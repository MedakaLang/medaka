# META
source_lines=2026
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

import driver.diagnostic_value.{Diag(..), diagIdText}
import driver.diagnostics.{diagIsError, loadErrorDiag}
import driver.import_edges.{importSpellings}
import driver.load_graph.{packageFaultsOf}
import driver.project_manifest.{readDeps}
import driver.search_roots.{targetSearchRoots}
import frontend.ast.{Loc(..)}
import frontend.parser.{parseLocatedResult}
import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import json.{Json(..), jArray, jObject}
import list.{drop, head, last, partition, reverse, sort, take, unique, zip}
import path.{normalize}
import string.{
  contains, endsWith, join, split, splitOnce, startsWith, stripPrefix,
  stripSuffix, trim
}
import support.path.{baseOf, canonicalOrSelf, dirOf}
import support.util.{gitAsksOnly, joinWith}
import tools.agent_symbols.{
  Coverage(..), Session, Snapshot, Source(..), coverageOf, isCurrent,
  openSnapshot, pathInSnapshot, projectSources, rootOf, secondPaths,
  snapshotRoot, sourceText
}
import driver.interface_files.{PreludeInputs(..)}
import tools.change_check.{
  ScopeCheck(..), checkScope, declaresMain, packageReaders, reachingPackages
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
-- files it held are another project's or programs of their own.  [chReached]
-- are those among them that do not differ and are judged as if they did, each
-- with why (`manifestsReaching`), and those git ignores, which no commit holds
-- to compare with.  [chAdded] are
-- the manifests among them that are new: one takes the files under it out of
-- the project above.  [chFreed] are the files under the directory of one that
-- is gone.
--
-- The other fields are the paths that no longer stand for what they did, so
-- that an import which read a module through one reads another now, or none.
-- [chGone] are those that are gone: a file, a directory, a link.  [chLinks] are
-- the links that changed and those with a changed path on the way to what they
-- stand for.  [chOutside] are the links that lead out of the repository, which
-- are not entered: those among them, and those the search for importers met.
-- [chRepos] are the git repositories of their
-- own, a submodule or one nested and untracked, that differ: git says no more
-- of one than that, so every `.mdk` file it lists is among [chFiles].
-- [chAbsent] are the submodules that are not checked out, and [chTurned] the
-- directories where something else was.  [chNames] are the names an import of
-- a module behind one of these paths has to write, and [chImporters] the files
-- whose imports write one.  They are looked for under the directory, or in the
-- whole project that holds it when a manifest above governs it: [chSearched]
-- is that project's directory.
public export data Change = Change {
  chFiles : List String,
  chManifests : List String,
  chReached : List (String, String),
  chAdded : List String,
  chFreed : List String,
  chGone : List String,
  chLinks : List String,
  chOutside : List String,
  chRepos : List String,
  chAbsent : List String,
  chTurned : List String,
  chNames : List String,
  chImporters : List String,
  chSearched : Option String,
} deriving (Eq, Debug)

-- Whether [change] holds nothing.  A submodule that is not checked out is no
-- change by itself, but the files that import through it are checked: git does
-- not say when it was last there.
export
nothingChanged : Change -> Bool
nothingChanged change = all isEmpty [
  change.chFiles,
  change.chManifests,
  change.chGone,
  change.chLinks,
  change.chRepos,
  change.chTurned,
  change.chImporters,
]

-- What differs from the commit [since] under the directory [dir], and the
-- manifest above it that governs it.
export
changedSince : String -> String -> <IO> Result String Change
changedSince dir since =
  if startsWith "-" since || trim since == "" then
    Err "`since` names a commit, such as `HEAD` or `origin/main`"
  else do
    tracked <- gitNames dir (differing ++ ["--relative", "-z", since, "--"])
    others <- gitNames dir untrackedNames
    added <- gitNames
      dir
      (differing ++ ["--diff-filter=A", "--relative", "-z", since, "--"])
    top <- gitNames dir ["rev-parse", "--show-toplevel"]
    indexed <- gitNames dir ["ls-files", "-s", "-z"]
    let above = canonicalOrSelf (trim (optionOr "." (head top)))
    let under = if dir == "." then identity else path => "\{dir}/\{path}"
    -- git names a repository of its own as a directory: a submodule by its
    -- path, one nested and untracked with a `/` after it.
    let named = map (name => under (optionOr name (stripSuffix "/" name)))
    let listed = unique (sort (named (tracked ++ others)))
    let submodules = map under (filterMap (entryOf gitlinkMode) indexed)
    -- A path the index holds as a link can be a file or a directory now.
    reaching <- linksReaching
      dir
      since
      above
      (filter isLink (map under (filterMap (entryOf linkMode) indexed)))
    let links = unique (sort (filter isLink listed ++ map fst reaching))
    let outside =
      filter
        (link => isDirectory link && not (isUnder above (canonicalOrSelf link)))
        links
    let repos = filter isRepository listed
    let absent = filter (path => not (isRepository path)) submodules
    let turned =
      filter
        (path =>
          isDirectory path
            && not (isLink path)
            && not (isRepository path)
            && not (any (== path) submodules))
        listed
    -- git lists the files of a repository of its own, and follows no link.
    let within = flatMap (reposWithin mostNested) repos
    inRepos <- traverse sourcesUnder within
    let paths =
      unique (sort (listed ++ flatMap snd reaching ++ flatMap identity inRepos))
    let gone = filter (path => importable path && isGone path) paths
    let fresh =
      unique
        (sort (filter fileExists (filter isManifest (named (added ++ others)))))
    let goneManifests =
      filter (path => isManifest path && not (fileExists path)) paths
    freed <- traverse (manifest => sourcesUnder (dirAt manifest)) goneManifests
    -- With the manifest that governed the directory from above gone, every
    -- file under the directory is another project's or a program of its own.
    let governing = manifestAbove dir since
    freedBelow <- if all fileExists governing then Ok [] else sourcesUnder dir
    -- The directories an import can name: one that holds other files than
    -- it did, and one that with a manifest that came or went is a package
    -- now, or no longer one.
    let held =
      filter (path => not (endsWith ".mdk" path)) gone
        ++ links
        ++ repos
        ++ absent
        ++ turned
    let packages = map dirAt (fresh ++ goneManifests)
    let places = held ++ packages
    let names =
      unique
        (sort (filterMap importName (filter (endsWith ".mdk") gone ++ places)))
    -- The manifests that name such a path as it was: a dependency by its
    -- directory reads another package now, or none.  A manifest that was
    -- edited can be another package as well, under another name.
    let edited = map dirAt (filter isManifest paths)
    -- A submodule that is checked out holds manifests git lists nothing of
    -- from here.
    let inside =
      flatMap manifestsInside (flatMap (reposWithin mostNested) submodules)
    let from = Since { snHome = above, snRev = since }
    -- A manifest git ignores is in no commit, so git does not say whether it
    -- differs, and it is judged as if it did: its package can be another
    -- one, under another name, to the manifests that depend on it.
    ignoredBelow <- gitNames dir ignoredManifests
    let unknown =
      unique
        (sort
          (filter
              (path => isManifest path && fileExists path)
              (map under ignoredBelow)
            ++ filter isIgnored governing))
    reaching <- manifestsReaching
      dir
      from
      inside
      held
      (unique (sort (packages ++ edited ++ map dirAt unknown)))
    -- Every file of a repository of its own that differs is taken as changed,
    -- and so is every manifest in it.
    let named = withThoseIn reaching (flatMap manifestsInside within)
    let naming =
      named
        ++ map
          (manifest => (
            manifest,
            "git ignores it, so whether it differs from \{since} is not known",
          ))
          (filter
            (manifest => not (any (pair => fst pair == manifest) named))
            unknown)
    -- A file of the project above the directory can import through such a
    -- path as well as one under it.
    let project = if isEmpty names then None else projectAbove dir
    sources <- if isEmpty names then
      Ok None
    else
      map Some (sourcesIn (option dir fst project))
    let fromDir = match project
      Some (up, below) =>
        path => option path under (stripPrefix "\{up}/\{below}/" path)
      None => identity
    let differs =
      filter isManifest paths
        ++ filter (manifest => not (any (== manifest) unknown)) governing
    let counted = unique (sort (filter isManifest paths ++ map fst naming))
    Ok
      Change {
        chFiles = filter fileExists (filter (endsWith ".mdk") paths),
        chManifests =
          counted ++ filter (above => not (any (== above) counted)) governing,
        chReached =
          filter
            (reached =>
              not (any (== fst reached) differs)
                && not (editedInPlace from (fst reached)))
            naming,
        chAdded = fresh,
        chFreed = unique (sort (flatMap identity freed ++ freedBelow)),
        chGone = gone,
        chLinks = links,
        chOutside =
          unique
            (sort
              (outside
                ++ option [] (found => map fromDir found.srOutside) sources)),
        chRepos = repos,
        chAbsent = absent,
        chTurned = turned,
        chNames = names,
        -- The search for importers enters no directory whose name starts
        -- with a dot; the files git lists in one are searched by the same
        -- names.
        chImporters =
          option [] (found => map fromDir (importersAmong names found)) sources
            ++ map
              fromDir
              (dotImporters (dotSources (option dir fst project)) names),
        chSearched = map fst project,
      }

-- The directory of the manifest that governs [dir] from above, and the path of
-- [dir] below it.  The nearest manifest inside the repository decides, and
-- with a manifest in [dir] itself none above governs it.
projectAbove : String -> <IO> Option (String, String)
projectAbove dir =
  if fileExists "\{dir}/medaka.toml" then
    None
  else match (gitSays dir "--show-cdup", gitSays dir "--show-prefix")
    (Some up, Some prefix) =>
      let segments = filter (/= "") (split "/" prefix)
      let levels = count (== "..") (split "/" up)
      let go above n =
        if n > levels || n > length segments then
          None
        else if fileExists "\{above}/medaka.toml" then
          Some (above, join "/" (drop (length segments - n) segments))
        else
          go (dirAbove above) (n + 1)
      go (dirAbove dir) 1
    _ => None

-- What `git rev-parse` prints for [what] in [dir].
gitSays : String -> String -> <IO> Option String
gitSays dir what =
  match runCommand "git" (gitAsksOnly ++ ["-C", dir, "rev-parse", what])
    Ok (0, said, _) => Some (trim said)
    _ => None

-- The paths that differ from a commit, by name.  Without `--no-renames` a path
-- that was renamed is listed under its new name alone, and the name it left is
-- not seen to be gone.  A submodule is listed whatever the repository's
-- settings say of ignoring one.
differing : List String
differing = [
  "diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-color",
  "--ignore-submodules=none"
]

untrackedNames : List String
untrackedNames = ["ls-files", "--others", "--exclude-standard", "-z"]

-- The mode of a link in git's index, and of a submodule.
linkMode : String
linkMode = "120000"

gitlinkMode : String
gitlinkMode = "160000"

-- The modes of a commit's entry that is a directory, and of one that is a
-- file.
treeMode : String
treeMode = "040000"

fileModes : List String
fileModes = ["100644", "100755"]

-- The path of a `git ls-files -s` entry of the mode [mode].
entryOf : String -> String -> Option String
entryOf mode entry = match splitOnce "\t" entry
  Some (about, path) if startsWith "\{mode} " about => Some path
  _ => None

isDirectory : String -> <IO> Bool
isDirectory path = isOk (listDir path)

isLink : String -> <IO> Bool
isLink path = isSymlink path == Ok True

-- Whether [path] is a git repository of its own: a directory, not a link, that
-- holds a `.git`.
isRepository : String -> <IO> Bool
isRepository path =
  isDirectory path
    && not (isLink path)
    && (fileExists "\{path}/.git" || isDirectory "\{path}/.git")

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
-- last segment of the path without `.mdk`.
importName : String -> Option String
importName path = match moduleStem path
  "" | "." | ".." => None
  name => Some name

-- The `.mdk` files under the directory [dir] that git lists there, tracked or
-- neither tracked nor ignored.  git follows no link and enters no repository
-- nested in the one [dir] is in.  None for a directory that is not there.
export
sourcesUnder : String -> <IO> Result String (List String)
sourcesUnder dir =
  if not (isDirectory dir) then
    Ok []
  else
    map
      (names =>
        filter
          fileExists
          (map (name => if dir == "." then name else "\{dir}/\{name}") names))
      (gitNames dir [
        "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
        "*.mdk"
      ])

-- ── the sources under the working directory ─────────────────────────────────

-- The source files under a directory, and what each imports.  [srFiles] are
-- their paths, a file a link stands for under the link's path as well: an
-- import is resolved from where the file is read.  [srOutside] are the links
-- to a directory that is not in the repository, which are not entered.
-- [srImports] gives the modules each import of a file may read, as the loader
-- spells them (`importSpellings`), or `None` for a file that cannot be read or
-- does not parse.  Every load that reads such a file fails in it, before the
-- change as after it, so the change makes nothing of what it would import.
-- [srHolding] are the files whose text holds one of some words.
public export data Sources = Sources {
  srFiles : List String,
  srOutside : List String,
  srImports : String -> <IO> Option (List (List String)),
  srHolding : List String -> <IO> List String,
}

-- Every path git lists under a directory, tracked or neither tracked nor
-- ignored.  git reads no file for this, so no attribute or setting of a file
-- hides one.
listedNames : List String
listedNames = ["ls-files", "--cached", "--others", "--exclude-standard", "-z"]

-- The most links to a directory a listing enters.
mostEntered : Int
mostEntered = 1000

-- With more words than this, every file is taken to hold one: a search of each
-- text for each word costs more than reading the imports of them all.
mostWords : Int
mostWords = 16

-- The sources under [dir].  The files are those git lists, outside the
-- directories whose name starts with a dot, as a project's are; the files
-- under a link to a directory of the repository are listed under the link.
-- The texts are read here and the imports are the parser's, so what is found
-- does not depend on how git would print a file or on how an import is
-- spaced.
export
sourcesIn : String -> <IO> Result String Sources
sourcesIn dir = do
  top <- gitNames dir ["rev-parse", "--show-toplevel"]
  let above = canonicalOrSelf (trim (optionOr "." (head top)))
  let outside = Ref []
  let entered = Ref 0
  -- The files under the directory at [real], named from [spelled].  [inside]
  -- are the directories this one was reached through.
  let listing inside spelled real = do
    names <- gitNames real listedNames
    let at name = if spelled == "." then name else "\{spelled}/\{name}"
    let shown = map at (filter (name => not (inDotDirectory name)) names)
    let files = filter fileExists (filter (endsWith ".mdk") shown)
    let links = filter (path => isLink path && isDirectory path) shown
    below <- traverse
      (link => match canonicalizePath link
        Ok target =>
          if any (== target) (real :: inside) then
            Ok []
          else if not (isUnder above target) then
            outside := link :: !outside
            Ok []
          else if !entered >= mostEntered then
            Err
              "more than \{intToString mostEntered} links to a directory were followed under the working directory"
          else
            entered := !entered + 1
            listing (real :: inside) link target
        Err _ => Ok [])
      links
    Ok (files ++ flatMap identity below)
  files <- listing [] dir (canonicalOrSelf dir)
  let texts = hmNew ()
  let textOf path = match hmGet path texts
    Some text => text
    None =>
      let text = toOption (readFile path)
      hmSet path text texts
      text
  let parsed = hmNew ()
  let importsOf path = match hmGet path parsed
    Some found => found
    None =>
      let found = andThen (textOf path) (text =>
        map importSpellings (toOption (parseLocatedResult text)))
      hmSet path found parsed
      found
  let all = unique (sort files)
  let holding words =
    if length words > mostWords then
      all
    else
      filter
        (path => match textOf path
          Some text => any (word => contains word text) words
          None => False)
        all
  Ok Sources {
    srFiles = all,
    srOutside = unique (sort !outside),
    srImports = importsOf,
    srHolding = holding,
  }

inDotDirectory : String -> Bool
inDotDirectory path = any (startsWith ".") (split "/" path)

-- The `.mdk` files git lists under [root] in a directory whose name starts
-- with a dot.
dotSources : String -> <IO> List String
dotSources root = match gitNames root (listedNames ++ ["--", "*.mdk"])
  Ok names =>
    filter
      fileExists
      (map
        (name => if root == "." then name else "\{root}/\{name}")
        (filter inDotDirectory names))
  Err _ => []

-- The files of [sources] whose imports write one of [names] as a segment of a
-- module's name.
export
importersAmong : List String -> Sources -> <IO> List String
importersAmong [] _ = []
importersAmong names sources =
  let wanted = hmNew ()
  each (name => hmSet name () wanted) names
  let isWanted module =
    any (segment => isSome (hmGet segment wanted)) (split "." module)
  let writes path = match sources.srImports path
    Some imports => any (any isWanted) imports
    None => False
  filter writes (sources.srHolding names)

-- The files [keep] admits, among [sources], that read one of the files
-- [targets] through an import, or read a file that does.  A file with no
-- manifest above it resolves an import from its own directory, or from the
-- directory of the program that reached it, which is above its own: so an
-- import of `a.b` in a file reads a target when `a/b.mdk` ends the target's
-- path and what is before it is the file's directory or above it.
--
-- A file is one file under every path that leads to it, so a target is
-- matched under each of its paths.  A reader is admitted once for each place it
-- is read at (`placeOf`): through a link in another directory it is another
-- program, which reads other imports.
readersOf : (String -> <IO> Bool) -> Sources -> List String -> <IO> List String
readersOf keep sources targets =
  let here = canonicalOrSelf "."
  let lexical path =
    normalize (if startsWith "/" path then path else "\{here}/\{path}")
  let spellings = hmNew ()
  each
    (path =>
      let real = canonicalOrSelf path
      hmSet real (lexical path :: optionOr [] (hmGet real spellings)) spellings)
    sources.srFiles
  let marksOf path =
    lexical path :: optionOr [] (hmGet (canonicalOrSelf path) spellings)
  let seen = hmNew ()
  each (target => hmSet (placeOf target) () seen) targets
  let admitted path =
    let place = placeOf path
    if isSome (hmGet place seen) then
      False
    else
      hmSet place () seen
      True
  let byStemOf marks =
    let byStem = hmNew ()
    each
      (mark =>
        let stem = moduleStem mark
        hmSet stem (mark :: optionOr [] (hmGet stem byStem)) byStem)
      marks
    byStem
  -- The marks of [byStem] that an import of the file at [path] can read.
  let marksRead byStem path =
    let home = dirAt (lexical path)
    let reads module =
      let segments = split "." module
      let ending = "/\{join "/" segments}.mdk"
      filter
        (mark => match stripSuffix ending mark
          Some above => isUnder above home
          None => False)
        (optionOr [] (hmGet (optionOr "" (last segments)) byStem))
    match sources.srImports path
      Some imports => flatMap (flatMap reads) imports
      None => []
  -- Each place is admitted once, so the search ends.
  let go marks =
    if isEmpty marks then
      []
    else
      let byStem = byStemOf marks
      let stems = unique (sort (map moduleStem marks))
      let found =
        filter
          (path =>
            keep path && not (isEmpty (marksRead byStem path)) && admitted path)
          (sources.srHolding stems)
      found ++ go (unique (sort (flatMap marksOf found)))
  go (unique (sort (flatMap marksOf targets)))

-- Where the file at [path] is read: its directory as the system resolves it,
-- and its own name, a link not followed.  A program that starts there reads
-- its imports from that directory, so two paths to one file in two
-- directories are two programs.
export
placeOf : String -> <IO> String
placeOf path = "\{homeOf path}/\{baseOf path}"

-- The directory of the file at [path] as the system resolves it: where a
-- program that starts at the file reads its imports from.
export
homeOf : String -> <IO> String
homeOf path = canonicalOrSelf (dirAt path)

-- The manifests above [dir] inside its git repository, nearest first, as
-- paths from [dir].
manifestsAbove : String -> <IO> List String
manifestsAbove dir = match gitSays dir "--show-cdup"
  Some up =>
    let go above n =
      if n <= 0 then
        []
      else
        let manifest = "\{above}/medaka.toml"
        (if fileExists manifest then [manifest] else [])
          ++ go (dirAbove above) (n - 1)
    go (dirAbove dir) (count (== "..") (split "/" up))
  None => []

-- Whether [path] is a directory, with no manifest of its own, that the commit
-- [since] does not hold: one git does not track, or does not see (an empty
-- one), or that came since.
newDirectory : Since -> String -> <IO> Bool
newDirectory since path =
  isDirectory path
    && not (fileExists "\{path}/medaka.toml")
    && not (heldAs [treeMode, gitlinkMode, linkMode] since path)

-- The entry of the directory [at] that shadows a dependency named [name] and
-- that the commit [since] does not hold: the directory of that name, or the
-- module `<name>.mdk`, as the loader looks for them (`shadowedBy`).
newEntry : Since -> String -> String -> <IO> Option String
newEntry since at name =
  let sub = if at == "." then name else "\{at}/\{name}"
  let file = "\{sub}.mdk"
  if fileExists file && not (heldAs (linkMode :: fileModes) since file) then
    Some file
  else if newDirectory since sub then
    Some sub
  else
    None

-- Whether the commit [since] holds an entry of one of [modes] at [path].  A
-- link it holds there counts whatever the link stood for.
heldAs : List String -> Since -> String -> <IO> Bool
heldAs modes since path = match revisionAt since (dirAt path)
  None => False
  Some commit =>
    let asked = ["ls-tree", "-z", commit, "--", baseOf path]
    match gitNames (dirAt path) asked
      Ok (entry :: _) => any (mode => startsWith "\{mode} " entry) modes
      _ => False

-- The commit a change is counted from: [snRev], in the repository whose top
-- directory is [snHome].
data Since = Since { snHome : String, snRev : String }

-- The commit that [since] stands for in the repository the directory [at] is
-- in: itself in its own repository, and the commit recorded there in a
-- repository that one records as its own.  A repository no other records is
-- asked for `HEAD`.  None where that commit records no such repository, or
-- [at] is in none.
revisionAt : Since -> String -> <IO> Option String
revisionAt since at = do
  top <- gitSays at "--show-toplevel"
  revisionIn since (canonicalOrSelf top)

revisionIn : Since -> String -> <IO> Option String
revisionIn since top =
  if top == since.snHome then
    Some since.snRev
  else match gitSays top "--show-superproject-working-tree"
    Some outer if outer /= "" && canonicalOrSelf outer /= top => do
      let over = canonicalOrSelf outer
      let inOuter = optionOr top (stripPrefix "\{over}/" top)
      commit <- revisionIn since over
      match gitNames over ["ls-tree", "-z", commit, "--", inOuter]
        Ok (entry :: _) => recordedCommit entry
        _ => None
    _ => Some "HEAD"

-- The commit a `git ls-tree` entry records for a repository of its own.
recordedCommit : String -> Option String
recordedCommit entry = match split " " (option entry fst (splitOnce "\t" entry))
  [mode, _, commit] if mode == gitlinkMode => Some commit
  _ => None

-- The manifests whose project is judged as if they had changed, each with
-- why.  A package's name and its own dependencies, and the directories that
-- have the name of one, are judged in every build that reaches the package,
-- whether or not a file imports it.  Three searches give them:
--
--   * a manifest under [dir] that writes, in quotes, a path which read from
--     the manifest's directory is one of [places] or under one, or is one of
--     [packages], as a dependency's directory is written;
--   * a manifest asked whose dependencies lead to such a path through any
--     number of packages;
--   * a manifest asked whose build has a directory or a module named like a
--     dependency which the commit [since] does not hold (`newEntry`): in the
--     package that declares the dependency, or in the manifest's own
--     directory.
--
-- The manifests asked are those under [dir], those of [inside] (the ones in a
-- repository of its own that git lists nothing of), and those above [dir]
-- inside its git repository.  The dependencies are read from each package's
-- manifest where it is, as a load reads them, so a package git does not list
-- is still passed through.
manifestsReaching : String ->
  Since ->
  List String ->
  List String ->
  List String ->
  <IO> Result String (List (String, String))
manifestsReaching dir since inside places packages =
  let here = canonicalOrSelf "."
  let quiet = isEmpty places && isEmpty packages
  let under base path = if startsWith "/" path then path else "\{base}/\{path}"
  let from base path = normalize (under base path)
  -- A directory is the same one under each of its spellings, so a path is
  -- compared as it is written and as the system resolves it, which follows
  -- a link before the `..` after it.
  let spellings path =
    let written = under here path
    [normalize written, resolvedPath written]
  let within = flatMap spellings places
  let exactly = flatMap spellings packages
  let names path =
    not quiet
      && any
        (spelled =>
          any (== spelled) exactly || any (mark => isUnder mark spelled) within)
        (spellings path)
  -- The dependencies are the ones the loader reads from the manifest.  Any
  -- other quoted text of it is taken as a path as well, which only adds.
  let writes manifest =
    let home = from here (dirAt manifest)
    let quoted = match readFile manifest
      Ok text => filter (/= "") (quotedTexts text)
      Err _ => []
    not quiet
      && (any (dep => names (snd dep)) (readDeps (dirAt manifest))
        || any (text => names (under home text)) quoted)
  -- The packages the manifests asked lead to, each read once: its
  -- dependencies and their names, the packages that depend on it, whether a
  -- spelling it is written under is such a path, and the new entry in it
  -- that has the name of one of its dependencies.
  let resolved = hmNew ()
  let depsOf = hmNew ()
  let declared = hmNew ()
  let readers = hmNew ()
  let called = hmNew ()
  let everyName = Ref []
  let found = Ref []
  let clashed = Ref []
  let visit package = match hmGet package resolved
    Some real => real
    None =>
      let real = canonicalOrSelf package
      hmSet package real resolved
      if names package then found := real :: !found
      if isNone (hmGet real depsOf) then
        hmSet real [] depsOf
        let lines = readDeps package
        hmSet real (map fst lines) declared
        each
          (name =>
            if isNone (hmGet name called) then
              hmSet name () called
              everyName := name :: !everyName)
          (map fst lines)
        match filterMap (newEntry since package) (map fst lines)
          entry :: _ => clashed := (real, entry) :: !clashed
          [] => ()
        let deps = map (dep => visit (snd dep)) lines
        hmSet real deps depsOf
        each
          (dep => hmSet dep (real :: optionOr [] (hmGet dep readers)) readers)
          deps
      real
  -- Every package from which such a path is reached, by one walk back from
  -- the ones found.
  let leading = hmNew ()
  let spread real =
    if isNone (hmGet real leading) then
      hmSet real () leading
      each spread (optionOr [] (hmGet real readers))
  -- The entry with a dependency's name that a package has or reaches, by one
  -- walk back from each package that has one.
  let clashOf = hmNew ()
  let spreadClash entry real =
    if isNone (hmGet real clashOf) then
      hmSet real entry clashOf
      each (spreadClash entry) (optionOr [] (hmGet real readers))
  -- The names of the dependencies declared in the build of the package at
  -- [home], which is walked only for a package that has a candidate.
  let namesFrom home =
    let met = hmNew ()
    let go real =
      if isSome (hmGet real met) then
        []
      else
        hmSet real () met
        optionOr [] (hmGet real declared)
          ++ flatMap go (optionOr [] (hmGet real depsOf))
    go home
  let clashText entry =
    "\{entry} has the name of a dependency, and the commit \{since.snRev} does not hold it"
  map
    (listed =>
      let below =
        map (name => if dir == "." then name else "\{dir}/\{name}") listed
      let written = filter writes below
      let asked = below ++ inside ++ manifestsAbove dir
      let homes = map (manifest => (manifest, visit (dirAt manifest))) asked
      each spread !found
      each (pair => spreadClash (snd pair) (fst pair)) (reverse !clashed)
      let leads home =
        any
          (dep => isSome (hmGet dep leading))
          (optionOr [] (hmGet home depsOf))
      -- An entry of the build's own root shadows a dependency declared
      -- anywhere in the build, which a root with no dependency has none of.
      let rootClash manifest home =
        let fresh =
          if isEmpty (optionOr [] (hmGet home depsOf)) then
            []
          else
            filterMap
              (name =>
                map
                  (entry => (name, entry))
                  (newEntry since (dirAt manifest) name))
              !everyName
        match fresh
          [] => None
          hits =>
            let reached = namesFrom home
            map
              (hit => clashText (snd hit))
              (head (filter (hit => any (== fst hit) reached) hits))
      let why entry =
        let (manifest, home) = entry
        if any (== manifest) written then
          Some (
            manifest,
            "it writes a path named above or the directory of a changed manifest",
          )
        else match hmGet home clashOf
          Some shadow => Some (manifest, clashText shadow)
          None =>
            if leads home then
              Some (
                manifest,
                "its dependencies lead to a path named above or to the package of a changed manifest",
              )
            else
              map (text => (manifest, text)) (rootClash manifest home)
      filterMap why homes)
    (gitNames dir listedManifests)

-- [reaching], and each of [manifests] it does not hold, which are those of
-- the repositories of their own that differ.
withThoseIn : List (String, String) -> List String -> <IO> List (String, String)
withThoseIn reaching manifests =
  let reached = hmNew ()
  each (entry => hmSet (fst entry) () reached) reaching
  reaching
    ++ map
      (manifest =>
        (manifest, "it is in a git repository of its own that differs"))
      (filter (manifest => isNone (hmGet manifest reached)) manifests)

-- The manifests git lists in the repository of its own at [repo].
manifestsInside : String -> <IO> List String
manifestsInside repo = match gitNames repo listedManifests
  Ok found => map (name => "\{repo}/\{name}") found
  Err _ => []

-- The repository of its own at [repo], and those it records as its own in
-- turn, [depth] of them deep at most.
reposWithin : Int -> String -> <IO> List String
reposWithin depth repo =
  if depth <= 0 || not (isRepository repo) then
    []
  else
    let nested = match gitNames repo ["ls-files", "-s", "-z"]
      Ok indexed =>
        map
          (name => "\{repo}/\{name}")
          (filterMap (entryOf gitlinkMode) indexed)
      Err _ => []
    repo :: flatMap (reposWithin (depth - 1)) nested

-- How many repositories deep, one inside the next, files and manifests are
-- looked for.
mostNested : Int
mostNested = 8

-- The manifests git lists under the directory it is run in: tracked, or not
-- tracked and not ignored.
listedManifests : List String
listedManifests = [
  "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
  "medaka.toml", "*/medaka.toml"
]

-- The manifests under the directory git is run in that it ignores by their
-- own name.  A directory git ignores is listed as itself and not entered, so a
-- manifest inside one is not among them.
ignoredManifests : List String
ignoredManifests = [
  "ls-files", "--others", "--ignored", "--exclude-standard", "--directory",
  "-z", "--", "medaka.toml", "*/medaka.toml"
]

-- Whether git ignores the manifest at [manifest].
isIgnored : String -> <IO> Bool
isIgnored manifest =
  match (gitNames (dirAt manifest) [
    "ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--",
    "medaka.toml"
  ])
    Ok (_ :: _) => True
    _ => False

-- [path] as the system resolves it, as far as it exists: a directory that is
-- gone is still under the directory its path led to, with every link before
-- it followed.
resolvedPath : String -> <IO> String
resolvedPath path =
  if fileExists path || isDirectory path then
    canonicalOrSelf path
  else match (dirOf path, baseOf path)
    ("", _) => path
    (above, name) if above /= path => normalize "\{resolvedPath above}/\{name}"
    _ => path

-- The texts between double quotes in [text].
quotedTexts : String -> List String
quotedTexts text = everyOther (drop 1 (split "\"" text))
  where
    everyOther (inside :: _ :: rest) = inside :: everyOther rest
    everyOther [inside] = [inside]
    everyOther [] = []

-- The change that is the files [files] and the manifests [manifests], and no
-- path that is gone or stands for something else.
export
changeOf : List String -> List String -> Change
changeOf files manifests = Change {
  chFiles = files,
  chManifests = manifests,
  chReached = [],
  chAdded = [],
  chFreed = [],
  chGone = [],
  chLinks = [],
  chOutside = [],
  chRepos = [],
  chAbsent = [],
  chTurned = [],
  chNames = [],
  chImporters = [],
  chSearched = None,
}

-- ── links ────────────────────────────────────────────────────────────────────

-- The links [links] with a changed path of the repository at [above] on the
-- way to what they stand for, each with the paths through it that changed: the
-- link itself, and the path through it when it stands for a directory above
-- the changed path.  The changed paths are the whole repository's: a link can
-- lead out of [dir].
linksReaching : String ->
  String ->
  String ->
  List String ->
  <IO> Result String (List (String, List String))
linksReaching _ _ _ [] = Ok []
linksReaching dir since above links = do
  tracked <- gitNames dir (differing ++ ["-z", since, "--"])
  others <- gitNames dir (untrackedNames ++ ["--full-name", "--", ":/"])
  let place name = "\{above}/\{optionOr name (stripSuffix "/" name)}"
  -- A changed path as git names it and as it resolves: a link that changed is
  -- on the way to another under the first, and is what it stands for under
  -- the second.
  let changed =
    unique
      (sort
        (flatMap
          (name => [normalize (place name), realOrWritten (place name)])
          (tracked ++ others)))
  Ok (flatMap (reachedBy changed) links)

-- The real path of [path], or the path as written, tidied, when nothing is
-- there to resolve.
realOrWritten : String -> <IO> String
realOrWritten path = resultOrElse (_ => normalize path) (canonicalizePath path)

-- How many links are followed on the way to what one stands for.
mostHops : Int
mostHops = 40

-- The links met on the way from the absolute path [path] to what it stands
-- for, and that path, which need not be there: each segment that is a link is
-- replaced by the link's text, as the system does, one link after another.
trailOf : String -> <IO> (List String, String)
trailOf path = walk mostHops [] "" (split "/" path)
  where
    walk _ met done [] = (met, if done == "" then "/" else done)
    walk hops met done (segment :: rest)
      | segment == "" || segment == "." = walk hops met done rest
      | segment == ".." = walk hops met (parentOf done) rest
      | otherwise =
        let next = "\{done}/\{segment}"
        match (hops > 0, readLink next)
          (True, Ok text) =>
            walk
              (hops - 1)
              (next :: met)
              (if startsWith "/" text then "" else done)
              (split "/" text ++ rest)
          _ => walk hops met next rest
    parentOf done =
      let segments = split "/" done
      join "/" (take (length segments - 1) segments)

-- [link] with the paths through it that changed, when one of the paths
-- [changed] is on the way to what it stands for, is under one that is, or is
-- above one.
reachedBy : List String -> String -> <IO> List (String, List String)
reachedBy changed link =
  let (met, target) = trailOf "\{canonicalOrSelf (dirAt link)}/\{baseOf link}"
  let marks = target :: met
  let through =
    flatMap
      (path => match stripPrefix "\{target}/" path
        Some rest => ["\{link}/\{rest}"]
        None =>
          if any (mark => isUnder mark path || isUnder path mark) marks then
            [link]
          else
            [])
      changed
  if isEmpty through then [] else [(link, unique (sort through))]

-- The manifest above [dir] that governs it, when it differs from [since], is new
-- or is gone, or git ignores it.  The nearest decides: one further up is another
-- project's, and with a manifest in [dir] itself none above governs it.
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
      (Ok [], Ok []) if fileExists manifest =>
        if isIgnored manifest then [manifest] else []
      (Ok [], Ok []) => nearestAbove since (dirAbove up) (levels - 1)
      (Ok _, Ok _) => [manifest]
      _ => []

-- Whether the file at [path] differs, now or from the commit [since], in the
-- repository it is in, which is another one than the working directory's for
-- a file inside a submodule, and lists a file above the working directory
-- that the changed names leave out.
editedInPlace : Since -> String -> <IO> Bool
editedInPlace since path =
  let at = dirAt path
  let now = gitNames at ["status", "--porcelain", "-z", "--", baseOf path]
  let sinceThen = match revisionAt since at
    Some commit =>
      gitNames at ["diff", "--name-only", "-z", commit, "--", baseOf path]
    None => Err "the commit does not record the repository"
  match (now, sinceThen)
    (Ok [], Ok []) => False
    _ => True

isManifest : String -> Bool
isManifest path = path == "medaka.toml" || endsWith "/medaka.toml" path

gitNames : String -> List String -> <IO> Result String (List String)
gitNames dir args =
  let asked = gitAsksOnly ++ asWritten ++ ["-C", dir] ++ args
  match runCommand "git" asked
    Ok (0, out, _) => Ok (filter (/= "") (split "\0" out))
    Ok (_, _, err) if contains "ot a git repository" err =>
      Err "the working directory is not in a git repository"
    Ok (_, _, err) =>
      Err "git could not say which files changed (\{firstLine err})"
    Err why => Err "git could not be run (\{why})"

-- A user's settings that change which names git prints, set as the calls
-- here read them: `diff.relative` leaves out the paths outside the directory
-- git is run in, and names the others from it.
asWritten : List String
asWritten = ["-c", "diff.relative=false"]

firstLine : String -> String
firstLine text = match split "\n" (trim text)
  first :: _ => first
  [] => ""

-- What a check of files with their dependents says.  [cdFiles] are the
-- `{"file", "diagnostics"}` entries to report, [cdLines] the answer's text for the
-- projects, and [cdProjects] a member for each.  [cdAlone] are the files that are
-- programs of their own, which no check here read, and [cdReaders] those with no
-- manifest above them that read one of them.  The caller checks both
-- (`tools.mcp_programs.checkedPrograms`), the readers while it has time.  [cdUnread] are
-- those of [cdAlone] that have a project above them whose walk did not read
-- them.
public export data Changed = Changed {
  cdFiles : List Json,
  cdLines : List String,
  cdProjects : List Json,
  cdErrors : Int,
  cdAlone : List String,
  cdUnread : List String,
  cdReaders : List String,
}

mostNamed : Int
mostNamed = 20

outsideLine : String -> String
outsideLine link =
  "INCOMPLETE: \{link} is a link that leads out of the repository, so the files behind it were not looked at."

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
  PreludeInputs ->
  Int ->
  Option Int ->
  String ->
  Change ->
  <IO> Changed
checkWithDependents session toolchain limit within dir change =
  let files = change.chFiles
  let manifests = change.chManifests
  let stdlibDir = toolchain.pnStdlibDir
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
      let place = placeOf file
      if isNone (hmGet place standing) then
        hmSet place () standing
        alone := file :: !alone
  -- A file is listed once for each place it is read at ([placeOf]): a link
  -- to it in another directory is another program.
  let listed = hmNew ()
  let changedIn =
    root file =>
      let place = placeOf file
      if isNone (hmGet place listed) then
        hmSet place () listed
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
  let (readers, unread) = match reverse !alone
    [] => ([], [])
    standing => match sourcesIn dir
      Ok sources => (
        readersOf outsideProjects sources standing,
        map
          outsideLine
          (filter
            (link => not (any (== link) change.chOutside))
            sources.srOutside),
      )
      Err why => (
        [],
        [
          "INCOMPLETE: \{why}, so the files with no manifest above them that read a changed file were not looked for.",
        ],
      )
  let readerLines =
    unread
      ++ (match length readers
        0 => []
        1 => [
          "1 file with no manifest above it reads a changed file through its imports.",
        ]
        n => [
          "\{intToString n} files with no manifest above them read a changed file through their imports.",
        ])
  let pathLines =
    map (path => "\{path} is gone.") change.chGone
      ++ map
        (link => "\{link} is a link, and what it stands for differs.")
        (filter (link => not (any (== link) change.chOutside)) change.chLinks)
      ++ map outsideLine change.chOutside
      ++ map
        (repo =>
          "\{repo} is a git repository of its own, and differs: every .mdk file git lists in it is taken as changed.")
        change.chRepos
      ++ map
        (path => "\{path} is a submodule that is not checked out.")
        change.chAbsent
      ++ map
        (path => "\{path} is a directory now, and was not one.")
        change.chTurned
      ++ reachedLines change.chReached
  let searched = match change.chSearched
    Some project => "in the project at \{project}"
    None => "under the working directory"
  let importerLines = match (change.chNames, length change.chImporters)
    ([], _) => []
    (names, 0) =>
      ["No file \{searched} writes an import that names \{quoted names}."]
    (names, 1) => [
      "The 1 file \{searched} whose imports name \{quoted names} is checked as a changed file.",
    ]
    (names, n) => [
      "The \{intToString n} files \{searched} whose imports name \{quoted names} are checked as changed files.",
    ]
  -- Whether the directory [held] holds [file].  The working directory, and one
  -- written with `..` above it, hold every file named from it.
  let holds held file =
    isUnder held file || held == "." || held == ".." || endsWith "/.." held
  let governed = hmNew ()
  let wholes = Ref []
  let govern =
    root =>
      if isNone (hmGet (canonicalOrSelf root) governed) then
        wholes := root :: !wholes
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
        -- still, and that project did not change.
        each
          (file =>
            if holds (dirAt manifest) file
              && not (isProject stdlibDir (rootOf stdlibDir file)) then
              standAlone file)
          change.chFreed)
    manifests
  -- A project's walk enters no directory whose name starts with a dot.  A
  -- program in one is checked under the manifest above it all the same, so it
  -- is a changed file of a project whose manifest changed: the project's check
  -- does not hold it, and it is checked alone.
  each
    (root =>
      each
        (file =>
          if canonicalOrSelf (rootOf stdlibDir file)
            == canonicalOrSelf root then
            changedIn root file)
        (dotSources root))
    (reverse !wholes)
  -- The projects whose manifest is taken as changed, with why.
  let taken = hmNew ()
  each
    (reached =>
      hmSet
        (canonicalOrSelf (rootOf stdlibDir (dirAt (fst reached))))
        (snd reached)
        taken)
    change.chReached
  let changedRoots = reverse !order
  let changed = hmNew ()
  each (root => hmSet (canonicalOrSelf root) () changed) changedRoots
  -- A path that is gone, or stands for something else, changed the project it
  -- is in, which may have no file left to check.
  let goneRoots =
    unique
      (sort
        (filter
          (isProject stdlibDir)
          (map
            (path => rootOf stdlibDir (dirAt path))
            (change.chGone ++ change.chTurned ++ change.chLinks))))
  let reached = hmNew ()
  each
    (root => hmSet (canonicalOrSelf root) () reached)
    (changedRoots ++ goneRoots)
  -- A project that reads a changed one has its files that import the changed
  -- package checked as well.  The projects looked at are the working
  -- directory's, the one each changed project lies inside, and those of the
  -- manifests git lists under [dir].
  let below =
    if isEmpty changedRoots && isEmpty goneRoots then
      []
    else match gitNames dir listedManifests
      Ok listed =>
        map
          (name => dirAt (if dir == "." then name else "\{dir}/\{name}"))
          listed
      Err _ => []
  let around = hmNew ()
  let readingRoots = Ref []
  let reaching = Ref []
  let partial = Ref []
  -- A project that reads a reached package is read to find the files that
  -- import it, which takes the time a check of it would.  Of the projects
  -- found by their manifests under [dir], one the call's seconds do not reach
  -- is named, and not read.
  let late = Ref []
  each
    ((place, bounded) =>
      let home = rootOf stdlibDir place
      let real = canonicalOrSelf home
      if isNone (hmGet real around) && isProject stdlibDir home then
        hmSet real Reading { rdPackages = [], rdFiles = [] } around
        match reachingPackages home reached
          [] => ()
          _ if bounded && not (mayStart ()) => late := home :: !late
          packages =>
            reaching := (home, packages) :: !reaching
            let snap = openSnapshot session stdlibDir home
            match packageReaders snap packages
              -- A walk that stopped at its limit found no importer among the
              -- files it read, and read not all.
              [] =>
                if not (coverageOf snap).cvWhole then
                  let line =
                    "INCOMPLETE: the project at \{home} reads \{reachedPackages packages} and has more files and directories than one call reads, so its files that import the package were not all read, and none was checked."
                  partial := line :: !partial
              files =>
                hmSet
                  real
                  Reading { rdPackages = packages, rdFiles = files }
                  around
                if isNone (hmGet real changed) then
                  readingRoots := home :: !readingRoots)
    (map
        (place => (place, False))
        ("." :: map dirAbove (changedRoots ++ goneRoots))
      ++ map (place => (place, True)) below)
  let lateLines = match reverse !late
    [] => []
    homes => [
      "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the \{intToString (optionOr 0 within)} seconds of the call being over (`seconds` gives it more): \{joinWith ", " (take mostNamed homes)}\{if length homes > mostNamed then " and \{intToString (length homes - mostNamed)} more" else ""}",
    ]
  let partRoots = changedRoots ++ reverse !readingRoots
  let parts =
    map
      (root =>
        let real = canonicalOrSelf root
        let reading =
          optionOr Reading { rdPackages = [], rdFiles = [] } (hmGet real around)
        let extent =
          if isNone (hmGet real governed) then
            InPart
          else
            option ManifestDiffers TakenAsChanged (hmGet real taken)
        let part =
          partCheck
            session
            toolchain
            limit
            mayStart
            root
            reading
            extent
            (reverse (optionOr [] (hmGet root roots)))
        (real, reading, extent, part))
      partRoots
  -- A project's walk enters no directory whose name starts with a dot, and
  -- neither does the search for the readers of a file with no manifest above
  -- it, so a program in one is no dependent of a file it reads.  It is found
  -- by the names its imports write: an import that reads a file writes the
  -- file's name, and one that reads a package writes the package's.  A
  -- changed file in such a directory is a name as well: the walk does not
  -- hold it, so no dependent of it is known.  The importers of a path that
  -- is gone are changed files already ([chImporters]), found here by their
  -- names as the others are, and so is every such file of a project whose
  -- manifest changed.
  let partNames =
    map
      ((root, (_, _, extent, part)) =>
        if isWhole extent then
          (root, [])
        else
          (
            root,
            map
              moduleStem
              (part.pkHeld
                ++ part.pkOutside
                ++ part.pkImporting
                ++ part.pkScope.skDependents),
          ))
      (zip partRoots parts)
  let packageNames =
    filter
      ((home, _) => isNone (hmGet (canonicalOrSelf home) governed))
      (reverse !reaching)
  let ownDots =
    root =>
      let real = canonicalOrSelf root
      filter
        (file => canonicalOrSelf (rootOf stdlibDir file) == real)
        (dotSources root)
  let partDots =
    flatMap
      ((root, names) =>
        if isEmpty names then [] else dotReaders (ownDots root) names)
      (partNames ++ packageNames)
  -- A file with no manifest above it is read by the files under the
  -- directory.
  let aloneNames = map moduleStem (reverse !alone ++ readers)
  let bare =
    if isEmpty aloneNames then
      []
    else
      filter
        (file => not (isProject stdlibDir (rootOf stdlibDir file)))
        (dotSources dir)
  -- A file is one file under every spelling of its path, and a changed one
  -- is checked already.
  let met = hmNew ()
  let unlisted =
    file =>
      let place = placeOf file
      if isSome (hmGet place met)
        || isSome (hmGet place listed)
        || isSome (hmGet place standing) then
        False
      else
        hmSet place () met
        True
  let dotted = filter unlisted (unique (sort partDots))
  let dottedBare = filter unlisted (dotReaders bare aloneNames)
  let dottedLines = match dotted ++ dottedBare
    [] => []
    files => [
      "In a directory whose name starts with a dot, where no dependent is looked for, \{counted (length files) "file"} \{if length files == 1 then "writes" else "write"} an import that names what the change reaches: \{joinWith ", " (take mostNamed files)}\{if length files > mostNamed then " and \{intToString (length files - mostNamed)} more" else ""}",
    ]
  -- One mistake is told once.  A part reports an error of a file of another
  -- project it reads, which that project's part reports as well: it is told
  -- under the project its file is in when that part has it, and under the
  -- first part that has it otherwise.
  let tellers = hmNew ()
  let errorsOf part = filter (f => diagIsError f.fdDiag) part.pkScope.skFindings
  each
    ((real, _, _, part) =>
      each
        (f =>
          if canonicalOrSelf (rootOf stdlibDir f.fdFile) == real then
            hmSet (errorMark f) real tellers)
        (errorsOf part))
    parts
  each
    ((real, _, _, part) =>
      each
        (f =>
          let mark = errorMark f
          if isNone (hmGet mark tellers) then hmSet mark real tellers)
        (errorsOf part))
    parts
  let reports =
    map
      ((real, reading, extent, part) =>
        projectReport
          toolchain
          within
          reading
          extent
          (f =>
            diagIsError f.fdDiag && hmGet (errorMark f) tellers /= Some real)
          part)
      parts
  let several = length reports > 1
  Changed {
    cdFiles = flatMap (r => r.prFiles) reports,
    cdLines =
      pathLines
        ++ addedLines
        ++ importerLines
        ++ readerLines
        ++ dottedLines
        ++ reverse !partial
        ++ lateLines
        ++ flatMap
          (r => if several then "In \{r.prRoot}:" :: r.prLines else r.prLines)
          reports,
    cdProjects = map (r => r.prJson) reports,
    cdErrors = sum (map (r => r.prErrors) reports),
    cdAlone = reverse !alone ++ flatMap (r => r.prOutside) reports,
    cdUnread = flatMap (r => r.prOutside) reports ++ dotted,
    cdReaders = readers ++ dotted ++ dottedBare,
  }

-- The files among [files] whose imports write one of [names] as a segment
-- of a module's name, and those whose imports write the name of one of these
-- in turn.  A file that does not parse writes no import that is known.
dotReaders : List String -> List String -> <IO> List String
dotReaders = filesNaming True

-- The files among [files] whose imports write one of [names] themselves.
dotImporters : List String -> List String -> <IO> List String
dotImporters = filesNaming False

-- The files among [files] whose imports write one of [names] as a segment of
-- a module's name; with [inTurn], those that write the name of one of these
-- as well.
filesNaming : Bool -> List String -> List String -> <IO> List String
filesNaming _ [] _ = []
filesNaming _ _ [] = []
filesNaming inTurn files names =
  let wanted = hmNew ()
  each (name => hmSet name () wanted) names
  let importsOf file =
    optionOr
      []
      (andThen (toOption (readFile file)) (text =>
        map importSpellings (toOption (parseLocatedResult text))))
  let isWanted module =
    any (segment => isSome (hmGet segment wanted)) (split "." module)
  importClosure
    (name => if inTurn then hmSet name () wanted)
    ((_, spellings) => any (any isWanted) spellings)
    (map (file => (file, importsOf file)) files)

-- The files of [rest] that [reads] admits, each adding its module's name
-- through [add], and then those it admits for that, until none is added.
importClosure : (String -> <IO> Unit) ->
  ((String, List (List String)) -> <IO> Bool) ->
  List (String, List (List String)) ->
  <IO> List String
importClosure add reads rest = go rest
  where
    go left = match partition reads left
      ([], _) => []
      (hit, miss) =>
        each ((file, _) => add (moduleStem file)) hit
        map fst hit ++ go miss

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

-- Whether every file of a project is checked, and why: its manifest differs,
-- or is taken as changed for the reason given.
data Whole = InPart | ManifestDiffers | TakenAsChanged String

-- A line for each reason a manifest is taken as changed, with the manifests it
-- holds of in the order of their names, the first `mostReachedNamed` of them.
export
reachedLines : List (String, String) -> List String
reachedLines reached =
  map
    (why =>
      let manifests = sort (map fst (filter (pair => snd pair == why) reached))
      let more = length manifests - mostReachedNamed
      let rest = if more > 0 then " and \{intToString more} more" else ""
      "Taken as a changed manifest, since \{why}: \{joinWith ", " (take mostReachedNamed manifests)}\{rest}.")
    (unique (sort (map snd reached)))

mostReachedNamed : Int
mostReachedNamed = 20

data ProjectReport = ProjectReport {
  prRoot : String,
  prFiles : List Json,
  prLines : List String,
  prJson : Json,
  prErrors : Int,
  -- the files asked for that the project's snapshot does not hold
  prOutside : List String,
}

-- What the check of a project's part found, before it is worded
-- (`projectReport`): the snapshot, the files asked for that it holds and
-- those it does not, the other files of a project whose manifest changed,
-- the files that import a reached package, and the check of them all.
data PartCheck = PartCheck {
  pkSnap : Snapshot,
  pkHeld : List String,
  pkOutside : List String,
  pkUnder : List String,
  pkImporting : List String,
  pkScope : ScopeCheck,
}

isWhole : Whole -> Bool
isWhole InPart = False
isWhole (ManifestDiffers | TakenAsChanged _) = True

-- What marks one error among those of several parts: its file, whatever
-- path a part reads it through, its range, its code and what it says.  Two
-- faults of one manifest have no range and one code, and differ in what
-- they say.
errorMark : Finding -> <IO> String
errorMark f =
  let (Diag _ code said loc _ _ _) = f.fdDiag
  let at = match loc
    Some (Loc _ sl sc el ec) => "\{sl}:\{sc}:\{el}:\{ec}"
    None => "-"
  "\{canonicalOrSelf f.fdFile}\t\{at}\t\{diagIdText code}\t\{manifestsByPlace said}"

-- [text] with each word that names a manifest by a path naming it by the
-- place it is at, so one fault is said the same way from each project that
-- reads the manifest.
export
manifestsByPlace : String -> <IO> String
manifestsByPlace text =
  join
    " "
    (map
      (word => match splitOnce "medaka.toml" word
        Some (before, after) =>
          "\{canonicalOrSelf "\{before}medaka.toml"}\{after}"
        None => word)
      (split " " text))

partCheck : Session ->
  PreludeInputs ->
  Int ->
  (Unit -> <IO> Bool) ->
  String ->
  Reading ->
  Whole ->
  List String ->
  <IO> PartCheck
partCheck session toolchain limit mayStart root reading extent files =
  let manifestChanged = isWhole extent
  let stdlibDir = toolchain.pnStdlibDir
  let snap = openSnapshot session stdlibDir (optionOr root (head files))
  -- A path the walk did not meet is no file of the project's check, though
  -- it is a link to one: a program that starts there reads its imports from
  -- the link's directory.
  let second = hmNew ()
  each ((path, _) => hmSet (placeOf path) () second) (secondPaths snap)
  let metAt file path =
    let place = placeOf file
    placeOf path == place || isSome (hmGet place second)
  let heldAs file = match pathInSnapshot snap file
    Some path if metAt file path => Some path
    _ => None
  let named = hmNew ()
  let fresh p =
    if isSome (hmGet p named) then
      False
    else
      hmSet p () named
      True
  -- A link the walk met and the file it leads to are one held path.
  let held = filter fresh (filterMap heldAs files)
  let outside = filter (f => isNone (heldAs f)) files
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
  -- A check of a file reports what is wrong with the manifest above it.  A
  -- project with no file to check, here or alone, has no such check, so the
  -- manifest is judged as a load of a file there would judge it.
  let manifestFaults =
    if manifestChanged && isEmpty subjects && isEmpty outside then
      faultsOfManifest stdlibDir "\{root}/medaka.toml"
    else
      []
  PartCheck {
    pkSnap = snap,
    pkHeld = held,
    pkOutside = outside,
    pkUnder = underManifest,
    pkImporting = importing,
    pkScope = { scoped |
      skFindings = withImportHints snap (manifestFaults ++ scoped.skFindings),
    },
  }

-- [part] worded.  [toldElsewhere] says of a finding whether another part
-- tells it: it is left out here, and counted there.
projectReport : PreludeInputs ->
  Option Int ->
  Reading ->
  Whole ->
  (Finding -> <IO> Bool) ->
  PartCheck ->
  <IO> ProjectReport
projectReport toolchain within reading extent toldElsewhere part =
  let manifestChanged = isWhole extent
  let asWhole = match extent
    TakenAsChanged _ => "taken as changed"
    _ => "whose `medaka.toml` changed"
  let stdlibDir = toolchain.pnStdlibDir
  let snap = part.pkSnap
  let held = part.pkHeld
  let outside = part.pkOutside
  let underManifest = part.pkUnder
  let importing = part.pkImporting
  let subjects = held ++ underManifest ++ importing
  let scope = part.pkScope
  let repeated = filter toldElsewhere scope.skFindings
  let check = { scope |
    skFindings = filter (f => not (toldElsewhere f)) scope.skFindings,
  }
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
    (1, True) => ["the 1 file of the project, \{asWhole}"]
    (n, True) => ["the \{intToString n} files of the project, \{asWhole}"]
    (1, False) => ["the 1 other file of the project, \{asWhole}"]
    (n, False) =>
      ["the \{intToString n} other files of the project, \{asWhole}"]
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
  -- A program that starts at a second path to a file, in another directory,
  -- reads its imports from there.  That is another load, and none is made of it.
  let startsProgram path =
    endsWith "_test.mdk" path
      || option False declaresMain (sourceText snap path)
  let elsewhere =
    map
      fst
      (filter
        ((path, at) =>
          canonicalOrSelf (dirAt path) /= canonicalOrSelf (dirAt at)
            && startsProgram at)
        (secondPaths snap))
  let said = hmNew ()
  each (f => hmSet (shown f.fdFile) () said) check.skFindings
  let unread =
    filter (p => isNone (hmGet (shown p) said)) (coverageOf snap).cvUnparsed
  -- A walk of the project that stopped at its limit read some files and not
  -- others, and no file it did not read is a dependent here.
  let whole = (coverageOf snap).cvWhole
  let partial =
    if whole then
      []
    else
      [
        "INCOMPLETE: the project at \{snapshotRoot snap} has more files and directories than one call reads, so some of its files were not read: a file that was not read is not checked as one that depends on the change, and whether it does is not known.",
      ]
  ProjectReport {
    prRoot = snapshotRoot snap,
    prFiles = items "files" (jObject [("files", entries)]),
    prLines =
      partial
        ++ listed
          "INCOMPLETE: these files depend on the change and were NOT checked (\{notChecked})"
          check.skUnchecked
        ++ listed
          "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"
          unread
        ++ listed
          "INCOMPLETE: these paths are links to a file of the project that starts a program, and the program as it starts at the link, which reads its imports from the link's directory, was NOT checked"
          elsewhere
        ++ (headline
          :: flatMap fileLines (items "files" (jObject [("files", entries)])))
        ++ (match mistakes repeated
          0 => []
          n => [
            "\{counted n "error"} in a file of another project \{isOrAre n} told under the project that tells \{themOrIt n}, and not counted here.",
          ])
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
          ++ (match extent
            InPart => []
            ManifestDiffers => [("manifestChanged", JBool True)]
            TakenAsChanged why => [("takenAsChanged", JString why)])
          ++ (if whole then [] else [("fileLimitReached", JBool True)])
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

-- What a load of a file beside the manifest at [manifest] finds wrong with the
-- packages of its project.
faultsOfManifest : String -> String -> <IO> List Finding
faultsOfManifest stdlibDir manifest =
  match packageFaultsOf manifest (targetSearchRoots stdlibDir manifest)
    Some fault =>
      let (file, _, diag) = loadErrorDiag (Some stdlibDir) "" manifest fault
      [Finding { fdFile = file, fdDiag = diag }]
    None => []

-- "a package the change reaches (`d`)", of one or several: the package may be
-- the changed project or one that depends on it.
reachedPackages : List String -> String
reachedPackages [one] = "a package the change reaches (`\{one}`)"
reachedPackages several =
  "packages the change reaches (\{join ", " (map (p => "`\{p}`") several)})"

themOrIt : Int -> String
themOrIt 1 = "it"
themOrIt _ = "them"

isOrAre : Int -> String
isOrAre 1 = "is"
isOrAre _ = "are"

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
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "diagIsError" false) (mem "loadErrorDiag" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "importSpellings" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false) (mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Snapshot" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "checkScope" false) (mem "declaresMain" false) (mem "packageReaders" false) (mem "reachingPackages" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "map") (ELam ((PVar "change")) (EFieldAccess (EVar "change") "chFiles"))) (EApp (EApp (EVar "changedSince") (EVar "dir")) (EVar "since"))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chReached" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chFreed" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "chTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String"))) (field "chSearched" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chOutside" (PVar "$der$a7")) (rf "chRepos" (PVar "$der$a8")) (rf "chAbsent" (PVar "$der$a9")) (rf "chTurned" (PVar "$der$a10")) (rf "chNames" (PVar "$der$a11")) (rf "chImporters" (PVar "$der$a12")) (rf "chSearched" (PVar "$der$a13"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chReached" (PVar "$der$b2")) (rf "chAdded" (PVar "$der$b3")) (rf "chFreed" (PVar "$der$b4")) (rf "chGone" (PVar "$der$b5")) (rf "chLinks" (PVar "$der$b6")) (rf "chOutside" (PVar "$der$b7")) (rf "chRepos" (PVar "$der$b8")) (rf "chAbsent" (PVar "$der$b9")) (rf "chTurned" (PVar "$der$b10")) (rf "chNames" (PVar "$der$b11")) (rf "chImporters" (PVar "$der$b12")) (rf "chSearched" (PVar "$der$b13"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chOutside" (PVar "$der$a7")) (rf "chRepos" (PVar "$der$a8")) (rf "chAbsent" (PVar "$der$a9")) (rf "chTurned" (PVar "$der$a10")) (rf "chNames" (PVar "$der$a11")) (rf "chImporters" (PVar "$der$a12")) (rf "chSearched" (PVar "$der$a13"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chReached = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chFreed = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", chAbsent = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", chTurned = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", chSearched = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EVar "all") (EVar "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos") (EFieldAccess (EVar "change") "chTurned") (EFieldAccess (EVar "change") "chImporters"))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change"))))))
(DFunDef false "changedSince" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "untrackedNames"))) (ELam ((PVar "others")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "added")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z"))))) (ELam ((PVar "indexed")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "named") (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EVar "under") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name")))))) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EVar "named") (EBinOp "++" (EVar "tracked") (EVar "others"))))) (ELet false (PVar "submodules") (EApp (EApp (EVar "map") (EVar "under")) (EApp (EApp (EVar "filterMap") (EApp (EVar "entryOf") (EVar "gitlinkMode"))) (EVar "indexed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linksReaching") (EVar "dir")) (EVar "since")) (EVar "above")) (EApp (EApp (EVar "filter") (EVar "isLink")) (EApp (EApp (EVar "map") (EVar "under")) (EApp (EApp (EVar "filterMap") (EApp (EVar "entryOf") (EVar "linkMode"))) (EVar "indexed")))))) (ELam ((PVar "reaching")) (ELet false (PVar "links") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isLink")) (EVar "listed")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "reaching"))))) (ELet false (PVar "outside") (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EVar "links")) (ELet false (PVar "repos") (EApp (EApp (EVar "filter") (EVar "isRepository")) (EVar "listed")) (ELet false (PVar "absent") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path"))))) (EVar "submodules")) (ELet false (PVar "turned") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path")))) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "submodules")))))) (EVar "listed")) (ELet false (PVar "within") (EApp (EApp (EVar "flatMap") (EApp (EVar "reposWithin") (EVar "mostNested"))) (EVar "repos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "sourcesUnder")) (EVar "within"))) (ELam ((PVar "inRepos")) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "reaching"))) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "inRepos"))))) (ELet false (PVar "gone") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))) (EVar "paths")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EApp (EVar "named") (EBinOp "++" (EVar "added") (EVar "others"))))))) (ELet false (PVar "goneManifests") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (EVar "paths")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "manifest")) (EApp (EVar "sourcesUnder") (EApp (EVar "dirAt") (EVar "manifest"))))) (EVar "goneManifests"))) (ELam ((PVar "freed")) (ELet false (PVar "governing") (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "all") (EVar "fileExists")) (EVar "governing")) (EApp (EVar "Ok") (EListLit)) (EApp (EVar "sourcesUnder") (EVar "dir")))) (ELam ((PVar "freedBelow")) (ELet false (PVar "held") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EVar "links")) (EVar "repos")) (EVar "absent")) (EVar "turned")) (ELet false (PVar "packages") (EApp (EApp (EVar "map") (EVar "dirAt")) (EBinOp "++" (EVar "fresh") (EVar "goneManifests"))) (ELet false (PVar "places") (EBinOp "++" (EVar "held") (EVar "packages")) (ELet false (PVar "names") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (EVar "importName")) (EBinOp "++" (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "gone")) (EVar "places"))))) (ELet false (PVar "edited") (EApp (EApp (EVar "map") (EVar "dirAt")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths"))) (ELet false (PVar "inside") (EApp (EApp (EVar "flatMap") (EVar "manifestsInside")) (EApp (EApp (EVar "flatMap") (EApp (EVar "reposWithin") (EVar "mostNested"))) (EVar "submodules"))) (ELet false (PVar "from") (ERecordCreate "Since" ((fa "snHome" (EVar "above")) (fa "snRev" (EVar "since")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "ignoredManifests"))) (ELam ((PVar "ignoredBelow")) (ELet false (PVar "unknown") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))))) (EApp (EApp (EVar "map") (EVar "under")) (EVar "ignoredBelow"))) (EApp (EApp (EVar "filter") (EVar "isIgnored")) (EVar "governing"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "manifestsReaching") (EVar "dir")) (EVar "from")) (EVar "inside")) (EVar "held")) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "packages") (EVar "edited")) (EApp (EApp (EVar "map") (EVar "dirAt")) (EVar "unknown"))))))) (ELam ((PVar "reaching")) (ELet false (PVar "named") (EApp (EApp (EVar "withThoseIn") (EVar "reaching")) (EApp (EApp (EVar "flatMap") (EVar "manifestsInside")) (EVar "within"))) (ELet false (PVar "naming") (EBinOp "++" (EVar "named") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "git ignores it, so whether it differs from ")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString " is not known")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "fst") (EVar "pair")) (EVar "manifest")))) (EVar "named"))))) (EVar "unknown")))) (ELet false (PVar "project") (EIf (EApp (EVar "isEmpty") (EVar "names")) (EVar "None") (EApp (EVar "projectAbove") (EVar "dir"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "names")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "sourcesIn") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))))) (ELam ((PVar "sources")) (ELet false (PVar "fromDir") (EMatch (EVar "project") (arm (PCon "Some" (PTuple (PVar "up") (PVar "below"))) () (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "path")) (EVar "under")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString "/")))) (EVar "path"))))) (arm (PCon "None") () (EVar "identity"))) (ELet false (PVar "differs") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "unknown"))))) (EVar "governing"))) (ELet false (PVar "counted") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "naming"))))) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")))) (fa "chManifests" (EBinOp "++" (EVar "counted") (EApp (EApp (EVar "filter") (ELam ((PVar "above")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "above")))) (EVar "counted"))))) (EVar "governing")))) (fa "chReached" (EApp (EApp (EVar "filter") (ELam ((PVar "reached")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "reached"))))) (EVar "differs"))) (EApp (EVar "not") (EApp (EApp (EVar "editedInPlace") (EVar "from")) (EApp (EVar "fst") (EVar "reached"))))))) (EVar "naming"))) (fa "chAdded" (EVar "fresh")) (fa "chFreed" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "freed")) (EVar "freedBelow"))))) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "outside") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EVar "map") (EVar "fromDir")) (EFieldAccess (EVar "found") "srOutside")))) (EVar "sources")))))) (fa "chRepos" (EVar "repos")) (fa "chAbsent" (EVar "absent")) (fa "chTurned" (EVar "turned")) (fa "chNames" (EVar "names")) (fa "chImporters" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EVar "map") (EVar "fromDir")) (EApp (EApp (EVar "importersAmong") (EVar "names")) (EVar "found"))))) (EVar "sources")) (EApp (EApp (EVar "map") (EVar "fromDir")) (EApp (EApp (EVar "dotImporters") (EApp (EVar "dotSources") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))) (EVar "names"))))) (fa "chSearched" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "project"))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "projectAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "projectAbove" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-prefix")))) (arm (PTuple (PCon "Some" (PVar "up")) (PCon "Some" (PVar "prefix"))) () (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "prefix")))) (DoLet false false (PVar "levels") (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up")))) (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "||" (EBinOp ">" (EVar "n") (EVar "levels")) (EBinOp ">" (EVar "n") (EApp (EVar "length") (EVar "segments")))) (EVar "None") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "Some") (ETuple (EVar "above") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "length") (EVar "segments")) (EVar "n"))) (EVar "segments"))))) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (ELit (LInt 1)))))) (arm PWild () (EVar "None")))))
(DTypeSig false "gitSays" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitSays" ((PVar "dir") (PVar "what")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (EVar "what")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "trim") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "differing" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "differing" () (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=none"))))
(DTypeSig false "untrackedNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "untrackedNames" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))
(DTypeSig false "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig false "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig false "treeMode" (TyCon "String"))
(DFunDef false "treeMode" () (ELit (LString "040000")))
(DTypeSig false "fileModes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileModes" () (EListLit (ELit (LString "100644")) (ELit (LString "100755"))))
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "entryOf" ((PVar "mode") (PVar "entry")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")) (arm (PCon "Some" (PTuple (PVar "about") (PVar "path"))) ((GBool (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "about")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig false "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig false "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))) (EApp (EVar "isDirectory") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EMatch (EApp (EVar "moduleStem") (EVar "path")) (arm (POr (PLit (LString "")) (PLit (LString ".")) (PLit (LString ".."))) () (EVar "None")) (arm (PVar "name") () (EApp (EVar "Some") (EVar "name")))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourcesUnder" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "dir"))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "names")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EVar "names"))))) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "*.mdk")))))))
(DData Public "Sources" () ((variant "Sources" (ConNamed (field "srFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "srOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "srImports" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) (field "srHolding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "listedNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listedNames" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))
(DTypeSig false "mostEntered" (TyCon "Int"))
(DFunDef false "mostEntered" () (ELit (LInt 1000)))
(DTypeSig false "mostWords" (TyCon "Int"))
(DFunDef false "mostWords" () (ELit (LInt 16)))
(DTypeSig true "sourcesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesIn" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "outside") (EApp (EVar "Ref") (EListLit)) (ELet false (PVar "entered") (EApp (EVar "Ref") (ELit (LInt 0))) (ELet false (PVar "listing") (ELam ((PVar "inside")) (ELam ((PVar "spelled")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "real")) (EVar "listedNames"))) (ELam ((PVar "names")) (ELet false (PVar "at") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "spelled") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELet false (PVar "shown") (EApp (EApp (EVar "map") (EVar "at")) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "name"))))) (EVar "names"))) (ELet false (PVar "files") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "shown"))) (ELet false (PVar "links") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isLink") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))))) (EVar "shown")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "link")) (EMatch (EApp (EVar "canonicalizePath") (EVar "link")) (arm (PCon "Ok" (PVar "target")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "target")))) (EBinOp "::" (EVar "real") (EVar "inside"))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "target"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outside")) (EBinOp "::" (EVar "link") (EUnOp "!" (EVar "outside"))))) (DoExpr (EApp (EVar "Ok") (EListLit)))) (EIf (EBinOp ">=" (EUnOp "!" (EVar "entered")) (EVar "mostEntered")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostEntered")))) (ELit (LString " links to a directory were followed under the working directory")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "+" (EUnOp "!" (EVar "entered")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "listing") (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "link")) (EVar "target")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EListLit)))))) (EVar "links"))) (ELam ((PVar "below")) (EApp (EVar "Ok") (EBinOp "++" (EVar "files") (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "below"))))))))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listing") (EListLit)) (EVar "dir")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "files")) (ELet false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit)) (ELet false (PVar "textOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "text") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "texts"))) (DoExpr (EVar "text")))))) (ELet false (PVar "parsed") (EApp (EVar "hmNew") (ELit LUnit)) (ELet false (PVar "importsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "parsed")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "andThen") (EApp (EVar "textOf") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "parsed"))) (DoExpr (EVar "found")))))) (ELet false (PVar "all") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "files"))) (ELet false (PVar "holding") (ELam ((PVar "words")) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "words")) (EVar "mostWords")) (EVar "all") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EMatch (EApp (EVar "textOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "any") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))) (EVar "all")))) (EApp (EVar "Ok") (ERecordCreate "Sources" ((fa "srFiles" (EVar "all")) (fa "srOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EUnOp "!" (EVar "outside"))))) (fa "srImports" (EVar "importsOf")) (fa "srHolding" (EVar "holding"))))))))))))))))))))
(DTypeSig false "inDotDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inDotDirectory" ((PVar "path")) (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig false "dotSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dotSources" ((PVar "root")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "root")) (EBinOp "++" (EVar "listedNames") (EListLit (ELit (LString "--")) (ELit (LString "*.mdk"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EApp (EApp (EVar "filter") (EVar "inDotDirectory")) (EVar "names"))))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig true "importersAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importersAmong" ((PList) PWild) (EListLit))
(DFunDef false "importersAmong" ((PVar "names") (PVar "sources")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")))) (EVar "names"))) (DoLet false true (PVar "isWanted") (ELam ((PVar "module")) (EApp (EApp (EVar "any") (ELam ((PVar "segment")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "segment")) (EVar "wanted"))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))))) (DoLet false true (PVar "writes") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EVar "any") (EApp (EVar "any") (EVar "isWanted"))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filter") (EVar "writes")) (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "names"))))))
(DTypeSig false "readersOf" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Sources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "keep") (PVar "sources") (PVar "targets")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (DoLet false false (PVar "spellings") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))) (EVar "spellings")))))) (EFieldAccess (EVar "sources") "srFiles"))) (DoLet false true (PVar "marksOf") (ELam ((PVar "path")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EVar "spellings")))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "path"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "byStemOf") (ELam ((PVar "marks")) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "mark")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "byStem"))))) (EVar "byStem")))))) (EVar "marks"))) (DoExpr (EVar "byStem"))))) (DoLet false true (PVar "marksRead") (ELam ((PVar "byStem")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EApp (EVar "lexical") (EVar "path")))) (DoLet false true (PVar "reads") (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "ending") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "mark")) (EMatch (EApp (EApp (EVar "stripSuffix") (EVar "ending")) (EVar "mark")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "home"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments")))) (EVar "byStem")))))))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "flatMap") (EVar "reads"))) (EVar "imports"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false true (PVar "go") (ELam ((PVar "marks")) (EIf (EApp (EVar "isEmpty") (EVar "marks")) (EListLit) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "byStemOf") (EVar "marks"))) (DoLet false false (PVar "stems") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "moduleStem")) (EVar "marks"))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "keep") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "marksRead") (EVar "byStem")) (EVar "path"))))) (EApp (EVar "admitted") (EVar "path"))))) (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "stems")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (EVar "marksOf")) (EVar "found"))))))))))) (DoExpr (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (EVar "marksOf")) (EVar "targets"))))))))
(DTypeSig true "placeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))
(DTypeSig true "homeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "homeOf" ((PVar "path")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))
(DTypeSig false "manifestsAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsAbove" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EBlock (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (DoExpr (EBinOp "++" (EIf (EApp (EVar "fileExists") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "newDirectory" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "newDirectory" ((PVar "since") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EListLit (EVar "treeMode") (EVar "gitlinkMode") (EVar "linkMode"))) (EVar "since")) (EVar "path")))))
(DTypeSig false "newEntry" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "newEntry" ((PVar "since") (PVar "at") (PVar "name")) (EBlock (DoLet false false (PVar "sub") (EIf (EBinOp "==" (EVar "at") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EBinOp "::" (EVar "linkMode") (EVar "fileModes"))) (EVar "since")) (EVar "file")))) (EApp (EVar "Some") (EVar "file")) (EIf (EApp (EApp (EVar "newDirectory") (EVar "since")) (EVar "sub")) (EApp (EVar "Some") (EVar "sub")) (EVar "None"))))))
(DTypeSig false "heldAs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "heldAs" ((PVar "modes") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EApp (EVar "dirAt") (EVar "path"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "commit")) () (EBlock (DoLet false false (PVar "asked") (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "path"))) (EVar "asked")) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EApp (EVar "any") (ELam ((PVar "mode")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "entry")))) (EVar "modes"))) (arm PWild () (EVar "False"))))))))
(DData Private "Since" () ((variant "Since" (ConNamed (field "snHome" (TyCon "String")) (field "snRev" (TyCon "String"))))) ())
(DTypeSig false "revisionAt" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionAt" ((PVar "since") (PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitSays") (EVar "at")) (ELit (LString "--show-toplevel")))) (ELam ((PVar "top")) (EApp (EApp (EVar "revisionIn") (EVar "since")) (EApp (EVar "canonicalOrSelf") (EVar "top"))))))
(DTypeSig false "revisionIn" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionIn" ((PVar "since") (PVar "top")) (EIf (EBinOp "==" (EVar "top") (EFieldAccess (EVar "since") "snHome")) (EApp (EVar "Some") (EFieldAccess (EVar "since") "snRev")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "top")) (ELit (LString "--show-superproject-working-tree"))) (arm (PCon "Some" (PVar "outer")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "outer") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "outer")) (EVar "top"))))) (ELet false (PVar "over") (EApp (EVar "canonicalOrSelf") (EVar "outer")) (ELet false (PVar "inOuter") (EApp (EApp (EVar "optionOr") (EVar "top")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString "/")))) (EVar "top"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "revisionIn") (EVar "since")) (EVar "over"))) (ELam ((PVar "commit")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "over")) (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EVar "inOuter"))) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EVar "recordedCommit") (EVar "entry"))) (arm PWild () (EVar "None")))))))) (arm PWild () (EApp (EVar "Some") (ELit (LString "HEAD")))))))
(DTypeSig false "recordedCommit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "recordedCommit" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "option") (EVar "entry")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")))) (arm (PList (PVar "mode") PWild (PVar "commit")) ((GBool (EBinOp "==" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EVar "commit"))) (arm PWild () (EVar "None"))))
(DTypeSig false "manifestsReaching" (TyFun (TyCon "String") (TyFun (TyCon "Since") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "manifestsReaching" ((PVar "dir") (PVar "since") (PVar "inside") (PVar "places") (PVar "packages")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "quiet") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "places")) (EApp (EVar "isEmpty") (EVar "packages")))) (DoLet false true (PVar "under") (ELam ((PVar "base")) (ELam ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (DoLet false true (PVar "from") (ELam ((PVar "base")) (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "under") (EVar "base")) (EVar "path")))))) (DoLet false true (PVar "spellings") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "under") (EVar "here")) (EVar "path"))) (DoExpr (EListLit (EApp (EVar "normalize") (EVar "written")) (EApp (EVar "resolvedPath") (EVar "written"))))))) (DoLet false false (PVar "within") (EApp (EApp (EVar "flatMap") (EVar "spellings")) (EVar "places"))) (DoLet false false (PVar "exactly") (EApp (EApp (EVar "flatMap") (EVar "spellings")) (EVar "packages"))) (DoLet false true (PVar "names") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EApp (EApp (EVar "any") (ELam ((PVar "spelled")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelled")))) (EVar "exactly")) (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "spelled")))) (EVar "within"))))) (EApp (EVar "spellings") (EVar "path")))))) (DoLet false true (PVar "writes") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "from") (EVar "here")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoLet false false (PVar "quoted") (EMatch (EApp (EVar "readFile") (EVar "manifest")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "quotedTexts") (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "dep")) (EApp (EVar "names") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))) (EApp (EApp (EVar "any") (ELam ((PVar "text")) (EApp (EVar "names") (EApp (EApp (EVar "under") (EVar "home")) (EVar "text"))))) (EVar "quoted")))))))) (DoLet false false (PVar "resolved") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "depsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "declared") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "called") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "everyName") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "clashed") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "visit") (ELam ((PVar "package")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "package")) (EVar "resolved")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "package")) (EVar "real")) (EVar "resolved"))) (DoExpr (EIf (EApp (EVar "names") (EVar "package")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "real") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EListLit)) (EVar "depsOf"))) (DoLet false false (PVar "lines") (EApp (EVar "readDeps") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines"))) (EVar "declared"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "called"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "called"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "everyName")) (EBinOp "::" (EVar "name") (EUnOp "!" (EVar "everyName")))))) (ELit LUnit)))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines")))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "newEntry") (EVar "since")) (EVar "package"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines"))) (arm (PCons (PVar "entry") PWild) () (EApp (EApp (EVar "$setRef") (EVar "clashed")) (EBinOp "::" (ETuple (EVar "real") (EVar "entry")) (EUnOp "!" (EVar "clashed"))))) (arm (PList) () (ELit LUnit)))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "map") (ELam ((PVar "dep")) (EApp (EVar "visit") (EApp (EVar "snd") (EVar "dep"))))) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "depsOf"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "dep")) (EApp (EApp (EApp (EVar "hmSet") (EVar "dep")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "readers"))))) (EVar "readers")))) (EVar "deps")))) (ELit LUnit))) (DoExpr (EVar "real"))))))) (DoLet false false (PVar "leading") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spread") (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leading"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "leading"))) (DoExpr (EApp (EApp (EVar "each") (EVar "spread")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit)))) (DoLet false false (PVar "clashOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spreadClash") (ELam ((PVar "entry")) (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "clashOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "entry")) (EVar "clashOf"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "spreadClash") (EVar "entry"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit))))) (DoLet false true (PVar "namesFrom") (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "declared"))) (EApp (EApp (EVar "flatMap") (EVar "go")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf")))))))))) (DoExpr (EApp (EVar "go") (EVar "home")))))) (DoLet false true (PVar "clashText") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " has the name of a dependency, and the commit "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "since") "snRev"))) (ELit (LString " does not hold it"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "listed")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EVar "listed"))) (DoLet false false (PVar "written") (EApp (EApp (EVar "filter") (EVar "writes")) (EVar "below"))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "below") (EVar "inside")) (EApp (EVar "manifestsAbove") (EVar "dir")))) (DoLet false false (PVar "homes") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EVar "visit") (EApp (EVar "dirAt") (EVar "manifest")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EVar "each") (EVar "spread")) (EUnOp "!" (EVar "found")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "pair")) (EApp (EApp (EVar "spreadClash") (EApp (EVar "snd") (EVar "pair"))) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "clashed"))))) (DoLet false true (PVar "leads") (ELam ((PVar "home")) (EApp (EApp (EVar "any") (ELam ((PVar "dep")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "leading"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))))) (DoLet false true (PVar "rootClash") (ELam ((PVar "manifest")) (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "fresh") (EIf (EApp (EVar "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (ETuple (EVar "name") (EVar "entry")))) (EApp (EApp (EApp (EVar "newEntry") (EVar "since")) (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "name"))))) (EUnOp "!" (EVar "everyName"))))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "None")) (arm (PVar "hits") () (EBlock (DoLet false false (PVar "reached") (EApp (EVar "namesFrom") (EVar "home"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "clashText") (EApp (EVar "snd") (EVar "hit"))))) (EApp (EVar "head") (EApp (EApp (EVar "filter") (ELam ((PVar "hit")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "hit"))))) (EVar "reached")))) (EVar "hits"))))))))))))) (DoLet false true (PVar "why") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "manifest") (PVar "home")) (EVar "entry")) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "written")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "it writes a path named above or the directory of a changed manifest")))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "clashOf")) (arm (PCon "Some" (PVar "shadow")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EApp (EVar "clashText") (EVar "shadow"))))) (arm (PCon "None") () (EIf (EApp (EVar "leads") (EVar "home")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "its dependencies lead to a path named above or to the package of a changed manifest")))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "manifest") (EVar "text")))) (EApp (EApp (EVar "rootClash") (EVar "manifest")) (EVar "home"))))))))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "why")) (EVar "homes")))))) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "listedManifests"))))))
(DTypeSig false "withThoseIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "withThoseIn" ((PVar "reaching") (PVar "manifests")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "fst") (EVar "entry"))) (ELit LUnit)) (EVar "reached")))) (EVar "reaching"))) (DoExpr (EBinOp "++" (EVar "reaching") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (ELit (LString "it is in a git repository of its own that differs"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "reached"))))) (EVar "manifests")))))))
(DTypeSig false "manifestsInside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsInside" ((PVar "repo")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "repo")) (EVar "listedManifests")) (arm (PCon "Ok" (PVar "found")) () (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "found"))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "reposWithin" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reposWithin" ((PVar "depth") (PVar "repo")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "repo")))) (EListLit) (EBlock (DoLet false false (PVar "nested") (EMatch (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z")))) (arm (PCon "Ok" (PVar "indexed")) () (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EApp (EVar "filterMap") (EApp (EVar "entryOf") (EVar "gitlinkMode"))) (EVar "indexed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "::" (EVar "repo") (EApp (EApp (EVar "flatMap") (EApp (EVar "reposWithin") (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EVar "nested")))))))
(DTypeSig false "mostNested" (TyCon "Int"))
(DFunDef false "mostNested" () (ELit (LInt 8)))
(DTypeSig false "listedManifests" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listedManifests" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml"))))
(DTypeSig false "ignoredManifests" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "ignoredManifests" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml"))))
(DTypeSig false "isIgnored" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isIgnored" ((PVar "manifest")) (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "manifest"))) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")))) (arm (PCon "Ok" (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "resolvedPath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "resolvedPath" ((PVar "path")) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EVar "path")) (EMatch (ETuple (EApp (EVar "dirOf") (EVar "path")) (EApp (EVar "baseOf") (EVar "path"))) (arm (PTuple (PLit (LString "")) PWild) () (EVar "path")) (arm (PTuple (PVar "above") (PVar "name")) ((GBool (EBinOp "/=" (EVar "above") (EVar "path")))) (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EVar "above")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm PWild () (EVar "path")))))
(DTypeSig false "quotedTexts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedTexts" ((PVar "text")) (ELetGroup ((lgb "everyOther" (clause ((PCons (PVar "inside") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "inside") (EApp (EVar "everyOther") (EVar "rest")))) (clause ((PList (PVar "inside"))) (EListLit (EVar "inside"))) (clause ((PList)) (EListLit)))) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "\""))) (EVar "text"))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chReached" (EListLit)) (fa "chAdded" (EListLit)) (fa "chFreed" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chAbsent" (EListLit)) (fa "chTurned" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)) (fa "chSearched" (EVar "None")))))
(DTypeSig false "linksReaching" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "linksReaching" (PWild PWild PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "linksReaching" ((PVar "dir") (PVar "since") (PVar "above") (PVar "links")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "untrackedNames") (EListLit (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/")))))) (ELam ((PVar "others")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (ELet false (PVar "changed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EListLit (EApp (EVar "normalize") (EApp (EVar "place") (EVar "name"))) (EApp (EVar "realOrWritten") (EApp (EVar "place") (EVar "name")))))) (EBinOp "++" (EVar "tracked") (EVar "others"))))) (EApp (EVar "Ok") (EApp (EApp (EVar "flatMap") (EApp (EVar "reachedBy") (EVar "changed"))) (EVar "links"))))))))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "mostHops" (TyCon "Int"))
(DFunDef false "mostHops" () (ELit (LInt 40)))
(DTypeSig false "trailOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "trailOf" ((PVar "path")) (ELetGroup ((lgb "walk" (clause (PWild (PVar "met") (PVar "done") (PList)) (ETuple (EVar "met") (EIf (EBinOp "==" (EVar "done") (ELit (LString ""))) (ELit (LString "/")) (EVar "done")))) (clause ((PVar "hops") (PVar "met") (PVar "done") (PCons (PVar "segment") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "segment") (ELit (LString ""))) (EBinOp "==" (EVar "segment") (ELit (LString ".")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "done")) (EVar "rest")) (EIf (EBinOp "==" (EVar "segment") (ELit (LString ".."))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EApp (EVar "parentOf") (EVar "done"))) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "done"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "segment"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EBinOp ">" (EVar "hops") (ELit (LInt 0))) (EApp (EVar "readLink") (EVar "next"))) (arm (PTuple (PCon "True") (PCon "Ok" (PVar "text"))) () (EApp (EApp (EApp (EApp (EVar "walk") (EBinOp "-" (EVar "hops") (ELit (LInt 1)))) (EBinOp "::" (EVar "next") (EVar "met"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (ELit (LString "")) (EVar "done"))) (EBinOp "++" (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "text")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "next")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "parentOf" (clause ((PVar "done")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "done"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments")))))))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "mostHops")) (EListLit)) (ELit (LString ""))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path")))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "trailOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "link"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "link")))) (ELit (LString ""))))) (DoLet false false (PVar "marks") (EBinOp "::" (EVar "target") (EVar "met"))) (DoLet false false (PVar "through") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "path")) (EApp (EApp (EVar "isUnder") (EVar "path")) (EVar "mark"))))) (EVar "marks")) (EListLit (EVar "link")) (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (ELit (LString "--show-cdup"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "up") PWild)) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EVar "trim") (EVar "up")))))) (arm PWild () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EIf (EApp (EVar "isIgnored") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit))) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "editedInPlace" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "editedInPlace" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "at") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "now") (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "status")) (ELit (LString "--porcelain")) (ELit (LString "-z")) (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (DoLet false false (PVar "sinceThen") (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EVar "at")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the commit does not record the repository")))))) (DoExpr (EMatch (ETuple (EVar "now") (EVar "sinceThen")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EVar "False")) (arm PWild () (EVar "True"))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DTypeSig false "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (ELit (LString "the working directory is not in a git repository")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EListLit (ELit (LString "-c")) (ELit (LString "diff.relative=false"))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String"))) (field "cdUnread" (TyApp (TyCon "List") (TyCon "String"))) (field "cdReaders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig false "outsideLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outsideLine" ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository, so the files behind it were not looked at."))))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "within") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EMatch (EVar "within") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EFieldAccess (EVar "change") "chImporters"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PTuple (PVar "readers") (PVar "unread")) (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PVar "standing") () (EMatch (EApp (EVar "sourcesIn") (EVar "dir")) (arm (PCon "Ok" (PVar "sources")) () (ETuple (EApp (EApp (EApp (EVar "readersOf") (EVar "outsideProjects")) (EVar "sources")) (EVar "standing")) (EApp (EApp (EVar "map") (EVar "outsideLine")) (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "sources") "srOutside"))))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files with no manifest above them that read a changed file were not looked for.")))))))))) (DoLet false false (PVar "readerLines") (EBinOp "++" (EVar "unread") (EMatch (EApp (EVar "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 file with no manifest above it reads a changed file through its imports.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them read a changed file through their imports.")))))))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EVar "map") (ELam ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs."))))) (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EVar "map") (EVar "outsideLine")) (EFieldAccess (EVar "change") "chOutside"))) (EApp (EApp (EVar "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file git lists in it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a submodule that is not checked out."))))) (EFieldAccess (EVar "change") "chAbsent"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a directory now, and was not one."))))) (EFieldAccess (EVar "change") "chTurned"))) (EApp (EVar "reachedLines") (EFieldAccess (EVar "change") "chReached")))) (DoLet false false (PVar "searched") (EMatch (EFieldAccess (EVar "change") "chSearched") (arm (PCon "Some" (PVar "project")) () (EBinOp "++" (EBinOp "++" (ELit (LString "in the project at ")) (EApp (EVar "$core.display") (EVar "project"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "under the working directory"))))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EVar "length") (EFieldAccess (EVar "change") "chImporters"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " writes an import that names "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString "."))))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false true (PVar "holds") (ELam ((PVar "held")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "held")) (EVar "file")) (EBinOp "==" (EVar "held") (ELit (LString ".")))) (EBinOp "==" (EVar "held") (ELit (LString "..")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "held")))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "wholes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed"))) (EApp (EApp (EVar "$setRef") (EVar "wholes")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "wholes")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EVar "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EIf (EBinOp "&&" (EApp (EApp (EVar "holds") (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chFreed"))))))) (EVar "manifests"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (ELit LUnit)))) (EApp (EVar "dotSources") (EVar "root"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "wholes"))))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "reached")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EApp (EVar "fst") (EVar "reached")))))) (EApp (EVar "snd") (EVar "reached"))) (EVar "taken")))) (EFieldAccess (EVar "change") "chReached"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "goneRoots") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chTurned")) (EFieldAccess (EVar "change") "chLinks"))))))) (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "reached")))) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots")))) (DoLet false false (PVar "below") (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "changedRoots")) (EApp (EVar "isEmpty") (EVar "goneRoots"))) (EListLit) (EMatch (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "listedManifests")) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EVar "dirAt") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (EVar "listed"))) (arm (PCon "Err" PWild) () (EListLit))))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "reaching") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "partial") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "place") (PVar "bounded"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "reached")) (arm (PList) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EVar "bounded") (EApp (EVar "not") (EApp (EVar "mayStart") (ELit LUnit)))))) (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "late"))))) (arm (PVar "packages") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reaching")) (EBinOp "::" (ETuple (EVar "home") (EVar "packages")) (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (EIf (EApp (EVar "not") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString " reads "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EVar "packages")))) (ELit (LString " and has more files and directories than one call reads, so its files that import the package were not all read, and none was checked.")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "partial")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "partial")))))) (ELit LUnit))) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "False")))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EVar "map") (EVar "dirAbove")) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "True")))) (EVar "below"))))) (DoLet false false (PVar "lateLines") (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "late"))) (arm (PList) () (EListLit)) (arm (PVar "homes") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "within"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "homes"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "homes")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "homes")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "partRoots") (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots"))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "map") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "reading") (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around")))) (DoLet false false (PVar "extent") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EVar "InPart") (EApp (EApp (EApp (EVar "option") (EVar "ManifestDiffers")) (EVar "TakenAsChanged")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "taken"))))) (DoLet false false (PVar "part") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partCheck") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "mayStart")) (EVar "root")) (EVar "reading")) (EVar "extent")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots")))))) (DoExpr (ETuple (EVar "real") (EVar "reading") (EVar "extent") (EVar "part")))))) (EVar "partRoots"))) (DoLet false false (PVar "partNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "root") (PTuple PWild PWild (PVar "extent") (PVar "part")))) (EIf (EApp (EVar "isWhole") (EVar "extent")) (ETuple (EVar "root") (EListLit)) (ETuple (EVar "root") (EApp (EApp (EVar "map") (EVar "moduleStem")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "part") "pkHeld") (EFieldAccess (EVar "part") "pkOutside")) (EFieldAccess (EVar "part") "pkImporting")) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skDependents"))))))) (EApp (EApp (EVar "zip") (EVar "partRoots")) (EVar "parts")))) (DoLet false false (PVar "packageNames") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "home") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (EVar "governed"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "ownDots") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EVar "real")))) (EApp (EVar "dotSources") (EVar "root"))))))) (DoLet false false (PVar "partDots") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "root") (PVar "names"))) (EIf (EApp (EVar "isEmpty") (EVar "names")) (EListLit) (EApp (EApp (EVar "dotReaders") (EApp (EVar "ownDots") (EVar "root"))) (EVar "names"))))) (EBinOp "++" (EVar "partNames") (EVar "packageNames")))) (DoLet false false (PVar "aloneNames") (EApp (EApp (EVar "map") (EVar "moduleStem")) (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EVar "readers")))) (DoLet false false (PVar "bare") (EIf (EApp (EVar "isEmpty") (EVar "aloneNames")) (EListLit) (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (EApp (EVar "dotSources") (EVar "dir"))))) (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "unlisted") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "met"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing")))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "True")))))))) (DoLet false false (PVar "dotted") (EApp (EApp (EVar "filter") (EVar "unlisted")) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "partDots"))))) (DoLet false false (PVar "dottedBare") (EApp (EApp (EVar "filter") (EVar "unlisted")) (EApp (EApp (EVar "dotReaders") (EVar "bare")) (EVar "aloneNames")))) (DoLet false false (PVar "dottedLines") (EMatch (EBinOp "++" (EVar "dotted") (EVar "dottedBare")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "In a directory whose name starts with a dot, where no dependent is looked for, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "files"))) (ELit (LString "file"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EVar "length") (EVar "files")) (ELit (LInt 1))) (ELit (LString "writes")) (ELit (LString "write"))))) (ELit (LString " an import that names what the change reaches: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "files")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "tellers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "errorsOf") (ELam ((PVar "part")) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skFindings")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EFieldAccess (EVar "f") "fdFile"))) (EVar "real")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "real")) (EVar "tellers")) (ELit LUnit)))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "mark") (EApp (EVar "errorMark") (EVar "f"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "tellers"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mark")) (EVar "real")) (EVar "tellers")) (ELit LUnit)))))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoLet false false (PVar "reports") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "real") (PVar "reading") (PVar "extent") (PVar "part"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "toolchain")) (EVar "within")) (EVar "reading")) (EVar "extent")) (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EBinOp "/=" (EApp (EApp (EVar "hmGet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "tellers")) (EApp (EVar "Some") (EVar "real")))))) (EVar "part")))) (EVar "parts"))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EVar "length") (EVar "reports")) (ELit (LInt 1)))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EVar "dottedLines")) (EApp (EVar "reverse") (EUnOp "!" (EVar "partial")))) (EVar "lateLines")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))) (fa "cdUnread" (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")) (EVar "dotted"))) (fa "cdReaders" (EBinOp "++" (EBinOp "++" (EVar "readers") (EVar "dotted")) (EVar "dottedBare"))))))))
(DTypeSig false "dotReaders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dotReaders" () (EApp (EVar "filesNaming") (EVar "True")))
(DTypeSig false "dotImporters" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dotImporters" () (EApp (EVar "filesNaming") (EVar "False")))
(DTypeSig false "filesNaming" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "filesNaming" (PWild (PList) PWild) (EListLit))
(DFunDef false "filesNaming" (PWild PWild (PList)) (EListLit))
(DFunDef false "filesNaming" ((PVar "inTurn") (PVar "files") (PVar "names")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")))) (EVar "names"))) (DoLet false true (PVar "importsOf") (ELam ((PVar "file")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "text")) (EApp (EApp (EVar "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))))) (DoLet false true (PVar "isWanted") (ELam ((PVar "module")) (EApp (EApp (EVar "any") (ELam ((PVar "segment")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "segment")) (EVar "wanted"))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))))) (DoExpr (EApp (EApp (EApp (EVar "importClosure") (ELam ((PVar "name")) (EIf (EVar "inTurn") (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")) (ELit LUnit)))) (ELam ((PTuple PWild (PVar "spellings"))) (EApp (EApp (EVar "any") (EApp (EVar "any") (EVar "isWanted"))) (EVar "spellings")))) (EApp (EApp (EVar "map") (ELam ((PVar "file")) (ETuple (EVar "file") (EApp (EVar "importsOf") (EVar "file"))))) (EVar "files"))))))
(DTypeSig false "importClosure" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importClosure" ((PVar "add") (PVar "reads") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PVar "left")) (EMatch (EApp (EApp (EVar "partition") (EVar "reads")) (EVar "left")) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "hit") (PVar "miss")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EVar "add") (EApp (EVar "moduleStem") (EVar "file"))))) (EVar "hit"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "hit")) (EApp (EVar "go") (EVar "miss")))))))))) (EApp (EVar "go") (EVar "rest"))))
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
(DData Private "Whole" () ((variant "InPart" (ConPos)) (variant "ManifestDiffers" (ConPos)) (variant "TakenAsChanged" (ConPos (TyCon "String")))) ())
(DTypeSig true "reachedLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reachedLines" ((PVar "reached")) (EApp (EApp (EVar "map") (ELam ((PVar "why")) (EBlock (DoLet false false (PVar "manifests") (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "snd") (EVar "pair")) (EVar "why")))) (EVar "reached"))))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "manifests")) (EVar "mostReachedNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Taken as a changed manifest, since ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostReachedNamed")) (EVar "manifests"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "."))))))) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "reached"))))))
(DTypeSig false "mostReachedNamed" (TyCon "Int"))
(DFunDef false "mostReachedNamed" () (ELit (LInt 20)))
(DData Private "ProjectReport" () ((variant "ProjectReport" (ConNamed (field "prRoot" (TyCon "String")) (field "prFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "prLines" (TyApp (TyCon "List") (TyCon "String"))) (field "prJson" (TyCon "Json")) (field "prErrors" (TyCon "Int")) (field "prOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "PartCheck" () ((variant "PartCheck" (ConNamed (field "pkSnap" (TyCon "Snapshot")) (field "pkHeld" (TyApp (TyCon "List") (TyCon "String"))) (field "pkOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "pkUnder" (TyApp (TyCon "List") (TyCon "String"))) (field "pkImporting" (TyApp (TyCon "List") (TyCon "String"))) (field "pkScope" (TyCon "ScopeCheck"))))) ())
(DTypeSig false "isWhole" (TyFun (TyCon "Whole") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "InPart")) (EVar "False"))
(DFunDef false "isWhole" ((POr (PCon "ManifestDiffers") (PCon "TakenAsChanged" PWild))) (EVar "True"))
(DTypeSig false "errorMark" (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "said") (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "at") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "f") "fdFile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "diagIdText") (EVar "code")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EVar "said")))) (ELit (LString ""))))))
(DTypeSig true "manifestsByPlace" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "manifestsByPlace" ((PVar "text")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (ELam ((PVar "word")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "medaka.toml"))) (EVar "word")) (arm (PCon "Some" (PTuple (PVar "before") (PVar "after"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "medaka.toml")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "word"))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")))))
(DTypeSig false "partCheck" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "PartCheck")))))))))))
(DFunDef false "partCheck" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "mayStart") (PVar "root") (PVar "reading") (PVar "extent") (PVar "files")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EVar "head") (EVar "files"))))) (DoLet false false (PVar "second") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "second")))) (EApp (EVar "secondPaths") (EVar "snap")))) (DoLet false true (PVar "metAt") (ELam ((PVar "file")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "placeOf") (EVar "path")) (EVar "place")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "second"))))))))) (DoLet false true (PVar "heldAs") (ELam ((PVar "file")) (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EApp (EVar "metAt") (EVar "file")) (EVar "path")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "named") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "fresh") (ELam ((PVar "p")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "named"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named"))) (DoExpr (EVar "True")))))) (DoLet false false (PVar "held") (EApp (EApp (EVar "filter") (EVar "fresh")) (EApp (EApp (EVar "filterMap") (EVar "heldAs")) (EVar "files")))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "isNone") (EApp (EVar "heldAs") (EVar "f"))))) (EVar "files"))) (DoLet false false (PVar "underManifest") (EIf (EVar "manifestChanged") (EApp (EApp (EVar "filter") (EVar "fresh")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))) (EListLit))) (DoLet false false (PVar "importing") (EApp (EApp (EVar "filter") (EVar "fresh")) (EFieldAccess (EVar "reading") "rdFiles"))) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scoped") (EApp (EApp (EApp (EApp (EApp (EVar "checkScope") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EVar "mayStart")) (EVar "subjects"))) (DoLet false false (PVar "manifestFaults") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "manifestChanged") (EApp (EVar "isEmpty") (EVar "subjects"))) (EApp (EVar "isEmpty") (EVar "outside"))) (EApp (EApp (EVar "faultsOfManifest") (EVar "stdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (EListLit))) (DoExpr (ERecordCreate "PartCheck" ((fa "pkSnap" (EVar "snap")) (fa "pkHeld" (EVar "held")) (fa "pkOutside" (EVar "outside")) (fa "pkUnder" (EVar "underManifest")) (fa "pkImporting" (EVar "importing")) (fa "pkScope" (ERecordUpdate (EVar "scoped") ((fa "skFindings" (EApp (EApp (EVar "withImportHints") (EVar "snap")) (EBinOp "++" (EVar "manifestFaults") (EFieldAccess (EVar "scoped") "skFindings"))))))))))))
(DTypeSig false "projectReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "PartCheck") (TyEffect ("IO") None (TyCon "ProjectReport")))))))))
(DFunDef false "projectReport" ((PVar "toolchain") (PVar "within") (PVar "reading") (PVar "extent") (PVar "toldElsewhere") (PVar "part")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "asWhole") (EMatch (EVar "extent") (arm (PCon "TakenAsChanged" PWild) () (ELit (LString "taken as changed"))) (arm PWild () (ELit (LString "whose `medaka.toml` changed"))))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EFieldAccess (EVar "part") "pkSnap")) (DoLet false false (PVar "held") (EFieldAccess (EVar "part") "pkHeld")) (DoLet false false (PVar "outside") (EFieldAccess (EVar "part") "pkOutside")) (DoLet false false (PVar "underManifest") (EFieldAccess (EVar "part") "pkUnder")) (DoLet false false (PVar "importing") (EFieldAccess (EVar "part") "pkImporting")) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scope") (EFieldAccess (EVar "part") "pkScope")) (DoLet false false (PVar "repeated") (EApp (EApp (EVar "filter") (EVar "toldElsewhere")) (EFieldAccess (EVar "scope") "skFindings"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scope") ((fa "skFindings" (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "toldElsewhere") (EVar "f"))))) (EFieldAccess (EVar "scope") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EVar "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EVar "length") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 other file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false true (PVar "startsProgram") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "elsewhere") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") (PVar "at"))) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "at")))) (EApp (EVar "startsProgram") (EVar "at"))))) (EApp (EVar "secondPaths") (EVar "snap"))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoLet false false (PVar "whole") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (DoLet false false (PVar "partial") (EIf (EVar "whole") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " has more files and directories than one call reads, so some of its files were not read: a file that was not read is not checked as one that depends on the change, and whether it does is not known.")))))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these paths are links to a file of the project that starts a program, and the program as it starts at the link, which reads its imports from the link's directory, was NOT checked"))) (EVar "elsewhere"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EMatch (EApp (EVar "mistakes") (EVar "repeated")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "error"))))) (ELit (LString " in a file of another project "))) (EApp (EVar "$core.display") (EApp (EVar "isOrAre") (EVar "n")))) (ELit (LString " told under the project that tells "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EVar "n")))) (ELit (LString ", and not counted here."))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EFieldAccess (EVar "check") "skUntyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EMatch (EVar "extent") (arm (PCon "InPart") () (EListLit)) (arm (PCon "ManifestDiffers") () (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "TakenAsChanged" (PVar "why")) () (EListLit (ETuple (ELit (LString "takenAsChanged")) (EApp (EVar "JString") (EVar "why"))))))) (EIf (EVar "whole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUntyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EVar "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
(DTypeSig false "faultsOfManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "faultsOfManifest" ((PVar "stdlibDir") (PVar "manifest")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "manifest")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "manifest"))) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "diag")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (ELit (LString ""))) (EVar "manifest")) (EVar "fault"))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "diag")))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "reachedPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "reachedPackages" ((PList (PVar "one"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a package the change reaches (`")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "`)"))))
(DFunDef false "reachedPackages" ((PVar "several")) (EBinOp "++" (EBinOp "++" (ELit (LString "packages the change reaches (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "several"))))) (ELit (LString ")"))))
(DTypeSig false "themOrIt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "themOrIt" ((PLit (LInt 1))) (ELit (LString "it")))
(DFunDef false "themOrIt" (PWild) (ELit (LString "them")))
(DTypeSig false "isOrAre" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isOrAre" ((PLit (LInt 1))) (ELit (LString "is")))
(DFunDef false "isOrAre" (PWild) (ELit (LString "are")))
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
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "diagIdText" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "diagIsError" false) (mem "loadErrorDiag" false))))
(DUse false (UseGroup ("driver" "import_edges") ((mem "importSpellings" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "project_manifest") ((mem "readDeps" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseLocatedResult" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false) (mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Snapshot" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "checkScope" false) (mem "declaresMain" false) (mem "packageReaders" false) (mem "reachingPackages" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "change")) (EFieldAccess (EVar "change") "chFiles"))) (EApp (EApp (EVar "changedSince") (EVar "dir")) (EVar "since"))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chReached" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chFreed" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "chTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String"))) (field "chSearched" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chOutside" (PVar "$der$a7")) (rf "chRepos" (PVar "$der$a8")) (rf "chAbsent" (PVar "$der$a9")) (rf "chTurned" (PVar "$der$a10")) (rf "chNames" (PVar "$der$a11")) (rf "chImporters" (PVar "$der$a12")) (rf "chSearched" (PVar "$der$a13"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chReached" (PVar "$der$b2")) (rf "chAdded" (PVar "$der$b3")) (rf "chFreed" (PVar "$der$b4")) (rf "chGone" (PVar "$der$b5")) (rf "chLinks" (PVar "$der$b6")) (rf "chOutside" (PVar "$der$b7")) (rf "chRepos" (PVar "$der$b8")) (rf "chAbsent" (PVar "$der$b9")) (rf "chTurned" (PVar "$der$b10")) (rf "chNames" (PVar "$der$b11")) (rf "chImporters" (PVar "$der$b12")) (rf "chSearched" (PVar "$der$b13"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chOutside" (PVar "$der$a7")) (rf "chRepos" (PVar "$der$a8")) (rf "chAbsent" (PVar "$der$a9")) (rf "chTurned" (PVar "$der$a10")) (rf "chNames" (PVar "$der$a11")) (rf "chImporters" (PVar "$der$a12")) (rf "chSearched" (PVar "$der$a13"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chReached = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chFreed = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", chAbsent = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", chTurned = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", chSearched = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EDictApp "all") (EMethodRef "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos") (EFieldAccess (EVar "change") "chTurned") (EFieldAccess (EVar "change") "chImporters"))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change"))))))
(DFunDef false "changedSince" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "untrackedNames"))) (ELam ((PVar "others")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "added")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z"))))) (ELam ((PVar "indexed")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "named") (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EVar "under") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name")))))) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EVar "named") (EBinOp "++" (EVar "tracked") (EVar "others"))))) (ELet false (PVar "submodules") (EApp (EApp (EMethodRef "map") (EVar "under")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "entryOf") (EVar "gitlinkMode"))) (EVar "indexed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "linksReaching") (EVar "dir")) (EVar "since")) (EVar "above")) (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EApp (EApp (EMethodRef "map") (EVar "under")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "entryOf") (EVar "linkMode"))) (EVar "indexed")))))) (ELam ((PVar "reaching")) (ELet false (PVar "links") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EVar "listed")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "reaching"))))) (ELet false (PVar "outside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EVar "links")) (ELet false (PVar "repos") (EApp (EApp (EMethodRef "filter") (EVar "isRepository")) (EVar "listed")) (ELet false (PVar "absent") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path"))))) (EVar "submodules")) (ELet false (PVar "turned") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path")))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "submodules")))))) (EVar "listed")) (ELet false (PVar "within") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reposWithin") (EVar "mostNested"))) (EVar "repos")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "sourcesUnder")) (EVar "within"))) (ELam ((PVar "inRepos")) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "reaching"))) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "inRepos"))))) (ELet false (PVar "gone") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))) (EVar "paths")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EApp (EVar "named") (EBinOp "++" (EVar "added") (EVar "others"))))))) (ELet false (PVar "goneManifests") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (EVar "paths")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "manifest")) (EApp (EVar "sourcesUnder") (EApp (EVar "dirAt") (EVar "manifest"))))) (EVar "goneManifests"))) (ELam ((PVar "freed")) (ELet false (PVar "governing") (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EDictApp "all") (EVar "fileExists")) (EVar "governing")) (EApp (EVar "Ok") (EListLit)) (EApp (EVar "sourcesUnder") (EVar "dir")))) (ELam ((PVar "freedBelow")) (ELet false (PVar "held") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EVar "links")) (EVar "repos")) (EVar "absent")) (EVar "turned")) (ELet false (PVar "packages") (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EBinOp "++" (EVar "fresh") (EVar "goneManifests"))) (ELet false (PVar "places") (EBinOp "++" (EVar "held") (EVar "packages")) (ELet false (PVar "names") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (EVar "importName")) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "gone")) (EVar "places"))))) (ELet false (PVar "edited") (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths"))) (ELet false (PVar "inside") (EApp (EApp (EDictApp "flatMap") (EVar "manifestsInside")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reposWithin") (EVar "mostNested"))) (EVar "submodules"))) (ELet false (PVar "from") (ERecordCreate "Since" ((fa "snHome" (EVar "above")) (fa "snRev" (EVar "since")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "ignoredManifests"))) (ELam ((PVar "ignoredBelow")) (ELet false (PVar "unknown") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))))) (EApp (EApp (EMethodRef "map") (EVar "under")) (EVar "ignoredBelow"))) (EApp (EApp (EMethodRef "filter") (EVar "isIgnored")) (EVar "governing"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "manifestsReaching") (EVar "dir")) (EVar "from")) (EVar "inside")) (EVar "held")) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "packages") (EVar "edited")) (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EVar "unknown"))))))) (ELam ((PVar "reaching")) (ELet false (PVar "named") (EApp (EApp (EVar "withThoseIn") (EVar "reaching")) (EApp (EApp (EDictApp "flatMap") (EVar "manifestsInside")) (EVar "within"))) (ELet false (PVar "naming") (EBinOp "++" (EVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "git ignores it, so whether it differs from ")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString " is not known")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "fst") (EVar "pair")) (EVar "manifest")))) (EVar "named"))))) (EVar "unknown")))) (ELet false (PVar "project") (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EVar "None") (EApp (EVar "projectAbove") (EVar "dir"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "sourcesIn") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))))) (ELam ((PVar "sources")) (ELet false (PVar "fromDir") (EMatch (EVar "project") (arm (PCon "Some" (PTuple (PVar "up") (PVar "below"))) () (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "path")) (EVar "under")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString "/")))) (EVar "path"))))) (arm (PCon "None") () (EVar "identity"))) (ELet false (PVar "differs") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "unknown"))))) (EVar "governing"))) (ELet false (PVar "counted") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "naming"))))) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")))) (fa "chManifests" (EBinOp "++" (EVar "counted") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "above")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "above")))) (EVar "counted"))))) (EVar "governing")))) (fa "chReached" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "reached")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "reached"))))) (EVar "differs"))) (EApp (EVar "not") (EApp (EApp (EVar "editedInPlace") (EVar "from")) (EApp (EVar "fst") (EVar "reached"))))))) (EVar "naming"))) (fa "chAdded" (EVar "fresh")) (fa "chFreed" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "freed")) (EVar "freedBelow"))))) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "outside") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EMethodRef "map") (EVar "fromDir")) (EFieldAccess (EVar "found") "srOutside")))) (EVar "sources")))))) (fa "chRepos" (EVar "repos")) (fa "chAbsent" (EVar "absent")) (fa "chTurned" (EVar "turned")) (fa "chNames" (EVar "names")) (fa "chImporters" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EMethodRef "map") (EVar "fromDir")) (EApp (EApp (EVar "importersAmong") (EVar "names")) (EVar "found"))))) (EVar "sources")) (EApp (EApp (EMethodRef "map") (EVar "fromDir")) (EApp (EApp (EVar "dotImporters") (EApp (EVar "dotSources") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))) (EVar "names"))))) (fa "chSearched" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "project"))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "projectAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "projectAbove" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-prefix")))) (arm (PTuple (PCon "Some" (PVar "up")) (PCon "Some" (PVar "prefix"))) () (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "prefix")))) (DoLet false false (PVar "levels") (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up")))) (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "||" (EBinOp ">" (EVar "n") (EVar "levels")) (EBinOp ">" (EVar "n") (EApp (EMethodRef "length") (EVar "segments")))) (EVar "None") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "Some") (ETuple (EVar "above") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segments")) (EVar "n"))) (EVar "segments"))))) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (ELit (LInt 1)))))) (arm PWild () (EVar "None")))))
(DTypeSig false "gitSays" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitSays" ((PVar "dir") (PVar "what")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (EVar "what")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "trim") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "differing" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "differing" () (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=none"))))
(DTypeSig false "untrackedNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "untrackedNames" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))
(DTypeSig false "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig false "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig false "treeMode" (TyCon "String"))
(DFunDef false "treeMode" () (ELit (LString "040000")))
(DTypeSig false "fileModes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileModes" () (EListLit (ELit (LString "100644")) (ELit (LString "100755"))))
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "entryOf" ((PVar "mode") (PVar "entry")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")) (arm (PCon "Some" (PTuple (PVar "about") (PVar "path"))) ((GBool (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "about")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig false "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig false "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))) (EApp (EVar "isDirectory") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EMatch (EApp (EVar "moduleStem") (EVar "path")) (arm (POr (PLit (LString "")) (PLit (LString ".")) (PLit (LString ".."))) () (EVar "None")) (arm (PVar "name") () (EApp (EVar "Some") (EVar "name")))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourcesUnder" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "dir"))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "names")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EVar "names"))))) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "*.mdk")))))))
(DData Public "Sources" () ((variant "Sources" (ConNamed (field "srFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "srOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "srImports" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) (field "srHolding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "listedNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listedNames" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))
(DTypeSig false "mostEntered" (TyCon "Int"))
(DFunDef false "mostEntered" () (ELit (LInt 1000)))
(DTypeSig false "mostWords" (TyCon "Int"))
(DFunDef false "mostWords" () (ELit (LInt 16)))
(DTypeSig true "sourcesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesIn" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "outside") (EApp (EVar "Ref") (EListLit)) (ELet false (PVar "entered") (EApp (EVar "Ref") (ELit (LInt 0))) (ELet false (PVar "listing") (ELam ((PVar "inside")) (ELam ((PVar "spelled")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "real")) (EVar "listedNames"))) (ELam ((PVar "names")) (ELet false (PVar "at") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "spelled") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "spelled"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (ELet false (PVar "shown") (EApp (EApp (EMethodRef "map") (EVar "at")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "name"))))) (EVar "names"))) (ELet false (PVar "files") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "shown"))) (ELet false (PVar "links") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isLink") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))))) (EVar "shown")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "link")) (EMatch (EApp (EVar "canonicalizePath") (EVar "link")) (arm (PCon "Ok" (PVar "target")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "target")))) (EBinOp "::" (EVar "real") (EVar "inside"))) (EApp (EVar "Ok") (EListLit)) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "target"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outside")) (EBinOp "::" (EVar "link") (EUnOp "!" (EVar "outside"))))) (DoExpr (EApp (EVar "Ok") (EListLit)))) (EIf (EBinOp ">=" (EUnOp "!" (EVar "entered")) (EVar "mostEntered")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostEntered")))) (ELit (LString " links to a directory were followed under the working directory")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "+" (EUnOp "!" (EVar "entered")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "listing") (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "link")) (EVar "target")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (EListLit)))))) (EVar "links"))) (ELam ((PVar "below")) (EApp (EVar "Ok") (EBinOp "++" (EVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "below"))))))))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listing") (EListLit)) (EVar "dir")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "files")) (ELet false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit)) (ELet false (PVar "textOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "text") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "texts"))) (DoExpr (EVar "text")))))) (ELet false (PVar "parsed") (EApp (EVar "hmNew") (ELit LUnit)) (ELet false (PVar "importsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "parsed")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "textOf") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "parsed"))) (DoExpr (EVar "found")))))) (ELet false (PVar "all") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "files"))) (ELet false (PVar "holding") (ELam ((PVar "words")) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "words")) (EVar "mostWords")) (EDictApp "all") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EMatch (EApp (EVar "textOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))) (EDictApp "all")))) (EApp (EVar "Ok") (ERecordCreate "Sources" ((fa "srFiles" (EDictApp "all")) (fa "srOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EUnOp "!" (EVar "outside"))))) (fa "srImports" (EVar "importsOf")) (fa "srHolding" (EVar "holding"))))))))))))))))))))
(DTypeSig false "inDotDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inDotDirectory" ((PVar "path")) (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig false "dotSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dotSources" ((PVar "root")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "root")) (EBinOp "++" (EVar "listedNames") (EListLit (ELit (LString "--")) (ELit (LString "*.mdk"))))) (arm (PCon "Ok" (PVar "names")) () (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EApp (EApp (EMethodRef "filter") (EVar "inDotDirectory")) (EVar "names"))))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig true "importersAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importersAmong" ((PList) PWild) (EListLit))
(DFunDef false "importersAmong" ((PVar "names") (PVar "sources")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")))) (EVar "names"))) (DoLet false true (PVar "isWanted") (ELam ((PVar "module")) (EApp (EApp (EDictApp "any") (ELam ((PVar "segment")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "segment")) (EVar "wanted"))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))))) (DoLet false true (PVar "writes") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EDictApp "any") (EApp (EDictApp "any") (EVar "isWanted"))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EVar "writes")) (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "names"))))))
(DTypeSig false "readersOf" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "Sources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "keep") (PVar "sources") (PVar "targets")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (DoLet false false (PVar "spellings") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))) (EVar "spellings")))))) (EFieldAccess (EVar "sources") "srFiles"))) (DoLet false true (PVar "marksOf") (ELam ((PVar "path")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EVar "spellings")))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "path"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "byStemOf") (ELam ((PVar "marks")) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "mark")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "byStem"))))) (EVar "byStem")))))) (EVar "marks"))) (DoExpr (EVar "byStem"))))) (DoLet false true (PVar "marksRead") (ELam ((PVar "byStem")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EApp (EVar "lexical") (EVar "path")))) (DoLet false true (PVar "reads") (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "ending") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mark")) (EMatch (EApp (EApp (EVar "stripSuffix") (EVar "ending")) (EVar "mark")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "home"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments")))) (EVar "byStem")))))))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (EVar "reads"))) (EVar "imports"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false true (PVar "go") (ELam ((PVar "marks")) (EIf (EApp (EMethodRef "isEmpty") (EVar "marks")) (EListLit) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "byStemOf") (EVar "marks"))) (DoLet false false (PVar "stems") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "moduleStem")) (EVar "marks"))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "keep") (EVar "path")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "marksRead") (EVar "byStem")) (EVar "path"))))) (EApp (EVar "admitted") (EVar "path"))))) (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "stems")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (EVar "marksOf")) (EVar "found"))))))))))) (DoExpr (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (EVar "marksOf")) (EVar "targets"))))))))
(DTypeSig true "placeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))
(DTypeSig true "homeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "homeOf" ((PVar "path")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))
(DTypeSig false "manifestsAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsAbove" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EBlock (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (DoExpr (EBinOp "++" (EIf (EApp (EVar "fileExists") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "newDirectory" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "newDirectory" ((PVar "since") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EListLit (EVar "treeMode") (EVar "gitlinkMode") (EVar "linkMode"))) (EVar "since")) (EVar "path")))))
(DTypeSig false "newEntry" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "newEntry" ((PVar "since") (PVar "at") (PVar "name")) (EBlock (DoLet false false (PVar "sub") (EIf (EBinOp "==" (EVar "at") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EBinOp "::" (EVar "linkMode") (EVar "fileModes"))) (EVar "since")) (EVar "file")))) (EApp (EVar "Some") (EVar "file")) (EIf (EApp (EApp (EVar "newDirectory") (EVar "since")) (EMethodRef "sub")) (EApp (EVar "Some") (EMethodRef "sub")) (EVar "None"))))))
(DTypeSig false "heldAs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "heldAs" ((PVar "modes") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EApp (EVar "dirAt") (EVar "path"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "commit")) () (EBlock (DoLet false false (PVar "asked") (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "path"))) (EVar "asked")) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EApp (EDictApp "any") (ELam ((PVar "mode")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "entry")))) (EVar "modes"))) (arm PWild () (EVar "False"))))))))
(DData Private "Since" () ((variant "Since" (ConNamed (field "snHome" (TyCon "String")) (field "snRev" (TyCon "String"))))) ())
(DTypeSig false "revisionAt" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionAt" ((PVar "since") (PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitSays") (EVar "at")) (ELit (LString "--show-toplevel")))) (ELam ((PVar "top")) (EApp (EApp (EVar "revisionIn") (EVar "since")) (EApp (EVar "canonicalOrSelf") (EVar "top"))))))
(DTypeSig false "revisionIn" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionIn" ((PVar "since") (PVar "top")) (EIf (EBinOp "==" (EVar "top") (EFieldAccess (EVar "since") "snHome")) (EApp (EVar "Some") (EFieldAccess (EVar "since") "snRev")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "top")) (ELit (LString "--show-superproject-working-tree"))) (arm (PCon "Some" (PVar "outer")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "outer") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "outer")) (EVar "top"))))) (ELet false (PVar "over") (EApp (EVar "canonicalOrSelf") (EVar "outer")) (ELet false (PVar "inOuter") (EApp (EApp (EVar "optionOr") (EVar "top")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString "/")))) (EVar "top"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "revisionIn") (EVar "since")) (EVar "over"))) (ELam ((PVar "commit")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "over")) (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EVar "inOuter"))) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EVar "recordedCommit") (EVar "entry"))) (arm PWild () (EVar "None")))))))) (arm PWild () (EApp (EVar "Some") (ELit (LString "HEAD")))))))
(DTypeSig false "recordedCommit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "recordedCommit" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "option") (EVar "entry")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")))) (arm (PList (PVar "mode") PWild (PVar "commit")) ((GBool (EBinOp "==" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EVar "commit"))) (arm PWild () (EVar "None"))))
(DTypeSig false "manifestsReaching" (TyFun (TyCon "String") (TyFun (TyCon "Since") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "manifestsReaching" ((PVar "dir") (PVar "since") (PVar "inside") (PVar "places") (PVar "packages")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "quiet") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "places")) (EApp (EMethodRef "isEmpty") (EVar "packages")))) (DoLet false true (PVar "under") (ELam ((PVar "base")) (ELam ((PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))) (DoLet false true (PVar "from") (ELam ((PVar "base")) (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "under") (EVar "base")) (EVar "path")))))) (DoLet false true (PVar "spellings") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "under") (EVar "here")) (EVar "path"))) (DoExpr (EListLit (EApp (EVar "normalize") (EVar "written")) (EApp (EVar "resolvedPath") (EVar "written"))))))) (DoLet false false (PVar "within") (EApp (EApp (EDictApp "flatMap") (EVar "spellings")) (EVar "places"))) (DoLet false false (PVar "exactly") (EApp (EApp (EDictApp "flatMap") (EVar "spellings")) (EVar "packages"))) (DoLet false true (PVar "names") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EApp (EApp (EDictApp "any") (ELam ((PVar "spelled")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelled")))) (EVar "exactly")) (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "spelled")))) (EVar "within"))))) (EApp (EVar "spellings") (EVar "path")))))) (DoLet false true (PVar "writes") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "from") (EVar "here")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoLet false false (PVar "quoted") (EMatch (EApp (EVar "readFile") (EVar "manifest")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "quotedTexts") (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "dep")) (EApp (EVar "names") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "text")) (EApp (EVar "names") (EApp (EApp (EVar "under") (EVar "home")) (EVar "text"))))) (EVar "quoted")))))))) (DoLet false false (PVar "resolved") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "depsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "declared") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "called") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "everyName") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "clashed") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "visit") (ELam ((PVar "package")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "package")) (EVar "resolved")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "package")) (EVar "real")) (EVar "resolved"))) (DoExpr (EIf (EApp (EVar "names") (EVar "package")) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "real") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EListLit)) (EVar "depsOf"))) (DoLet false false (PVar "lines") (EApp (EVar "readDeps") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines"))) (EVar "declared"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "called"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "called"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "everyName")) (EBinOp "::" (EVar "name") (EUnOp "!" (EVar "everyName")))))) (ELit LUnit)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "newEntry") (EVar "since")) (EVar "package"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines"))) (arm (PCons (PVar "entry") PWild) () (EApp (EApp (EVar "$setRef") (EVar "clashed")) (EBinOp "::" (ETuple (EVar "real") (EVar "entry")) (EUnOp "!" (EVar "clashed"))))) (arm (PList) () (ELit LUnit)))) (DoLet false false (PVar "deps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "dep")) (EApp (EVar "visit") (EApp (EVar "snd") (EVar "dep"))))) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "depsOf"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "dep")) (EApp (EApp (EApp (EVar "hmSet") (EVar "dep")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "readers"))))) (EVar "readers")))) (EVar "deps")))) (ELit LUnit))) (DoExpr (EVar "real"))))))) (DoLet false false (PVar "leading") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spread") (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leading"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "leading"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "spread")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit)))) (DoLet false false (PVar "clashOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spreadClash") (ELam ((PVar "entry")) (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "clashOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "entry")) (EVar "clashOf"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "spreadClash") (EVar "entry"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit))))) (DoLet false true (PVar "namesFrom") (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "declared"))) (EApp (EApp (EDictApp "flatMap") (EVar "go")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf")))))))))) (DoExpr (EApp (EVar "go") (EVar "home")))))) (DoLet false true (PVar "clashText") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " has the name of a dependency, and the commit "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "since") "snRev"))) (ELit (LString " does not hold it"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "listed")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (EVar "listed"))) (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "filter") (EVar "writes")) (EVar "below"))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "below") (EVar "inside")) (EApp (EVar "manifestsAbove") (EVar "dir")))) (DoLet false false (PVar "homes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EVar "visit") (EApp (EVar "dirAt") (EVar "manifest")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "spread")) (EUnOp "!" (EVar "found")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "pair")) (EApp (EApp (EVar "spreadClash") (EApp (EVar "snd") (EVar "pair"))) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "clashed"))))) (DoLet false true (PVar "leads") (ELam ((PVar "home")) (EApp (EApp (EDictApp "any") (ELam ((PVar "dep")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "leading"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))))) (DoLet false true (PVar "rootClash") (ELam ((PVar "manifest")) (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "fresh") (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (ETuple (EVar "name") (EVar "entry")))) (EApp (EApp (EApp (EVar "newEntry") (EVar "since")) (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "name"))))) (EUnOp "!" (EVar "everyName"))))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "None")) (arm (PVar "hits") () (EBlock (DoLet false false (PVar "reached") (EApp (EVar "namesFrom") (EVar "home"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "clashText") (EApp (EVar "snd") (EVar "hit"))))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "hit")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "hit"))))) (EVar "reached")))) (EVar "hits"))))))))))))) (DoLet false true (PVar "why") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "manifest") (PVar "home")) (EVar "entry")) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "written")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "it writes a path named above or the directory of a changed manifest")))) (EMatch (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "clashOf")) (arm (PCon "Some" (PVar "shadow")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EApp (EVar "clashText") (EVar "shadow"))))) (arm (PCon "None") () (EIf (EApp (EVar "leads") (EVar "home")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "its dependencies lead to a path named above or to the package of a changed manifest")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "manifest") (EVar "text")))) (EApp (EApp (EVar "rootClash") (EVar "manifest")) (EVar "home"))))))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "why")) (EVar "homes")))))) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "listedManifests"))))))
(DTypeSig false "withThoseIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "withThoseIn" ((PVar "reaching") (PVar "manifests")) (EBlock (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "fst") (EVar "entry"))) (ELit LUnit)) (EVar "reached")))) (EVar "reaching"))) (DoExpr (EBinOp "++" (EVar "reaching") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (ELit (LString "it is in a git repository of its own that differs"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "reached"))))) (EVar "manifests")))))))
(DTypeSig false "manifestsInside" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsInside" ((PVar "repo")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "repo")) (EVar "listedManifests")) (arm (PCon "Ok" (PVar "found")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EVar "found"))) (arm (PCon "Err" PWild) () (EListLit))))
(DTypeSig false "reposWithin" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reposWithin" ((PVar "depth") (PVar "repo")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "depth") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "repo")))) (EListLit) (EBlock (DoLet false false (PVar "nested") (EMatch (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z")))) (arm (PCon "Ok" (PVar "indexed")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "entryOf") (EVar "gitlinkMode"))) (EVar "indexed")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "::" (EVar "repo") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reposWithin") (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (EVar "nested")))))))
(DTypeSig false "mostNested" (TyCon "Int"))
(DFunDef false "mostNested" () (ELit (LInt 8)))
(DTypeSig false "listedManifests" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "listedManifests" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--cached")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml"))))
(DTypeSig false "ignoredManifests" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "ignoredManifests" () (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml"))))
(DTypeSig false "isIgnored" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isIgnored" ((PVar "manifest")) (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "manifest"))) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")))) (arm (PCon "Ok" (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "resolvedPath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "resolvedPath" ((PVar "path")) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EVar "path")) (EMatch (ETuple (EApp (EVar "dirOf") (EVar "path")) (EApp (EVar "baseOf") (EVar "path"))) (arm (PTuple (PLit (LString "")) PWild) () (EVar "path")) (arm (PTuple (PVar "above") (PVar "name")) ((GBool (EBinOp "/=" (EVar "above") (EVar "path")))) (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EVar "above")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm PWild () (EVar "path")))))
(DTypeSig false "quotedTexts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedTexts" ((PVar "text")) (ELetGroup ((lgb "everyOther" (clause ((PCons (PVar "inside") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "inside") (EApp (EVar "everyOther") (EVar "rest")))) (clause ((PList (PVar "inside"))) (EListLit (EVar "inside"))) (clause ((PList)) (EListLit)))) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "\""))) (EVar "text"))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chReached" (EListLit)) (fa "chAdded" (EListLit)) (fa "chFreed" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chAbsent" (EListLit)) (fa "chTurned" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)) (fa "chSearched" (EVar "None")))))
(DTypeSig false "linksReaching" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "linksReaching" (PWild PWild PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "linksReaching" ((PVar "dir") (PVar "since") (PVar "above") (PVar "links")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "untrackedNames") (EListLit (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/")))))) (ELam ((PVar "others")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (ELet false (PVar "changed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EListLit (EApp (EVar "normalize") (EApp (EVar "place") (EVar "name"))) (EApp (EVar "realOrWritten") (EApp (EVar "place") (EVar "name")))))) (EBinOp "++" (EVar "tracked") (EVar "others"))))) (EApp (EVar "Ok") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reachedBy") (EVar "changed"))) (EVar "links"))))))))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "mostHops" (TyCon "Int"))
(DFunDef false "mostHops" () (ELit (LInt 40)))
(DTypeSig false "trailOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "trailOf" ((PVar "path")) (ELetGroup ((lgb "walk" (clause (PWild (PVar "met") (PVar "done") (PList)) (ETuple (EVar "met") (EIf (EBinOp "==" (EVar "done") (ELit (LString ""))) (ELit (LString "/")) (EVar "done")))) (clause ((PVar "hops") (PVar "met") (PVar "done") (PCons (PVar "segment") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "segment") (ELit (LString ""))) (EBinOp "==" (EVar "segment") (ELit (LString ".")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "done")) (EVar "rest")) (EIf (EBinOp "==" (EVar "segment") (ELit (LString ".."))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EApp (EVar "parentOf") (EVar "done"))) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "done"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "segment"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EBinOp ">" (EVar "hops") (ELit (LInt 0))) (EApp (EVar "readLink") (EVar "next"))) (arm (PTuple (PCon "True") (PCon "Ok" (PVar "text"))) () (EApp (EApp (EApp (EApp (EVar "walk") (EBinOp "-" (EVar "hops") (ELit (LInt 1)))) (EBinOp "::" (EVar "next") (EVar "met"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (ELit (LString "")) (EVar "done"))) (EBinOp "++" (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "text")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "next")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "parentOf" (clause ((PVar "done")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "done"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments")))))))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "mostHops")) (EListLit)) (ELit (LString ""))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path")))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "trailOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "link"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "link")))) (ELit (LString ""))))) (DoLet false false (PVar "marks") (EBinOp "::" (EVar "target") (EVar "met"))) (DoLet false false (PVar "through") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "path")) (EApp (EApp (EVar "isUnder") (EVar "path")) (EVar "mark"))))) (EVar "marks")) (EListLit (EVar "link")) (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (ELit (LString "--show-cdup"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "up") PWild)) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EVar "trim") (EVar "up")))))) (arm PWild () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EIf (EApp (EVar "isIgnored") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit))) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "editedInPlace" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "editedInPlace" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "at") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "now") (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "status")) (ELit (LString "--porcelain")) (ELit (LString "-z")) (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (DoLet false false (PVar "sinceThen") (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EVar "at")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the commit does not record the repository")))))) (DoExpr (EMatch (ETuple (EVar "now") (EVar "sinceThen")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EVar "False")) (arm PWild () (EVar "True"))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DTypeSig false "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (ELit (LString "the working directory is not in a git repository")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EListLit (ELit (LString "-c")) (ELit (LString "diff.relative=false"))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String"))) (field "cdUnread" (TyApp (TyCon "List") (TyCon "String"))) (field "cdReaders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig false "outsideLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outsideLine" ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository, so the files behind it were not looked at."))))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "within") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EMatch (EVar "within") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EVar "files"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EFieldAccess (EVar "change") "chImporters"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PTuple (PVar "readers") (PVar "unread")) (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PVar "standing") () (EMatch (EApp (EVar "sourcesIn") (EVar "dir")) (arm (PCon "Ok" (PVar "sources")) () (ETuple (EApp (EApp (EApp (EVar "readersOf") (EVar "outsideProjects")) (EVar "sources")) (EVar "standing")) (EApp (EApp (EMethodRef "map") (EVar "outsideLine")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "sources") "srOutside"))))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files with no manifest above them that read a changed file were not looked for.")))))))))) (DoLet false false (PVar "readerLines") (EBinOp "++" (EVar "unread") (EMatch (EApp (EMethodRef "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 file with no manifest above it reads a changed file through its imports.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them read a changed file through their imports.")))))))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs."))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EMethodRef "map") (EVar "outsideLine")) (EFieldAccess (EVar "change") "chOutside"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file git lists in it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a submodule that is not checked out."))))) (EFieldAccess (EVar "change") "chAbsent"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a directory now, and was not one."))))) (EFieldAccess (EVar "change") "chTurned"))) (EApp (EVar "reachedLines") (EFieldAccess (EVar "change") "chReached")))) (DoLet false false (PVar "searched") (EMatch (EFieldAccess (EVar "change") "chSearched") (arm (PCon "Some" (PVar "project")) () (EBinOp "++" (EBinOp "++" (ELit (LString "in the project at ")) (EApp (EVar "$core.display") (EVar "project"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "under the working directory"))))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EMethodRef "length") (EFieldAccess (EVar "change") "chImporters"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " writes an import that names "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString "."))))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false true (PVar "holds") (ELam ((PVar "held")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "held")) (EVar "file")) (EBinOp "==" (EVar "held") (ELit (LString ".")))) (EBinOp "==" (EVar "held") (ELit (LString "..")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "held")))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "wholes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed"))) (EApp (EApp (EVar "$setRef") (EVar "wholes")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "wholes")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EIf (EBinOp "&&" (EApp (EApp (EVar "holds") (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chFreed"))))))) (EVar "manifests"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (ELit LUnit)))) (EApp (EVar "dotSources") (EVar "root"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "wholes"))))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "reached")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EApp (EVar "fst") (EVar "reached")))))) (EApp (EVar "snd") (EVar "reached"))) (EVar "taken")))) (EFieldAccess (EVar "change") "chReached"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "goneRoots") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chTurned")) (EFieldAccess (EVar "change") "chLinks"))))))) (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "reached")))) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots")))) (DoLet false false (PVar "below") (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "changedRoots")) (EApp (EMethodRef "isEmpty") (EVar "goneRoots"))) (EListLit) (EMatch (EApp (EApp (EVar "gitNames") (EVar "dir")) (EVar "listedManifests")) (arm (PCon "Ok" (PVar "listed")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EVar "dirAt") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))))) (EVar "listed"))) (arm (PCon "Err" PWild) () (EListLit))))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "reaching") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "partial") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "place") (PVar "bounded"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "reached")) (arm (PList) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EVar "bounded") (EApp (EVar "not") (EApp (EVar "mayStart") (ELit LUnit)))))) (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "late"))))) (arm (PVar "packages") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reaching")) (EBinOp "::" (ETuple (EVar "home") (EVar "packages")) (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (EIf (EApp (EVar "not") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString " reads "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EVar "packages")))) (ELit (LString " and has more files and directories than one call reads, so its files that import the package were not all read, and none was checked.")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "partial")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "partial")))))) (ELit LUnit))) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "False")))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EMethodRef "map") (EVar "dirAbove")) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "True")))) (EVar "below"))))) (DoLet false false (PVar "lateLines") (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "late"))) (arm (PList) () (EListLit)) (arm (PVar "homes") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "within"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "homes"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "homes")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "homes")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "partRoots") (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots"))))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "reading") (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around")))) (DoLet false false (PVar "extent") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EVar "InPart") (EApp (EApp (EApp (EVar "option") (EVar "ManifestDiffers")) (EVar "TakenAsChanged")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "taken"))))) (DoLet false false (PVar "part") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partCheck") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "mayStart")) (EVar "root")) (EVar "reading")) (EVar "extent")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots")))))) (DoExpr (ETuple (EVar "real") (EVar "reading") (EVar "extent") (EVar "part")))))) (EVar "partRoots"))) (DoLet false false (PVar "partNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "root") (PTuple PWild PWild (PVar "extent") (PVar "part")))) (EIf (EApp (EVar "isWhole") (EVar "extent")) (ETuple (EVar "root") (EListLit)) (ETuple (EVar "root") (EApp (EApp (EMethodRef "map") (EVar "moduleStem")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "part") "pkHeld") (EFieldAccess (EVar "part") "pkOutside")) (EFieldAccess (EVar "part") "pkImporting")) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skDependents"))))))) (EApp (EApp (EVar "zip") (EVar "partRoots")) (EVar "parts")))) (DoLet false false (PVar "packageNames") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "home") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (EVar "governed"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "ownDots") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EVar "real")))) (EApp (EVar "dotSources") (EVar "root"))))))) (DoLet false false (PVar "partDots") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "root") (PVar "names"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "names")) (EListLit) (EApp (EApp (EVar "dotReaders") (EApp (EVar "ownDots") (EVar "root"))) (EVar "names"))))) (EBinOp "++" (EVar "partNames") (EVar "packageNames")))) (DoLet false false (PVar "aloneNames") (EApp (EApp (EMethodRef "map") (EVar "moduleStem")) (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EVar "readers")))) (DoLet false false (PVar "bare") (EIf (EApp (EMethodRef "isEmpty") (EVar "aloneNames")) (EListLit) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (EApp (EVar "dotSources") (EVar "dir"))))) (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "unlisted") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "met"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing")))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "True")))))))) (DoLet false false (PVar "dotted") (EApp (EApp (EMethodRef "filter") (EVar "unlisted")) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "partDots"))))) (DoLet false false (PVar "dottedBare") (EApp (EApp (EMethodRef "filter") (EVar "unlisted")) (EApp (EApp (EVar "dotReaders") (EVar "bare")) (EVar "aloneNames")))) (DoLet false false (PVar "dottedLines") (EMatch (EBinOp "++" (EVar "dotted") (EVar "dottedBare")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "In a directory whose name starts with a dot, where no dependent is looked for, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "files"))) (ELit (LString "file"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 1))) (ELit (LString "writes")) (ELit (LString "write"))))) (ELit (LString " an import that names what the change reaches: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "files")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "tellers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "errorsOf") (ELam ((PVar "part")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skFindings")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EFieldAccess (EVar "f") "fdFile"))) (EVar "real")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "real")) (EVar "tellers")) (ELit LUnit)))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "mark") (EApp (EVar "errorMark") (EVar "f"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "tellers"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mark")) (EVar "real")) (EVar "tellers")) (ELit LUnit)))))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoLet false false (PVar "reports") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "real") (PVar "reading") (PVar "extent") (PVar "part"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "toolchain")) (EVar "within")) (EVar "reading")) (EVar "extent")) (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EBinOp "/=" (EApp (EApp (EVar "hmGet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "tellers")) (EApp (EVar "Some") (EVar "real")))))) (EVar "part")))) (EVar "parts"))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EMethodRef "length") (EVar "reports")) (ELit (LInt 1)))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EVar "dottedLines")) (EApp (EVar "reverse") (EUnOp "!" (EVar "partial")))) (EVar "lateLines")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))) (fa "cdUnread" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")) (EVar "dotted"))) (fa "cdReaders" (EBinOp "++" (EBinOp "++" (EVar "readers") (EVar "dotted")) (EVar "dottedBare"))))))))
(DTypeSig false "dotReaders" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dotReaders" () (EApp (EVar "filesNaming") (EVar "True")))
(DTypeSig false "dotImporters" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dotImporters" () (EApp (EVar "filesNaming") (EVar "False")))
(DTypeSig false "filesNaming" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "filesNaming" (PWild (PList) PWild) (EListLit))
(DFunDef false "filesNaming" (PWild PWild (PList)) (EListLit))
(DFunDef false "filesNaming" ((PVar "inTurn") (PVar "files") (PVar "names")) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")))) (EVar "names"))) (DoLet false true (PVar "importsOf") (ELam ((PVar "file")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))))) (DoLet false true (PVar "isWanted") (ELam ((PVar "module")) (EApp (EApp (EDictApp "any") (ELam ((PVar "segment")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "segment")) (EVar "wanted"))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))))) (DoExpr (EApp (EApp (EApp (EVar "importClosure") (ELam ((PVar "name")) (EIf (EVar "inTurn") (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "wanted")) (ELit LUnit)))) (ELam ((PTuple PWild (PVar "spellings"))) (EApp (EApp (EDictApp "any") (EApp (EDictApp "any") (EVar "isWanted"))) (EVar "spellings")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (ETuple (EVar "file") (EApp (EVar "importsOf") (EVar "file"))))) (EVar "files"))))))
(DTypeSig false "importClosure" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importClosure" ((PVar "add") (PVar "reads") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PVar "left")) (EMatch (EApp (EApp (EVar "partition") (EVar "reads")) (EVar "left")) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "hit") (PVar "miss")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "file") PWild)) (EApp (EMethodRef "add") (EApp (EVar "moduleStem") (EVar "file"))))) (EVar "hit"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "hit")) (EApp (EVar "go") (EVar "miss")))))))))) (EApp (EVar "go") (EVar "rest"))))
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
(DData Private "Whole" () ((variant "InPart" (ConPos)) (variant "ManifestDiffers" (ConPos)) (variant "TakenAsChanged" (ConPos (TyCon "String")))) ())
(DTypeSig true "reachedLines" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reachedLines" ((PVar "reached")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (EBlock (DoLet false false (PVar "manifests") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "snd") (EVar "pair")) (EVar "why")))) (EVar "reached"))))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "manifests")) (EVar "mostReachedNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Taken as a changed manifest, since ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostReachedNamed")) (EVar "manifests"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "."))))))) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "reached"))))))
(DTypeSig false "mostReachedNamed" (TyCon "Int"))
(DFunDef false "mostReachedNamed" () (ELit (LInt 20)))
(DData Private "ProjectReport" () ((variant "ProjectReport" (ConNamed (field "prRoot" (TyCon "String")) (field "prFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "prLines" (TyApp (TyCon "List") (TyCon "String"))) (field "prJson" (TyCon "Json")) (field "prErrors" (TyCon "Int")) (field "prOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "PartCheck" () ((variant "PartCheck" (ConNamed (field "pkSnap" (TyCon "Snapshot")) (field "pkHeld" (TyApp (TyCon "List") (TyCon "String"))) (field "pkOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "pkUnder" (TyApp (TyCon "List") (TyCon "String"))) (field "pkImporting" (TyApp (TyCon "List") (TyCon "String"))) (field "pkScope" (TyCon "ScopeCheck"))))) ())
(DTypeSig false "isWhole" (TyFun (TyCon "Whole") (TyCon "Bool")))
(DFunDef false "isWhole" ((PCon "InPart")) (EVar "False"))
(DFunDef false "isWhole" ((POr (PCon "ManifestDiffers") (PCon "TakenAsChanged" PWild))) (EVar "True"))
(DTypeSig false "errorMark" (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild (PVar "code") (PVar "said") (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoLet false false (PVar "at") (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "-"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "f") "fdFile")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "diagIdText") (EVar "code")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EVar "said")))) (ELit (LString ""))))))
(DTypeSig true "manifestsByPlace" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "manifestsByPlace" ((PVar "text")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "word")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "medaka.toml"))) (EVar "word")) (arm (PCon "Some" (PTuple (PVar "before") (PVar "after"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "medaka.toml")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "word"))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "text")))))
(DTypeSig false "partCheck" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "PartCheck")))))))))))
(DFunDef false "partCheck" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "mayStart") (PVar "root") (PVar "reading") (PVar "extent") (PVar "files")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EVar "head") (EVar "files"))))) (DoLet false false (PVar "second") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "path") PWild)) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "second")))) (EApp (EVar "secondPaths") (EVar "snap")))) (DoLet false true (PVar "metAt") (ELam ((PVar "file")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EBinOp "||" (EBinOp "==" (EApp (EVar "placeOf") (EVar "path")) (EVar "place")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "second"))))))))) (DoLet false true (PVar "heldAs") (ELam ((PVar "file")) (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "Some" (PVar "path")) ((GBool (EApp (EApp (EVar "metAt") (EVar "file")) (EVar "path")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))) (DoLet false false (PVar "named") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "fresh") (ELam ((PVar "p")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "named"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named"))) (DoExpr (EVar "True")))))) (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "filter") (EVar "fresh")) (EApp (EApp (EMethodRef "filterMap") (EVar "heldAs")) (EVar "files")))) (DoLet false false (PVar "outside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "isNone") (EApp (EVar "heldAs") (EVar "f"))))) (EVar "files"))) (DoLet false false (PVar "underManifest") (EIf (EVar "manifestChanged") (EApp (EApp (EMethodRef "filter") (EVar "fresh")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))) (EListLit))) (DoLet false false (PVar "importing") (EApp (EApp (EMethodRef "filter") (EVar "fresh")) (EFieldAccess (EVar "reading") "rdFiles"))) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scoped") (EApp (EApp (EApp (EApp (EApp (EVar "checkScope") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EVar "mayStart")) (EVar "subjects"))) (DoLet false false (PVar "manifestFaults") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "manifestChanged") (EApp (EMethodRef "isEmpty") (EVar "subjects"))) (EApp (EMethodRef "isEmpty") (EVar "outside"))) (EApp (EApp (EVar "faultsOfManifest") (EVar "stdlibDir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (EListLit))) (DoExpr (ERecordCreate "PartCheck" ((fa "pkSnap" (EVar "snap")) (fa "pkHeld" (EVar "held")) (fa "pkOutside" (EVar "outside")) (fa "pkUnder" (EVar "underManifest")) (fa "pkImporting" (EVar "importing")) (fa "pkScope" (ERecordUpdate (EVar "scoped") ((fa "skFindings" (EApp (EApp (EVar "withImportHints") (EVar "snap")) (EBinOp "++" (EVar "manifestFaults") (EFieldAccess (EVar "scoped") "skFindings"))))))))))))
(DTypeSig false "projectReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "PartCheck") (TyEffect ("IO") None (TyCon "ProjectReport")))))))))
(DFunDef false "projectReport" ((PVar "toolchain") (PVar "within") (PVar "reading") (PVar "extent") (PVar "toldElsewhere") (PVar "part")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "asWhole") (EMatch (EVar "extent") (arm (PCon "TakenAsChanged" PWild) () (ELit (LString "taken as changed"))) (arm PWild () (ELit (LString "whose `medaka.toml` changed"))))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EFieldAccess (EVar "part") "pkSnap")) (DoLet false false (PVar "held") (EFieldAccess (EVar "part") "pkHeld")) (DoLet false false (PVar "outside") (EFieldAccess (EVar "part") "pkOutside")) (DoLet false false (PVar "underManifest") (EFieldAccess (EVar "part") "pkUnder")) (DoLet false false (PVar "importing") (EFieldAccess (EVar "part") "pkImporting")) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scope") (EFieldAccess (EVar "part") "pkScope")) (DoLet false false (PVar "repeated") (EApp (EApp (EMethodRef "filter") (EVar "toldElsewhere")) (EFieldAccess (EVar "scope") "skFindings"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scope") ((fa "skFindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "toldElsewhere") (EVar "f"))))) (EFieldAccess (EVar "scope") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EMethodRef "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EMethodRef "length") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 other file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false true (PVar "startsProgram") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "elsewhere") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") (PVar "at"))) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "at")))) (EApp (EVar "startsProgram") (EVar "at"))))) (EApp (EVar "secondPaths") (EVar "snap"))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoLet false false (PVar "whole") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (DoLet false false (PVar "partial") (EIf (EVar "whole") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " has more files and directories than one call reads, so some of its files were not read: a file that was not read is not checked as one that depends on the change, and whether it does is not known.")))))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these paths are links to a file of the project that starts a program, and the program as it starts at the link, which reads its imports from the link's directory, was NOT checked"))) (EVar "elsewhere"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EMatch (EApp (EVar "mistakes") (EVar "repeated")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "error"))))) (ELit (LString " in a file of another project "))) (EApp (EVar "$core.display") (EApp (EVar "isOrAre") (EVar "n")))) (ELit (LString " told under the project that tells "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EVar "n")))) (ELit (LString ", and not counted here."))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EFieldAccess (EVar "check") "skUntyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EMatch (EVar "extent") (arm (PCon "InPart") () (EListLit)) (arm (PCon "ManifestDiffers") () (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "TakenAsChanged" (PVar "why")) () (EListLit (ETuple (ELit (LString "takenAsChanged")) (EApp (EVar "JString") (EVar "why"))))))) (EIf (EVar "whole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUntyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EMethodRef "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
(DTypeSig false "faultsOfManifest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "faultsOfManifest" ((PVar "stdlibDir") (PVar "manifest")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "manifest")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "manifest"))) (arm (PCon "Some" (PVar "fault")) () (EBlock (DoLet false false (PTuple (PVar "file") PWild (PVar "diag")) (EApp (EApp (EApp (EApp (EVar "loadErrorDiag") (EApp (EVar "Some") (EVar "stdlibDir"))) (ELit (LString ""))) (EVar "manifest")) (EVar "fault"))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "fdFile" (EVar "file")) (fa "fdDiag" (EVar "diag")))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "reachedPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "reachedPackages" ((PList (PVar "one"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a package the change reaches (`")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "`)"))))
(DFunDef false "reachedPackages" ((PVar "several")) (EBinOp "++" (EBinOp "++" (ELit (LString "packages the change reaches (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "several"))))) (ELit (LString ")"))))
(DTypeSig false "themOrIt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "themOrIt" ((PLit (LInt 1))) (ELit (LString "it")))
(DFunDef false "themOrIt" (PWild) (ELit (LString "them")))
(DTypeSig false "isOrAre" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isOrAre" ((PLit (LInt 1))) (ELit (LString "is")))
(DFunDef false "isOrAre" (PWild) (ELit (LString "are")))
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
