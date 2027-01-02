# META
source_lines=2252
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
import hash_map as H
import json.{Json(..), jArray, jObject}
import list.{
  drop, head, last, partition, reverse, sort, sortOn, take, unique, zip
}
import path.{normalize}
import string.{
  contains, endsWith, join, split, splitOnce, startsWith, stripPrefix,
  stripSuffix, trim
}
import support.path.{baseOf, canonicalOrSelf, dirOf}
import support.util.{joinWith}
import tools.agent_symbols.{
  Coverage(..), Session, Snapshot, Source(..), coverageOf, isCurrent,
  openSnapshot, pathInSnapshot, projectSources, rootOf, secondPaths,
  snapshotRoot, sourceText
}
import driver.interface_files.{PreludeInputs(..)}
import tools.change_check.{
  ScopeCheck(..), checkScope, declaresMain, packageReaders, reachingPackages,
  firstSegment, remembered, setOf
}
import tools.diagnostic_delta.{Finding(..), mistakes}
import tools.import_hints.{withImportHints}
import tools.mcp_edits.{findingFiles, profileText}
import tools.mcp_summary.{counted, fileLines, items}
import tools.repo_listing.{
  Listing(..), gitNames, gitSays, gitlinkMode, ignoredAmong, ignoredManifests,
  isDirectory, isLink, isRepository, linkMode, listedPaths, listingOf,
  namedFrom, notInRepository
}

-- The `.mdk` files under the directory [dir] that differ from the commit [since], or
-- that git does not track and does not ignore.  A file that was deleted is not one.
export
changedFiles : String -> String -> <IO> Result String (List String)
changedFiles dir since = do
  checkedRevision since
  found <- differingUnder dir since
  Ok found.dfFiles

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
-- stand for.  [chUnseen] are links among [chLinks] and [chFiles] that did not
-- change and have a path git ignores on that way: no commit holds it, so they
-- are judged as if they had.  [chOutside] are the links that lead out of the
-- repository, which
-- are not entered: those among them, and those the search for importers met.
-- [chRepos] are the git repositories of their
-- own, a submodule or one nested and untracked, that differ: git says no more
-- of one than that, so every `.mdk` file it lists is among [chFiles].
-- [chAbsent] are the submodules that are not checked out, and [chTurned] the
-- directories where something else was.  [chNames] are the names an import of
-- a module behind one of these paths has to write, and [chImporters] the files
-- with an import that could have read one.  They are looked for under the
-- directory, or in the
-- whole project that holds it when a manifest above governs it: [chSearched]
-- is that project's directory.
--
-- [chElsewhere] are the changed paths of the repository that are not under the
-- directory, which nothing here looks at.
public export data Change = Change {
  chFiles : List String,
  chManifests : List String,
  chReached : List (String, String),
  chAdded : List String,
  chFreed : List String,
  chGone : List String,
  chLinks : List String,
  chUnseen : List String,
  chOutside : List String,
  chRepos : List String,
  chAbsent : List String,
  chTurned : List String,
  chNames : List String,
  chImporters : List String,
  chSearched : Option String,
  chElsewhere : List String,
} deriving (Eq, Debug)

-- Whether [change] holds nothing to check.  A submodule that is not checked out
-- is no change by itself, but the files that import through it are checked: git
-- does not say when it was last there.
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

checkedRevision : String -> Result String Unit
checkedRevision since =
  if startsWith "-" since || trim since == "" then
    Err "`since` names a commit, such as `HEAD` or `origin/main`"
  else
    Ok ()

-- The paths under a directory that differ from a commit, by what each is.
-- [dfTop] is the top directory of the repository the directory is in and
-- [dfListing] what git holds under it.  [dfPaths] are all of them, with the
-- changed paths through a link and every source of a repository of its own that
-- differs; [dfFiles], [dfGone], [dfLinks], [dfUnseen], [dfRepos] and [dfTurned]
-- are those of `Change`, [dfFiles] without those of [dfUnseen], and [dfGone] with
-- each path that is gone, whether an import could name it or not; [dfEmptied] are
-- the directories that went with one.  [dfWithin] are the repositories that
-- differ and those inside them, with what each holds.  [dfElsewhere] are the
-- changed paths of the repository outside the directory, absolute.
data Differing = Differing {
  dfTop : String,
  dfListing : Listing,
  dfPaths : List String,
  dfFiles : List String,
  dfGone : List String,
  dfEmptied : List String,
  dfLinks : List String,
  dfUnseen : List String,
  dfRepos : List String,
  dfTurned : List String,
  dfWithin : List (String, List String),
  dfElsewhere : List String,
}

differingUnder : String -> String -> <IO> Result String Differing
differingUnder dir since = do
  tracked <- gitNames dir (differing ++ ["--relative", "-z", since, "--"])
  top <- gitNames dir ["rev-parse", "--show-toplevel"]
  listing <- listingOf dir
  let above = canonicalOrSelf (trim (optionOr "." (head top)))
  let here = canonicalOrSelf dir
  let listed = unique (sort (map (namedFrom dir) tracked ++ listing.lsOthers))
  let fromHere path = optionOr path (stripPrefix "\{dir}/" path)
  everywhere <- if here == above then
    Ok (map (path => "\{above}/\{fromHere path}") listed)
  else do
    everyTracked <- gitNames dir (differing ++ ["-z", since, "--"])
    everyOther <- gitNames dir [
      "ls-files", "--others", "--exclude-standard", "-z", "--full-name", "--",
      ":/"
    ]
    let place name = "\{above}/\{optionOr name (stripSuffix "/" name)}"
    Ok (map place (everyTracked ++ everyOther))
  -- A path the index holds as a link can be a file or a directory now.
  let tracked = filter isLink (unique (sort listing.lsLinks))
  let reaching = linksReaching everywhere tracked
  let changedLinks = filter isLink listed ++ map fst reaching
  let isChanged = setOf changedLinks
  let unseen =
    linksUnseen
      above
      listing
      (filter (link => isNone (hmGet link isChanged)) tracked)
  let repos = filter isRepository listed
  let submodules = setOf listing.lsSubmodules
  let turned =
    filter
      (path =>
        isDirectory path
          && not (isLink path)
          && not (isRepository path)
          && isNone (hmGet path submodules))
      listed
  -- git lists the files of a repository of its own, and follows no link.
  let within =
    filter
      ((place, _) => any (repo => isUnder repo place) repos)
      (drop 1 listing.lsRepos)
  let isPresentSource path = endsWith ".mdk" path && fileExists path
  let inRepos = filter isPresentSource (flatMap snd within)
  let paths = unique (sort (listed ++ flatMap snd reaching ++ inRepos))
  let gone = filter isGone paths
  Ok Differing {
    dfTop = above,
    dfListing = listing,
    dfPaths = paths,
    dfFiles =
      unique (sort (filter fileExists (filter (endsWith ".mdk") paths))),
    dfGone = gone,
    dfEmptied = goneAbove gone,
    dfLinks = unique (sort (changedLinks ++ unseen)),
    dfUnseen = unseen,
    dfRepos = repos,
    dfTurned = turned,
    dfWithin = within,
    dfElsewhere = filter (path => not (isUnder here path)) everywhere,
  }

-- The directories that are gone with the paths [gone].
goneAbove : List String -> <IO> List String
goneAbove gone =
  let met = setOf gone
  let climb path = match dirOf path
    "" => []
    above if isSome (hmGet above met) || isDirectory above => []
    above =>
      hmSet above () met
      above :: climb above
  flatMap climb gone

-- What differs from the commit [since] under the directory [dir], and the
-- manifest above it that governs it.
export
changedSince : String -> String -> String -> <IO> Result String Change
changedSince stdlibDir dir since = do
  checkedRevision since
  found <- differingUnder dir since
  added <- gitNames
    dir
    (differing ++ ["--diff-filter=A", "--relative", "-z", since, "--"])
  let listing = found.dfListing
  let names = listedPaths listing
  let under = namedFrom dir
  let paths = found.dfPaths
  let gone = filter importable found.dfGone
  let outside =
    filter
      (link =>
        isDirectory link && not (isUnder found.dfTop (canonicalOrSelf link)))
      found.dfLinks
  let fresh =
    unique
      (sort
        (filter
          fileExists
          (filter isManifest (map under added ++ listing.lsOthers))))
  let goneManifests =
    filter (path => isManifest path && not (fileExists path)) paths
  let sourcesAt at =
    filter
      fileExists
      (filter
        (path => endsWith ".mdk" path && (at == "." || isUnder at path))
        names)
  let freed = flatMap (manifest => sourcesAt (dirAt manifest)) goneManifests
  -- With the manifest that governed the directory from above gone, every
  -- file under the directory is another project's or a program of its own.
  let governing = manifestAbove dir since
  let freedBelow = if all fileExists governing then [] else sourcesAt dir
  -- The directories an import can name: one that holds other files than
  -- it did, and one that with a manifest that came or went is a package
  -- now, or no longer one.
  let heldBy links =
    filter (path => not (endsWith ".mdk" path)) gone
      ++ links
      ++ found.dfRepos
      ++ listing.lsAbsent
      ++ found.dfTurned
  let packages = map dirAt (fresh ++ goneManifests)
  let placesOf links =
    filter
      (path => isSome (importName path))
      (filter (endsWith ".mdk") gone ++ heldBy links ++ packages)
  -- The manifests that name such a path as it was: a dependency by its
  -- directory reads another package now, or none.  A manifest that was
  -- edited can be another package as well, under another name.
  let edited = map dirAt (filter isManifest paths)
  let from = Since { snHome = found.dfTop, snRev = since }
  -- A manifest git ignores is in no commit, so git does not say whether it
  -- differs, and it is judged as if it did: its package can be another
  -- one, under another name, to the manifests that depend on it.
  ignoredBelow <- ignoredManifests listing
  let unknown =
    unique
      (sort
        (filter (path => isManifest path && fileExists path) ignoredBelow
          ++ filter isIgnored governing))
  let reaching =
    manifestsReaching
      dir
      from
      (unique (sort (filter isManifest names)))
      (heldBy found.dfLinks)
      (found.dfGone ++ found.dfEmptied ++ found.dfLinks ++ found.dfTurned)
      (unique (sort (packages ++ edited ++ map dirAt unknown)))
  -- Every file of a repository of its own that differs is taken as changed,
  -- and so is every manifest in it.
  let named =
    withThoseIn reaching (filter isManifest (flatMap snd found.dfWithin))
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
  let places = placesOf found.dfLinks
  let project = if isEmpty places then None else projectAbove dir
  sources <- if isEmpty places then
    Ok None
  else
    map Some (sourcesIn (option dir fst project))
  let importersOf through = option [] (importersAmong stdlibDir through) sources
  -- A link that did not change, into what git ignores, is a change only to
  -- what reads it: a module it stands for itself, or the files an import of
  -- which goes through it.
  let isUnseen = setOf found.dfUnseen
  let links =
    filter
      (link =>
        isNone (hmGet link isUnseen)
          || endsWith ".mdk" link
          || not (isEmpty (importersOf [link])))
      found.dfLinks
  let importing = placesOf links
  let fromDir = match project
    Some (up, below) =>
      path => option path under (stripPrefix "\{up}/\{below}/" path)
    None => identity
  let differs =
    filter isManifest paths
      ++ filter (manifest => not (any (== manifest) unknown)) governing
  let counted = unique (sort (filter isManifest paths ++ map fst naming))
  let above = filter (path => not (any (== path) counted)) governing
  Ok Change {
    chFiles =
      unique
        (sort
          (found.dfFiles
            ++ filter (endsWith ".mdk") (filter fileExists links))),
    chManifests = counted ++ above,
    chReached =
      filter
        (reached =>
          not (any (== fst reached) differs)
            && not (editedInPlace from (fst reached)))
        naming,
    chAdded = fresh,
    chFreed = unique (sort (freed ++ freedBelow)),
    chGone = gone,
    chLinks = links,
    chUnseen = filter (link => isSome (hmGet link isUnseen)) links,
    chOutside =
      unique
        (sort
          (outside
            ++ option [] (found => map fromDir found.srOutside) sources)),
    chRepos = found.dfRepos,
    chAbsent = listing.lsAbsent,
    chTurned = found.dfTurned,
    chNames = unique (sort (filterMap importName importing)),
    chImporters = map fromDir (importersOf importing),
    chSearched = if isEmpty importing then None else map fst project,
    chElsewhere = elsewhereFrom dir found governing,
  }

-- The changed paths outside the directory [dir] that a check could have to do
-- with: a source, a manifest, or a path an import or a dependency can lead
-- through.  A manifest among [governing] is looked at.
elsewhereFrom : String -> Differing -> List String -> <IO> List String
elsewhereFrom dir found governing =
  let looked = setOf (map (path => "\{homeOf path}/\{baseOf path}") governing)
  let up = if dir == "." then gitSays dir "--show-cdup" else None
  let spelled path = match up
    Some over => "\{over}\{optionOr path (stripPrefix "\{found.dfTop}/" path)}"
    None => path
  found.dfElsewhere
    |> filter (path =>
      endsWith ".mdk" path
        || isManifest path
        || isLink path
        || isRepository path
        || importable path && isGone path)
    |> filter (path => isNone (hmGet path looked))
    |> sort
    |> unique
    |> map spelled

-- What an answer says of changed paths outside the working directory.
export
elsewhereLines : List String -> List String
elsewhereLines [] = []
elsewhereLines paths =
  let more = length paths - mostNamed
  let rest = if more > 0 then " and \{intToString more} more" else ""
  [
    "INCOMPLETE: these paths outside the working directory changed as well, and neither they nor the files that depend on them were looked at (call from the top of the repository for them): \{join ", " (take mostNamed paths)}\{rest}",
  ]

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

-- The paths that differ from a commit, by name.  Without `--no-renames` a path
-- that was renamed is listed under its new name alone, and the name it left is
-- not seen to be gone.  A submodule is listed whatever the repository's
-- settings say of ignoring one.
differing : List String
differing = [
  "diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-color",
  "--ignore-submodules=none"
]

-- The modes of a commit's entry that is a directory, and of one that is a
-- file.
treeMode : String
treeMode = "040000"

fileModes : List String
fileModes = ["100644", "100755"]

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
-- neither tracked nor ignored, in whichever repository.  git follows no link.
-- None for a directory that is not there.
export
sourcesUnder : String -> <IO> Result String (List String)
sourcesUnder dir =
  if not (isDirectory dir) then
    Ok []
  else
    map
      (listing =>
        filter fileExists (filter (endsWith ".mdk") (listedPaths listing)))
      (listingOf dir)

-- ── the sources under the working directory ─────────────────────────────────

-- The source files under a directory, and what each imports.  [srFiles] are
-- their paths, a file a link stands for under the link's path as well: an
-- import is resolved from where the file is read.  [srLinked] are those among
-- them that are links or are behind one.  [srOutside] are the links
-- to a directory that is not in the repository, which are not entered.
-- [srImports] gives the modules each import of a file may read, as the loader
-- spells them (`importSpellings`), or `None` for a file that cannot be read or
-- does not parse.  Every load that reads such a file fails in it, before the
-- change as after it, so the change makes nothing of what it would import.
-- [srHolding files words] are those of [files] whose text holds one of [words].
public export data Sources = Sources {
  srFiles : List String,
  srLinked : List String,
  srOutside : List String,
  srImports : String -> <IO> Option (List (List String)),
  srHolding : List String -> List String -> <IO> List String,
}

-- The most links to a directory a listing enters.
mostEntered : Int
mostEntered = 1000

-- With more words than this, every file is taken to hold one: a search of each
-- text for each word costs more than reading the imports of them all.
mostWords : Int
mostWords = 16

-- The sources under [dir].  The files are those git lists; the files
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
  -- The files under the directory at [real], named from [spelled], and those
  -- among them that are links or are behind one.  [inside]
  -- are the directories this one was reached through.
  let listing inside spelled real = do
    found <- listingOf real
    let at path =
      namedFrom spelled (optionOr path (stripPrefix "\{real}/" path))
    let shown = map at (listedPaths found)
    let files = filter fileExists (filter (endsWith ".mdk") shown)
    let links = filter isLink shown
    let linked =
      if isEmpty inside then filter (endsWith ".mdk") links else files
    below <- traverse
      (link => match canonicalizePath link
        Ok target =>
          if any (== target) (real :: inside) then
            Ok ([], [])
          else if not (isUnder above target) then
            outside := link :: !outside
            Ok ([], [])
          else if !entered >= mostEntered then
            Err
              "more than \{intToString mostEntered} links to a directory were followed under the working directory"
          else
            entered := !entered + 1
            listing (real :: inside) link target
        Err _ => Ok ([], []))
      (filter isDirectory links)
    Ok (files ++ flatMap fst below, linked ++ flatMap snd below)
  (files, linked) <- listing [] dir (canonicalOrSelf dir)
  Ok
    (sourcesOf
      (unique (sort files))
      (unique (sort linked))
      (unique (sort !outside)))

-- The sources that are the files [files].
sourcesOf : List String -> List String -> List String -> Sources
sourcesOf files linked outside =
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
  let holding among words =
    if length words > mostWords then
      among
    else
      filter
        (path => match textOf path
          Some text => any (word => contains word text) words
          None => False)
        among
  Sources {
    srFiles = files,
    srLinked = linked,
    srOutside = outside,
    srImports = importsOf,
    srHolding = holding,
  }

-- Whether the path of the file at [file] below [root], where it is read, has a
-- name that starts with a dot, which no project's walk enters.
isDotted : String -> String -> <IO> Bool
isDotted root file = match stripPrefix "\{canonicalOrSelf root}/" (placeOf file)
  Some below => any (startsWith ".") (split "/" below)
  None => False

-- Whether the path [file] has a name that starts with a dot after [root].
isDottedName : String -> String -> Bool
isDottedName root file =
  any (startsWith ".") (split "/" (optionOr file (stripPrefix "\{root}/" file)))

-- The files of [sources] with an import that could have read a module at one
-- of the paths [places], or behind one that is no `.mdk` file, as the path
-- was.  An import `a.b` reads `a/b.mdk` in a directory the loader looks in, so
-- a place is on its way when the place's path ends with the import's first
-- segments, and with all of them for a file.  What is before them is the
-- directory: one of the file's project, the project being where each program
-- that reads the file starts, or the library's.  For a file with no manifest
-- above it, it is the file's own directory or one above.  An import through a
-- dependency writes the dependency's name first, and the path inside it after.
export
importersAmong : String -> List String -> Sources -> <IO> List String
importersAmong _ [] _ = []
importersAmong stdlibDir places sources =
  let here = canonicalOrSelf "."
  let lexical path = normalize (fromDirectory here path)
  let marks = hmNew ()
  each
    (place =>
      let stem = moduleStem place
      let spelled = unique [
        lexical place,
        "\{resolvedPath (fromDirectory here (dirAt place))}/\{baseOf place}",
      ]
      hmSet stem (spelled ++ optionOr [] (hmGet stem marks)) marks)
    places
  let library = canonicalOrSelf stdlibDir
  -- What is before [segments] in each place they lead to or through.
  let before segments =
    let ending = join "/" segments
    let whole = length segments
    flatMap
      (n =>
        let taken = take n segments
        let through = "/\{join "/" taken}"
        filterMap
          (mark =>
            if endsWith ".mdk" mark then
              if n == whole then stripSuffix "/\{ending}.mdk" mark else None
            else
              stripSuffix through mark)
          (optionOr [] (hmGet (optionOr "" (last taken)) marks)))
      [1..=whole]
  let readsFrom = hmNew ()
  -- Whether a file of the directory [home] reads modules from a directory, and
  -- the names of its project's dependencies.
  let contextOf path = match hmGet path readsFrom
    Some found => found
    None =>
      let home = dirAt path
      let roots =
        filter
          (isProject stdlibDir)
          (unique [rootOf stdlibDir path, rootOf stdlibDir home])
      let spelled = flatMap (at => [lexical at, canonicalOrSelf at])
      let found =
        if isEmpty roots then
          let homes = spelled [home]
          (above => any (isUnder above) homes, setOf [])
        else
          let tops = spelled roots
          (
            above => any (top => isUnder top above) tops,
            setOf (map fst (flatMap readDeps roots)),
          )
      hmSet path found readsFrom
      found
  let isRead path module =
    let segments = split "." module
    let own = before segments
    let (holds, dependencies) = contextOf path
    any (above => above == library || holds above) own
      || (match segments
        name :: rest =>
          isSome (hmGet name dependencies) && not (isEmpty (before rest))
        [] => False)
  let reads path = match sources.srImports path
    Some imports => any (any (isRead path)) imports
    None => False
  filter
    reads
    (sources.srHolding sources.srFiles (unique (sort (map moduleStem places))))

fromDirectory : String -> String -> String
fromDirectory base path =
  if startsWith "/" path then path else "\{base}/\{path}"

-- Those of the files [files], among [sources], that [keep] admits and that read one
-- of the files
-- [targets] through an import, or read a file that does.  A file with no
-- manifest above it resolves an import from its own directory, or from the
-- directory of the program that reached it, which is above its own, and so does
-- a program in a dot directory, or from its project's: so an
-- import of `a.b` in a file reads a target when `a/b.mdk` ends the target's
-- path and what is before it is the file's directory or above it.
--
-- A file is one file under every path that leads to it, so a target is
-- matched under each of its paths.  A reader is admitted once for each place it
-- is read at (`placeOf`): through a link in another directory it is another
-- program, which reads other imports.
readersOf : (String -> <IO> Bool) ->
  List String ->
  Sources ->
  List String ->
  <IO> List String
readersOf keep files sources targets =
  let here = canonicalOrSelf "."
  let lexical path = normalize (fromDirectory here path)
  let spellings = hmNew ()
  each
    (path =>
      let real = canonicalOrSelf path
      hmSet real (lexical path :: optionOr [] (hmGet real spellings)) spellings)
    sources.srLinked
  let marksOf path =
    let real = canonicalOrSelf path
    lexical path :: real :: optionOr [] (hmGet real spellings)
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
            not (isEmpty (marksRead byStem path)) && keep path && admitted path)
          (sources.srHolding files stems)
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

-- Whether [path] is a directory with no manifest of its own, which the commit
-- [since] does not hold as one: one git does not track, or does not see (an
-- empty one), or that came since, or that had a manifest then.
newDirectory : Since -> String -> <IO> Bool
newDirectory since path =
  isDirectory path
    && not (fileExists "\{path}/medaka.toml")
    && (not (heldAs [treeMode, gitlinkMode] since path)
      || heldAs fileModes since "\{path}/medaka.toml")

-- The entry of the directory [at] that shadows a dependency named [name] and
-- that the commit [since] does not hold: the directory of that name, or the
-- module `<name>.mdk`, as the loader looks for them (`shadowedBy`).
newEntry : Since -> String -> String -> <IO> Option String
newEntry since at name =
  let sub = namedFrom at name
  let file = "\{sub}.mdk"
  if fileExists file && not (heldAs fileModes since file) then
    Some file
  else if newDirectory since sub then
    Some sub
  else
    None

-- Whether the commit [since] holds an entry of one of [modes] at [path], or
-- for a link at what it stands for now, with each link on the way.  A link
-- that the commit holds and that stands for what it does not hold stood for
-- nothing then, or for something else.
heldAs : List String -> Since -> String -> <IO> Bool
heldAs modes since path =
  let (met, target) = trailOf "\{canonicalOrSelf (dirAt path)}/\{baseOf path}"
  all (isEntry [linkMode] since) met && isEntry modes since target

-- Whether the commit [since] holds an entry of one of [modes] at [path].
isEntry : List String -> Since -> String -> <IO> Bool
isEntry modes since path = match revisionAt since (dirAt path)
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
-- whether or not a file imports it.  Four searches give them:
--
--   * a manifest that writes, in quotes, a path which read from
--     the manifest's directory is one of [places] or under one, or is one of
--     [packages], as a dependency's directory is written;
--   * a manifest with a dependency whose directory is found by way of one of
--     [steps], as `../x/../dep` is by way of `../x`, wherever it ends;
--   * a manifest whose dependencies lead to such a path through any
--     number of packages;
--   * a manifest whose build has a directory or a module named like a
--     dependency which the commit [since] does not hold (`newEntry`): in the
--     package that declares the dependency, or in the manifest's own
--     directory.
--
-- The manifests asked are [manifests], the ones git lists under [dir] in
-- whichever repository, and those above [dir]
-- inside its git repository.  The dependencies are read from each package's
-- manifest where it is, as a load reads them, so a package git does not list
-- is still passed through.
manifestsReaching : String ->
  Since ->
  List String ->
  List String ->
  List String ->
  List String ->
  <IO> List (String, String)
manifestsReaching dir since manifests places steps packages =
  let here = canonicalOrSelf "."
  let quiet = isEmpty places && isEmpty packages
  let from base path = normalize (fromDirectory base path)
  -- A directory is the same one under each of its spellings, so a path is
  -- compared as it is written and as the system resolves it, which follows
  -- a link before the `..` after it.
  let spellings path =
    let written = fromDirectory here path
    [normalize written, resolvedPath written]
  let within = flatMap spellings places
  let exactly = flatMap spellings packages
  let names path =
    not quiet
      && any
        (spelled =>
          any (== spelled) exactly || any (mark => isUnder mark spelled) within)
        (spellings path)
  let marked = hmNew ()
  each
    (step =>
      let above = resolvedPath (fromDirectory here (dirAt step))
      hmSet "\{above}/\{baseOf step}" step marked)
    steps
  -- The path among [steps] on the way to the directory written as [path].
  let wayOf = remembered
    (path =>
      if isEmpty steps then
        None
      else
        head
          (filterMap
            (at => hmGet at marked)
            (stepsTo (fromDirectory here path))))
  -- The dependencies are the ones the loader reads from the manifest.  Any
  -- other quoted text of it is taken as a path as well, which only adds.
  let writes manifest =
    let home = from here (dirAt manifest)
    let quoted = match readFile manifest
      Ok text => filter (/= "") (quotedTexts text)
      Err _ => []
    not quiet
      && (any (dep => names (snd dep)) (readDeps (dirAt manifest))
        || any (text => names (fromDirectory home text)) quoted)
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
      if names package || isSome (wayOf package) then found := real :: !found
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
  let written = setOf (filter writes manifests)
  let asked = unique (manifests ++ manifestsAbove dir)
  let homes = map (manifest => (manifest, visit (dirAt manifest))) asked
  each spread !found
  each (pair => spreadClash (snd pair) (fst pair)) (reverse !clashed)
  let leads home =
    any (dep => isSome (hmGet dep leading)) (optionOr [] (hmGet home depsOf))
  -- An entry of the build's own root shadows a dependency declared
  -- anywhere in the build, which a root with no dependency has none of.
  let rootClash manifest home =
    let fresh =
      if isEmpty (optionOr [] (hmGet home depsOf)) then
        []
      else
        filterMap
          (name =>
            map (entry => (name, entry)) (newEntry since (dirAt manifest) name))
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
    let way =
      head (filterMap (dep => wayOf (snd dep)) (readDeps (dirAt manifest)))
    if isSome (hmGet manifest written) then
      Some (
        manifest,
        "it writes a path named above or the directory of a changed manifest",
      )
    else match way
      Some step => Some (
        manifest,
        "the path of a dependency of it goes through \{step}, which is gone or stands for something else",
      )
      None => match hmGet home clashOf
        Some shadow => Some (manifest, clashText shadow)
        None =>
          if leads home then
            Some (
              manifest,
              "its dependencies lead to a path named above or to the package of a changed manifest",
            )
          else
            map (text => (manifest, text)) (rootClash manifest home)
  filterMap why homes

-- [manifests], which are those of the repositories of their own that differ,
-- and [reaching] without them.
withThoseIn : List (String, String) -> List String -> List (String, String)
withThoseIn reaching manifests =
  let inside = setOf manifests
  filter ((manifest, _) => isNone (hmGet manifest inside)) reaching
    ++ map
      (manifest =>
        (manifest, "it is in a git repository of its own that differs"))
      manifests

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
  chUnseen = [],
  chOutside = [],
  chRepos = [],
  chAbsent = [],
  chTurned = [],
  chNames = [],
  chImporters = [],
  chSearched = None,
  chElsewhere = [],
}

-- ── links ────────────────────────────────────────────────────────────────────

-- The links [links] with one of the changed paths [changed] of their repository,
-- absolute, on the way to what they stand for, each with the paths through it
-- that changed: the link itself, and the path through it when it stands for a
-- directory above the changed path.
linksReaching : List String -> List String -> <IO> List (String, List String)
linksReaching _ [] = []
linksReaching [] _ = []
linksReaching changed links =
  -- A changed path as git names it and as it resolves: a link that changed is
  -- on the way to another under the first, and is what it stands for under
  -- the second.
  let marks =
    unique
      (sort (flatMap (path => [normalize path, realOrWritten path]) changed))
  flatMap (reachedBy marks) links

-- Those of [links], of the repositories of [listing] in the one at [above], with
-- a path that git ignores on the way to what they stand for, or at its end.  git
-- has no earlier state of such a path to tell a change from.
linksUnseen : String -> Listing -> List String -> <IO> List String
linksUnseen _ _ [] = []
linksUnseen above listing links =
  let trails =
    map
      (link =>
        let (met, target) = linkTrail link
        (link, target :: filter (/= placeOf link) met))
      links
  let inner = map (canonicalOrSelf << fst) (drop 1 listing.lsRepos)
  let absent = map canonicalOrSelf listing.lsAbsent
  -- The innermost repository a path is in: the longest of those above it.
  let holderOf path =
    optionOr
      above
      (last
        (sortOn
          stringLength
          (filter (repo => startsWith "\{repo}/" path) inner)))
  let held = hmNew ()
  each
    (mark =>
      if startsWith "\{above}/" mark
        && not (any (repo => startsWith "\{repo}/" mark) absent) then
        let repo = holderOf mark
        hmSet repo (mark :: optionOr [] (hmGet repo held)) held)
    (unique (sort (flatMap snd trails)))
  let isIgnoredPath =
    setOf (flatMap ((repo, paths) => ignoredAmong repo paths) (H.entries held))
  map
    fst
    (filter
      ((_, marks) => any (mark => isSome (hmGet mark isIgnoredPath)) marks)
      trails)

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
trailOf path =
  let (steps, target) = walkTo path
  (filter isLink steps, target)

-- Every path the system goes through from the root to the absolute path
-- [path], each link and each directory a `..` leaves among them.
stepsTo : String -> <IO> List String
stepsTo path = fst (walkTo path)

-- `trailOf` the link at [link].
linkTrail : String -> <IO> (List String, String)
linkTrail link = trailOf (placeOf link)

walkTo : String -> <IO> (List String, String)
walkTo path = walk mostHops [] "" (split "/" path)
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
          _ => walk hops (next :: met) next rest
    parentOf done =
      let segments = split "/" done
      join "/" (take (length segments - 1) segments)

-- [link] with the paths through it that changed, when one of the paths
-- [changed] is on the way to what it stands for, is under one that is, or is
-- above one.
reachedBy : List String -> String -> <IO> List (String, List String)
reachedBy changed link =
  let (met, target) = linkTrail link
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
  else match gitSays dir "--show-cdup"
    Some up =>
      nearestAbove since (dirAbove dir) (count (== "..") (split "/" up))
    None => []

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

-- What a check of files with their dependents says.  [cdFiles] are the
-- `{"file", "diagnostics"}` entries to report, [cdLines] the answer's text for the
-- projects, [cdIncomplete] the `INCOMPLETE:` ones of them, each with the project it is
-- about where there are several, and [cdProjects] a member for each.  [cdAlone] are the files that are
-- programs of their own, which no check here read, and [cdReaders] those with no
-- manifest above them that read one of them, with the files of a dot directory
-- that read what the change reaches.  The caller checks both
-- (`tools.mcp_programs.checkedPrograms`), the readers while it has time.  [cdUnread] are
-- those of [cdAlone] that have a project above them whose walk did not read
-- them.
public export data Changed = Changed {
  cdFiles : List Json,
  cdLines : List String,
  cdIncomplete : List String,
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

-- How long a call goes on starting the checks it may leave out: [bgSeconds] from
-- [bgStarted], or as long as they take.
public export data Budget = Budget { bgStarted : Float, bgSeconds : Option Int }

-- [seconds] from now.
export
budgetOf : Option Int -> <IO> Budget
budgetOf seconds = Budget { bgStarted = monotonicSec (), bgSeconds = seconds }

export
hasTime : Budget -> <IO> Bool
hasTime budget = match budget.bgSeconds
  Some seconds => monotonicSec () - budget.bgStarted < intToFloat seconds
  None => True

-- The check of the files of [change], each with the files of its project that
-- depend on it, and of every file of a project whose manifest is one of its
-- manifests; where a manifest is gone and no project is above it, of each file
-- under its directory as a program of its own.  A file that imports a module that
-- is gone is checked as a changed file is, and so are the files under [dir]
-- with no manifest above them that read a changed file with none.  The checks
-- of dependents load about [limit] files in all, and none that
-- the files do not need is started once [budget] is spent.
export
checkWithDependents : Session ->
  PreludeInputs ->
  Int ->
  Budget ->
  String ->
  Change ->
  <IO> Changed
checkWithDependents session toolchain limit budget dir change =
  let files = change.chFiles
  let manifests = change.chManifests
  let stdlibDir = toolchain.pnStdlibDir
  let mayStart () = hasTime budget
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
  let changedFile =
    file =>
      let root = rootOf stdlibDir file
      if isProject stdlibDir root then changedIn root file else standAlone file
  each changedFile files
  -- A path that is gone, or that stands for something else now, changes what
  -- an import reads without changing the file that writes it.  The files with
  -- an import that could have read one are checked as changed files.  One in a
  -- dot directory is no file of a project's walk, and is a check of its own, as
  -- the files that read it are: those are made while the call has time.
  let outsideProjects file = not (isProject stdlibDir (rootOf stdlibDir file))
  let (dotImporters, importers) =
    partition
      (file =>
        isDotted
          (if outsideProjects file then dir else rootOf stdlibDir file)
          file)
      change.chImporters
  each changedFile importers
  let (dotBare, dotOwned) = partition outsideProjects dotImporters
  -- A project's files are found by what depends on them.  A file with no
  -- manifest above it has no project to say so: its readers are found by
  -- their imports.
  let (found, unread) = match reverse !alone ++ dotBare
    [] => ([], [])
    standing => match sourcesIn dir
      Ok sources => (
        readersOf outsideProjects sources.srFiles sources standing,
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
  let (dotReaders, readers) = partition (isDotted dir) found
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
  let isUnseen = setOf change.chUnseen
  let pathLines =
    map (path => "\{path} is gone.") change.chGone
      ++ map
        (link =>
          if isSome (hmGet link isUnseen) then
            "\{link} is a link to what git ignores, so whether that differs is not known, and it is taken as changed."
          else
            "\{link} is a link, and what it stands for differs.")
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
  let importerLines = match (change.chNames, length importers)
    ([], _) => []
    (names, 0) =>
      if isEmpty dotImporters then
        [
          "No file \{searched} writes an import that could have read \{quoted names}.",
        ]
      else
        []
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
  -- The files of the project at a directory, and those among them in a dot
  -- directory, which its walk does not enter.
  let unlistedLines = Ref []
  let dotsIn = remembered
    (root => match sourcesIn root
      Ok sources =>
        let real = canonicalOrSelf root
        Some (
          sources,
          filter
            (file =>
              isDottedName root file
                && canonicalOrSelf (rootOf stdlibDir file) == real)
            sources.srFiles,
        )
      Err why =>
        if why /= notInRepository then
          unlistedLines :=
            "INCOMPLETE: \{why}, so the files of the project at \{root} in a directory whose name starts with a dot were not looked for."
              :: !unlistedLines
        None)
  -- A program in a dot directory is checked under the manifest above it all the
  -- same, so it is a changed file of a project whose manifest changed: the
  -- project's check does not hold it, and it is checked alone.
  each
    (root =>
      each
        (changedIn root)
        (filter (isDotted root) (option [] snd (dotsIn root))))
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
  -- manifests git lists under [dir], in whichever repository.
  let (below, belowLines) =
    if isEmpty changedRoots && isEmpty goneRoots && isEmpty dotOwned then
      ([], [])
    else match listingOf dir
      Ok listing => (
        map dirAt (unique (filter isManifest (listedPaths listing))),
        [],
      )
      Err why => (
        [],
        if why == notInRepository then
          []
        else
          [
            "INCOMPLETE: \{why}, so the projects under the working directory that depend on a changed one were not looked for.",
          ],
      )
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
      "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the \{intToString (optionOr 0 budget.bgSeconds)} seconds of the call being over (`seconds` gives it more): \{joinWith ", " (take mostNamed homes)}\{if length homes > mostNamed then " and \{intToString (length homes - mostNamed)} more" else ""}",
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
  -- A project's walk enters no directory whose name starts with a dot, so a
  -- program in one is no dependent of a file it reads.  It is found by what its
  -- imports read: a file the change reaches, a package it reaches, or another
  -- such file that does.  A changed file in such a directory is one the change
  -- reaches as well, and so is an importer of a path that is gone.  Every such
  -- file of a project whose manifest changed is a changed file already.
  let reachedIn = hmNew ()
  let packagesOf = hmNew ()
  let dotRoots = Ref []
  let reaches root targets packages =
    let real = canonicalOrSelf root
    if isNone (hmGet real governed) then
      if isNone (hmGet real reachedIn) then dotRoots := root :: !dotRoots
      hmSet real (targets ++ optionOr [] (hmGet real reachedIn)) reachedIn
      hmSet real (packages ++ optionOr [] (hmGet real packagesOf)) packagesOf
  each
    ((root, (_, _, _, part)) =>
      reaches
        root
        (part.pkHeld
          ++ part.pkOutside
          ++ part.pkImporting
          ++ part.pkScope.skDependents)
        [])
    (zip partRoots parts)
  each (file => reaches (rootOf stdlibDir file) [file] []) dotOwned
  each ((home, packages) => reaches home [] packages) (reverse !reaching)
  let dotReadersIn root = match dotsIn root
    None | Some (_, []) => []
    Some (sources, dots) =>
      let real = canonicalOrSelf root
      let packages = setOf (optionOr [] (hmGet real packagesOf))
      let importsPackage path = match sources.srImports path
        Some imports =>
          any (any (m => isSome (hmGet (firstSegment m) packages))) imports
        None => False
      let seeds =
        if H.size packages == 0 then [] else filter importsPackage dots
      let targets = optionOr [] (hmGet real reachedIn)
      filter
        (isDotted root)
        (seeds ++ readersOf (_ => True) dots sources (targets ++ seeds))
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
  let dotted =
    filter
      unlisted
      (unique (sort (dotOwned ++ flatMap dotReadersIn (reverse !dotRoots))))
  let dottedBare = filter unlisted (dotBare ++ dotReaders)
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
  let apart =
    setOf (map placeOf (flatMap ((_, _, _, part) => part.pkOutside) parts))
  let reports =
    map
      ((real, reading, extent, part) =>
        projectReport
          toolchain
          budget.bgSeconds
          reading
          extent
          (f =>
            diagIsError f.fdDiag && hmGet (errorMark f) tellers /= Some real)
          (file => isSome (hmGet (placeOf file) apart))
          part)
      parts
  let several = length reports > 1
  let before =
    pathLines
      ++ addedLines
      ++ importerLines
      ++ readerLines
      ++ dottedLines
      ++ belowLines
      ++ reverse !unlistedLines
      ++ reverse !partial
      ++ lateLines
  Changed {
    cdFiles = flatMap (r => r.prFiles) reports,
    cdLines =
      before
        ++ flatMap
          (r => if several then "In \{r.prRoot}:" :: r.prLines else r.prLines)
          reports,
    cdIncomplete =
      map (incompleteIn None) (filterMap incompleteText before)
        ++ flatMap
          (r =>
            map
              (incompleteIn (if several then Some r.prRoot else None))
              (filterMap incompleteText r.prLines))
          reports,
    cdProjects = map (r => r.prJson) reports,
    cdErrors = sum (map (r => r.prErrors) reports),
    cdAlone = reverse !alone ++ flatMap (r => r.prOutside) reports,
    cdUnread = flatMap (r => r.prOutside) reports ++ dotted,
    cdReaders = readers ++ dotted ++ dottedBare,
  }

-- What a line that starts `INCOMPLETE:` says after that.
incompleteText : String -> Option String
incompleteText = stripPrefix "INCOMPLETE: "

-- Such a line on its own, which names the project it is about when the answer
-- has several.
incompleteIn : Option String -> String -> String
incompleteIn None said = "INCOMPLETE: \{said}"
incompleteIn (Some root) said = "INCOMPLETE: in \{root}: \{said}"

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
-- tells it: it is left out here, and counted there.  [typedApart] says of a file whether it is
-- checked alone, which types it where the project's check does not.
projectReport : PreludeInputs ->
  Option Int ->
  Reading ->
  Whole ->
  (Finding -> <IO> Bool) ->
  (String -> <IO> Bool) ->
  PartCheck ->
  <IO> ProjectReport
projectReport toolchain within reading extent toldElsewhere typedApart part =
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
  let untyped = filter (path => not (typedApart path)) check.skUntyped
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
          untyped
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
            ("untyped", names untyped),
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
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Snapshot" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "checkScope" false) (mem "declaresMain" false) (mem "packageReaders" false) (mem "reachingPackages" false) (mem "firstSegment" false) (mem "remembered" false) (mem "setOf" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Listing" true) (mem "gitNames" false) (mem "gitSays" false) (mem "gitlinkMode" false) (mem "ignoredAmong" false) (mem "ignoredManifests" false) (mem "isDirectory" false) (mem "isLink" false) (mem "isRepository" false) (mem "linkMode" false) (mem "listedPaths" false) (mem "listingOf" false) (mem "namedFrom" false) (mem "notInRepository" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkedRevision") (EVar "since"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differingUnder") (EVar "dir")) (EVar "since"))) (ELam ((PVar "found")) (EApp (EVar "Ok") (EFieldAccess (EVar "found") "dfFiles")))))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chReached" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chFreed" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chUnseen" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "chTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String"))) (field "chSearched" (TyApp (TyCon "Option") (TyCon "String"))) (field "chElsewhere" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chUnseen" (PVar "$der$a7")) (rf "chOutside" (PVar "$der$a8")) (rf "chRepos" (PVar "$der$a9")) (rf "chAbsent" (PVar "$der$a10")) (rf "chTurned" (PVar "$der$a11")) (rf "chNames" (PVar "$der$a12")) (rf "chImporters" (PVar "$der$a13")) (rf "chSearched" (PVar "$der$a14")) (rf "chElsewhere" (PVar "$der$a15"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chReached" (PVar "$der$b2")) (rf "chAdded" (PVar "$der$b3")) (rf "chFreed" (PVar "$der$b4")) (rf "chGone" (PVar "$der$b5")) (rf "chLinks" (PVar "$der$b6")) (rf "chUnseen" (PVar "$der$b7")) (rf "chOutside" (PVar "$der$b8")) (rf "chRepos" (PVar "$der$b9")) (rf "chAbsent" (PVar "$der$b10")) (rf "chTurned" (PVar "$der$b11")) (rf "chNames" (PVar "$der$b12")) (rf "chImporters" (PVar "$der$b13")) (rf "chSearched" (PVar "$der$b14")) (rf "chElsewhere" (PVar "$der$b15"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a14")) (EVar "$der$b14"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a15")) (EVar "$der$b15"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chUnseen" (PVar "$der$a7")) (rf "chOutside" (PVar "$der$a8")) (rf "chRepos" (PVar "$der$a9")) (rf "chAbsent" (PVar "$der$a10")) (rf "chTurned" (PVar "$der$a11")) (rf "chNames" (PVar "$der$a12")) (rf "chImporters" (PVar "$der$a13")) (rf "chSearched" (PVar "$der$a14")) (rf "chElsewhere" (PVar "$der$a15"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chReached = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chFreed = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chUnseen = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", chAbsent = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", chTurned = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString ", chSearched = "))) (EApp (EVar "$core.debug") (EVar "$der$a14"))) (ELit (LString ", chElsewhere = "))) (EApp (EVar "$core.debug") (EVar "$der$a15"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EVar "all") (EVar "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos") (EFieldAccess (EVar "change") "chTurned") (EFieldAccess (EVar "change") "chImporters"))))
(DTypeSig false "checkedRevision" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "checkedRevision" ((PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EVar "Ok") (ELit LUnit))))
(DData Private "Differing" () ((variant "Differing" (ConNamed (field "dfTop" (TyCon "String")) (field "dfListing" (TyCon "Listing")) (field "dfPaths" (TyApp (TyCon "List") (TyCon "String"))) (field "dfFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "dfGone" (TyApp (TyCon "List") (TyCon "String"))) (field "dfEmptied" (TyApp (TyCon "List") (TyCon "String"))) (field "dfLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "dfUnseen" (TyApp (TyCon "List") (TyCon "String"))) (field "dfRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "dfTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "dfWithin" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "dfElsewhere" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "differingUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Differing"))))))
(DFunDef false "differingUnder" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listingOf") (EVar "dir"))) (ELam ((PVar "listing")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "here") (EApp (EVar "canonicalOrSelf") (EVar "dir")) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EVar "tracked")) (EFieldAccess (EVar "listing") "lsOthers")))) (ELet false (PVar "fromHere") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "here") (EVar "above")) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "fromHere") (EVar "path")))) (ELit (LString ""))))) (EVar "listed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "everyTracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/"))))) (ELam ((PVar "everyOther")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "place")) (EBinOp "++" (EVar "everyTracked") (EVar "everyOther"))))))))))) (ELam ((PVar "everywhere")) (ELet false (PVar "tracked") (EApp (EApp (EVar "filter") (EVar "isLink")) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "listing") "lsLinks")))) (ELet false (PVar "reaching") (EApp (EApp (EVar "linksReaching") (EVar "everywhere")) (EVar "tracked")) (ELet false (PVar "changedLinks") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isLink")) (EVar "listed")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "reaching"))) (ELet false (PVar "isChanged") (EApp (EVar "setOf") (EVar "changedLinks")) (ELet false (PVar "unseen") (EApp (EApp (EApp (EVar "linksUnseen") (EVar "above")) (EVar "listing")) (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isChanged"))))) (EVar "tracked"))) (ELet false (PVar "repos") (EApp (EApp (EVar "filter") (EVar "isRepository")) (EVar "listed")) (ELet false (PVar "submodules") (EApp (EVar "setOf") (EFieldAccess (EVar "listing") "lsSubmodules")) (ELet false (PVar "turned") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path")))) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "submodules")))))) (EVar "listed")) (ELet false (PVar "within") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "place") PWild)) (EApp (EApp (EVar "any") (ELam ((PVar "repo")) (EApp (EApp (EVar "isUnder") (EVar "repo")) (EVar "place")))) (EVar "repos")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "listing") "lsRepos"))) (ELet false (PVar "isPresentSource") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path")))) (ELet false (PVar "inRepos") (EApp (EApp (EVar "filter") (EVar "isPresentSource")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "within"))) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "reaching"))) (EVar "inRepos")))) (ELet false (PVar "gone") (EApp (EApp (EVar "filter") (EVar "isGone")) (EVar "paths")) (EApp (EVar "Ok") (ERecordCreate "Differing" ((fa "dfTop" (EVar "above")) (fa "dfListing" (EVar "listing")) (fa "dfPaths" (EVar "paths")) (fa "dfFiles" (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")))))) (fa "dfGone" (EVar "gone")) (fa "dfEmptied" (EApp (EVar "goneAbove") (EVar "gone"))) (fa "dfLinks" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "changedLinks") (EVar "unseen"))))) (fa "dfUnseen" (EVar "unseen")) (fa "dfRepos" (EVar "repos")) (fa "dfTurned" (EVar "turned")) (fa "dfWithin" (EVar "within")) (fa "dfElsewhere" (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "here")) (EVar "path"))))) (EVar "everywhere"))))))))))))))))))))))))))))))))
(DTypeSig false "goneAbove" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "goneAbove" ((PVar "gone")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "setOf") (EVar "gone"))) (DoLet false true (PVar "climb") (ELam ((PVar "path")) (EMatch (EApp (EVar "dirOf") (EVar "path")) (arm (PLit (LString "")) () (EListLit)) (arm (PVar "above") ((GBool (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "above")) (EVar "met"))) (EApp (EVar "isDirectory") (EVar "above"))))) (EListLit)) (arm (PVar "above") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "above")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "::" (EVar "above") (EApp (EVar "climb") (EVar "above"))))))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "climb")) (EVar "gone")))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change")))))))
(DFunDef false "changedSince" ((PVar "stdlibDir") (PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkedRevision") (EVar "since"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differingUnder") (EVar "dir")) (EVar "since"))) (ELam ((PVar "found")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "added")) (ELet false (PVar "listing") (EFieldAccess (EVar "found") "dfListing") (ELet false (PVar "names") (EApp (EVar "listedPaths") (EVar "listing")) (ELet false (PVar "under") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PVar "paths") (EFieldAccess (EVar "found") "dfPaths") (ELet false (PVar "gone") (EApp (EApp (EVar "filter") (EVar "importable")) (EFieldAccess (EVar "found") "dfGone")) (ELet false (PVar "outside") (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EFieldAccess (EVar "found") "dfTop")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "under")) (EVar "added")) (EFieldAccess (EVar "listing") "lsOthers")))))) (ELet false (PVar "goneManifests") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (EVar "paths")) (ELet false (PVar "sourcesAt") (ELam ((PVar "at")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EBinOp "||" (EBinOp "==" (EVar "at") (ELit (LString "."))) (EApp (EApp (EVar "isUnder") (EVar "at")) (EVar "path")))))) (EVar "names")))) (ELet false (PVar "freed") (EApp (EApp (EVar "flatMap") (ELam ((PVar "manifest")) (EApp (EVar "sourcesAt") (EApp (EVar "dirAt") (EVar "manifest"))))) (EVar "goneManifests")) (ELet false (PVar "governing") (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")) (ELet false (PVar "freedBelow") (EIf (EApp (EApp (EVar "all") (EVar "fileExists")) (EVar "governing")) (EListLit) (EApp (EVar "sourcesAt") (EVar "dir"))) (ELet false (PVar "heldBy") (ELam ((PVar "links")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EVar "links")) (EFieldAccess (EVar "found") "dfRepos")) (EFieldAccess (EVar "listing") "lsAbsent")) (EFieldAccess (EVar "found") "dfTurned"))) (ELet false (PVar "packages") (EApp (EApp (EVar "map") (EVar "dirAt")) (EBinOp "++" (EVar "fresh") (EVar "goneManifests"))) (ELet false (PVar "placesOf") (ELam ((PVar "links")) (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "importName") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "gone")) (EApp (EVar "heldBy") (EVar "links"))) (EVar "packages")))) (ELet false (PVar "edited") (EApp (EApp (EVar "map") (EVar "dirAt")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths"))) (ELet false (PVar "from") (ERecordCreate "Since" ((fa "snHome" (EFieldAccess (EVar "found") "dfTop")) (fa "snRev" (EVar "since")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ignoredManifests") (EVar "listing"))) (ELam ((PVar "ignoredBelow")) (ELet false (PVar "unknown") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))))) (EVar "ignoredBelow")) (EApp (EApp (EVar "filter") (EVar "isIgnored")) (EVar "governing"))))) (ELet false (PVar "reaching") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "manifestsReaching") (EVar "dir")) (EVar "from")) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "names"))))) (EApp (EVar "heldBy") (EFieldAccess (EVar "found") "dfLinks"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "found") "dfGone") (EFieldAccess (EVar "found") "dfEmptied")) (EFieldAccess (EVar "found") "dfLinks")) (EFieldAccess (EVar "found") "dfTurned"))) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "packages") (EVar "edited")) (EApp (EApp (EVar "map") (EVar "dirAt")) (EVar "unknown")))))) (ELet false (PVar "named") (EApp (EApp (EVar "withThoseIn") (EVar "reaching")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "found") "dfWithin")))) (ELet false (PVar "naming") (EBinOp "++" (EVar "named") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "git ignores it, so whether it differs from ")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString " is not known")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "fst") (EVar "pair")) (EVar "manifest")))) (EVar "named"))))) (EVar "unknown")))) (ELet false (PVar "places") (EApp (EVar "placesOf") (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "project") (EIf (EApp (EVar "isEmpty") (EVar "places")) (EVar "None") (EApp (EVar "projectAbove") (EVar "dir"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "places")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "sourcesIn") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))))) (ELam ((PVar "sources")) (ELet false (PVar "importersOf") (ELam ((PVar "through")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EApp (EVar "importersAmong") (EVar "stdlibDir")) (EVar "through"))) (EVar "sources"))) (ELet false (PVar "isUnseen") (EApp (EVar "setOf") (EFieldAccess (EVar "found") "dfUnseen")) (ELet false (PVar "links") (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "link"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "importersOf") (EListLit (EVar "link")))))))) (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "importing") (EApp (EVar "placesOf") (EVar "links")) (ELet false (PVar "fromDir") (EMatch (EVar "project") (arm (PCon "Some" (PTuple (PVar "up") (PVar "below"))) () (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "path")) (EVar "under")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString "/")))) (EVar "path"))))) (arm (PCon "None") () (EVar "identity"))) (ELet false (PVar "differs") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "unknown"))))) (EVar "governing"))) (ELet false (PVar "counted") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "naming"))))) (ELet false (PVar "above") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "counted"))))) (EVar "governing")) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "found") "dfFiles") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EVar "links"))))))) (fa "chManifests" (EBinOp "++" (EVar "counted") (EVar "above"))) (fa "chReached" (EApp (EApp (EVar "filter") (ELam ((PVar "reached")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "reached"))))) (EVar "differs"))) (EApp (EVar "not") (EApp (EApp (EVar "editedInPlace") (EVar "from")) (EApp (EVar "fst") (EVar "reached"))))))) (EVar "naming"))) (fa "chAdded" (EVar "fresh")) (fa "chFreed" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "freed") (EVar "freedBelow"))))) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chUnseen" (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))))) (EVar "links"))) (fa "chOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "outside") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EVar "map") (EVar "fromDir")) (EFieldAccess (EVar "found") "srOutside")))) (EVar "sources")))))) (fa "chRepos" (EFieldAccess (EVar "found") "dfRepos")) (fa "chAbsent" (EFieldAccess (EVar "listing") "lsAbsent")) (fa "chTurned" (EFieldAccess (EVar "found") "dfTurned")) (fa "chNames" (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (EVar "importName")) (EVar "importing"))))) (fa "chImporters" (EApp (EApp (EVar "map") (EVar "fromDir")) (EApp (EVar "importersOf") (EVar "importing")))) (fa "chSearched" (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EVar "None") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "project")))) (fa "chElsewhere" (EApp (EApp (EApp (EVar "elsewhereFrom") (EVar "dir")) (EVar "found")) (EVar "governing"))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "elsewhereFrom" (TyFun (TyCon "String") (TyFun (TyCon "Differing") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "elsewhereFrom" ((PVar "dir") (PVar "found") (PVar "governing")) (EBlock (DoLet false false (PVar "looked") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))) (EVar "governing")))) (DoLet false false (PVar "up") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EVar "None"))) (DoLet false true (PVar "spelled") (ELam ((PVar "path")) (EMatch (EVar "up") (arm (PCon "Some" (PVar "over")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "found") "dfTop"))) (ELit (LString "/")))) (EVar "path"))))) (ELit (LString "")))) (arm (PCon "None") () (EVar "path"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "found") "dfElsewhere") (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "isManifest") (EVar "path"))) (EApp (EVar "isLink") (EVar "path"))) (EApp (EVar "isRepository") (EVar "path"))) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))))) (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "looked")))))) (EVar "sort")) (EVar "unique")) (EApp (EVar "map") (EVar "spelled"))))))
(DTypeSig true "elsewhereLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "elsewhereLines" ((PList)) (EListLit))
(DFunDef false "elsewhereLines" ((PVar "paths")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "paths")) (EVar "mostNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these paths outside the working directory changed as well, and neither they nor the files that depend on them were looked at (call from the top of the repository for them): ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))))))
(DTypeSig false "projectAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "projectAbove" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-prefix")))) (arm (PTuple (PCon "Some" (PVar "up")) (PCon "Some" (PVar "prefix"))) () (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "prefix")))) (DoLet false false (PVar "levels") (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up")))) (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "||" (EBinOp ">" (EVar "n") (EVar "levels")) (EBinOp ">" (EVar "n") (EApp (EVar "length") (EVar "segments")))) (EVar "None") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "Some") (ETuple (EVar "above") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "length") (EVar "segments")) (EVar "n"))) (EVar "segments"))))) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (ELit (LInt 1)))))) (arm PWild () (EVar "None")))))
(DTypeSig false "differing" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "differing" () (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=none"))))
(DTypeSig false "treeMode" (TyCon "String"))
(DFunDef false "treeMode" () (ELit (LString "040000")))
(DTypeSig false "fileModes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileModes" () (EListLit (ELit (LString "100644")) (ELit (LString "100755"))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EMatch (EApp (EVar "moduleStem") (EVar "path")) (arm (POr (PLit (LString "")) (PLit (LString ".")) (PLit (LString ".."))) () (EVar "None")) (arm (PVar "name") () (EApp (EVar "Some") (EVar "name")))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourcesUnder" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "dir"))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "map") (ELam ((PVar "listing")) (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EApp (EVar "listedPaths") (EVar "listing")))))) (EApp (EVar "listingOf") (EVar "dir")))))
(DData Public "Sources" () ((variant "Sources" (ConNamed (field "srFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "srLinked" (TyApp (TyCon "List") (TyCon "String"))) (field "srOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "srImports" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) (field "srHolding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DTypeSig false "mostEntered" (TyCon "Int"))
(DFunDef false "mostEntered" () (ELit (LInt 1000)))
(DTypeSig false "mostWords" (TyCon "Int"))
(DFunDef false "mostWords" () (ELit (LInt 16)))
(DTypeSig true "sourcesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesIn" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "outside") (EApp (EVar "Ref") (EListLit)) (ELet false (PVar "entered") (EApp (EVar "Ref") (ELit (LInt 0))) (ELet false (PVar "listing") (ELam ((PVar "inside")) (ELam ((PVar "spelled")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listingOf") (EVar "real"))) (ELam ((PVar "found")) (ELet false (PVar "at") (ELam ((PVar "path")) (EApp (EApp (EVar "namedFrom") (EVar "spelled")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString "/")))) (EVar "path"))))) (ELet false (PVar "shown") (EApp (EApp (EVar "map") (EVar "at")) (EApp (EVar "listedPaths") (EVar "found"))) (ELet false (PVar "files") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "shown"))) (ELet false (PVar "links") (EApp (EApp (EVar "filter") (EVar "isLink")) (EVar "shown")) (ELet false (PVar "linked") (EIf (EApp (EVar "isEmpty") (EVar "inside")) (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "links")) (EVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "link")) (EMatch (EApp (EVar "canonicalizePath") (EVar "link")) (arm (PCon "Ok" (PVar "target")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "target")))) (EBinOp "::" (EVar "real") (EVar "inside"))) (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "target"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outside")) (EBinOp "::" (EVar "link") (EUnOp "!" (EVar "outside"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))))) (EIf (EBinOp ">=" (EUnOp "!" (EVar "entered")) (EVar "mostEntered")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostEntered")))) (ELit (LString " links to a directory were followed under the working directory")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "+" (EUnOp "!" (EVar "entered")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "listing") (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "link")) (EVar "target")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))))))) (EApp (EApp (EVar "filter") (EVar "isDirectory")) (EVar "links")))) (ELam ((PVar "below")) (EApp (EVar "Ok") (ETuple (EBinOp "++" (EVar "files") (EApp (EApp (EVar "flatMap") (EVar "fst")) (EVar "below"))) (EBinOp "++" (EVar "linked") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "below"))))))))))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listing") (EListLit)) (EVar "dir")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "files") (PVar "linked")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "sourcesOf") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "files")))) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "linked")))) (EApp (EVar "unique") (EApp (EVar "sort") (EUnOp "!" (EVar "outside")))))))))))))))))
(DTypeSig false "sourcesOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesOf" ((PVar "files") (PVar "linked") (PVar "outside")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "textOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "text") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "texts"))) (DoExpr (EVar "text"))))))) (DoLet false false (PVar "parsed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "importsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "parsed")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "andThen") (EApp (EVar "textOf") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EVar "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "parsed"))) (DoExpr (EVar "found"))))))) (DoLet false true (PVar "holding") (ELam ((PVar "among")) (ELam ((PVar "words")) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "words")) (EVar "mostWords")) (EVar "among") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EMatch (EApp (EVar "textOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "any") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))) (EVar "among")))))) (DoExpr (ERecordCreate "Sources" ((fa "srFiles" (EVar "files")) (fa "srLinked" (EVar "linked")) (fa "srOutside" (EVar "outside")) (fa "srImports" (EVar "importsOf")) (fa "srHolding" (EVar "holding")))))))
(DTypeSig false "isDotted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isDotted" ((PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "root")))) (ELit (LString "/")))) (EApp (EVar "placeOf") (EVar "file"))) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "below")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isDottedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isDottedName" ((PVar "root") (PVar "file")) (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "file"))))))
(DTypeSig true "importersAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importersAmong" (PWild (PList) PWild) (EListLit))
(DFunDef false "importersAmong" ((PVar "stdlibDir") (PVar "places") (PVar "sources")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))) (DoLet false false (PVar "marks") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "place")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "place"))) (DoLet false false (PVar "spelled") (EApp (EVar "unique") (EListLit (EApp (EVar "lexical") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EApp (EVar "dirAt") (EVar "place")))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "place")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "++" (EVar "spelled") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "marks"))))) (EVar "marks")))))) (EVar "places"))) (DoLet false false (PVar "library") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false true (PVar "before") (ELam ((PVar "segments")) (EBlock (DoLet false false (PVar "ending") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments"))) (DoLet false false (PVar "whole") (EApp (EVar "length") (EVar "segments"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EVar "take") (EVar "n")) (EVar "segments"))) (DoLet false false (PVar "through") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "taken")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "mark")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "mark")) (EIf (EBinOp "==" (EVar "n") (EVar "whole")) (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "ending"))) (ELit (LString ".mdk")))) (EVar "mark")) (EVar "None")) (EApp (EApp (EVar "stripSuffix") (EVar "through")) (EVar "mark"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "taken")))) (EVar "marks")))))))) (ERangeList (ELit (LInt 1)) (EVar "whole") true)))))) (DoLet false false (PVar "readsFrom") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "contextOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "readsFrom")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EApp (EVar "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EVar "unique") (EListLit (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "home")))))) (DoLet false false (PVar "spelled") (EApp (EVar "flatMap") (ELam ((PVar "at")) (EListLit (EApp (EVar "lexical") (EVar "at")) (EApp (EVar "canonicalOrSelf") (EVar "at")))))) (DoLet false false (PVar "found") (EIf (EApp (EVar "isEmpty") (EVar "roots")) (EBlock (DoLet false false (PVar "homes") (EApp (EVar "spelled") (EListLit (EVar "home")))) (DoExpr (ETuple (ELam ((PVar "above")) (EApp (EApp (EVar "any") (EApp (EVar "isUnder") (EVar "above"))) (EVar "homes"))) (EApp (EVar "setOf") (EListLit))))) (EBlock (DoLet false false (PVar "tops") (EApp (EVar "spelled") (EVar "roots"))) (DoExpr (ETuple (ELam ((PVar "above")) (EApp (EApp (EVar "any") (ELam ((PVar "top")) (EApp (EApp (EVar "isUnder") (EVar "top")) (EVar "above")))) (EVar "tops"))) (EApp (EVar "setOf") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "flatMap") (EVar "readDeps")) (EVar "roots"))))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "readsFrom"))) (DoExpr (EVar "found"))))))) (DoLet false true (PVar "isRead") (ELam ((PVar "path")) (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "own") (EApp (EVar "before") (EVar "segments"))) (DoLet false false (PTuple (PVar "holds") (PVar "dependencies")) (EApp (EVar "contextOf") (EVar "path"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "above")) (EBinOp "||" (EBinOp "==" (EVar "above") (EVar "library")) (EApp (EVar "holds") (EVar "above"))))) (EVar "own")) (EMatch (EVar "segments") (arm (PCons (PVar "name") (PVar "rest")) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "dependencies"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "before") (EVar "rest")))))) (arm (PList) () (EVar "False"))))))))) (DoLet false true (PVar "reads") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EVar "any") (EApp (EVar "any") (EApp (EVar "isRead") (EVar "path")))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filter") (EVar "reads")) (EApp (EApp (EFieldAccess (EVar "sources") "srHolding") (EFieldAccess (EVar "sources") "srFiles")) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "moduleStem")) (EVar "places")))))))))
(DTypeSig false "fromDirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fromDirectory" ((PVar "base") (PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))
(DTypeSig false "readersOf" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "readersOf" ((PVar "keep") (PVar "files") (PVar "sources") (PVar "targets")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))) (EVar "spellings")))))) (EFieldAccess (EVar "sources") "srLinked"))) (DoLet false true (PVar "marksOf") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "path"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "byStemOf") (ELam ((PVar "marks")) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "mark")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "byStem"))))) (EVar "byStem")))))) (EVar "marks"))) (DoExpr (EVar "byStem"))))) (DoLet false true (PVar "marksRead") (ELam ((PVar "byStem")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EApp (EVar "lexical") (EVar "path")))) (DoLet false true (PVar "reads") (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "ending") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "mark")) (EMatch (EApp (EApp (EVar "stripSuffix") (EVar "ending")) (EVar "mark")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "home"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments")))) (EVar "byStem")))))))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "flatMap") (EVar "reads"))) (EVar "imports"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false true (PVar "go") (ELam ((PVar "marks")) (EIf (EApp (EVar "isEmpty") (EVar "marks")) (EListLit) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "byStemOf") (EVar "marks"))) (DoLet false false (PVar "stems") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "moduleStem")) (EVar "marks"))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "marksRead") (EVar "byStem")) (EVar "path")))) (EApp (EVar "keep") (EVar "path"))) (EApp (EVar "admitted") (EVar "path"))))) (EApp (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "files")) (EVar "stems")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (EVar "marksOf")) (EVar "found"))))))))))) (DoExpr (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (EVar "marksOf")) (EVar "targets"))))))))
(DTypeSig true "placeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))
(DTypeSig true "homeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "homeOf" ((PVar "path")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))
(DTypeSig false "manifestsAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsAbove" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EBlock (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (DoExpr (EBinOp "++" (EIf (EApp (EVar "fileExists") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "newDirectory" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "newDirectory" ((PVar "since") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EListLit (EVar "treeMode") (EVar "gitlinkMode"))) (EVar "since")) (EVar "path"))) (EApp (EApp (EApp (EVar "heldAs") (EVar "fileModes")) (EVar "since")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))))
(DTypeSig false "newEntry" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "newEntry" ((PVar "since") (PVar "at") (PVar "name")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "namedFrom") (EVar "at")) (EVar "name"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sub"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EVar "fileModes")) (EVar "since")) (EVar "file")))) (EApp (EVar "Some") (EVar "file")) (EIf (EApp (EApp (EVar "newDirectory") (EVar "since")) (EVar "sub")) (EApp (EVar "Some") (EVar "sub")) (EVar "None"))))))
(DTypeSig false "heldAs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "heldAs" ((PVar "modes") (PVar "since") (PVar "path")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "trailOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (EApp (EApp (EVar "isEntry") (EListLit (EVar "linkMode"))) (EVar "since"))) (EVar "met")) (EApp (EApp (EApp (EVar "isEntry") (EVar "modes")) (EVar "since")) (EVar "target"))))))
(DTypeSig false "isEntry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "isEntry" ((PVar "modes") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EApp (EVar "dirAt") (EVar "path"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "commit")) () (EBlock (DoLet false false (PVar "asked") (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "path"))) (EVar "asked")) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EApp (EVar "any") (ELam ((PVar "mode")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "entry")))) (EVar "modes"))) (arm PWild () (EVar "False"))))))))
(DData Private "Since" () ((variant "Since" (ConNamed (field "snHome" (TyCon "String")) (field "snRev" (TyCon "String"))))) ())
(DTypeSig false "revisionAt" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionAt" ((PVar "since") (PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitSays") (EVar "at")) (ELit (LString "--show-toplevel")))) (ELam ((PVar "top")) (EApp (EApp (EVar "revisionIn") (EVar "since")) (EApp (EVar "canonicalOrSelf") (EVar "top"))))))
(DTypeSig false "revisionIn" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionIn" ((PVar "since") (PVar "top")) (EIf (EBinOp "==" (EVar "top") (EFieldAccess (EVar "since") "snHome")) (EApp (EVar "Some") (EFieldAccess (EVar "since") "snRev")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "top")) (ELit (LString "--show-superproject-working-tree"))) (arm (PCon "Some" (PVar "outer")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "outer") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "outer")) (EVar "top"))))) (ELet false (PVar "over") (EApp (EVar "canonicalOrSelf") (EVar "outer")) (ELet false (PVar "inOuter") (EApp (EApp (EVar "optionOr") (EVar "top")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString "/")))) (EVar "top"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "revisionIn") (EVar "since")) (EVar "over"))) (ELam ((PVar "commit")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "over")) (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EVar "inOuter"))) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EVar "recordedCommit") (EVar "entry"))) (arm PWild () (EVar "None")))))))) (arm PWild () (EApp (EVar "Some") (ELit (LString "HEAD")))))))
(DTypeSig false "recordedCommit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "recordedCommit" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "option") (EVar "entry")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")))) (arm (PList (PVar "mode") PWild (PVar "commit")) ((GBool (EBinOp "==" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EVar "commit"))) (arm PWild () (EVar "None"))))
(DTypeSig false "manifestsReaching" (TyFun (TyCon "String") (TyFun (TyCon "Since") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "manifestsReaching" ((PVar "dir") (PVar "since") (PVar "manifests") (PVar "places") (PVar "steps") (PVar "packages")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "quiet") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "places")) (EApp (EVar "isEmpty") (EVar "packages")))) (DoLet false true (PVar "from") (ELam ((PVar "base")) (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "base")) (EVar "path")))))) (DoLet false true (PVar "spellings") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))) (DoExpr (EListLit (EApp (EVar "normalize") (EVar "written")) (EApp (EVar "resolvedPath") (EVar "written"))))))) (DoLet false false (PVar "within") (EApp (EApp (EVar "flatMap") (EVar "spellings")) (EVar "places"))) (DoLet false false (PVar "exactly") (EApp (EApp (EVar "flatMap") (EVar "spellings")) (EVar "packages"))) (DoLet false true (PVar "names") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EApp (EApp (EVar "any") (ELam ((PVar "spelled")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelled")))) (EVar "exactly")) (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "spelled")))) (EVar "within"))))) (EApp (EVar "spellings") (EVar "path")))))) (DoLet false false (PVar "marked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "step")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "resolvedPath") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EApp (EVar "dirAt") (EVar "step"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "step")))) (ELit (LString "")))) (EVar "step")) (EVar "marked")))))) (EVar "steps"))) (DoLet false false (PVar "wayOf") (EApp (EVar "remembered") (ELam ((PVar "path")) (EIf (EApp (EVar "isEmpty") (EVar "steps")) (EVar "None") (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "at")) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "marked")))) (EApp (EVar "stepsTo") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))))))) (DoLet false true (PVar "writes") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "from") (EVar "here")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoLet false false (PVar "quoted") (EMatch (EApp (EVar "readFile") (EVar "manifest")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "quotedTexts") (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "dep")) (EApp (EVar "names") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))) (EApp (EApp (EVar "any") (ELam ((PVar "text")) (EApp (EVar "names") (EApp (EApp (EVar "fromDirectory") (EVar "home")) (EVar "text"))))) (EVar "quoted")))))))) (DoLet false false (PVar "resolved") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "depsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "declared") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "called") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "everyName") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "clashed") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "visit") (ELam ((PVar "package")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "package")) (EVar "resolved")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "package")) (EVar "real")) (EVar "resolved"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "names") (EVar "package")) (EApp (EVar "isSome") (EApp (EVar "wayOf") (EVar "package")))) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "real") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EListLit)) (EVar "depsOf"))) (DoLet false false (PVar "lines") (EApp (EVar "readDeps") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines"))) (EVar "declared"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "called"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "called"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "everyName")) (EBinOp "::" (EVar "name") (EUnOp "!" (EVar "everyName")))))) (ELit LUnit)))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines")))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EApp (EVar "newEntry") (EVar "since")) (EVar "package"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "lines"))) (arm (PCons (PVar "entry") PWild) () (EApp (EApp (EVar "$setRef") (EVar "clashed")) (EBinOp "::" (ETuple (EVar "real") (EVar "entry")) (EUnOp "!" (EVar "clashed"))))) (arm (PList) () (ELit LUnit)))) (DoLet false false (PVar "deps") (EApp (EApp (EVar "map") (ELam ((PVar "dep")) (EApp (EVar "visit") (EApp (EVar "snd") (EVar "dep"))))) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "depsOf"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "dep")) (EApp (EApp (EApp (EVar "hmSet") (EVar "dep")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "readers"))))) (EVar "readers")))) (EVar "deps")))) (ELit LUnit))) (DoExpr (EVar "real"))))))) (DoLet false false (PVar "leading") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spread") (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leading"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "leading"))) (DoExpr (EApp (EApp (EVar "each") (EVar "spread")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit)))) (DoLet false false (PVar "clashOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spreadClash") (ELam ((PVar "entry")) (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "clashOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "entry")) (EVar "clashOf"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "spreadClash") (EVar "entry"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit))))) (DoLet false true (PVar "namesFrom") (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "declared"))) (EApp (EApp (EVar "flatMap") (EVar "go")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf")))))))))) (DoExpr (EApp (EVar "go") (EVar "home")))))) (DoLet false true (PVar "clashText") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " has the name of a dependency, and the commit "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "since") "snRev"))) (ELit (LString " does not hold it"))))) (DoLet false false (PVar "written") (EApp (EVar "setOf") (EApp (EApp (EVar "filter") (EVar "writes")) (EVar "manifests")))) (DoLet false false (PVar "asked") (EApp (EVar "unique") (EBinOp "++" (EVar "manifests") (EApp (EVar "manifestsAbove") (EVar "dir"))))) (DoLet false false (PVar "homes") (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EVar "visit") (EApp (EVar "dirAt") (EVar "manifest")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EVar "each") (EVar "spread")) (EUnOp "!" (EVar "found")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "pair")) (EApp (EApp (EVar "spreadClash") (EApp (EVar "snd") (EVar "pair"))) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "clashed"))))) (DoLet false true (PVar "leads") (ELam ((PVar "home")) (EApp (EApp (EVar "any") (ELam ((PVar "dep")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "leading"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))))) (DoLet false true (PVar "rootClash") (ELam ((PVar "manifest")) (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "fresh") (EIf (EApp (EVar "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (ETuple (EVar "name") (EVar "entry")))) (EApp (EApp (EApp (EVar "newEntry") (EVar "since")) (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "name"))))) (EUnOp "!" (EVar "everyName"))))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "None")) (arm (PVar "hits") () (EBlock (DoLet false false (PVar "reached") (EApp (EVar "namesFrom") (EVar "home"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "hit")) (EApp (EVar "clashText") (EApp (EVar "snd") (EVar "hit"))))) (EApp (EVar "head") (EApp (EApp (EVar "filter") (ELam ((PVar "hit")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "hit"))))) (EVar "reached")))) (EVar "hits"))))))))))))) (DoLet false true (PVar "why") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "manifest") (PVar "home")) (EVar "entry")) (DoLet false false (PVar "way") (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "dep")) (EApp (EVar "wayOf") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "written"))) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "it writes a path named above or the directory of a changed manifest")))) (EMatch (EVar "way") (arm (PCon "Some" (PVar "step")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "the path of a dependency of it goes through ")) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString ", which is gone or stands for something else")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "clashOf")) (arm (PCon "Some" (PVar "shadow")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EApp (EVar "clashText") (EVar "shadow"))))) (arm (PCon "None") () (EIf (EApp (EVar "leads") (EVar "home")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "its dependencies lead to a path named above or to the package of a changed manifest")))) (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "manifest") (EVar "text")))) (EApp (EApp (EVar "rootClash") (EVar "manifest")) (EVar "home"))))))))))))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "why")) (EVar "homes")))))
(DTypeSig false "withThoseIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withThoseIn" ((PVar "reaching") (PVar "manifests")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "setOf") (EVar "manifests"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "manifest") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "inside"))))) (EVar "reaching")) (EApp (EApp (EVar "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (ELit (LString "it is in a git repository of its own that differs"))))) (EVar "manifests"))))))
(DTypeSig false "isIgnored" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isIgnored" ((PVar "manifest")) (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "manifest"))) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")))) (arm (PCon "Ok" (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "resolvedPath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "resolvedPath" ((PVar "path")) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EVar "path")) (EMatch (ETuple (EApp (EVar "dirOf") (EVar "path")) (EApp (EVar "baseOf") (EVar "path"))) (arm (PTuple (PLit (LString "")) PWild) () (EVar "path")) (arm (PTuple (PVar "above") (PVar "name")) ((GBool (EBinOp "/=" (EVar "above") (EVar "path")))) (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EVar "above")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm PWild () (EVar "path")))))
(DTypeSig false "quotedTexts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedTexts" ((PVar "text")) (ELetGroup ((lgb "everyOther" (clause ((PCons (PVar "inside") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "inside") (EApp (EVar "everyOther") (EVar "rest")))) (clause ((PList (PVar "inside"))) (EListLit (EVar "inside"))) (clause ((PList)) (EListLit)))) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "\""))) (EVar "text"))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chReached" (EListLit)) (fa "chAdded" (EListLit)) (fa "chFreed" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chUnseen" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chAbsent" (EListLit)) (fa "chTurned" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)) (fa "chSearched" (EVar "None")) (fa "chElsewhere" (EListLit)))))
(DTypeSig false "linksReaching" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "linksReaching" (PWild (PList)) (EListLit))
(DFunDef false "linksReaching" ((PList) PWild) (EListLit))
(DFunDef false "linksReaching" ((PVar "changed") (PVar "links")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EListLit (EApp (EVar "normalize") (EVar "path")) (EApp (EVar "realOrWritten") (EVar "path"))))) (EVar "changed"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "reachedBy") (EVar "marks"))) (EVar "links")))))
(DTypeSig false "linksUnseen" (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linksUnseen" (PWild PWild (PList)) (EListLit))
(DFunDef false "linksUnseen" ((PVar "above") (PVar "listing") (PVar "links")) (EBlock (DoLet false false (PVar "trails") (EApp (EApp (EVar "map") (ELam ((PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "linkTrail") (EVar "link"))) (DoExpr (ETuple (EVar "link") (EBinOp "::" (EVar "target") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "placeOf") (EVar "link"))))) (EVar "met")))))))) (EVar "links"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "canonicalOrSelf") (EVar "fst"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "listing") "lsRepos")))) (DoLet false false (PVar "absent") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EFieldAccess (EVar "listing") "lsAbsent"))) (DoLet false true (PVar "holderOf") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "above")) (EApp (EVar "last") (EApp (EApp (EVar "sortOn") (EVar "stringLength")) (EApp (EApp (EVar "filter") (ELam ((PVar "repo")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/")))) (EVar "path")))) (EVar "inner"))))))) (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "mark")) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "mark")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "repo")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/")))) (EVar "mark")))) (EVar "absent")))) (EBlock (DoLet false false (PVar "repo") (EApp (EVar "holderOf") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "repo")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "repo")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "trails")))))) (DoLet false false (PVar "isIgnoredPath") (EApp (EVar "setOf") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "repo") (PVar "paths"))) (EApp (EApp (EVar "ignoredAmong") (EVar "repo")) (EVar "paths")))) (EApp (EVar "H.entries") (EVar "held"))))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "marks"))) (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "isIgnoredPath"))))) (EVar "marks")))) (EVar "trails"))))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "mostHops" (TyCon "Int"))
(DFunDef false "mostHops" () (ELit (LInt 40)))
(DTypeSig false "trailOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "trailOf" ((PVar "path")) (EBlock (DoLet false false (PTuple (PVar "steps") (PVar "target")) (EApp (EVar "walkTo") (EVar "path"))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (EVar "isLink")) (EVar "steps")) (EVar "target")))))
(DTypeSig false "stepsTo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stepsTo" ((PVar "path")) (EApp (EVar "fst") (EApp (EVar "walkTo") (EVar "path"))))
(DTypeSig false "linkTrail" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "linkTrail" ((PVar "link")) (EApp (EVar "trailOf") (EApp (EVar "placeOf") (EVar "link"))))
(DTypeSig false "walkTo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "walkTo" ((PVar "path")) (ELetGroup ((lgb "walk" (clause (PWild (PVar "met") (PVar "done") (PList)) (ETuple (EVar "met") (EIf (EBinOp "==" (EVar "done") (ELit (LString ""))) (ELit (LString "/")) (EVar "done")))) (clause ((PVar "hops") (PVar "met") (PVar "done") (PCons (PVar "segment") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "segment") (ELit (LString ""))) (EBinOp "==" (EVar "segment") (ELit (LString ".")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "done")) (EVar "rest")) (EIf (EBinOp "==" (EVar "segment") (ELit (LString ".."))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EApp (EVar "parentOf") (EVar "done"))) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "done"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "segment"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EBinOp ">" (EVar "hops") (ELit (LInt 0))) (EApp (EVar "readLink") (EVar "next"))) (arm (PTuple (PCon "True") (PCon "Ok" (PVar "text"))) () (EApp (EApp (EApp (EApp (EVar "walk") (EBinOp "-" (EVar "hops") (ELit (LInt 1)))) (EBinOp "::" (EVar "next") (EVar "met"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (ELit (LString "")) (EVar "done"))) (EBinOp "++" (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "text")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EBinOp "::" (EVar "next") (EVar "met"))) (EVar "next")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "parentOf" (clause ((PVar "done")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "done"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments")))))))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "mostHops")) (EListLit)) (ELit (LString ""))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path")))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "linkTrail") (EVar "link"))) (DoLet false false (PVar "marks") (EBinOp "::" (EVar "target") (EVar "met"))) (DoLet false false (PVar "through") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "mark")) (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "path")) (EApp (EApp (EVar "isUnder") (EVar "path")) (EVar "mark"))))) (EVar "marks")) (EListLit (EVar "link")) (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))) (arm (PCon "None") () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EIf (EApp (EVar "isIgnored") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit))) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "editedInPlace" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "editedInPlace" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "at") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "now") (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "status")) (ELit (LString "--porcelain")) (ELit (LString "-z")) (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (DoLet false false (PVar "sinceThen") (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EVar "at")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the commit does not record the repository")))))) (DoExpr (EMatch (ETuple (EVar "now") (EVar "sinceThen")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EVar "False")) (arm PWild () (EVar "True"))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdIncomplete" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String"))) (field "cdUnread" (TyApp (TyCon "List") (TyCon "String"))) (field "cdReaders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig false "outsideLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outsideLine" ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository, so the files behind it were not looked at."))))
(DData Public "Budget" () ((variant "Budget" (ConNamed (field "bgStarted" (TyCon "Float")) (field "bgSeconds" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "budgetOf" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Budget"))))
(DFunDef false "budgetOf" ((PVar "seconds")) (ERecordCreate "Budget" ((fa "bgStarted" (EApp (EVar "monotonicSec") (ELit LUnit))) (fa "bgSeconds" (EVar "seconds")))))
(DTypeSig true "hasTime" (TyFun (TyCon "Budget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "hasTime" ((PVar "budget")) (EMatch (EFieldAccess (EVar "budget") "bgSeconds") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EFieldAccess (EVar "budget") "bgStarted")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyCon "Budget") (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "budget") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EApp (EVar "hasTime") (EVar "budget")))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "changedFile") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (DoExpr (EApp (EApp (EVar "each") (EVar "changedFile")) (EVar "files"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PTuple (PVar "dotImporters") (PVar "importers")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "isDotted") (EIf (EApp (EVar "outsideProjects") (EVar "file")) (EVar "dir") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))) (EVar "file")))) (EFieldAccess (EVar "change") "chImporters"))) (DoExpr (EApp (EApp (EVar "each") (EVar "changedFile")) (EVar "importers"))) (DoLet false false (PTuple (PVar "dotBare") (PVar "dotOwned")) (EApp (EApp (EVar "partition") (EVar "outsideProjects")) (EVar "dotImporters"))) (DoLet false false (PTuple (PVar "found") (PVar "unread")) (EMatch (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EVar "dotBare")) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PVar "standing") () (EMatch (EApp (EVar "sourcesIn") (EVar "dir")) (arm (PCon "Ok" (PVar "sources")) () (ETuple (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "outsideProjects")) (EFieldAccess (EVar "sources") "srFiles")) (EVar "sources")) (EVar "standing")) (EApp (EApp (EVar "map") (EVar "outsideLine")) (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "sources") "srOutside"))))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files with no manifest above them that read a changed file were not looked for.")))))))))) (DoLet false false (PTuple (PVar "dotReaders") (PVar "readers")) (EApp (EApp (EVar "partition") (EApp (EVar "isDotted") (EVar "dir"))) (EVar "found"))) (DoLet false false (PVar "readerLines") (EBinOp "++" (EVar "unread") (EMatch (EApp (EVar "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 file with no manifest above it reads a changed file through its imports.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them read a changed file through their imports.")))))))) (DoLet false false (PVar "isUnseen") (EApp (EVar "setOf") (EFieldAccess (EVar "change") "chUnseen"))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EVar "map") (ELam ((PVar "link")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link to what git ignores, so whether that differs is not known, and it is taken as changed."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs.")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EVar "map") (EVar "outsideLine")) (EFieldAccess (EVar "change") "chOutside"))) (EApp (EApp (EVar "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file git lists in it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a submodule that is not checked out."))))) (EFieldAccess (EVar "change") "chAbsent"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a directory now, and was not one."))))) (EFieldAccess (EVar "change") "chTurned"))) (EApp (EVar "reachedLines") (EFieldAccess (EVar "change") "chReached")))) (DoLet false false (PVar "searched") (EMatch (EFieldAccess (EVar "change") "chSearched") (arm (PCon "Some" (PVar "project")) () (EBinOp "++" (EBinOp "++" (ELit (LString "in the project at ")) (EApp (EVar "$core.display") (EVar "project"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "under the working directory"))))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EVar "length") (EVar "importers"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EIf (EApp (EVar "isEmpty") (EVar "dotImporters")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " writes an import that could have read "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString ".")))) (EListLit))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false true (PVar "holds") (ELam ((PVar "held")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "held")) (EVar "file")) (EBinOp "==" (EVar "held") (ELit (LString ".")))) (EBinOp "==" (EVar "held") (ELit (LString "..")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "held")))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "wholes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed"))) (EApp (EApp (EVar "$setRef") (EVar "wholes")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "wholes")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EVar "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EIf (EBinOp "&&" (EApp (EApp (EVar "holds") (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chFreed"))))))) (EVar "manifests"))) (DoLet false false (PVar "unlistedLines") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "dotsIn") (EApp (EVar "remembered") (ELam ((PVar "root")) (EMatch (EApp (EVar "sourcesIn") (EVar "root")) (arm (PCon "Ok" (PVar "sources")) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "sources") (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EApp (EVar "isDottedName") (EVar "root")) (EVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EVar "real"))))) (EFieldAccess (EVar "sources") "srFiles"))))))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "why") (EVar "notInRepository")) (EApp (EApp (EVar "$setRef") (EVar "unlistedLines")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files of the project at "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " in a directory whose name starts with a dot were not looked for."))) (EUnOp "!" (EVar "unlistedLines")))) (ELit LUnit))) (DoExpr (EVar "None")))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EVar "each") (EApp (EVar "changedIn") (EVar "root"))) (EApp (EApp (EVar "filter") (EApp (EVar "isDotted") (EVar "root"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EApp (EVar "dotsIn") (EVar "root"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "wholes"))))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "reached")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EApp (EVar "fst") (EVar "reached")))))) (EApp (EVar "snd") (EVar "reached"))) (EVar "taken")))) (EFieldAccess (EVar "change") "chReached"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "goneRoots") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chTurned")) (EFieldAccess (EVar "change") "chLinks"))))))) (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "reached")))) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots")))) (DoLet false false (PTuple (PVar "below") (PVar "belowLines")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "changedRoots")) (EApp (EVar "isEmpty") (EVar "goneRoots"))) (EApp (EVar "isEmpty") (EVar "dotOwned"))) (ETuple (EListLit) (EListLit)) (EMatch (EApp (EVar "listingOf") (EVar "dir")) (arm (PCon "Ok" (PVar "listing")) () (ETuple (EApp (EApp (EVar "map") (EVar "dirAt")) (EApp (EVar "unique") (EApp (EApp (EVar "filter") (EVar "isManifest")) (EApp (EVar "listedPaths") (EVar "listing"))))) (EListLit))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EIf (EBinOp "==" (EVar "why") (EVar "notInRepository")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the projects under the working directory that depend on a changed one were not looked for.")))))))))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "reaching") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "partial") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "place") (PVar "bounded"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "reached")) (arm (PList) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EVar "bounded") (EApp (EVar "not") (EApp (EVar "mayStart") (ELit LUnit)))))) (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "late"))))) (arm (PVar "packages") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reaching")) (EBinOp "::" (ETuple (EVar "home") (EVar "packages")) (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (EIf (EApp (EVar "not") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString " reads "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EVar "packages")))) (ELit (LString " and has more files and directories than one call reads, so its files that import the package were not all read, and none was checked.")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "partial")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "partial")))))) (ELit LUnit))) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "False")))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EVar "map") (EVar "dirAbove")) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "True")))) (EVar "below"))))) (DoLet false false (PVar "lateLines") (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "late"))) (arm (PList) () (EListLit)) (arm (PVar "homes") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "budget") "bgSeconds"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "homes"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "homes")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "homes")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "partRoots") (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots"))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "map") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "reading") (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around")))) (DoLet false false (PVar "extent") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EVar "InPart") (EApp (EApp (EApp (EVar "option") (EVar "ManifestDiffers")) (EVar "TakenAsChanged")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "taken"))))) (DoLet false false (PVar "part") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partCheck") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "mayStart")) (EVar "root")) (EVar "reading")) (EVar "extent")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots")))))) (DoExpr (ETuple (EVar "real") (EVar "reading") (EVar "extent") (EVar "part")))))) (EVar "partRoots"))) (DoLet false false (PVar "reachedIn") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packagesOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "dotRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "reaches") (ELam ((PVar "root")) (ELam ((PVar "targets")) (ELam ((PVar "packages")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn"))) (EApp (EApp (EVar "$setRef") (EVar "dotRoots")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "dotRoots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "++" (EVar "targets") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn"))))) (EVar "reachedIn"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "++" (EVar "packages") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "packagesOf"))))) (EVar "packagesOf")))) (ELit LUnit)))))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "root") (PTuple PWild PWild PWild (PVar "part")))) (EApp (EApp (EApp (EVar "reaches") (EVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "part") "pkHeld") (EFieldAccess (EVar "part") "pkOutside")) (EFieldAccess (EVar "part") "pkImporting")) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skDependents"))) (EListLit)))) (EApp (EApp (EVar "zip") (EVar "partRoots")) (EVar "parts")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EApp (EApp (EApp (EVar "reaches") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EListLit (EVar "file"))) (EListLit)))) (EVar "dotOwned"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "home") (PVar "packages"))) (EApp (EApp (EApp (EVar "reaches") (EVar "home")) (EListLit)) (EVar "packages")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "reaching"))))) (DoLet false true (PVar "dotReadersIn") (ELam ((PVar "root")) (EMatch (EApp (EVar "dotsIn") (EVar "root")) (arm (POr (PCon "None") (PCon "Some" (PTuple PWild (PList)))) () (EListLit)) (arm (PCon "Some" (PTuple (PVar "sources") (PVar "dots"))) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "packagesOf"))))) (DoLet false true (PVar "importsPackage") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EVar "any") (EApp (EVar "any") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "seeds") (EIf (EBinOp "==" (EApp (EVar "H.size") (EVar "packages")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EVar "filter") (EVar "importsPackage")) (EVar "dots")))) (DoLet false false (PVar "targets") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn")))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "isDotted") (EVar "root"))) (EBinOp "++" (EVar "seeds") (EApp (EApp (EApp (EApp (EVar "readersOf") (ELam (PWild) (EVar "True"))) (EVar "dots")) (EVar "sources")) (EBinOp "++" (EVar "targets") (EVar "seeds"))))))))))) (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "unlisted") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "met"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing")))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "True")))))))) (DoLet false false (PVar "dotted") (EApp (EApp (EVar "filter") (EVar "unlisted")) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "dotOwned") (EApp (EApp (EVar "flatMap") (EVar "dotReadersIn")) (EApp (EVar "reverse") (EUnOp "!" (EVar "dotRoots"))))))))) (DoLet false false (PVar "dottedBare") (EApp (EApp (EVar "filter") (EVar "unlisted")) (EBinOp "++" (EVar "dotBare") (EVar "dotReaders")))) (DoLet false false (PVar "dottedLines") (EMatch (EBinOp "++" (EVar "dotted") (EVar "dottedBare")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "In a directory whose name starts with a dot, where no dependent is looked for, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "files"))) (ELit (LString "file"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EVar "length") (EVar "files")) (ELit (LInt 1))) (ELit (LString "writes")) (ELit (LString "write"))))) (ELit (LString " an import that names what the change reaches: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "files")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "tellers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "errorsOf") (ELam ((PVar "part")) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skFindings")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EFieldAccess (EVar "f") "fdFile"))) (EVar "real")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "real")) (EVar "tellers")) (ELit LUnit)))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "mark") (EApp (EVar "errorMark") (EVar "f"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "tellers"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mark")) (EVar "real")) (EVar "tellers")) (ELit LUnit)))))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoLet false false (PVar "apart") (EApp (EVar "setOf") (EApp (EApp (EVar "map") (EVar "placeOf")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild PWild PWild (PVar "part"))) (EFieldAccess (EVar "part") "pkOutside"))) (EVar "parts"))))) (DoLet false false (PVar "reports") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "real") (PVar "reading") (PVar "extent") (PVar "part"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "toolchain")) (EFieldAccess (EVar "budget") "bgSeconds")) (EVar "reading")) (EVar "extent")) (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EBinOp "/=" (EApp (EApp (EVar "hmGet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "tellers")) (EApp (EVar "Some") (EVar "real")))))) (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "file"))) (EVar "apart"))))) (EVar "part")))) (EVar "parts"))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EVar "length") (EVar "reports")) (ELit (LInt 1)))) (DoLet false false (PVar "before") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EVar "dottedLines")) (EVar "belowLines")) (EApp (EVar "reverse") (EUnOp "!" (EVar "unlistedLines")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "partial")))) (EVar "lateLines"))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EVar "before") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdIncomplete" (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "incompleteIn") (EVar "None"))) (EApp (EApp (EVar "filterMap") (EVar "incompleteText")) (EVar "before"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EVar "map") (EApp (EVar "incompleteIn") (EIf (EVar "several") (EApp (EVar "Some") (EFieldAccess (EVar "r") "prRoot")) (EVar "None")))) (EApp (EApp (EVar "filterMap") (EVar "incompleteText")) (EFieldAccess (EVar "r") "prLines"))))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))) (fa "cdUnread" (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")) (EVar "dotted"))) (fa "cdReaders" (EBinOp "++" (EBinOp "++" (EVar "readers") (EVar "dotted")) (EVar "dottedBare"))))))))
(DTypeSig false "incompleteText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "incompleteText" () (EApp (EVar "stripPrefix") (ELit (LString "INCOMPLETE: "))))
(DTypeSig false "incompleteIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "incompleteIn" ((PCon "None") (PVar "said")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))
(DFunDef false "incompleteIn" ((PCon "Some" (PVar "root")) (PVar "said")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))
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
(DTypeSig false "projectReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "PartCheck") (TyEffect ("IO") None (TyCon "ProjectReport"))))))))))
(DFunDef false "projectReport" ((PVar "toolchain") (PVar "within") (PVar "reading") (PVar "extent") (PVar "toldElsewhere") (PVar "typedApart") (PVar "part")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "asWhole") (EMatch (EVar "extent") (arm (PCon "TakenAsChanged" PWild) () (ELit (LString "taken as changed"))) (arm PWild () (ELit (LString "whose `medaka.toml` changed"))))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EFieldAccess (EVar "part") "pkSnap")) (DoLet false false (PVar "held") (EFieldAccess (EVar "part") "pkHeld")) (DoLet false false (PVar "outside") (EFieldAccess (EVar "part") "pkOutside")) (DoLet false false (PVar "underManifest") (EFieldAccess (EVar "part") "pkUnder")) (DoLet false false (PVar "importing") (EFieldAccess (EVar "part") "pkImporting")) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scope") (EFieldAccess (EVar "part") "pkScope")) (DoLet false false (PVar "repeated") (EApp (EApp (EVar "filter") (EVar "toldElsewhere")) (EFieldAccess (EVar "scope") "skFindings"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scope") ((fa "skFindings" (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "toldElsewhere") (EVar "f"))))) (EFieldAccess (EVar "scope") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "untyped") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "typedApart") (EVar "path"))))) (EFieldAccess (EVar "check") "skUntyped"))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EVar "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EVar "length") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 other file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false true (PVar "startsProgram") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "elsewhere") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "path") (PVar "at"))) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "at")))) (EApp (EVar "startsProgram") (EVar "at"))))) (EApp (EVar "secondPaths") (EVar "snap"))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoLet false false (PVar "whole") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (DoLet false false (PVar "partial") (EIf (EVar "whole") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " has more files and directories than one call reads, so some of its files were not read: a file that was not read is not checked as one that depends on the change, and whether it does is not known.")))))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these paths are links to a file of the project that starts a program, and the program as it starts at the link, which reads its imports from the link's directory, was NOT checked"))) (EVar "elsewhere"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EMatch (EApp (EVar "mistakes") (EVar "repeated")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "error"))))) (ELit (LString " in a file of another project "))) (EApp (EVar "$core.display") (EApp (EVar "isOrAre") (EVar "n")))) (ELit (LString " told under the project that tells "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EVar "n")))) (ELit (LString ", and not counted here."))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EVar "untyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EMatch (EVar "extent") (arm (PCon "InPart") () (EListLit)) (arm (PCon "ManifestDiffers") () (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "TakenAsChanged" (PVar "why")) () (EListLit (ETuple (ELit (LString "takenAsChanged")) (EApp (EVar "JString") (EVar "why"))))))) (EIf (EVar "whole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EVar "untyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EVar "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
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
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Snapshot" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "secondPaths" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "checkScope" false) (mem "declaresMain" false) (mem "packageReaders" false) (mem "reachingPackages" false) (mem "firstSegment" false) (mem "remembered" false) (mem "setOf" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Listing" true) (mem "gitNames" false) (mem "gitSays" false) (mem "gitlinkMode" false) (mem "ignoredAmong" false) (mem "ignoredManifests" false) (mem "isDirectory" false) (mem "isLink" false) (mem "isRepository" false) (mem "linkMode" false) (mem "listedPaths" false) (mem "listingOf" false) (mem "namedFrom" false) (mem "notInRepository" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkedRevision") (EVar "since"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differingUnder") (EVar "dir")) (EVar "since"))) (ELam ((PVar "found")) (EApp (EVar "Ok") (EFieldAccess (EVar "found") "dfFiles")))))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chReached" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chFreed" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chUnseen" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "chTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String"))) (field "chSearched" (TyApp (TyCon "Option") (TyCon "String"))) (field "chElsewhere" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chUnseen" (PVar "$der$a7")) (rf "chOutside" (PVar "$der$a8")) (rf "chRepos" (PVar "$der$a9")) (rf "chAbsent" (PVar "$der$a10")) (rf "chTurned" (PVar "$der$a11")) (rf "chNames" (PVar "$der$a12")) (rf "chImporters" (PVar "$der$a13")) (rf "chSearched" (PVar "$der$a14")) (rf "chElsewhere" (PVar "$der$a15"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chReached" (PVar "$der$b2")) (rf "chAdded" (PVar "$der$b3")) (rf "chFreed" (PVar "$der$b4")) (rf "chGone" (PVar "$der$b5")) (rf "chLinks" (PVar "$der$b6")) (rf "chUnseen" (PVar "$der$b7")) (rf "chOutside" (PVar "$der$b8")) (rf "chRepos" (PVar "$der$b9")) (rf "chAbsent" (PVar "$der$b10")) (rf "chTurned" (PVar "$der$b11")) (rf "chNames" (PVar "$der$b12")) (rf "chImporters" (PVar "$der$b13")) (rf "chSearched" (PVar "$der$b14")) (rf "chElsewhere" (PVar "$der$b15"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a12")) (EVar "$der$b12"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a13")) (EVar "$der$b13"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a14")) (EVar "$der$b14"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a15")) (EVar "$der$b15"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chReached" (PVar "$der$a2")) (rf "chAdded" (PVar "$der$a3")) (rf "chFreed" (PVar "$der$a4")) (rf "chGone" (PVar "$der$a5")) (rf "chLinks" (PVar "$der$a6")) (rf "chUnseen" (PVar "$der$a7")) (rf "chOutside" (PVar "$der$a8")) (rf "chRepos" (PVar "$der$a9")) (rf "chAbsent" (PVar "$der$a10")) (rf "chTurned" (PVar "$der$a11")) (rf "chNames" (PVar "$der$a12")) (rf "chImporters" (PVar "$der$a13")) (rf "chSearched" (PVar "$der$a14")) (rf "chElsewhere" (PVar "$der$a15"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chReached = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chFreed = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chUnseen = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", chAbsent = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", chTurned = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a12"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a13"))) (ELit (LString ", chSearched = "))) (EApp (EVar "$core.debug") (EVar "$der$a14"))) (ELit (LString ", chElsewhere = "))) (EApp (EVar "$core.debug") (EVar "$der$a15"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EDictApp "all") (EMethodRef "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos") (EFieldAccess (EVar "change") "chTurned") (EFieldAccess (EVar "change") "chImporters"))))
(DTypeSig false "checkedRevision" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "checkedRevision" ((PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EVar "Ok") (ELit LUnit))))
(DData Private "Differing" () ((variant "Differing" (ConNamed (field "dfTop" (TyCon "String")) (field "dfListing" (TyCon "Listing")) (field "dfPaths" (TyApp (TyCon "List") (TyCon "String"))) (field "dfFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "dfGone" (TyApp (TyCon "List") (TyCon "String"))) (field "dfEmptied" (TyApp (TyCon "List") (TyCon "String"))) (field "dfLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "dfUnseen" (TyApp (TyCon "List") (TyCon "String"))) (field "dfRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "dfTurned" (TyApp (TyCon "List") (TyCon "String"))) (field "dfWithin" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "dfElsewhere" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "differingUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Differing"))))))
(DFunDef false "differingUnder" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listingOf") (EVar "dir"))) (ELam ((PVar "listing")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "here") (EApp (EVar "canonicalOrSelf") (EVar "dir")) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EVar "tracked")) (EFieldAccess (EVar "listing") "lsOthers")))) (ELet false (PVar "fromHere") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "here") (EVar "above")) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "fromHere") (EVar "path")))) (ELit (LString ""))))) (EVar "listed"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "everyTracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/"))))) (ELam ((PVar "everyOther")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "place")) (EBinOp "++" (EVar "everyTracked") (EVar "everyOther"))))))))))) (ELam ((PVar "everywhere")) (ELet false (PVar "tracked") (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EApp (EVar "unique") (EApp (EVar "sort") (EFieldAccess (EVar "listing") "lsLinks")))) (ELet false (PVar "reaching") (EApp (EApp (EVar "linksReaching") (EVar "everywhere")) (EVar "tracked")) (ELet false (PVar "changedLinks") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EVar "listed")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "reaching"))) (ELet false (PVar "isChanged") (EApp (EVar "setOf") (EVar "changedLinks")) (ELet false (PVar "unseen") (EApp (EApp (EApp (EVar "linksUnseen") (EVar "above")) (EVar "listing")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isChanged"))))) (EVar "tracked"))) (ELet false (PVar "repos") (EApp (EApp (EMethodRef "filter") (EVar "isRepository")) (EVar "listed")) (ELet false (PVar "submodules") (EApp (EVar "setOf") (EFieldAccess (EVar "listing") "lsSubmodules")) (ELet false (PVar "turned") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isRepository") (EVar "path")))) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "submodules")))))) (EVar "listed")) (ELet false (PVar "within") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "place") PWild)) (EApp (EApp (EDictApp "any") (ELam ((PVar "repo")) (EApp (EApp (EVar "isUnder") (EVar "repo")) (EVar "place")))) (EVar "repos")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "listing") "lsRepos"))) (ELet false (PVar "isPresentSource") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "fileExists") (EVar "path")))) (ELet false (PVar "inRepos") (EApp (EApp (EMethodRef "filter") (EVar "isPresentSource")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "within"))) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "reaching"))) (EVar "inRepos")))) (ELet false (PVar "gone") (EApp (EApp (EMethodRef "filter") (EVar "isGone")) (EVar "paths")) (EApp (EVar "Ok") (ERecordCreate "Differing" ((fa "dfTop" (EVar "above")) (fa "dfListing" (EVar "listing")) (fa "dfPaths" (EVar "paths")) (fa "dfFiles" (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")))))) (fa "dfGone" (EVar "gone")) (fa "dfEmptied" (EApp (EVar "goneAbove") (EVar "gone"))) (fa "dfLinks" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "changedLinks") (EVar "unseen"))))) (fa "dfUnseen" (EVar "unseen")) (fa "dfRepos" (EVar "repos")) (fa "dfTurned" (EVar "turned")) (fa "dfWithin" (EVar "within")) (fa "dfElsewhere" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "here")) (EVar "path"))))) (EVar "everywhere"))))))))))))))))))))))))))))))))
(DTypeSig false "goneAbove" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "goneAbove" ((PVar "gone")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "setOf") (EVar "gone"))) (DoLet false true (PVar "climb") (ELam ((PVar "path")) (EMatch (EApp (EVar "dirOf") (EVar "path")) (arm (PLit (LString "")) () (EListLit)) (arm (PVar "above") ((GBool (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "above")) (EVar "met"))) (EApp (EVar "isDirectory") (EVar "above"))))) (EListLit)) (arm (PVar "above") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "above")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "::" (EVar "above") (EApp (EVar "climb") (EVar "above"))))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "climb")) (EVar "gone")))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change")))))))
(DFunDef false "changedSince" ((PVar "stdlibDir") (PVar "dir") (PVar "since")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "checkedRevision") (EVar "since"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differingUnder") (EVar "dir")) (EVar "since"))) (ELam ((PVar "found")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EVar "differing") (EListLit (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")))))) (ELam ((PVar "added")) (ELet false (PVar "listing") (EFieldAccess (EVar "found") "dfListing") (ELet false (PVar "names") (EApp (EVar "listedPaths") (EVar "listing")) (ELet false (PVar "under") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PVar "paths") (EFieldAccess (EVar "found") "dfPaths") (ELet false (PVar "gone") (EApp (EApp (EMethodRef "filter") (EVar "importable")) (EFieldAccess (EVar "found") "dfGone")) (ELet false (PVar "outside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EFieldAccess (EVar "found") "dfTop")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "under")) (EVar "added")) (EFieldAccess (EVar "listing") "lsOthers")))))) (ELet false (PVar "goneManifests") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))))) (EVar "paths")) (ELet false (PVar "sourcesAt") (ELam ((PVar "at")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EBinOp "||" (EBinOp "==" (EVar "at") (ELit (LString "."))) (EApp (EApp (EVar "isUnder") (EVar "at")) (EVar "path")))))) (EVar "names")))) (ELet false (PVar "freed") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "manifest")) (EApp (EVar "sourcesAt") (EApp (EVar "dirAt") (EVar "manifest"))))) (EVar "goneManifests")) (ELet false (PVar "governing") (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")) (ELet false (PVar "freedBelow") (EIf (EApp (EApp (EDictApp "all") (EVar "fileExists")) (EVar "governing")) (EListLit) (EApp (EVar "sourcesAt") (EVar "dir"))) (ELet false (PVar "heldBy") (ELam ((PVar "links")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EVar "links")) (EFieldAccess (EVar "found") "dfRepos")) (EFieldAccess (EVar "listing") "lsAbsent")) (EFieldAccess (EVar "found") "dfTurned"))) (ELet false (PVar "packages") (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EBinOp "++" (EVar "fresh") (EVar "goneManifests"))) (ELet false (PVar "placesOf") (ELam ((PVar "links")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "isSome") (EApp (EVar "importName") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "gone")) (EApp (EVar "heldBy") (EVar "links"))) (EVar "packages")))) (ELet false (PVar "edited") (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths"))) (ELet false (PVar "from") (ERecordCreate "Since" ((fa "snHome" (EFieldAccess (EVar "found") "dfTop")) (fa "snRev" (EVar "since")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ignoredManifests") (EVar "listing"))) (ELam ((PVar "ignoredBelow")) (ELet false (PVar "unknown") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isManifest") (EVar "path")) (EApp (EVar "fileExists") (EVar "path"))))) (EVar "ignoredBelow")) (EApp (EApp (EMethodRef "filter") (EVar "isIgnored")) (EVar "governing"))))) (ELet false (PVar "reaching") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "manifestsReaching") (EVar "dir")) (EVar "from")) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "names"))))) (EApp (EVar "heldBy") (EFieldAccess (EVar "found") "dfLinks"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "found") "dfGone") (EFieldAccess (EVar "found") "dfEmptied")) (EFieldAccess (EVar "found") "dfLinks")) (EFieldAccess (EVar "found") "dfTurned"))) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "packages") (EVar "edited")) (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EVar "unknown")))))) (ELet false (PVar "named") (EApp (EApp (EVar "withThoseIn") (EVar "reaching")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "found") "dfWithin")))) (ELet false (PVar "naming") (EBinOp "++" (EVar "named") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "git ignores it, so whether it differs from ")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString " is not known")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "pair")) (EBinOp "==" (EApp (EVar "fst") (EVar "pair")) (EVar "manifest")))) (EVar "named"))))) (EVar "unknown")))) (ELet false (PVar "places") (EApp (EVar "placesOf") (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "project") (EIf (EApp (EMethodRef "isEmpty") (EVar "places")) (EVar "None") (EApp (EVar "projectAbove") (EVar "dir"))) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "places")) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "sourcesIn") (EApp (EApp (EApp (EVar "option") (EVar "dir")) (EVar "fst")) (EVar "project")))))) (ELam ((PVar "sources")) (ELet false (PVar "importersOf") (ELam ((PVar "through")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EApp (EVar "importersAmong") (EVar "stdlibDir")) (EVar "through"))) (EVar "sources"))) (ELet false (PVar "isUnseen") (EApp (EVar "setOf") (EFieldAccess (EVar "found") "dfUnseen")) (ELet false (PVar "links") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))) (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "link"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "importersOf") (EListLit (EVar "link")))))))) (EFieldAccess (EVar "found") "dfLinks")) (ELet false (PVar "importing") (EApp (EVar "placesOf") (EVar "links")) (ELet false (PVar "fromDir") (EMatch (EVar "project") (arm (PCon "Some" (PTuple (PVar "up") (PVar "below"))) () (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "path")) (EVar "under")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString "/")))) (EVar "path"))))) (arm (PCon "None") () (EVar "identity"))) (ELet false (PVar "differs") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "manifest")))) (EVar "unknown"))))) (EVar "governing"))) (ELet false (PVar "counted") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "naming"))))) (ELet false (PVar "above") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "path")))) (EVar "counted"))))) (EVar "governing")) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EFieldAccess (EVar "found") "dfFiles") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EVar "links"))))))) (fa "chManifests" (EBinOp "++" (EVar "counted") (EVar "above"))) (fa "chReached" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "reached")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "reached"))))) (EVar "differs"))) (EApp (EVar "not") (EApp (EApp (EVar "editedInPlace") (EVar "from")) (EApp (EVar "fst") (EVar "reached"))))))) (EVar "naming"))) (fa "chAdded" (EVar "fresh")) (fa "chFreed" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "freed") (EVar "freedBelow"))))) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chUnseen" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))))) (EVar "links"))) (fa "chOutside" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "outside") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "found")) (EApp (EApp (EMethodRef "map") (EVar "fromDir")) (EFieldAccess (EVar "found") "srOutside")))) (EVar "sources")))))) (fa "chRepos" (EFieldAccess (EVar "found") "dfRepos")) (fa "chAbsent" (EFieldAccess (EVar "listing") "lsAbsent")) (fa "chTurned" (EFieldAccess (EVar "found") "dfTurned")) (fa "chNames" (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (EVar "importName")) (EVar "importing"))))) (fa "chImporters" (EApp (EApp (EMethodRef "map") (EVar "fromDir")) (EApp (EVar "importersOf") (EVar "importing")))) (fa "chSearched" (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EVar "None") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "project")))) (fa "chElsewhere" (EApp (EApp (EApp (EVar "elsewhereFrom") (EVar "dir")) (EVar "found")) (EVar "governing"))))))))))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "elsewhereFrom" (TyFun (TyCon "String") (TyFun (TyCon "Differing") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "elsewhereFrom" ((PVar "dir") (PVar "found") (PVar "governing")) (EBlock (DoLet false false (PVar "looked") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))) (EVar "governing")))) (DoLet false false (PVar "up") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EVar "None"))) (DoLet false true (PVar "spelled") (ELam ((PVar "path")) (EMatch (EVar "up") (arm (PCon "Some" (PVar "over")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "found") "dfTop"))) (ELit (LString "/")))) (EVar "path"))))) (ELit (LString "")))) (arm (PCon "None") () (EVar "path"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "found") "dfElsewhere") (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "isManifest") (EVar "path"))) (EApp (EVar "isLink") (EVar "path"))) (EApp (EVar "isRepository") (EVar "path"))) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))))) (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "looked")))))) (EVar "sort")) (EVar "unique")) (EApp (EMethodRef "map") (EVar "spelled"))))))
(DTypeSig true "elsewhereLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "elsewhereLines" ((PList)) (EListLit))
(DFunDef false "elsewhereLines" ((PVar "paths")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "paths")) (EVar "mostNamed"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these paths outside the working directory changed as well, and neither they nor the files that depend on them were looked at (call from the top of the repository for them): ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "")))))))
(DTypeSig false "projectAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "projectAbove" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EVar "None") (EMatch (ETuple (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-prefix")))) (arm (PTuple (PCon "Some" (PVar "up")) (PCon "Some" (PVar "prefix"))) () (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "prefix")))) (DoLet false false (PVar "levels") (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up")))) (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "||" (EBinOp ">" (EVar "n") (EVar "levels")) (EBinOp ">" (EVar "n") (EApp (EMethodRef "length") (EVar "segments")))) (EVar "None") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (EApp (EVar "Some") (ETuple (EVar "above") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segments")) (EVar "n"))) (EVar "segments"))))) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (ELit (LInt 1)))))) (arm PWild () (EVar "None")))))
(DTypeSig false "differing" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "differing" () (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=none"))))
(DTypeSig false "treeMode" (TyCon "String"))
(DFunDef false "treeMode" () (ELit (LString "040000")))
(DTypeSig false "fileModes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "fileModes" () (EListLit (ELit (LString "100644")) (ELit (LString "100755"))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EMatch (EApp (EVar "moduleStem") (EVar "path")) (arm (POr (PLit (LString "")) (PLit (LString ".")) (PLit (LString ".."))) () (EVar "None")) (arm (PVar "name") () (EApp (EVar "Some") (EVar "name")))))
(DTypeSig true "sourcesUnder" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sourcesUnder" ((PVar "dir")) (EIf (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "dir"))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "listing")) (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EApp (EVar "listedPaths") (EVar "listing")))))) (EApp (EVar "listingOf") (EVar "dir")))))
(DData Public "Sources" () ((variant "Sources" (ConNamed (field "srFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "srLinked" (TyApp (TyCon "List") (TyCon "String"))) (field "srOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "srImports" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))))))) (field "srHolding" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DTypeSig false "mostEntered" (TyCon "Int"))
(DFunDef false "mostEntered" () (ELit (LInt 1000)))
(DTypeSig false "mostWords" (TyCon "Int"))
(DFunDef false "mostWords" () (ELit (LInt 16)))
(DTypeSig true "sourcesIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesIn" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "outside") (EApp (EVar "Ref") (EListLit)) (ELet false (PVar "entered") (EApp (EVar "Ref") (ELit (LInt 0))) (ELet false (PVar "listing") (ELam ((PVar "inside")) (ELam ((PVar "spelled")) (ELam ((PVar "real")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "listingOf") (EVar "real"))) (ELam ((PVar "found")) (ELet false (PVar "at") (ELam ((PVar "path")) (EApp (EApp (EVar "namedFrom") (EVar "spelled")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString "/")))) (EVar "path"))))) (ELet false (PVar "shown") (EApp (EApp (EMethodRef "map") (EVar "at")) (EApp (EVar "listedPaths") (EVar "found"))) (ELet false (PVar "files") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "shown"))) (ELet false (PVar "links") (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EVar "shown")) (ELet false (PVar "linked") (EIf (EApp (EMethodRef "isEmpty") (EVar "inside")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "links")) (EVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "link")) (EMatch (EApp (EVar "canonicalizePath") (EVar "link")) (arm (PCon "Ok" (PVar "target")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "target")))) (EBinOp "::" (EVar "real") (EVar "inside"))) (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "target"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "outside")) (EBinOp "::" (EVar "link") (EUnOp "!" (EVar "outside"))))) (DoExpr (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))))) (EIf (EBinOp ">=" (EUnOp "!" (EVar "entered")) (EVar "mostEntered")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostEntered")))) (ELit (LString " links to a directory were followed under the working directory")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "entered")) (EBinOp "+" (EUnOp "!" (EVar "entered")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "listing") (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "link")) (EVar "target")))))))) (arm (PCon "Err" PWild) () (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))))))) (EApp (EApp (EMethodRef "filter") (EVar "isDirectory")) (EVar "links")))) (ELam ((PVar "below")) (EApp (EVar "Ok") (ETuple (EBinOp "++" (EVar "files") (EApp (EApp (EDictApp "flatMap") (EVar "fst")) (EVar "below"))) (EBinOp "++" (EVar "linked") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "below"))))))))))))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "listing") (EListLit)) (EVar "dir")) (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "files") (PVar "linked")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "sourcesOf") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "files")))) (EApp (EVar "unique") (EApp (EVar "sort") (EVar "linked")))) (EApp (EVar "unique") (EApp (EVar "sort") (EUnOp "!" (EVar "outside")))))))))))))))))
(DTypeSig false "sourcesOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Sources")))))
(DFunDef false "sourcesOf" ((PVar "files") (PVar "linked") (PVar "outside")) (EBlock (DoLet false false (PVar "texts") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "textOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "texts")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "text") (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "text")) (EVar "texts"))) (DoExpr (EVar "text"))))))) (DoLet false false (PVar "parsed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "importsOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "parsed")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "textOf") (EVar "path"))) (ELam ((PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "importSpellings")) (EApp (EVar "toOption") (EApp (EVar "parseLocatedResult") (EVar "text"))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "parsed"))) (DoExpr (EVar "found"))))))) (DoLet false true (PVar "holding") (ELam ((PVar "among")) (ELam ((PVar "words")) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "words")) (EVar "mostWords")) (EVar "among") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EMatch (EApp (EVar "textOf") (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "word")) (EApp (EApp (EVar "contains") (EVar "word")) (EVar "text")))) (EVar "words"))) (arm (PCon "None") () (EVar "False"))))) (EVar "among")))))) (DoExpr (ERecordCreate "Sources" ((fa "srFiles" (EVar "files")) (fa "srLinked" (EVar "linked")) (fa "srOutside" (EVar "outside")) (fa "srImports" (EVar "importsOf")) (fa "srHolding" (EVar "holding")))))))
(DTypeSig false "isDotted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isDotted" ((PVar "root") (PVar "file")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "root")))) (ELit (LString "/")))) (EApp (EVar "placeOf") (EVar "file"))) (arm (PCon "Some" (PVar "below")) () (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "below")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "isDottedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isDottedName" ((PVar "root") (PVar "file")) (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "file"))))))
(DTypeSig true "importersAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importersAmong" (PWild (PList) PWild) (EListLit))
(DFunDef false "importersAmong" ((PVar "stdlibDir") (PVar "places") (PVar "sources")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))) (DoLet false false (PVar "marks") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "place")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "place"))) (DoLet false false (PVar "spelled") (EApp (EVar "unique") (EListLit (EApp (EVar "lexical") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EApp (EVar "dirAt") (EVar "place")))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "place")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "++" (EVar "spelled") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "marks"))))) (EVar "marks")))))) (EVar "places"))) (DoLet false false (PVar "library") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false true (PVar "before") (ELam ((PVar "segments")) (EBlock (DoLet false false (PVar "ending") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments"))) (DoLet false false (PVar "whole") (EApp (EMethodRef "length") (EVar "segments"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EVar "take") (EVar "n")) (EVar "segments"))) (DoLet false false (PVar "through") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "taken")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "mark")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "mark")) (EIf (EBinOp "==" (EVar "n") (EVar "whole")) (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EVar "ending"))) (ELit (LString ".mdk")))) (EVar "mark")) (EVar "None")) (EApp (EApp (EVar "stripSuffix") (EVar "through")) (EVar "mark"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "taken")))) (EVar "marks")))))))) (ERangeList (ELit (LInt 1)) (EVar "whole") true)))))) (DoLet false false (PVar "readsFrom") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "contextOf") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "readsFrom")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "roots") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EVar "unique") (EListLit (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "home")))))) (DoLet false false (PVar "spelled") (EApp (EDictApp "flatMap") (ELam ((PVar "at")) (EListLit (EApp (EVar "lexical") (EVar "at")) (EApp (EVar "canonicalOrSelf") (EVar "at")))))) (DoLet false false (PVar "found") (EIf (EApp (EMethodRef "isEmpty") (EVar "roots")) (EBlock (DoLet false false (PVar "homes") (EApp (EVar "spelled") (EListLit (EVar "home")))) (DoExpr (ETuple (ELam ((PVar "above")) (EApp (EApp (EDictApp "any") (EApp (EVar "isUnder") (EVar "above"))) (EVar "homes"))) (EApp (EVar "setOf") (EListLit))))) (EBlock (DoLet false false (PVar "tops") (EApp (EVar "spelled") (EVar "roots"))) (DoExpr (ETuple (ELam ((PVar "above")) (EApp (EApp (EDictApp "any") (ELam ((PVar "top")) (EApp (EApp (EVar "isUnder") (EVar "top")) (EVar "above")))) (EVar "tops"))) (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "flatMap") (EVar "readDeps")) (EVar "roots"))))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EVar "found")) (EVar "readsFrom"))) (DoExpr (EVar "found"))))))) (DoLet false true (PVar "isRead") (ELam ((PVar "path")) (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "own") (EApp (EVar "before") (EVar "segments"))) (DoLet false false (PTuple (PVar "holds") (PVar "dependencies")) (EApp (EVar "contextOf") (EVar "path"))) (DoExpr (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "above")) (EBinOp "||" (EBinOp "==" (EVar "above") (EVar "library")) (EApp (EVar "holds") (EVar "above"))))) (EVar "own")) (EMatch (EVar "segments") (arm (PCons (PVar "name") (PVar "rest")) () (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "dependencies"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "before") (EVar "rest")))))) (arm (PList) () (EVar "False"))))))))) (DoLet false true (PVar "reads") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EDictApp "any") (EApp (EDictApp "any") (EApp (EVar "isRead") (EVar "path")))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EVar "reads")) (EApp (EApp (EFieldAccess (EVar "sources") "srHolding") (EFieldAccess (EVar "sources") "srFiles")) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "moduleStem")) (EVar "places")))))))))
(DTypeSig false "fromDirectory" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fromDirectory" ((PVar "base") (PVar "path")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "path")) (EVar "path") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))
(DTypeSig false "readersOf" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Sources") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "readersOf" ((PVar "keep") (PVar "files") (PVar "sources") (PVar "targets")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false true (PVar "lexical") (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))) (DoLet false false (PVar "spellings") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))) (EVar "spellings")))))) (EFieldAccess (EVar "sources") "srLinked"))) (DoLet false true (PVar "marksOf") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoExpr (EBinOp "::" (EApp (EVar "lexical") (EVar "path")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "spellings"))))))))) (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "admitted") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "path"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "byStemOf") (ELam ((PVar "marks")) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "mark")) (EBlock (DoLet false false (PVar "stem") (EApp (EVar "moduleStem") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "stem")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "stem")) (EVar "byStem"))))) (EVar "byStem")))))) (EVar "marks"))) (DoExpr (EVar "byStem"))))) (DoLet false true (PVar "marksRead") (ELam ((PVar "byStem")) (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "dirAt") (EApp (EVar "lexical") (EVar "path")))) (DoLet false true (PVar "reads") (ELam ((PVar "module")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "module"))) (DoLet false false (PVar "ending") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mark")) (EMatch (EApp (EApp (EVar "stripSuffix") (EVar "ending")) (EVar "mark")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "home"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "segments")))) (EVar "byStem")))))))) (DoExpr (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EDictApp "flatMap") (EApp (EDictApp "flatMap") (EVar "reads"))) (EVar "imports"))) (arm (PCon "None") () (EListLit)))))))) (DoLet false true (PVar "go") (ELam ((PVar "marks")) (EIf (EApp (EMethodRef "isEmpty") (EVar "marks")) (EListLit) (EBlock (DoLet false false (PVar "byStem") (EApp (EVar "byStemOf") (EVar "marks"))) (DoLet false false (PVar "stems") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "moduleStem")) (EVar "marks"))))) (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "marksRead") (EVar "byStem")) (EVar "path")))) (EApp (EVar "keep") (EVar "path"))) (EApp (EVar "admitted") (EVar "path"))))) (EApp (EApp (EFieldAccess (EVar "sources") "srHolding") (EVar "files")) (EVar "stems")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (EVar "marksOf")) (EVar "found"))))))))))) (DoExpr (EApp (EVar "go") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (EVar "marksOf")) (EVar "targets"))))))))
(DTypeSig true "placeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "placeOf" ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "homeOf") (EVar "path")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))
(DTypeSig true "homeOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "homeOf" ((PVar "path")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))
(DTypeSig false "manifestsAbove" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "manifestsAbove" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EBlock (DoLet false true (PVar "go") (ELam ((PVar "above")) (ELam ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/medaka.toml")))) (DoExpr (EBinOp "++" (EIf (EApp (EVar "fileExists") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit)) (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "above"))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "newDirectory" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "newDirectory" ((PVar "since") (PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EListLit (EVar "treeMode") (EVar "gitlinkMode"))) (EVar "since")) (EVar "path"))) (EApp (EApp (EApp (EVar "heldAs") (EVar "fileModes")) (EVar "since")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml")))))))
(DTypeSig false "newEntry" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "newEntry" ((PVar "since") (PVar "at") (PVar "name")) (EBlock (DoLet false false (PVar "sub") (EApp (EApp (EVar "namedFrom") (EVar "at")) (EVar "name"))) (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EMethodRef "sub"))) (ELit (LString ".mdk")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "heldAs") (EVar "fileModes")) (EVar "since")) (EVar "file")))) (EApp (EVar "Some") (EVar "file")) (EIf (EApp (EApp (EVar "newDirectory") (EVar "since")) (EMethodRef "sub")) (EApp (EVar "Some") (EMethodRef "sub")) (EVar "None"))))))
(DTypeSig false "heldAs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "heldAs" ((PVar "modes") (PVar "since") (PVar "path")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "trailOf") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "path")))) (ELit (LString ""))))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "isEntry") (EListLit (EVar "linkMode"))) (EVar "since"))) (EVar "met")) (EApp (EApp (EApp (EVar "isEntry") (EVar "modes")) (EVar "since")) (EVar "target"))))))
(DTypeSig false "isEntry" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "isEntry" ((PVar "modes") (PVar "since") (PVar "path")) (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EApp (EVar "dirAt") (EVar "path"))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "commit")) () (EBlock (DoLet false false (PVar "asked") (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "path"))) (EVar "asked")) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EApp (EDictApp "any") (ELam ((PVar "mode")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mode"))) (ELit (LString " ")))) (EVar "entry")))) (EVar "modes"))) (arm PWild () (EVar "False"))))))))
(DData Private "Since" () ((variant "Since" (ConNamed (field "snHome" (TyCon "String")) (field "snRev" (TyCon "String"))))) ())
(DTypeSig false "revisionAt" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionAt" ((PVar "since") (PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitSays") (EVar "at")) (ELit (LString "--show-toplevel")))) (ELam ((PVar "top")) (EApp (EApp (EVar "revisionIn") (EVar "since")) (EApp (EVar "canonicalOrSelf") (EVar "top"))))))
(DTypeSig false "revisionIn" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "revisionIn" ((PVar "since") (PVar "top")) (EIf (EBinOp "==" (EVar "top") (EFieldAccess (EVar "since") "snHome")) (EApp (EVar "Some") (EFieldAccess (EVar "since") "snRev")) (EMatch (EApp (EApp (EVar "gitSays") (EVar "top")) (ELit (LString "--show-superproject-working-tree"))) (arm (PCon "Some" (PVar "outer")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "outer") (ELit (LString ""))) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "outer")) (EVar "top"))))) (ELet false (PVar "over") (EApp (EVar "canonicalOrSelf") (EVar "outer")) (ELet false (PVar "inOuter") (EApp (EApp (EVar "optionOr") (EVar "top")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "over"))) (ELit (LString "/")))) (EVar "top"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "revisionIn") (EVar "since")) (EVar "over"))) (ELam ((PVar "commit")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "over")) (EListLit (ELit (LString "ls-tree")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EVar "inOuter"))) (arm (PCon "Ok" (PCons (PVar "entry") PWild)) () (EApp (EVar "recordedCommit") (EVar "entry"))) (arm PWild () (EVar "None")))))))) (arm PWild () (EApp (EVar "Some") (ELit (LString "HEAD")))))))
(DTypeSig false "recordedCommit" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "recordedCommit" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "option") (EVar "entry")) (EVar "fst")) (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")))) (arm (PList (PVar "mode") PWild (PVar "commit")) ((GBool (EBinOp "==" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EVar "commit"))) (arm PWild () (EVar "None"))))
(DTypeSig false "manifestsReaching" (TyFun (TyCon "String") (TyFun (TyCon "Since") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "manifestsReaching" ((PVar "dir") (PVar "since") (PVar "manifests") (PVar "places") (PVar "steps") (PVar "packages")) (EBlock (DoLet false false (PVar "here") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (DoLet false false (PVar "quiet") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "places")) (EApp (EMethodRef "isEmpty") (EVar "packages")))) (DoLet false true (PVar "from") (ELam ((PVar "base")) (ELam ((PVar "path")) (EApp (EVar "normalize") (EApp (EApp (EVar "fromDirectory") (EVar "base")) (EVar "path")))))) (DoLet false true (PVar "spellings") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))) (DoExpr (EListLit (EApp (EVar "normalize") (EVar "written")) (EApp (EVar "resolvedPath") (EVar "written"))))))) (DoLet false false (PVar "within") (EApp (EApp (EDictApp "flatMap") (EVar "spellings")) (EVar "places"))) (DoLet false false (PVar "exactly") (EApp (EApp (EDictApp "flatMap") (EVar "spellings")) (EVar "packages"))) (DoLet false true (PVar "names") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EApp (EApp (EDictApp "any") (ELam ((PVar "spelled")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "spelled")))) (EVar "exactly")) (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "spelled")))) (EVar "within"))))) (EApp (EVar "spellings") (EVar "path")))))) (DoLet false false (PVar "marked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "step")) (EBlock (DoLet false false (PVar "above") (EApp (EVar "resolvedPath") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EApp (EVar "dirAt") (EVar "step"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "step")))) (ELit (LString "")))) (EVar "step")) (EVar "marked")))))) (EVar "steps"))) (DoLet false false (PVar "wayOf") (EApp (EVar "remembered") (ELam ((PVar "path")) (EIf (EApp (EMethodRef "isEmpty") (EVar "steps")) (EVar "None") (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "at")) (EApp (EApp (EVar "hmGet") (EVar "at")) (EVar "marked")))) (EApp (EVar "stepsTo") (EApp (EApp (EVar "fromDirectory") (EVar "here")) (EVar "path"))))))))) (DoLet false true (PVar "writes") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "from") (EVar "here")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoLet false false (PVar "quoted") (EMatch (EApp (EVar "readFile") (EVar "manifest")) (arm (PCon "Ok" (PVar "text")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EVar "quotedTexts") (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit)))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EVar "quiet")) (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "dep")) (EApp (EVar "names") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))) (EApp (EApp (EDictApp "any") (ELam ((PVar "text")) (EApp (EVar "names") (EApp (EApp (EVar "fromDirectory") (EVar "home")) (EVar "text"))))) (EVar "quoted")))))))) (DoLet false false (PVar "resolved") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "depsOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "declared") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "called") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "everyName") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "clashed") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "visit") (ELam ((PVar "package")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "package")) (EVar "resolved")) (arm (PCon "Some" (PVar "real")) () (EVar "real")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "package")) (EVar "real")) (EVar "resolved"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "names") (EVar "package")) (EApp (EVar "isSome") (EApp (EVar "wayOf") (EVar "package")))) (EApp (EApp (EVar "$setRef") (EVar "found")) (EBinOp "::" (EVar "real") (EUnOp "!" (EVar "found")))) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EListLit)) (EVar "depsOf"))) (DoLet false false (PVar "lines") (EApp (EVar "readDeps") (EVar "package"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines"))) (EVar "declared"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "name")) (EVar "called"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "name")) (ELit LUnit)) (EVar "called"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "everyName")) (EBinOp "::" (EVar "name") (EUnOp "!" (EVar "everyName")))))) (ELit LUnit)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "newEntry") (EVar "since")) (EVar "package"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "lines"))) (arm (PCons (PVar "entry") PWild) () (EApp (EApp (EVar "$setRef") (EVar "clashed")) (EBinOp "::" (ETuple (EVar "real") (EVar "entry")) (EUnOp "!" (EVar "clashed"))))) (arm (PList) () (ELit LUnit)))) (DoLet false false (PVar "deps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "dep")) (EApp (EVar "visit") (EApp (EVar "snd") (EVar "dep"))))) (EVar "lines"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "deps")) (EVar "depsOf"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "dep")) (EApp (EApp (EApp (EVar "hmSet") (EVar "dep")) (EBinOp "::" (EVar "real") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "readers"))))) (EVar "readers")))) (EVar "deps")))) (ELit LUnit))) (DoExpr (EVar "real"))))))) (DoLet false false (PVar "leading") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spread") (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "leading"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "leading"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "spread")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit)))) (DoLet false false (PVar "clashOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "spreadClash") (ELam ((PVar "entry")) (ELam ((PVar "real")) (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "clashOf"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EVar "entry")) (EVar "clashOf"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "spreadClash") (EVar "entry"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "readers")))))) (ELit LUnit))))) (DoLet false true (PVar "namesFrom") (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "go") (ELam ((PVar "real")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "met"))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "met"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "declared"))) (EApp (EApp (EDictApp "flatMap") (EVar "go")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "depsOf")))))))))) (DoExpr (EApp (EVar "go") (EVar "home")))))) (DoLet false true (PVar "clashText") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString " has the name of a dependency, and the commit "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "since") "snRev"))) (ELit (LString " does not hold it"))))) (DoLet false false (PVar "written") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "filter") (EVar "writes")) (EVar "manifests")))) (DoLet false false (PVar "asked") (EApp (EVar "unique") (EBinOp "++" (EVar "manifests") (EApp (EVar "manifestsAbove") (EVar "dir"))))) (DoLet false false (PVar "homes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (EApp (EVar "visit") (EApp (EVar "dirAt") (EVar "manifest")))))) (EVar "asked"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "spread")) (EUnOp "!" (EVar "found")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "pair")) (EApp (EApp (EVar "spreadClash") (EApp (EVar "snd") (EVar "pair"))) (EApp (EVar "fst") (EVar "pair"))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "clashed"))))) (DoLet false true (PVar "leads") (ELam ((PVar "home")) (EApp (EApp (EDictApp "any") (ELam ((PVar "dep")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "dep")) (EVar "leading"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))))) (DoLet false true (PVar "rootClash") (ELam ((PVar "manifest")) (ELam ((PVar "home")) (EBlock (DoLet false false (PVar "fresh") (EIf (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "depsOf")))) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (ETuple (EVar "name") (EVar "entry")))) (EApp (EApp (EApp (EVar "newEntry") (EVar "since")) (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "name"))))) (EUnOp "!" (EVar "everyName"))))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "None")) (arm (PVar "hits") () (EBlock (DoLet false false (PVar "reached") (EApp (EVar "namesFrom") (EVar "home"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "hit")) (EApp (EVar "clashText") (EApp (EVar "snd") (EVar "hit"))))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "hit")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "fst") (EVar "hit"))))) (EVar "reached")))) (EVar "hits"))))))))))))) (DoLet false true (PVar "why") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "manifest") (PVar "home")) (EVar "entry")) (DoLet false false (PVar "way") (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "dep")) (EApp (EVar "wayOf") (EApp (EVar "snd") (EVar "dep"))))) (EApp (EVar "readDeps") (EApp (EVar "dirAt") (EVar "manifest")))))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "written"))) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "it writes a path named above or the directory of a changed manifest")))) (EMatch (EVar "way") (arm (PCon "Some" (PVar "step")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "the path of a dependency of it goes through ")) (EApp (EVar "$core.display") (EVar "step"))) (ELit (LString ", which is gone or stands for something else")))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "hmGet") (EVar "home")) (EVar "clashOf")) (arm (PCon "Some" (PVar "shadow")) () (EApp (EVar "Some") (ETuple (EVar "manifest") (EApp (EVar "clashText") (EVar "shadow"))))) (arm (PCon "None") () (EIf (EApp (EVar "leads") (EVar "home")) (EApp (EVar "Some") (ETuple (EVar "manifest") (ELit (LString "its dependencies lead to a path named above or to the package of a changed manifest")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "manifest") (EVar "text")))) (EApp (EApp (EVar "rootClash") (EVar "manifest")) (EVar "home"))))))))))))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "why")) (EVar "homes")))))
(DTypeSig false "withThoseIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withThoseIn" ((PVar "reaching") (PVar "manifests")) (EBlock (DoLet false false (PVar "inside") (EApp (EVar "setOf") (EVar "manifests"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "manifest") PWild)) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "manifest")) (EVar "inside"))))) (EVar "reaching")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "manifest")) (ETuple (EVar "manifest") (ELit (LString "it is in a git repository of its own that differs"))))) (EVar "manifests"))))))
(DTypeSig false "isIgnored" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isIgnored" ((PVar "manifest")) (EMatch (EApp (EApp (EVar "gitNames") (EApp (EVar "dirAt") (EVar "manifest"))) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")))) (arm (PCon "Ok" (PCons PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "resolvedPath" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "resolvedPath" ((PVar "path")) (EIf (EBinOp "||" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isDirectory") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EVar "path")) (EMatch (ETuple (EApp (EVar "dirOf") (EVar "path")) (EApp (EVar "baseOf") (EVar "path"))) (arm (PTuple (PLit (LString "")) PWild) () (EVar "path")) (arm (PTuple (PVar "above") (PVar "name")) ((GBool (EBinOp "/=" (EVar "above") (EVar "path")))) (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "resolvedPath") (EVar "above")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (arm PWild () (EVar "path")))))
(DTypeSig false "quotedTexts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "quotedTexts" ((PVar "text")) (ELetGroup ((lgb "everyOther" (clause ((PCons (PVar "inside") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "inside") (EApp (EVar "everyOther") (EVar "rest")))) (clause ((PList (PVar "inside"))) (EListLit (EVar "inside"))) (clause ((PList)) (EListLit)))) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "\""))) (EVar "text"))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chReached" (EListLit)) (fa "chAdded" (EListLit)) (fa "chFreed" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chUnseen" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chAbsent" (EListLit)) (fa "chTurned" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)) (fa "chSearched" (EVar "None")) (fa "chElsewhere" (EListLit)))))
(DTypeSig false "linksReaching" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "linksReaching" (PWild (PList)) (EListLit))
(DFunDef false "linksReaching" ((PList) PWild) (EListLit))
(DFunDef false "linksReaching" ((PVar "changed") (PVar "links")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EListLit (EApp (EVar "normalize") (EVar "path")) (EApp (EVar "realOrWritten") (EVar "path"))))) (EVar "changed"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reachedBy") (EVar "marks"))) (EVar "links")))))
(DTypeSig false "linksUnseen" (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "linksUnseen" (PWild PWild (PList)) (EListLit))
(DFunDef false "linksUnseen" ((PVar "above") (PVar "listing") (PVar "links")) (EBlock (DoLet false false (PVar "trails") (EApp (EApp (EMethodRef "map") (ELam ((PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "linkTrail") (EVar "link"))) (DoExpr (ETuple (EVar "link") (EBinOp "::" (EVar "target") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EApp (EVar "placeOf") (EVar "link"))))) (EVar "met")))))))) (EVar "links"))) (DoLet false false (PVar "inner") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "canonicalOrSelf") (EVar "fst"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EFieldAccess (EVar "listing") "lsRepos")))) (DoLet false false (PVar "absent") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EFieldAccess (EVar "listing") "lsAbsent"))) (DoLet false true (PVar "holderOf") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "above")) (EApp (EVar "last") (EApp (EApp (EVar "sortOn") (EVar "stringLength")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "repo")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/")))) (EVar "path")))) (EVar "inner"))))))) (DoLet false false (PVar "held") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "mark")) (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "mark")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "repo")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/")))) (EVar "mark")))) (EVar "absent")))) (EBlock (DoLet false false (PVar "repo") (EApp (EVar "holderOf") (EVar "mark"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "repo")) (EBinOp "::" (EVar "mark") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "repo")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))) (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "trails")))))) (DoLet false false (PVar "isIgnoredPath") (EApp (EVar "setOf") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "repo") (PVar "paths"))) (EApp (EApp (EVar "ignoredAmong") (EVar "repo")) (EVar "paths")))) (EApp (EVar "H.entries") (EVar "held"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "marks"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "isIgnoredPath"))))) (EVar "marks")))) (EVar "trails"))))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "mostHops" (TyCon "Int"))
(DFunDef false "mostHops" () (ELit (LInt 40)))
(DTypeSig false "trailOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "trailOf" ((PVar "path")) (EBlock (DoLet false false (PTuple (PVar "steps") (PVar "target")) (EApp (EVar "walkTo") (EVar "path"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EVar "steps")) (EVar "target")))))
(DTypeSig false "stepsTo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stepsTo" ((PVar "path")) (EApp (EVar "fst") (EApp (EVar "walkTo") (EVar "path"))))
(DTypeSig false "linkTrail" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "linkTrail" ((PVar "link")) (EApp (EVar "trailOf") (EApp (EVar "placeOf") (EVar "link"))))
(DTypeSig false "walkTo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "walkTo" ((PVar "path")) (ELetGroup ((lgb "walk" (clause (PWild (PVar "met") (PVar "done") (PList)) (ETuple (EVar "met") (EIf (EBinOp "==" (EVar "done") (ELit (LString ""))) (ELit (LString "/")) (EVar "done")))) (clause ((PVar "hops") (PVar "met") (PVar "done") (PCons (PVar "segment") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "segment") (ELit (LString ""))) (EBinOp "==" (EVar "segment") (ELit (LString ".")))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EVar "done")) (EVar "rest")) (EIf (EBinOp "==" (EVar "segment") (ELit (LString ".."))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EVar "met")) (EApp (EVar "parentOf") (EVar "done"))) (EVar "rest")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "done"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "segment"))) (ELit (LString "")))) (DoExpr (EMatch (ETuple (EBinOp ">" (EVar "hops") (ELit (LInt 0))) (EApp (EVar "readLink") (EVar "next"))) (arm (PTuple (PCon "True") (PCon "Ok" (PVar "text"))) () (EApp (EApp (EApp (EApp (EVar "walk") (EBinOp "-" (EVar "hops") (ELit (LInt 1)))) (EBinOp "::" (EVar "next") (EVar "met"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")) (ELit (LString "")) (EVar "done"))) (EBinOp "++" (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "text")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "walk") (EVar "hops")) (EBinOp "::" (EVar "next") (EVar "met"))) (EVar "next")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "parentOf" (clause ((PVar "done")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "done"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "/"))) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments")))))))) (EApp (EApp (EApp (EApp (EVar "walk") (EVar "mostHops")) (EListLit)) (ELit (LString ""))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path")))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PTuple (PVar "met") (PVar "target")) (EApp (EVar "linkTrail") (EVar "link"))) (DoLet false false (PVar "marks") (EBinOp "::" (EVar "target") (EVar "met"))) (DoLet false false (PVar "through") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "mark")) (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "mark")) (EVar "path")) (EApp (EApp (EVar "isUnder") (EVar "path")) (EVar "mark"))))) (EVar "marks")) (EListLit (EVar "link")) (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "gitSays") (EVar "dir")) (ELit (LString "--show-cdup"))) (arm (PCon "Some" (PVar "up")) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "up"))))) (arm (PCon "None") () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EIf (EApp (EVar "isIgnored") (EVar "manifest")) (EListLit (EVar "manifest")) (EListLit))) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "editedInPlace" (TyFun (TyCon "Since") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "editedInPlace" ((PVar "since") (PVar "path")) (EBlock (DoLet false false (PVar "at") (EApp (EVar "dirAt") (EVar "path"))) (DoLet false false (PVar "now") (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "status")) (ELit (LString "--porcelain")) (ELit (LString "-z")) (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (DoLet false false (PVar "sinceThen") (EMatch (EApp (EApp (EVar "revisionAt") (EVar "since")) (EVar "at")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "gitNames") (EVar "at")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "-z")) (EVar "commit") (ELit (LString "--")) (EApp (EVar "baseOf") (EVar "path"))))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the commit does not record the repository")))))) (DoExpr (EMatch (ETuple (EVar "now") (EVar "sinceThen")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EVar "False")) (arm PWild () (EVar "True"))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdIncomplete" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String"))) (field "cdUnread" (TyApp (TyCon "List") (TyCon "String"))) (field "cdReaders" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig false "outsideLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "outsideLine" ((PVar "link")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository, so the files behind it were not looked at."))))
(DData Public "Budget" () ((variant "Budget" (ConNamed (field "bgStarted" (TyCon "Float")) (field "bgSeconds" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "budgetOf" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyCon "Budget"))))
(DFunDef false "budgetOf" ((PVar "seconds")) (ERecordCreate "Budget" ((fa "bgStarted" (EApp (EVar "monotonicSec") (ELit LUnit))) (fa "bgSeconds" (EVar "seconds")))))
(DTypeSig true "hasTime" (TyFun (TyCon "Budget") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "hasTime" ((PVar "budget")) (EMatch (EFieldAccess (EVar "budget") "bgSeconds") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EFieldAccess (EVar "budget") "bgStarted")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Int") (TyFun (TyCon "Budget") (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "budget") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EApp (EVar "hasTime") (EVar "budget")))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "changedFile") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "changedFile")) (EVar "files"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PTuple (PVar "dotImporters") (PVar "importers")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "isDotted") (EIf (EApp (EVar "outsideProjects") (EVar "file")) (EVar "dir") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))) (EVar "file")))) (EFieldAccess (EVar "change") "chImporters"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "changedFile")) (EVar "importers"))) (DoLet false false (PTuple (PVar "dotBare") (PVar "dotOwned")) (EApp (EApp (EVar "partition") (EVar "outsideProjects")) (EVar "dotImporters"))) (DoLet false false (PTuple (PVar "found") (PVar "unread")) (EMatch (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EVar "dotBare")) (arm (PList) () (ETuple (EListLit) (EListLit))) (arm (PVar "standing") () (EMatch (EApp (EVar "sourcesIn") (EVar "dir")) (arm (PCon "Ok" (PVar "sources")) () (ETuple (EApp (EApp (EApp (EApp (EVar "readersOf") (EVar "outsideProjects")) (EFieldAccess (EVar "sources") "srFiles")) (EVar "sources")) (EVar "standing")) (EApp (EApp (EMethodRef "map") (EVar "outsideLine")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "sources") "srOutside"))))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files with no manifest above them that read a changed file were not looked for.")))))))))) (DoLet false false (PTuple (PVar "dotReaders") (PVar "readers")) (EApp (EApp (EVar "partition") (EApp (EVar "isDotted") (EVar "dir"))) (EVar "found"))) (DoLet false false (PVar "readerLines") (EBinOp "++" (EVar "unread") (EMatch (EApp (EMethodRef "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 file with no manifest above it reads a changed file through its imports.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them read a changed file through their imports.")))))))) (DoLet false false (PVar "isUnseen") (EApp (EVar "setOf") (EFieldAccess (EVar "change") "chUnseen"))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "link")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "link")) (EVar "isUnseen"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link to what git ignores, so whether that differs is not known, and it is taken as changed."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs.")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside"))))) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EMethodRef "map") (EVar "outsideLine")) (EFieldAccess (EVar "change") "chOutside"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file git lists in it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a submodule that is not checked out."))))) (EFieldAccess (EVar "change") "chAbsent"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is a directory now, and was not one."))))) (EFieldAccess (EVar "change") "chTurned"))) (EApp (EVar "reachedLines") (EFieldAccess (EVar "change") "chReached")))) (DoLet false false (PVar "searched") (EMatch (EFieldAccess (EVar "change") "chSearched") (arm (PCon "Some" (PVar "project")) () (EBinOp "++" (EBinOp "++" (ELit (LString "in the project at ")) (EApp (EVar "$core.display") (EVar "project"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "under the working directory"))))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EMethodRef "length") (EVar "importers"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EIf (EApp (EMethodRef "isEmpty") (EVar "dotImporters")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " writes an import that could have read "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString ".")))) (EListLit))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file ")) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files "))) (EApp (EVar "$core.display") (EVar "searched"))) (ELit (LString " whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false true (PVar "holds") (ELam ((PVar "held")) (ELam ((PVar "file")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "isUnder") (EVar "held")) (EVar "file")) (EBinOp "==" (EVar "held") (ELit (LString ".")))) (EBinOp "==" (EVar "held") (ELit (LString "..")))) (EApp (EApp (EVar "endsWith") (ELit (LString "/.."))) (EVar "held")))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "wholes") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed"))) (EApp (EApp (EVar "$setRef") (EVar "wholes")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "wholes")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EIf (EBinOp "&&" (EApp (EApp (EVar "holds") (EApp (EVar "dirAt") (EVar "manifest"))) (EVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chFreed"))))))) (EVar "manifests"))) (DoLet false false (PVar "unlistedLines") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "dotsIn") (EApp (EVar "remembered") (ELam ((PVar "root")) (EMatch (EApp (EVar "sourcesIn") (EVar "root")) (arm (PCon "Ok" (PVar "sources")) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "sources") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EApp (EVar "isDottedName") (EVar "root")) (EVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EVar "real"))))) (EFieldAccess (EVar "sources") "srFiles"))))))) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "why") (EVar "notInRepository")) (EApp (EApp (EVar "$setRef") (EVar "unlistedLines")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the files of the project at "))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString " in a directory whose name starts with a dot were not looked for."))) (EUnOp "!" (EVar "unlistedLines")))) (ELit LUnit))) (DoExpr (EVar "None")))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EDictApp "each") (EApp (EVar "changedIn") (EVar "root"))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "isDotted") (EVar "root"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "snd")) (EApp (EVar "dotsIn") (EVar "root"))))))) (EApp (EVar "reverse") (EUnOp "!" (EVar "wholes"))))) (DoLet false false (PVar "taken") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "reached")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EApp (EVar "fst") (EVar "reached")))))) (EApp (EVar "snd") (EVar "reached"))) (EVar "taken")))) (EFieldAccess (EVar "change") "chReached"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "goneRoots") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EApp (EVar "isProject") (EVar "stdlibDir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "path"))))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chTurned")) (EFieldAccess (EVar "change") "chLinks"))))))) (DoLet false false (PVar "reached") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "reached")))) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots")))) (DoLet false false (PTuple (PVar "below") (PVar "belowLines")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "changedRoots")) (EApp (EMethodRef "isEmpty") (EVar "goneRoots"))) (EApp (EMethodRef "isEmpty") (EVar "dotOwned"))) (ETuple (EListLit) (EListLit)) (EMatch (EApp (EVar "listingOf") (EVar "dir")) (arm (PCon "Ok" (PVar "listing")) () (ETuple (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EApp (EVar "unique") (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EApp (EVar "listedPaths") (EVar "listing"))))) (EListLit))) (arm (PCon "Err" (PVar "why")) () (ETuple (EListLit) (EIf (EBinOp "==" (EVar "why") (EVar "notInRepository")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so the projects under the working directory that depend on a changed one were not looked for.")))))))))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "reaching") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "partial") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "place") (PVar "bounded"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "reached")) (arm (PList) () (ELit LUnit)) (arm PWild ((GBool (EBinOp "&&" (EVar "bounded") (EApp (EVar "not") (EApp (EVar "mayStart") (ELit LUnit)))))) (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "late"))))) (arm (PVar "packages") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reaching")) (EBinOp "::" (ETuple (EVar "home") (EVar "packages")) (EUnOp "!" (EVar "reaching"))))) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (EIf (EApp (EVar "not") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString " reads "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EVar "packages")))) (ELit (LString " and has more files and directories than one call reads, so its files that import the package were not all read, and none was checked.")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "partial")) (EBinOp "::" (EVar "line") (EUnOp "!" (EVar "partial")))))) (ELit LUnit))) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "False")))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EMethodRef "map") (EVar "dirAbove")) (EBinOp "++" (EVar "changedRoots") (EVar "goneRoots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "place")) (ETuple (EVar "place") (EVar "True")))) (EVar "below"))))) (DoLet false false (PVar "lateLines") (EMatch (EApp (EVar "reverse") (EUnOp "!" (EVar "late"))) (arm (PList) () (EListLit)) (arm (PVar "homes") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these projects depend on a package the change reaches and were NOT read, so their files that import it were not checked, the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "budget") "bgSeconds"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "homes"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "homes")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "homes")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "partRoots") (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots"))))) (DoLet false false (PVar "parts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "root")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "reading") (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around")))) (DoLet false false (PVar "extent") (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EVar "InPart") (EApp (EApp (EApp (EVar "option") (EVar "ManifestDiffers")) (EVar "TakenAsChanged")) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "taken"))))) (DoLet false false (PVar "part") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "partCheck") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "mayStart")) (EVar "root")) (EVar "reading")) (EVar "extent")) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots")))))) (DoExpr (ETuple (EVar "real") (EVar "reading") (EVar "extent") (EVar "part")))))) (EVar "partRoots"))) (DoLet false false (PVar "reachedIn") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "packagesOf") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "dotRoots") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "reaches") (ELam ((PVar "root")) (ELam ((PVar "targets")) (ELam ((PVar "packages")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "governed"))) (EBlock (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn"))) (EApp (EApp (EVar "$setRef") (EVar "dotRoots")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "dotRoots")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "++" (EVar "targets") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn"))))) (EVar "reachedIn"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (EBinOp "++" (EVar "packages") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "packagesOf"))))) (EVar "packagesOf")))) (ELit LUnit)))))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "root") (PTuple PWild PWild PWild (PVar "part")))) (EApp (EApp (EApp (EVar "reaches") (EVar "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "part") "pkHeld") (EFieldAccess (EVar "part") "pkOutside")) (EFieldAccess (EVar "part") "pkImporting")) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skDependents"))) (EListLit)))) (EApp (EApp (EVar "zip") (EVar "partRoots")) (EVar "parts")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EApp (EApp (EApp (EVar "reaches") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (EListLit (EVar "file"))) (EListLit)))) (EVar "dotOwned"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "home") (PVar "packages"))) (EApp (EApp (EApp (EVar "reaches") (EVar "home")) (EListLit)) (EVar "packages")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "reaching"))))) (DoLet false true (PVar "dotReadersIn") (ELam ((PVar "root")) (EMatch (EApp (EVar "dotsIn") (EVar "root")) (arm (POr (PCon "None") (PCon "Some" (PTuple PWild (PList)))) () (EListLit)) (arm (PCon "Some" (PTuple (PVar "sources") (PVar "dots"))) () (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoLet false false (PVar "packages") (EApp (EVar "setOf") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "packagesOf"))))) (DoLet false true (PVar "importsPackage") (ELam ((PVar "path")) (EMatch (EApp (EFieldAccess (EVar "sources") "srImports") (EVar "path")) (arm (PCon "Some" (PVar "imports")) () (EApp (EApp (EDictApp "any") (EApp (EDictApp "any") (ELam ((PVar "m")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "firstSegment") (EVar "m"))) (EVar "packages")))))) (EVar "imports"))) (arm (PCon "None") () (EVar "False"))))) (DoLet false false (PVar "seeds") (EIf (EBinOp "==" (EApp (EVar "H.size") (EVar "packages")) (ELit (LInt 0))) (EListLit) (EApp (EApp (EMethodRef "filter") (EVar "importsPackage")) (EVar "dots")))) (DoLet false false (PVar "targets") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "reachedIn")))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "isDotted") (EVar "root"))) (EBinOp "++" (EVar "seeds") (EApp (EApp (EApp (EApp (EVar "readersOf") (ELam (PWild) (EVar "True"))) (EVar "dots")) (EVar "sources")) (EBinOp "++" (EVar "targets") (EVar "seeds"))))))))))) (DoLet false false (PVar "met") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "unlisted") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "met"))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "listed")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "place")) (EVar "standing")))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "place")) (ELit LUnit)) (EVar "met"))) (DoExpr (EVar "True")))))))) (DoLet false false (PVar "dotted") (EApp (EApp (EMethodRef "filter") (EVar "unlisted")) (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "dotOwned") (EApp (EApp (EDictApp "flatMap") (EVar "dotReadersIn")) (EApp (EVar "reverse") (EUnOp "!" (EVar "dotRoots"))))))))) (DoLet false false (PVar "dottedBare") (EApp (EApp (EMethodRef "filter") (EVar "unlisted")) (EBinOp "++" (EVar "dotBare") (EVar "dotReaders")))) (DoLet false false (PVar "dottedLines") (EMatch (EBinOp "++" (EVar "dotted") (EVar "dottedBare")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "In a directory whose name starts with a dot, where no dependent is looked for, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "files"))) (ELit (LString "file"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 1))) (ELit (LString "writes")) (ELit (LString "write"))))) (ELit (LString " an import that names what the change reaches: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "files")) (EVar "mostNamed")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (EVar "mostNamed"))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))))) (DoLet false false (PVar "tellers") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "errorsOf") (ELam ((PVar "part")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EFieldAccess (EVar "part") "pkScope") "skFindings")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EFieldAccess (EVar "f") "fdFile"))) (EVar "real")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "real")) (EVar "tellers")) (ELit LUnit)))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "real") PWild PWild (PVar "part"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "mark") (EApp (EVar "errorMark") (EVar "f"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "mark")) (EVar "tellers"))) (EApp (EApp (EApp (EVar "hmSet") (EVar "mark")) (EVar "real")) (EVar "tellers")) (ELit LUnit)))))) (EApp (EVar "errorsOf") (EVar "part"))))) (EVar "parts"))) (DoLet false false (PVar "apart") (EApp (EVar "setOf") (EApp (EApp (EMethodRef "map") (EVar "placeOf")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild PWild PWild (PVar "part"))) (EFieldAccess (EVar "part") "pkOutside"))) (EVar "parts"))))) (DoLet false false (PVar "reports") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "real") (PVar "reading") (PVar "extent") (PVar "part"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "toolchain")) (EFieldAccess (EVar "budget") "bgSeconds")) (EVar "reading")) (EVar "extent")) (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EBinOp "/=" (EApp (EApp (EVar "hmGet") (EApp (EVar "errorMark") (EVar "f"))) (EVar "tellers")) (EApp (EVar "Some") (EVar "real")))))) (ELam ((PVar "file")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "file"))) (EVar "apart"))))) (EVar "part")))) (EVar "parts"))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EMethodRef "length") (EVar "reports")) (ELit (LInt 1)))) (DoLet false false (PVar "before") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EVar "dottedLines")) (EVar "belowLines")) (EApp (EVar "reverse") (EUnOp "!" (EVar "unlistedLines")))) (EApp (EVar "reverse") (EUnOp "!" (EVar "partial")))) (EVar "lateLines"))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EVar "before") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdIncomplete" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "incompleteIn") (EVar "None"))) (EApp (EApp (EMethodRef "filterMap") (EVar "incompleteText")) (EVar "before"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EMethodRef "map") (EApp (EVar "incompleteIn") (EIf (EVar "several") (EApp (EVar "Some") (EFieldAccess (EVar "r") "prRoot")) (EVar "None")))) (EApp (EApp (EMethodRef "filterMap") (EVar "incompleteText")) (EFieldAccess (EVar "r") "prLines"))))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))) (fa "cdUnread" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")) (EVar "dotted"))) (fa "cdReaders" (EBinOp "++" (EBinOp "++" (EVar "readers") (EVar "dotted")) (EVar "dottedBare"))))))))
(DTypeSig false "incompleteText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "incompleteText" () (EApp (EVar "stripPrefix") (ELit (LString "INCOMPLETE: "))))
(DTypeSig false "incompleteIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "incompleteIn" ((PCon "None") (PVar "said")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))
(DFunDef false "incompleteIn" ((PCon "Some" (PVar "root")) (PVar "said")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: in ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))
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
(DTypeSig false "projectReport" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Reading") (TyFun (TyCon "Whole") (TyFun (TyFun (TyCon "Finding") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "PartCheck") (TyEffect ("IO") None (TyCon "ProjectReport"))))))))))
(DFunDef false "projectReport" ((PVar "toolchain") (PVar "within") (PVar "reading") (PVar "extent") (PVar "toldElsewhere") (PVar "typedApart") (PVar "part")) (EBlock (DoLet false false (PVar "manifestChanged") (EApp (EVar "isWhole") (EVar "extent"))) (DoLet false false (PVar "asWhole") (EMatch (EVar "extent") (arm (PCon "TakenAsChanged" PWild) () (ELit (LString "taken as changed"))) (arm PWild () (ELit (LString "whose `medaka.toml` changed"))))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "snap") (EFieldAccess (EVar "part") "pkSnap")) (DoLet false false (PVar "held") (EFieldAccess (EVar "part") "pkHeld")) (DoLet false false (PVar "outside") (EFieldAccess (EVar "part") "pkOutside")) (DoLet false false (PVar "underManifest") (EFieldAccess (EVar "part") "pkUnder")) (DoLet false false (PVar "importing") (EFieldAccess (EVar "part") "pkImporting")) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scope") (EFieldAccess (EVar "part") "pkScope")) (DoLet false false (PVar "repeated") (EApp (EApp (EMethodRef "filter") (EVar "toldElsewhere")) (EFieldAccess (EVar "scope") "skFindings"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scope") ((fa "skFindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EVar "toldElsewhere") (EVar "f"))))) (EFieldAccess (EVar "scope") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "untyped") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "typedApart") (EVar "path"))))) (EFieldAccess (EVar "check") "skUntyped"))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EMethodRef "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EMethodRef "length") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 other file of the project, ")) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, "))) (EApp (EVar "$core.display") (EVar "asWhole"))) (ELit (LString ""))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false true (PVar "startsProgram") (ELam ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))))) (DoLet false false (PVar "elsewhere") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "path") (PVar "at"))) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "at")))) (EApp (EVar "startsProgram") (EVar "at"))))) (EApp (EVar "secondPaths") (EVar "snap"))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoLet false false (PVar "whole") (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvWhole")) (DoLet false false (PVar "partial") (EIf (EVar "whole") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " has more files and directories than one call reads, so some of its files were not read: a file that was not read is not checked as one that depends on the change, and whether it does is not known.")))))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these paths are links to a file of the project that starts a program, and the program as it starts at the link, which reads its imports from the link's directory, was NOT checked"))) (EVar "elsewhere"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EMatch (EApp (EVar "mistakes") (EVar "repeated")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "error"))))) (ELit (LString " in a file of another project "))) (EApp (EVar "$core.display") (EApp (EVar "isOrAre") (EVar "n")))) (ELit (LString " told under the project that tells "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EVar "n")))) (ELit (LString ", and not counted here."))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EVar "untyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EMatch (EVar "extent") (arm (PCon "InPart") () (EListLit)) (arm (PCon "ManifestDiffers") () (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "TakenAsChanged" (PVar "why")) () (EListLit (ETuple (ELit (LString "takenAsChanged")) (EApp (EVar "JString") (EVar "why"))))))) (EIf (EVar "whole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EVar "untyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EMethodRef "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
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
