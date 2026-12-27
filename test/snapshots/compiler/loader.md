# META
source_lines=3928
stages=DESUGAR,MARK
# SOURCE
-- Parse a root .mdk file's transitive imports and return
-- them in dependency-first (topological) order.
--
-- Simplifications vs the reference (sufficient for the flat, single-root compiler
-- tree; noted so they're not mistaken for completeness):
--   * Nested module paths ARE supported: a dotted module ID `a.b` maps to the
--     nested file `<root>/a/b.mdk`, and a file path's module ID replaces `/`→`.`
--     (mirrors loader.ml file_of_module_id / module_id_of_path).  Flat bare names
--     (no `.` / no nested `/`) round-trip unchanged.
--   * No LSP buffer-override `read`, no multi-root AmbiguousModule check.
--   * Cycles ARE detected (an in-progress stack) and reported as an Err.

import support.stage_count.{stageBump}
import support.content_digest.{sha256Hex}
import support.path.{
  hostTextAt, dirOf, baseOf, relativeBetween, stripMdk, canonicalOrSelf,
  joinPath, RealPaths, newRealPaths, realPathIn
}
import fs.{errCode}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
  omFromPairs,
}
import frontend.ast.{
  Decl(..),
  bareDecl,
  UsePath(..),
  Loc,
  ModuleHome(..),
  ModuleId(..),
  SiblingPair(..),
  moduleKey,
}
import frontend.parser.{
  ParseError,
  parseResult,
  parseLocated,
  parseLocatedResult,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
}
import frontend.visibility.{useModId}
import frontend.resolve.{TrustClass(..), TrustClasses(..), nearestAmong}
import support.diag_codes.{DiagCode(..)}
import driver.package_graph.{
  DepLine(..),
  DepSource(..),
  FormFault(..),
  ImportTarget(..),
  PackageCtx,
  PackageError(..),
  PackageGraph,
  realPathsOf,
  ShadowKind(..),
  ShadowOwner(..),
  Shadowed(..),
  Unnamed(..),
  Unread(..),
  GraphReading,
  contextOf,
  declaredContext,
  declaredNamesOf,
  entryDirOf,
  entryDirOfRoots,
  faultManifests,
  findManifestDir,
  inDependency,
  isName,
  judgePackageGraphBy,
  packageCacheRoot,
  readDepLines,
  readPackageName,
  resolveImport,
  rootName,
  rootOverrides,
  rootPackageDir,
  shadowedBy,
}
import string as Str
import list.{drop, dropEnd, head, last, sortOn, take}
import support.manifest.{
  ManifestLine(..),
  Opener(..),
  codePointText,
  controlsEscaped,
  manifestThere,
  readManifestAt,
}
import driver.manifest_keys.{
  KeyFault(..),
  allowsInternalOf,
  keyFaultText,
  lintInternalOf,
  siteRootOf,
}
import support.util.{
  anyList,
  contains,
  orElseOpt,
  reverseL,
  startsWith,
  endsWith,
  joinDot,
  joinWith,
  lookupAssoc,
  sortUniqS,
  testFileSuffix,
}

-- ── small list helpers (no stdlib import — compiler is single-root) ──

lastOr : a -> List a -> a
lastOr d [] = d
lastOr _ [x] = x
lastOr d (_ :: xs) = lastOr d xs

-- split a String on a single-char separator (mirrors String.split_on_char).
-- Always returns ≥1 segment; empty input → [""].  No-sep input → [s].
splitOnChar : String -> String -> List String
splitOnChar sep s = Str.split sep s

-- join segments with "/" (mirrors String.concat "/")
joinSlash : List String -> String
joinSlash [] = ""
joinSlash [x] = x
joinSlash (x :: xs) = stringConcat [x, "/", joinSlash xs]

-- replace every "/" with "." in a path (mirrors loader.ml module_id_of_path's
-- `String.map (fun c -> if c = '/' then '.' else c)`)
slashToDot : String -> String
slashToDot s = joinDot (splitOnChar "/" s)

-- ── path / module-id utilities ──

dropPrefix : Int -> String -> String
dropPrefix k s = stringSlice k (stringLength s) s

-- the file path a module ID maps to under a single root (no existence check).
-- A dotted module ID maps to a nested path: split on `.`, join with `/`, append
-- `.mdk` (mirrors loader.ml file_of_module_id).  A flat bare name (no `.`) →
-- `[name]` → `name`, so `<root>/name.mdk` — unchanged from the flat behaviour.
-- Another module asks `moduleFileOf` instead.
fileOfModuleId : String -> String -> String
fileOfModuleId root modId =
  stringConcat [root, "/", joinSlash (splitOnChar "." modId), ".mdk"]

-- the module ID a file path carries: strip the first matching root prefix, then
-- the `.mdk` suffix, then replace `/`→`.` (mirrors loader.ml module_id_of_path).
-- A flat file under the root has no `/` left after stripping → slashToDot is a
-- no-op, so flat behaviour is unchanged.
relUnderRoots : List String -> String -> String
relUnderRoots [] path = path
relUnderRoots (r :: rs) path =
  let pre = stringConcat [r, "/"]
  if startsWith pre path then
    dropPrefix (stringLength pre) path
  else
    relUnderRoots rs path

-- The dotted spelling of `path` below the first root containing it: the
-- entry's spelling when it must be resolved like an import (`walkFromEntry`).
-- Lossy, so it is never a module's key; another module asks `canonicalPathId`.
moduleIdOfPath : List String -> String -> String
moduleIdOfPath roots path =
  let rel = relUnderRoots roots path
  slashToDot (optionOr rel (Str.stripSuffix ".mdk" rel))

-- The text of a Medaka source file, or why it could not be read: `Err None`
-- for a file that is not valid UTF-8, `Err (Some msg)` with the host's text of
-- `readFile`'s message (`hostTextAt`: no error token, no path) for any other failure.
-- `readFile` words the encoding refusal for a library caller (use
-- `readFileBytes`); a source file wants the compiler's own wording, and `--json`
-- its own code.
export
readSourceE : String -> <FileRead> Result (Option String) String
readSourceE path =
  stageBump "read.source"
  match readFile path
    Ok src => Ok src
    Err e =>
      if errCode e == "EILSEQ" then Err None else Err (Some (hostTextAt path e))

-- Why [path] cannot be the file of a load, or of a verb that reads its target
-- again or writes it back, or `None`.  A pipe or another special file gives its text once and is
-- empty after that, and where opening a descriptor's name shares its offset
-- (macOS) so does a regular file under `/dev/stdin` or `/dev/fd/`: the second
-- reader would judge an empty program.
export
readOnceFault : String -> <FileRead> Option String
readOnceFault path =
  let special = match statFile path
    Ok (_, isDirectory, isRegular, _) => not isDirectory && not isRegular
    Err _ => False
  if special || path == stdinPath || startsWith "/dev/fd/" path then
    Some
      "a pipe or another special file gives its text only once; save the program to a file"
  else
    None

-- The file name of standard input.
export
stdinPath : String
stdinPath = "/dev/stdin"

-- `readSourceE` for a file that is read again or written back
-- (`readOnceFault`).
export
readTargetE : String -> <FileRead> Result (Option String) String
readTargetE path = match readOnceFault path
  Some why => Err (Some why)
  None => readSourceE path

-- The message for a source file that is not valid UTF-8.
export
sourceNotUtf8Message : String -> String
sourceNotUtf8Message path =
  "\{path}: not valid UTF-8; re-save the file as UTF-8"

-- `readSourceE` with the failure as the line a verb prints: the encoding
-- refusal as an `Error:` naming the path, any other failure as `<path>: <reason>`.
export
readSource : String -> <FileRead> Result String String
readSource path = match readSourceE path
  Ok src => Ok src
  Err None => Err "Error: \{sourceNotUtf8Message path}"
  Err (Some e) => Err "\{path}: \{e}"

-- The text of a verb's target file. A file that cannot be read fails with
-- `medaka <verb>: <path>: <reason>`: `readFile`'s reason carries no path of
-- its own. A file that is not valid UTF-8 keeps `readSource`'s line, which
-- already names the path.
export
readVerbTarget : String -> String -> <FileRead> Result String String
readVerbTarget verb path = verbRead verb path (readSourceE path)

-- `readVerbTarget` for a verb that reads the file again or writes it back
-- (`readOnceFault`).
export
readKeptTarget : String -> String -> <FileRead> Result String String
readKeptTarget verb path = verbRead verb path (readTargetE path)

verbRead : String ->
  String ->
  Result (Option String) String ->
  Result String String
verbRead _ _ (Ok src) = Ok src
verbRead _ path (Err None) = Err "Error: \{sourceNotUtf8Message path}"
verbRead verb path (Err (Some e)) = Err "medaka \{verb}: \{path}: \{e}"

-- Walk up from `startDir` to the nearest directory containing `medaka.toml` (the
-- project / module root).  This
-- is what lets tooling (LSP, run) resolve nested modules whose IDs are rooted at
-- the PROJECT dir, not the edited file's immediate directory — e.g. a file
-- `compiler/frontend/parser.mdk` importing `frontend.ast` resolves only when the
-- root is `compiler/` (where `medaka.toml` lives), not `compiler/frontend/`.
-- `None` when no `medaka.toml` is found walking up to the top — distinct from
-- "found a root", so a caller cannot mistake "gave up" for "found" (#220).
export
findProjectRoot : String -> <IO> Option String
findProjectRoot startDir = findManifestDir startDir

-- Convenience wrapper for the (common) callers that want the old
-- fallback-to-`startDir` behaviour outright — module-resolution roots, where
-- "no project" and "resolve against the start dir" are the same thing.  Callers
-- that need to tell "found" from "gave up" (e.g. the internal-extern trust
-- boundary, or a `medaka lint` with no target args) must match on
-- `findProjectRoot` directly instead of reaching for this.
export
findProjectRootOrSelf : String -> <IO> String
findProjectRootOrSelf startDir = optionOr startDir (findProjectRoot startDir)

-- The root of the project the file at [path] belongs to: the nearest
-- `medaka.toml` above it, or the file's own directory when none is above it.
export
projectRootOfPath : String -> String -> <IO> String
projectRootOfPath stdlibDir path =
  findProjectRootOrSelf (canonicalOrSelf (entryDirOf stdlibDir path))

-- The module-resolution roots for a single entry file, from [entryDir], the
-- directory its package is found from (`entryDirOf`): that directory first,
-- then the project root found by walking up from there (`findProjectRoot`).
-- Two roots, not one, because they answer different questions and neither
-- subsumes the other:
--   * the entry's dir resolves a BARE sibling import (`import helper`) next to
--     the entry file, regardless of where (or whether) a `medaka.toml` lives;
--   * the project root resolves a DOTTED cross-package import rooted at the
--     project dir (`import frontend.ast` from `compiler/frontend/parser.mdk`,
--     where the root is `compiler/`, not `compiler/frontend/`).
-- Before this exported publicly, callers used just `findProjectRoot entryDir`
-- as the sole non-stdlib root — correct for the dotted case, but it silently
-- swallows a sibling import once a `medaka.toml` sits above the entry's own
-- dir (P0-13: `medaka run src/main.mdk` from a project root with
-- `src/helper.mdk` failed with `unknown module: helper`, because helper
-- resolved against the project root, not `src/`).  De-duplicated to a single
-- root when the entry already sits AT the project root (or no `medaka.toml`
-- was found, in which case `findProjectRoot` falls back to `entryDir` itself).
export
entrySearchRoots : String -> <IO> List String
entrySearchRoots entryDir =
  searchRootsAt entryDir (findProjectRootOrSelf entryDir)

-- The entry search roots of [entryDir] whose project root is [projRoot].
searchRootsAt : String -> String -> List String
searchRootsAt entryDir projRoot =
  if projRoot == entryDir then [projRoot] else [entryDir, projRoot]

-- The project one single-document analysis derives once: [dpHome], the
-- directory the entry's package is found from (`entryDirOf`), and [dpRoot],
-- the project root found from it (`findProjectRoot`).
public export data DerivedProject = DerivedProject {
  dpHome : String,
  dpRoot : Option String,
}

-- The project of the entry file [entry] over [stdlibDir]: two walks, which
-- every question the analysis asks of the home directory then reuses.
export
deriveProject : String -> String -> <IO> DerivedProject
deriveProject stdlibDir entry =
  let home = entryDirOf stdlibDir entry
  DerivedProject { dpHome = home, dpRoot = findProjectRoot home }

-- `findProjectRoot` over [project]: the derived root for its home directory,
-- a walk for any other directory.
export
projectRootFrom : DerivedProject -> String -> <IO> Option String
projectRootFrom project dir =
  if dir == project.dpHome then project.dpRoot else findProjectRoot dir

-- The directory of [project]: its root, or its home when no manifest holds it
-- (`findProjectRootOrSelf` of the home).
export
projectDirOf : DerivedProject -> String
projectDirOf project = optionOr project.dpHome project.dpRoot

-- `targetSearchRoots` of the entry [project] derives, over [stdlibDir].
export
targetSearchRootsOf : DerivedProject -> String -> List String
targetSearchRootsOf project stdlibDir =
  searchRootsAt project.dpHome (projectDirOf project) ++ [stdlibDir]

-- The roots a target file's imports resolve against short of the stdlib: the
-- entry search roots of the directory its package is found from (see
-- `entrySearchRoots`), over [stdlibDir].
export
targetEntryRoots : String -> String -> <IO> List String
targetEntryRoots stdlibDir target =
  entrySearchRoots (entryDirOf stdlibDir target)

-- The roots a target file's imports resolve against: `targetEntryRoots`, then
-- the stdlib. Every verb that loads a target by path resolves through this one
-- definition.
export
targetSearchRoots : String -> String -> <IO> List String
targetSearchRoots stdlibDir target =
  targetEntryRoots stdlibDir target ++ [stdlibDir]

-- parent directory: strip the last `/`-component (mirrors the loader's dir logic).
parentDir : String -> String
parentDir = dirOf

-- ── cross-project dependencies (medaka.toml [dependencies]) ──────────────────
--
-- A project's `medaka.toml` may carry a `[dependencies]` section of the form
--
--     [dependencies]
--     parsec = "../parsec"
--
-- where each value is a path relative to the project root (the directory
-- holding the manifest) or a git source, `git+<url>#<commit>`.  The lines of a
-- manifest are read by `support/manifest.mdk`; the dependency lines and the
-- rules over the packages of a load are `driver/package_graph.mdk`'s.

-- `<root>/medaka.toml`'s declared (name, directory) pairs, a path joined onto
-- [root] and left literal, a git source's directory its cache entry; [] if
-- there is no manifest or no section.
export
readDeps : String -> <IO> List (String, String)
readDeps root = map (l => (l.dlName, l.dlRoot)) (readDepLines root)

-- ── the import a load failure names ─────────────────────────────────────────

-- The Loc of the first `DUse` (top-level or under `DAttrib`) importing module
-- id `mid`, or `None` if no such import appears in `decls`.
export
findImportLoc : String -> List Decl -> Option Loc
findImportLoc _ [] = None
findImportLoc mid ((DUse _ path loc) :: rest) =
  if useModId path == mid then Some loc else findImportLoc mid rest
findImportLoc mid ((DAttrib _ d) :: rest) = findImportLoc mid (d :: rest)
findImportLoc mid (_ :: rest) = findImportLoc mid rest

-- What to add to "unknown module: [mid]" when the import that named it is
-- `import a.b` and one of [roots] holds a directory `a`: the form reads the
-- module `a.b` first, so the miss is of a module under `a/`.
export
nestedImportNote : List String -> String -> List Decl -> <IO> String
nestedImportNote roots mid decls = match dottedImportOf mid decls
  Some ns if holdsModules mid roots =>
    let whole = joinDot ns
    "; `import \{whole}` reads the module `\{whole}`, or else the name `\{lastOr "" ns}` from a module `\{mid}`, and there is neither: `\{mid}` is a directory of modules"
  _ => ""

-- The name the import that missed module [mid] writes: `a.b` of `import a.b`,
-- which was read as the name `b` of a module `a` once no module `a.b` was found.
export
importWritten : String -> List Decl -> String
importWritten mid decls = option mid joinDot (dottedImportOf mid decls)

-- The segments of the first `import a.b` whose module is [mid].
dottedImportOf : String -> List Decl -> Option (List String)
dottedImportOf _ [] = None
dottedImportOf mid ((DUse _ (path@(UseName (ns@(_ :: _ :: _)))) _) :: rest) =
  if useModId path == mid then Some ns else dottedImportOf mid rest
dottedImportOf mid ((DAttrib _ d) :: rest) = dottedImportOf mid (d :: rest)
dottedImportOf mid (_ :: rest) = dottedImportOf mid rest

holdsModules : String -> List String -> <IO> Bool
holdsModules _ [] = False
holdsModules mid (root :: rest) =
  match listDir "\{root}/\{joinSlash (splitOnChar "." mid)}"
    Ok _ => True
    Err _ => holdsModules mid rest

-- ── F: available-module hint enumeration ────────────────────────────────────
-- List the importable stdlib module ids, which build the "available
-- modules: ..." hint on an `unknown module` error (see diagnostics.mdk loadErrorDiag /
-- runCheckJsonCmd in medaka_cli.mdk).  Enumerates the STDLIB DIRECTORY ONLY
-- (not the project/CWD root): the stdlib set is the stable, canonical "which
-- module did you mean" list, whereas the project root can hold loose `.mdk`
-- files (e.g. sibling test fixtures) that would pollute the suggestion and
-- churn the golden.  A subdirectory contributes dotted ids (`crypto/hmac.mdk`
-- is `crypto.hmac`).  `core`/`runtime` are excluded: they are the implicit
-- prelude, never spelled in an `import`.  Deduped + sorted (`sortUniqS`) so
-- the result is deterministic regardless of `listDir`'s on-disk ordering —
-- required for a stable golden.
export
availableModuleIds : String -> <IO> List String
availableModuleIds stdlibDir =
  sortUniqS (moduleIdsUnder ["core", "runtime"] stdlibDir "")

-- The module ids under `dir`, each spelled with `prefix` in front, leaving out
-- the module names in [hidden] at any depth.  An entry that is neither a `.mdk`
-- file nor a listable directory contributes nothing.
moduleIdsUnder : List String -> String -> String -> <IO> List String
moduleIdsUnder hidden dir prefix = match listDir dir
  Err _ => []
  Ok entries => entryModuleIds hidden dir prefix entries

entryModuleIds : List String ->
  String ->
  String ->
  List String ->
  <IO> List String
entryModuleIds hidden dir prefix xs0 = go xs0
  where
    go [] = []
    go (name :: rest) =
      let here = match mdkBaseName hidden name
        Some base => ["\{prefix}\{base}"]
        None =>
          if startsWith "." name then
            []
          else
            moduleIdsUnder hidden "\{dir}/\{name}" "\{prefix}\{name}."
      here ++ go rest

-- `foo.mdk` -> `Some "foo"`; dotfiles, non-`.mdk` entries, the names in
-- [hidden], and a `*_test.mdk` sibling (a module's tests, never an import to
-- suggest) are dropped.
mdkBaseName : List String -> String -> Option String
mdkBaseName hidden name =
  if endsWith ".mdk" name && not (startsWith "." name) then
    let base = stringSlice 0 (stringLength name - 4) name
    if contains base hidden || endsWith "_test" base then None else Some base
  else
    None

-- What to say of [written], an import nothing answers, in a file of the project
-- at [projectRoot], `None` for a text of no project: the module it is likely to mean, else, for a dotted name
-- under no directory of the standard library, where that module was looked for.
-- `None` leaves the list of the standard library's modules to say.
export
missingModuleHelp : Option String ->
  Option String ->
  String ->
  <IO> Option String
missingModuleHelp projectRoot stdlibDir written =
  let ids = option [] availableModuleIds stdlibDir
  match nearModule projectRoot ids written
    Some near => Some "did you mean `\{near}`?"
    None => match splitOnChar "." written
      top :: _ :: _ if isSome projectRoot
        && not (anyList (startsWith "\{top}.") ids) =>
        Some
          "this project has no file `\{joinSlash (splitOnChar "." written)}.mdk`, and no dependency `\{top}` that holds one"
      _ => None

-- The nearest module beside the place [written] names in the project, or the
-- one of the standard library it spells as another language does, as `HashMap`
-- or `Data.List`, or nearly.
nearModule : Option String -> List String -> String -> <IO> Option String
nearModule projectRoot ids written =
  let segments = splitOnChar "." written
  let bare = plainName (optionOr written (last segments))
  let inside = dropEnd 1 segments
  let entries = root => resultOr [] (listDir (joinSlash (root :: inside)))
  let beside =
    filterMap (mdkBaseName []) (sortUniqS (option [] entries projectRoot))
  match nearName beside (optionOr written (last segments))
    Some base => Some (joinDot (inside ++ [base]))
    None =>
      orElseOpt
        (find (id => plainName id == bare) ids)
        (nearestAmong ids written)

-- The name of [names] that is [written] in other capitals, else the nearest.
nearName : List String -> String -> Option String
nearName names written =
  orElseOpt
    (find (n => plainName n == plainName written) names)
    (nearestAmong names written)

-- A module's name without its capitals and underscores: `HashMap` and
-- `hash_map` are one module's in two languages.
plainName : String -> String
plainName name = Str.toLower (Str.replaceAll "_" "" name)

-- Plain "available modules: array, list, map, string" text (no leading
-- separator) — this is what feeds the structured JSON "help" field.  `[]` (no
-- stdlib dir readable) yields "".
export
availableModulesText : String -> <IO> String
availableModulesText stdlibDir = match availableModuleIds stdlibDir
  [] => ""
  ids => stringConcat ["available modules: ", joinWith ", " ids]

-- Render the hint SUFFIX appended to an `unknown module: <id>` CLI-text
-- message, e.g. "; available modules: array, list, map, string".  `[]` (no
-- stdlib dir readable) yields "" so callers can unconditionally append without
-- a conditional.
export
availableModulesHint : String -> <IO> String
availableModulesHint stdlibDir = match availableModulesText stdlibDir
  "" => ""
  txt => "; " ++ txt

-- The name `medaka run -` gives a program read from standard input: the entry
-- path every diagnostic shows, and the one entry `entryUnderRoots` accepts
-- without a file behind it.  Relative imports and the `medaka.toml` walk-up
-- resolve against the working directory, since it has no directory of its own.
export
stdinEntry : String
stdinEntry = "<stdin>"

-- The name a load gives a program text with no file and no directory behind
-- it, whose text the caller's `read` override serves.  Nothing of it is found
-- relative to the working directory, as `stdinEntry`'s is: `entryDirectory`
-- says what it has instead.
export
textEntry : String
textEntry = "<source>"

-- The path of a file the user typed: a file named `<source>` is spelled so that
-- the load does not read it as `textEntry`.
export
typedFile : String -> String
typedFile path = if path == textEntry then "./\{path}" else path

-- The directory the entry [entry] is found from, or `None` for `textEntry`,
-- which has none.  An entry with no directory is admitted under the stdlib
-- root, the last root of its load, and its imports resolve there; it reads no
-- `medaka.toml` and declares no dependency; its home is no root, so trust
-- grants it nothing; and it is judged as a file of no project.
export
entryDirectory : String -> Option String
entryDirectory entry =
  if entry == textEntry then None else Some (parentDir entry)

-- The whole program text from standard input, or why there is none.  A failed
-- read stops the process (`E-STDIN-READ`) before this sees it, so an empty
-- result is an empty stream.  `readAll` decodes lossily, so a U+FFFD in the
-- text is refused the way a non-UTF-8 source file is (a program that spells
-- U+FFFD itself is refused too; write it as an escape).
export
readStdinProgram : Unit -> <Stdin> Result String String
readStdinProgram _ =
  let text = readAll ()
  if text == "" then
    Err
      "\{stdinEntry}: standard input is empty, so there is no program text to run"
  else if Str.contains "\u{fffd}" text then
    Err (sourceNotUtf8Message stdinEntry)
  else
    Ok text

-- The loader `read` override serving `text` for the stdin entry only.
export
stdinReadOverride : String -> String -> Option String
stdinReadOverride text path = if path == stdinEntry then Some text else None

-- The loader `read` override serving `text` for the file `held` only.  A verb
-- that has read its target hands the load those bytes, so the load parses the
-- text the verb renders its diagnostics from and the file is read once.  The
-- load reads any other spelling of the file from disk.
export
heldSourceOverride : String -> String -> String -> Option String
heldSourceOverride held text path = if path == held then Some text else None

-- The root a typed entry path lies under, the first that holds it.  The entry's
-- id is derived from its path (`moduleIdOfPath`), so an entry file with an
-- interior dot (`probe.perm.mdk`) carries the id `probe.perm`, which as an import
-- would read as the nested path `probe/perm.mdk`.  The entry is a file the user
-- named, so that file wins when it lies under a root; an import never gets this,
-- so `import probe.perm` still means `probe/perm.mdk`.  An entry with no
-- directory (`entryDirectory`) lies under the stdlib root, with no file.
entryUnderRoots : List String -> String -> <IO> Option (String, String)
entryUnderRoots roots entry = match entryDirectory entry
  Some _ => fileUnderRoots roots entry
  None => map (r => (entry, r)) (last roots)

-- `entryUnderRoots` for an entry with a directory.
fileUnderRoots : List String -> String -> <IO> Option (String, String)
fileUnderRoots [] _ = None
fileUnderRoots (r :: rs) entry =
  let under = entryUnder r entry
  if entry /= "" && under && (entry == stdinEntry || fileExists entry) then
    Some (entry, r)
  else
    fileUnderRoots rs entry

-- Whether the root `r` holds the entry path `entry` as the user typed it:
-- `entry` is below `r`, or `r` is the working directory `.` and `entry` is
-- relative, which covers `x.mdk` as well as `./x.mdk`.
entryUnder : String -> String -> Bool
entryUnder r entry =
  startsWith "\{r}/" entry || r == "." && not (startsWith "/" entry)

-- The file a load over [roots] (the stdlib root last) reads as the entry
-- [entry]: the real file, spelled under the directory its package is found
-- from (`entryDirOf`), when that is another directory than the entry's own and
-- a root holds that spelling; else [entry] as typed.  Roots derived from that
-- directory (`targetSearchRoots`) always hold it.
export
entryFileOf : List String -> String -> <IO> String
entryFileOf roots entry =
  entryFileFrom (entryDirOfRoots roots entry) roots entry

-- `entryFileOf` for the directory [home] its package is found from.
export
entryFileFrom : String -> List String -> String -> <IO> String
entryFileFrom home roots entry =
  if home == dirOf entry then
    entry
  else
    let file = "\{home}/\{baseOf (canonicalOrSelf entry)}"
    match entryUnderRoots roots file
      Some _ => file
      None => entry

-- ── the loader's error channel (issue #100) ─────────────────────────────────
--
-- A load failure is DATA, not a panic.  `LoadMsg` is a failure that names no
-- import (an unreadable file, an entry with no module name).  `loadErrorMessage` is
-- every failure as text.  `LoadParseFailed path src err` is the structured half: a
-- parse or lex error inside a MODULE of the graph, carrying the owning module's
-- FILE PATH and the exact SOURCE that was parsed, plus the located `ParseError`.
--
-- Both extra fields are load-bearing.  The path is the whole point: before this,
-- the parser panicked and the failure lost the module it belonged to, so the
-- driver could only ever attribute it to the ENTRY file.  The source must travel
-- WITH the error rather than be re-read by the caller, because under the LSP's
-- unsaved-buffer `read` override the on-disk bytes are NOT what was parsed —
-- re-reading would render the caret against stale text.
--
-- `LoadUnknownModule written importer site` is an import of the entry's own package
-- that names no module, with the text of the importing file and the import's span.
-- [importer] is "" when the entry itself is what was not found.
--
-- `LoadPackages` carries every fault of the load's packages
-- (`driver/package_graph.mdk`); `LoadImport written importer target site` an
-- import that names a package but does not resolve in it, names a package the
-- importing one does not declare, or finds nothing from a module of a dependency.  Each also carries what its wording reads from
-- the disk, read where the fault is raised so that the message stays a pure
-- function of the error.
public export data LoadError =
  | LoadMsg String
  | LoadUnknownModule String String (Option (String, Loc))
  | LoadParseFailed String String ParseError
  | LoadCycle String String (Option (String, Loc))
  | LoadTestImport String String (Option (String, Loc))
  | LoadNotImportable String String (Option (String, Loc))
  | LoadPackages (List PackageError) PackageNotes
  | LoadImport String String ImportTarget (Option (String, Loc)) ImportNotes

-- The entry's manifest, the package name behind each manifest (path, name)
-- that a fault of the load cites, for each `KeyNotName` fault whose package
-- name is no key its manifest accepts, and each `NamesNoPackage` fault whose
-- key is no name a package can take there, why not, and what each fault's
-- line sits in, all by the manifest and line the fault is at (`lineRef`).
public export data PackageNotes = PackageNotes {
  pnRootManifest : String,
  pnNames : List (String, String),
  pnNotKeys : List (String, NotKey),
  pnLineNotes : List (String, LineNote),
}

-- Why a name is no key (`nkWhy`), and when the manifest holds that key
-- already, the line that does (`nkHolder`).
public export data NotKey = NotKey {
  nkWhy : String,
  nkHolder : Option KeyHolder,
} deriving (Eq, Debug)

-- The line of a manifest that holds a key a fault's line needs, by what the
-- step that frees the key is: `HeldSame` names the fault's own directory, so
-- the fault's line is the one to drop; `HeldFaulted` is itself a key fault,
-- whose own step frees the key; `HeldRing` is a key fault too, one of a ring
-- of key faults that each hold the key the next needs, with the lines of the
-- ring and the name each needs as its key, so no line is mended first;
-- `HeldUnnamed` names no package (no manifest, no directory, not fetched, not
-- a directory, no name), so its own fault is the one to mend; `HeldOther`
-- names another package that has a name, so either is renamed.
public export data KeyHolder =
  | HeldSame DepLine
  | HeldFaulted DepLine
  | HeldRing DepLine (List (DepLine, String))
  | HeldUnnamed DepLine
  | HeldOther DepLine
  deriving (Eq, Debug)

-- What the package name [name] of a two-roots line is as that line's key:
-- `OwnKeyFree`, a key the manifest takes; `OwnKeyTaken held`, a key the line
-- [held] of the same manifest declares already; `OwnKeyRefused why`, no key
-- (`whyNotKey`).
public export data OwnKey =
  | OwnKeyFree
  | OwnKeyTaken DepLine
  | OwnKeyRefused String
  deriving (Eq, Debug)

-- A package name and what it is as the key of its two-roots line.
public export data OwnName = OwnName String OwnKey deriving (Eq, Debug)

-- What the wording of a fault reads of its line.  `InFetchedCopy`: the
-- manifest of the line lies in a fetched copy, which is not edited.
-- `DirectoryAbsent`: the line's path is no directory (it does not exist, or is
-- a file), so no package is there to change.  On the first line of a two-roots
-- fault: `KeyOfNeither a b`, the key is the `[package] name` of neither
-- package, whose names are [a] and [b], both read; `RootDeclares key`, the root
-- manifest declares [key] already.
public export data LineNote =
  | InFetchedCopy
  | DirectoryAbsent
  | RootDeclares String
  | KeyOfNeither OwnName OwnName
  deriving (Eq, Debug)

-- For an import that names a package: the modules of that package, and for a
-- package the importer does not declare, the names of the declaring package and
-- of the importer, the importer's manifest and the path that manifest should
-- give the package.  For an import that finds nothing in a dependency: the
-- dependency's name, its directory and the names it declares.  For an import
-- that reaches a file of another package: the importer's name, the directory of
-- its package and its manifest (`inHasManifest`: the root package may have none),
-- the name of the package the file belongs to (`None` for the stdlib), the path
-- the importer's manifest should give it, and the step the reader takes
-- (`OtherRemedy`); `inRename`, the step for a package whose name is no key
-- that manifest takes (`None`: it is one).
public export data ImportNotes = ImportNotes {
  inModules : List String,
  inDeclarer : Option String,
  inImporter : Option String,
  inManifest : Option String,
  inPath : Option String,
  inRoot : Option String,
  inDeclares : List String,
  inOwner : Option String,
  inRootDir : Option String,
  inHasManifest : Bool,
  inRemedy : OtherRemedy,
  inRename : Option String,
}

-- What the reader does about a file of another package, decided where the
-- fault is raised and worded by `importErrorText`.  `DeclaredAs k`: the
-- importer's package declares that package under `k`.  `OwnPackage`: the file
-- is the importer's own package's, reached through a dependency on its parent.
-- `Overridden k by path`: the importer declares it as `k`, and the root
-- package `by` replaces that line with `path`.  `FetchedImporter why`: the
-- importer is a fetched copy, so its manifest is not the one to edit; `why` is
-- `None` when the package's name is a key a manifest of it can write, else the
-- reason it is not.  `FetchedBoundary key`: the package lies
-- inside the fetched copy the importer's package declares as `key`.
-- `SameName`: the package has the importer's own name.  `RenamePackage`: its
-- name is no key a manifest accepts (`keyAccepted`), so the package is renamed
-- in its own manifest.  `AddLine`: its name is a key.
public export data OtherRemedy =
  | NoRemedy
  | DeclaredAs String
  | OwnPackage
  | Overridden String String String
  | FetchedImporter (Option String)
  | FetchedBoundary (Option String)
  | SameName
  | RenamePackage
  | AddLine

noImportNotes : ImportNotes
noImportNotes = ImportNotes {
  inModules = [],
  inDeclarer = None,
  inImporter = None,
  inManifest = None,
  inPath = None,
  inRoot = None,
  inDeclares = [],
  inOwner = None,
  inRootDir = None,
  inHasManifest = True,
  inRemedy = NoRemedy,
  inRename = None,
}

-- Flatten a LoadError to the free-text message the pre-#100 `Result String` API
-- returned.  Keeps the ~15 callers that only report a string a one-line change,
-- and upgrades them for free: a module parse error now prints
-- `path:line:col: message` instead of a bare unlocated `parse error` panic.
export
loadErrorMessage : LoadError -> String
loadErrorMessage (LoadMsg m) = m
loadErrorMessage (LoadUnknownModule written _ _) = "unknown module: \{written}"
loadErrorMessage (LoadCycle m _ _) = m
loadErrorMessage (LoadTestImport m _ _) = m
loadErrorMessage (LoadNotImportable m _ _) = m
loadErrorMessage (LoadParseFailed path _ e) =
  "\{path}:\{parseErrorLine e}:\{parseErrorCol e}: \{parseErrorMessage e}"
loadErrorMessage (LoadPackages errs notes) =
  joinWith "\n" (map (packageErrorText notes) errs)
loadErrorMessage (LoadImport written importer target _ notes) =
  controlsEscaped (importErrorText written importer target notes)

-- A fault of the package graph as one text.  A name, a path or a line of a
-- manifest in it can hold a control character, so no fault prints one raw
-- (`controlsEscaped`): it would forge a line of the output or move the cursor.
packageErrorText : PackageNotes -> PackageError -> String
packageErrorText notes err = controlsEscaped (packageErrorBody notes err)

packageErrorBody : PackageNotes -> PackageError -> String
packageErrorBody _ (TwoRoots a b)
  | a.dlManifest == b.dlManifest =
    "dependency `\{a.dlName}` is declared twice in \{a.dlManifest} (lines \{intToString (min a.dlLine b.dlLine)} and \{intToString (max a.dlLine b.dlLine)}): keep one."
packageErrorBody notes (TwoRoots a b) =
  let clash =
    "dependency `\{a.dlName}` names two \{twoWhat a b}: `\{sourceText a}` (required by `\{packageOf notes a}` at \{lineRef a}) and `\{sourceText b}` (required by `\{packageOf notes b}` at \{lineRef b})."
  match keyOfNeither (lineNotes notes a)
    None =>
      "\{clash} One name means one directory per build: declare `\{a.dlName}` in the root manifest \{notes.pnRootManifest} to choose."
    Some (ownA, ownB) =>
      "\{clash} One name means one directory per build, and the root manifest cannot choose: `\{a.dlName}` is the `[package] name` of neither package, and a dependency is declared under its package's own name. The two lines are the fault: \{ownNameStep notes a ownA}, and \{ownNameStep notes b ownB}.\{sameNameStep notes a ownA ownB}"
packageErrorBody notes (ShadowingName l what) =
  "\{lineRef l}: dependency `\{l.dlName}` has the name of \{shadowText notes l.dlName what}, so `import \{l.dlName}.x` could mean either, and a package named `\{l.dlName}` cannot be declared here.\{shadowRemedy notes l what}"
packageErrorBody _ (MissingDirectory l) =
  "\{lineRef l}: dependency `\{l.dlName}` names a directory that does not exist: `\{l.dlPath}` (as written), `\{l.dlRoot}` (resolved)."
packageErrorBody notes (NotADirectory l)
  | isGitLine l =
    "\{lineRef l}: dependency `\{l.dlName}` (`\{l.dlPath}`) has a file where its cache entry belongs: `\{l.dlRoot}` is not a directory. Remove the file, and run `medaka fetch` in \{dirOf notes.pnRootManifest} to fetch the entry."
packageErrorBody notes (LinkedEntry l) =
  "\{lineRef l}: dependency `\{l.dlName}` (`\{l.dlPath}`) has a symbolic link where its cache entry belongs: `\{l.dlRoot}` is another directory. Remove the link, and run `medaka fetch` in \{dirOf notes.pnRootManifest} to fetch the entry; to build against a working copy, name its directory in the root manifest."
packageErrorBody _ (NotADirectory l) =
  "\{lineRef l}: dependency `\{l.dlName}` names a file, not a directory: `\{l.dlPath}` (as written), `\{l.dlRoot}` (resolved). A dependency is the directory of a package."
packageErrorBody _ (BadForm l why) = "\{lineRef l}: \{formFaultText l why}"
packageErrorBody notes (NotFetched l) =
  -- `here` when the project's directory prints as `.`.
  let fetchPlace = match dirOf notes.pnRootManifest
    "." => "here"
    dir => "in \{dir}"
  "\{lineRef l}: dependency `\{l.dlName}` (`\{l.dlPath}`) is not fetched: its cache entry `\{l.dlRoot}` does not exist or is empty. Run `medaka fetch` \{fetchPlace} to fetch it."
packageErrorBody _ (NoCacheDirectory l) =
  "\{lineRef l}: dependency `\{l.dlName}` (`\{l.dlPath}`) is a git source, and no cache directory applies to look for it in: set `MEDAKA_CACHE_DIR`, `XDG_CACHE_HOME` or `HOME`."
packageErrorBody _ (LeavesEntry l entry) =
  "\{lineRef l}: dependency `\{l.dlName}` names `\{l.dlPath}` (as written), `\{l.dlRoot}` (resolved), outside the fetched repository `\{entry}` that declares it. A path dependency of a fetched package stays inside its repository."
packageErrorBody _ (UnreadLine u) =
  let at = "\{u.urManifest}:\{intToString u.urLine}"
  match u.urOpens
    None =>
      "\{at}: the line `\{Str.trimAscii u.urText}` is not read (\{u.urReason}). Write it as `key = \"value\"`, an integer, `true`, `false` or an array of strings, on one line."
    Some opens =>
      "\{at}: `\{openedKey opens}` opens a multi-line \{openedWhat opens}, which medaka.toml does not read; write it on one line. The lines after it are not read."
packageErrorBody _ (ManifestUnread manifest line why) =
  keyFaultText manifest KeyFault { kfLine = line, kfReason = why }
packageErrorBody notes (NamesNoPackage l what) = namesNoPackageText notes l what
packageErrorBody notes (KeyNotName l name) =
  let lead =
    "\{lineRef l}: dependency `\{l.dlName}` is \{packageText name} (\{l.dlRoot}), and a dependency is declared under its package's own name"
  match lookupAssoc (lineRef l) notes.pnNotKeys
    None =>
      let line = "`\{name} = \"\{l.dlPath}\"`"
      let write = "Write \{line}, then import it as `\{name}.<module>`."
      let copy = "that holds \{line}"
      "\{lead}. \{copyStep notes l copy write}"
    Some nk => "\{lead}\{notKeyStep notes l name nk}"

-- What a package is called in a fault's lead: by its name, which can be empty.
packageText : String -> String
packageText "" = "a package with an empty name"
packageText name = "the package `\{name}`"

-- The name as the reason a key cannot be it names it.
cannotBeText : String -> String
cannotBeText "" = "an empty name"
cannotBeText name = "`\{name}`"

-- What follows the lead of a key fault whose package name is no key
-- ([nk]): why, and the step that frees the line.
notKeyStep : PackageNotes -> DepLine -> String -> NotKey -> String
notKeyStep notes l name nk = match nk.nkHolder
  Some (HeldSame held) =>
    let said =
      "and line \{intToString held.dlLine} declares that directory as `\{name}` already"
    ", \{said}. \{copyStep notes l "that does not declare it twice" "Remove this line."}"
  Some (HeldFaulted held) =>
    let n = intToString held.dlLine
    let line = "`\{name} = \"\{l.dlPath}\"`"
    let edit =
      "Mend line \{n} first, which frees `\{name}`, then write \{line} here."
    let copy = "in which line \{n} is mended, and this one holds \{line}"
    ", which `\{name}` cannot be yet: \{nk.nkWhy} (line \{n}), and that line is itself refused. \{copyStep notes l copy edit}"
  Some (HeldRing held ring) =>
    let n = intToString held.dlLine
    let items = map ringItem (sortOn (r => (fst r).dlLine) ring)
    let edit =
      "Rewrite the lines at once, each as its package's name: \{joinWith "; " items}."
    let copy =
      "in which each of those lines holds its package's name as the key"
    ", which `\{name}` cannot be yet: \{nk.nkWhy} (line \{n}), and that line is itself refused: the refused lines hold each other's keys, so none is mended first. \{copyStep notes l copy edit}"
  Some (HeldUnnamed held) =>
    let n = intToString held.dlLine
    let edit =
      "Line \{n} names no package, so there is none to rename there: remove or mend that line (its own fault is printed with it), or \{renameOwnStep l}."
    ", which `\{name}` cannot be: \{nk.nkWhy} (line \{n}, for \{held.dlRoot}). \{copyStep notes l (renamed l) edit}"
  Some (HeldOther held) =>
    let at = "line \{intToString held.dlLine}, for \{held.dlRoot}"
    ", which `\{name}` cannot be: \{nk.nkWhy} (\{at}). \{copyStep notes l (renamed l) (renameEither l held)}"
  None =>
    ", which \{cannotBeText name} cannot be: \{nk.nkWhy}. \{copyStep notes l (renamed l) (renameOwn l)}"

-- What another commit of a fetched copy does about a package whose name is
-- no key.
renamed : DepLine -> String
renamed l =
  "in which the package at \{l.dlRoot} has a name a dependency can have, declared under that name"

-- The step that gives the package of the line [l] another name.
renameOwn : DepLine -> String
renameOwn l = "\{Str.capitalize (renameOwnStep l)}."

-- The same, as the clause of a sentence.
renameOwnStep : DepLine -> String
renameOwnStep l = match l.dlSource
  GitSource _ _ =>
    "use a commit of it whose `[package] name` is a name a dependency can have, then declare it under that name"
  _ =>
    "rename the package in \{l.dlRoot}/medaka.toml, then declare it under its new name"

-- A line of a ring of key faults: the line, written as its package's name.
ringItem : (DepLine, String) -> String
ringItem (l, need) =
  "line \{intToString l.dlLine} as `\{need} = \"\{l.dlPath}\"`"

-- The same, when the line [held] of the manifest names another package of that
-- name: either one is renamed.
renameEither : DepLine -> DepLine -> String
renameEither l held = match l.dlSource
  GitSource _ _ =>
    "Use a commit of it whose `[package] name` is a name a dependency can have, or rename the package line \{intToString held.dlLine} names, then declare it under that name."
  _ =>
    "Rename the package in \{l.dlRoot}/medaka.toml, or the one in \{held.dlRoot}/medaka.toml, then declare it under its new name."

-- The step [edit] that changes the manifest of the line [l]; when that manifest
-- lies in a fetched copy, which is not edited, another commit of the copy
-- [what].
copyStep : PackageNotes -> DepLine -> String -> String -> String
copyStep notes l what edit =
  if hasNote InFetchedCopy notes l then
    "That manifest is in a fetched copy of `\{packageOf notes l}`, which is not edited: use another commit of it \{what}."
  else
    edit

-- The notes of the fault line [l].
lineNotes : PackageNotes -> DepLine -> List LineNote
lineNotes notes l =
  map snd (filter (kv => fst kv == lineRef l) notes.pnLineNotes)

-- Whether the fault line [l] has the note [note].
hasNote : LineNote -> PackageNotes -> DepLine -> Bool
hasNote note notes l = any (== note) (lineNotes notes l)

-- The names of the two packages of a two-roots fault whose key is the name of
-- neither.
keyOfNeither : List LineNote -> Option (OwnName, OwnName)
keyOfNeither [] = None
keyOfNeither ((KeyOfNeither a b) :: _) = Some (a, b)
keyOfNeither (_ :: rest) = keyOfNeither rest

-- The step that declares the package of the line [l] under its own name, when
-- the key of [l] is no package's name: the line rewritten as that name when the
-- name is a key the manifest takes, else the step that makes it one.
ownNameStep : PackageNotes -> DepLine -> OwnName -> String
ownNameStep notes l (OwnName name key) =
  let line = "`\{name} = \"\{l.dlPath}\"`"
  match key
    OwnKeyFree =>
      if hasNote InFetchedCopy notes l then
        copyClause notes l "that declares the package under its own name"
      else
        "rewrite \{lineRef l} as \{line}"
    OwnKeyTaken held =>
      let n = intToString held.dlLine
      if hasNote InFetchedCopy notes l then
        copyClause
          notes
          l
          "in which line \{n} is mended, and this one holds \{line}"
      else
        "mend line \{n} of that manifest, which declares `\{name}` already (for \{held.dlRoot}), then rewrite \{lineRef l} as \{line}"
    OwnKeyRefused why =>
      if hasNote InFetchedCopy notes l then
        copyClause
          notes
          l
          "in which the package at \{l.dlRoot} has a name a dependency can have, declared under that name (\{cannotBeText name} cannot be a key: \{why})"
      else
        "\{lineRef l} has no line to write, as \{cannotBeText name}, the name of the package at \{l.dlRoot}, cannot be a key (\{why}); \{renameOwnStep l}"

-- What the rewrites of a two-roots fault leave when both packages have the
-- same name: the key they are rewritten as clashes again, and the root
-- manifest declares it to choose.
sameNameStep : PackageNotes -> DepLine -> OwnName -> OwnName -> String
sameNameStep notes a (OwnName nameA keyA) (OwnName nameB keyB)
  | nameA == nameB
    && not (isRefused keyA)
    && not (isRefused keyB)
    && not (hasNote (RootDeclares nameA) notes a) =
    " Both packages are named `\{nameA}`, so the two rewritten lines clash again under it: declare `\{nameA}` in the root manifest \{notes.pnRootManifest} to choose."
  | otherwise = ""

isRefused : OwnKey -> Bool
isRefused (OwnKeyRefused _) = True
isRefused _ = False

-- A line in a fetched copy, which is not edited: another commit of the copy
-- [what].
copyClause : PackageNotes -> DepLine -> String -> String
copyClause notes l what =
  "\{lineRef l} is in a fetched copy of `\{packageOf notes l}`, which is not edited: use another commit of it \{what}"

-- A dependency line whose directory is no package, with the step that makes it
-- one: the manifest to write, naming the package as the line does when the line's
-- key is a name a package can have there (`keyAccepted`), else with a name of
-- the author's choosing under which the line is then declared.  A git line
-- asks for another commit of the dependency, and a line in a fetched copy,
-- which is not edited, for another commit of the copy.
namesNoPackageText : PackageNotes -> DepLine -> Unnamed -> String
namesNoPackageText _ l TheStdlib =
  "\{lineRef l}: dependency `\{l.dlName}` names the stdlib (\{l.dlRoot}), which is not a dependency: its modules are imported by their own names, such as `import list`. Remove the line."
namesNoPackageText notes l what =
  let lead = match what
    NoManifest => "has no medaka.toml"
    _ => "has a medaka.toml with no `[package] name` the reader reads"
  let head =
    "\{lineRef l}: dependency `\{l.dlName}` (\{l.dlRoot}) \{lead}, and a dependency is a package: a directory whose medaka.toml names it."
  let own = "`name = \"\{l.dlName}\"`"
  let anyName = "a `name` a dependency can have"
  let ownStep = nameStep l what own
  let anyStep = nameStep l what anyName
  let ownCopy = becomesPackage l own
  let anyCopy = "\{becomesPackage l anyName}, declared under that name"
  match (lookupAssoc (lineRef l) notes.pnNotKeys, l.dlSource)
    (None, GitSource _ _) =>
      let edit =
        "Use a commit of it whose medaka.toml has `[package]` and \{own}."
      "\{head} \{copyStep notes l ownCopy edit}"
    (None, _) =>
      let edit = "\{ownStep}."
      "\{head} \{copyStep notes l ownCopy edit}"
    (Some nk, GitSource _ _) =>
      let edit =
        "Use a commit of it whose medaka.toml has \{anyName}, then declare it under that name."
      "\{head} `\{l.dlName}` cannot be its name: \{nk.nkWhy}. \{copyStep notes l anyCopy edit}"
    (Some nk, _) =>
      let edit = "\{anyStep}, then declare it under that name."
      "\{head} `\{l.dlName}` cannot be its name: \{nk.nkWhy}. \{copyStep notes l anyCopy edit}"

-- What another commit of a fetched copy does about a line whose directory is
-- no package: [nameText] is what its medaka.toml gives it.
becomesPackage : DepLine -> String -> String
becomesPackage l nameText =
  "in which \{l.dlRoot} is a package whose medaka.toml has `[package]` and \{nameText}"

-- The step that gives the directory of [l] a package name, [nameText] the name
-- (or what to write for one).
nameStep : DepLine -> Unnamed -> String -> String
nameStep l NoManifest nameText =
  "Create \{l.dlRoot}/medaka.toml with `[package]` and \{nameText}"
nameStep l _ nameText =
  "Add \{nameText} under `[package]` in \{l.dlRoot}/medaka.toml"

openedKey : Opener -> String
openedKey (OpensString key) = key
openedKey (OpensArray key) = key

openedWhat : Opener -> String
openedWhat (OpensString _) = "string"
openedWhat (OpensArray _) = "array"

-- Why a line names nothing, and the line to write instead.
formFaultText : DepLine -> FormFault -> String
formFaultText l (NotAString opens) =
  let stop = match opens
    Some _ => " The lines after it are not read."
    None => ""
  "the value of dependency `\{l.dlName}` is not a double-quoted string: `\{l.dlPath}`. A dependency is a path, `\{l.dlName} = \"../\{l.dlName}\"`, or a git source, `\{l.dlName} = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id.\{stop}"
formFaultText l (ControlChar code) =
  "the value of dependency `\{l.dlName}` holds a control character (\{codePointText code}), which a path cannot hold. Write the path without the escape."
formFaultText l DottedName =
  "dependency name `\{l.dlName}` has a dot in it, and a dependency name is one import segment: it is the first segment of every import from the package. The key is the package's own `[package] name`, and a package whose name has a dot cannot be declared: rename it in its own manifest."
formFaultText l NotAName =
  "dependency name `\{l.dlName}` is not one import segment: a dependency name is the first segment of every import from the package, a letter or `_`, then letters, digits and `_`; not `_` alone. The key is the package's own `[package] name`, and a package whose name is not one import segment cannot be declared: rename it in its own manifest."
formFaultText l (QuotedName written) =
  "dependency name `\{written}` is quoted, and a dependency name is written bare, as imports write it. Write `\{l.dlName} = \"\{l.dlPath}\"`."
formFaultText l TableHeader =
  "`\{l.dlPath}` declares dependency `\{l.dlName}` as a table, and a dependency is one line of the `[dependencies]` section. Write it there: `\{l.dlName} = \"../\{l.dlName}\"`, or `\{l.dlName} = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."
formFaultText l NoEquals =
  "the line `\{l.dlPath}` of the `[dependencies]` section has no `=`. A dependency is `name = \"source\"`: the name, `=`, then a double-quoted path or git source, such as `json5 = \"../json5\"`."
formFaultText l OtherSpelling =
  let example = if l.dlName == "dependencies" then "name" else l.dlName
  "`\{l.dlPath}` is a TOML spelling of the dependencies that is not read: only the lines of the `[dependencies]` section are. Write each dependency there: `\{example} = \"../\{example}\"`, or `\{example} = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."
formFaultText l QuotedHeader =
  "`\{l.dlPath}` is not the plain `[dependencies]` header, and the lines under it are read as if it were. Write the header as `[dependencies]`."
formFaultText l (TransportNotAllowed url) =
  "dependency `\{l.dlName}` (`\{l.dlPath}`) has a git URL that does not start with `https://`, `ssh://` or `file://`: `\{url}`. Only those transports are fetched; another can run a command."
formFaultText l (NotACommit "") =
  "dependency `\{l.dlName}` (`\{l.dlPath}`) does not name a commit: a git source ends in `#` and the commit's full 40-digit hex id. Write the id; `git rev-parse <ref>` prints it."
formFaultText l (NotACommit commit) =
  "dependency `\{l.dlName}` (`\{l.dlPath}`) does not name a full commit: a git source ends in `#` and the commit's full 40-digit hex id, and `\{commit}` is not one. Write the id; `git rev-parse \{commit}` prints it."

-- What a package whose name shadows [what] does to be declared, with the space
-- that sets it off: the thing it shadows is renamed (the stdlib's is not ours
-- to rename), or the package is.  A line whose path is no directory has no
-- package to rename: its own fault is the one to mend first.  A line in a
-- fetched copy, which is not edited, asks for another commit of the copy; what
-- the line shadows in the root package is not in the copy.
shadowRemedy : PackageNotes -> DepLine -> Shadowed -> String
shadowRemedy notes l what =
  let package = match l.dlSource
    GitSource _ _ =>
      "use a commit of the package whose `[package] name` is another name, and declare it under that name"
    _ =>
      "rename the package in \{l.dlRoot}/medaka.toml and declare it under its new name"
  let renamedPackage =
    "in which the package at \{l.dlRoot} has another name, declared under that name"
  let renamedThing = "in which \{shadowedText what} is renamed"
  let renamedBoth = "\{renamedThing}, or \{renamedPackage}"
  let absent = hasNote DirectoryAbsent notes l
  let copy = hasNote InFetchedCopy notes l
  match (what.shOwner, absent, copy)
    (StdlibPackage, True, _) => ""
    (StdlibPackage, False, False) => " To declare it, \{package}."
    (StdlibPackage, False, True) => " \{copyStep notes l renamedPackage ""}"
    (DeclaringPackage, True, True) => " \{copyStep notes l renamedThing ""}"
    (DeclaringPackage, False, True) => " \{copyStep notes l renamedBoth ""}"
    (RootPackage, False, True) =>
      " To declare it, rename \{shadowedText what}. \{copyStep notes l renamedPackage ""}"
    (_, True, _) => " To declare it, rename \{shadowedText what}."
    (_, False, _) =>
      " To declare it, rename \{shadowedText what}, or \{package}."

-- A line's source as the two-roots fault names it: a path as resolved, any
-- other line as written.
sourceText : DepLine -> String
sourceText l = match l.dlSource
  PathSource => l.dlRoot
  _ => l.dlPath

twoWhat : DepLine -> DepLine -> String
twoWhat a b = if isGitLine a || isGitLine b then "sources" else "directories"

isGitLine : DepLine -> Bool
isGitLine l = match l.dlSource
  GitSource _ _ => True
  _ => False

shadowText : PackageNotes -> String -> Shadowed -> String
shadowText _ name (Shadowed StdlibPackage ShadowModule _) =
  "a module `\{name}` of the stdlib"
shadowText _ name (Shadowed StdlibPackage ShadowDirectory _) =
  "a directory `\{name}` of the stdlib"
shadowText _ _ (Shadowed DeclaringPackage ShadowModule path) =
  "the module `\{path}` of this package"
shadowText _ _ (Shadowed DeclaringPackage ShadowDirectory path) =
  "the directory `\{path}` of this package"
shadowText notes _ (Shadowed RootPackage ShadowModule path) =
  "the module `\{path}` of the root package `\{rootPackageOf notes path}`"
shadowText notes _ (Shadowed RootPackage ShadowDirectory path) =
  "the directory `\{path}` of the root package `\{rootPackageOf notes path}`"

-- The name of the root package that holds the top-level entry [path].
rootPackageOf : PackageNotes -> String -> String
rootPackageOf notes path =
  let manifest = shadowedManifest path
  optionOrElse (_ => baseOf (dirOf path)) (lookupAssoc manifest notes.pnNames)

-- The manifest of the package whose top-level entry is [path].
shadowedManifest : String -> String
shadowedManifest path = "\{dirOf path}/medaka.toml"

packageOf : PackageNotes -> DepLine -> String
packageOf notes l = optionOr l.dlName (lookupAssoc l.dlManifest notes.pnNames)

lineRef : DepLine -> String
lineRef l = "\{l.dlManifest}:\{intToString l.dlLine}"

importErrorText : String -> String -> ImportTarget -> ImportNotes -> String
importErrorText written _ (NotInPackage name _) notes
  | written == name = match notes.inModules
    [] =>
      "import `\{written}`: `\{name}` is a package, not a module, and it has no modules."
    m :: _ =>
      "import `\{written}`: `\{name}` is a package, not a module. Import one of its modules, for example `import \{name}.\{m}`."
importErrorText written importer (NotInPackage name root) notes =
  let missing = optionOr written (Str.stripPrefix "\{name}." written)
  "import `\{written}`\{inImporter importer}: package `\{name}` (\{root}) has no module `\{missing}`. \{modulesText notes.inModules}"
importErrorText written importer (Undeclared l) notes =
  "import `\{written}`\{inImporter importer}: `\{l.dlName}` is a dependency of `\{noteText notes.inDeclarer}` (declared at \{lineRef l}); \{ownText notes} does not declare it. \{addLineText l.dlName notes}"
importErrorText written importer (OtherPackage file boundary) notes =
  let own = noteText notes.inImporter
  let rest =
    slashToDot (stripMdk (optionOr file (Str.stripPrefix "\{boundary}/" file)))
  let at = "import `\{written}`\{inImporter importer}: \{file} belongs to"
  match notes.inOwner
    None => "\{at} the stdlib, not to `\{own}`. Write `import \{rest}`."
    Some name => match notes.inRemedy
      OwnPackage =>
        "\{at} this package, `\{own}` (\{boundary}), which a dependency on its parent reaches. Write `import \{rest}`."
      SameName =>
        "\{at} a different package that is also named `\{own}` (\{boundary}), not to the one that imports it. \{packageStepText rest notes}"
      remedy =>
        let first =
          "\{at} package `\{name}` (\{boundary}), not to \{ownText notes}."
        "\{first} \{otherRemedyText name rest notes remedy}"
importErrorText written importer _ notes =
  "import `\{written}`\{inImporter importer}: no module `\{written}` in package `\{noteText notes.inImporter}` (\{noteText notes.inRoot}) or the stdlib. \{declaresText (noteText notes.inImporter) notes.inDeclares}"

-- The importer's package as a fault names it: by its name, and by its
-- directory when it has no manifest to hold the name.
ownText : ImportNotes -> String
ownText notes =
  let own = noteText notes.inImporter
  if notes.inHasManifest then
    "`\{own}`"
  else
    "`\{own}` (\{noteText notes.inRootDir})"

-- The step that makes an import of a file of the package [name] load.
otherRemedyText : String -> String -> ImportNotes -> OtherRemedy -> String
otherRemedyText _ rest notes (DeclaredAs k) =
  "`\{noteText notes.inImporter}` declares it as `\{k}`: write `import \{k}.\{rest}`."
otherRemedyText _ rest notes (Overridden k by path) =
  "`\{noteText notes.inImporter}` declares it as `\{k}`, but `\{by}` overrides `\{k}` to `\{path}`. \{packageStepText rest notes}"
otherRemedyText name _ notes (FetchedImporter why) =
  let fetched =
    "`\{noteText notes.inImporter}` is a fetched, immutable copy, so its manifest is not edited here"
  match why
    None =>
      "\{fetched}: use a commit of it whose `[dependencies]` hold `\{name} = \"\{noteText notes.inPath}\"`."
    Some reason =>
      "\{fetched}, and `\{name}` cannot be the key of that line: \{reason}. The package is renamed in its own manifest, and a commit of `\{noteText notes.inImporter}` declares it under its new name."
otherRemedyText name _ _ (FetchedBoundary (Some k)) =
  "`\{name}` is inside the fetched copy of `\{k}` and is reached through `\{k}`; a path into the cache is not a line to commit. Depend on `\{name}` from its own source, or use what `\{k}` offers."
otherRemedyText name _ _ (FetchedBoundary None) =
  "`\{name}` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `\{name}` from its own source."
otherRemedyText _ rest notes RenamePackage = packageStepText rest notes
otherRemedyText name _ notes AddLine = addLineText "\{name}" notes
otherRemedyText _ _ _ OwnPackage = ""
otherRemedyText _ _ _ SameName = ""
otherRemedyText _ _ _ NoRemedy = ""

-- Add the line `[key] = "<path>"` to the importer's manifest, which may not
-- exist yet.
addLineText : String -> ImportNotes -> String
addLineText key notes = addLineThen key notes "."

-- `addLineText`, ending in [tail].
addLineThen : String -> ImportNotes -> String -> String
addLineThen key notes tail =
  let line = "`\{key} = \"\{noteText notes.inPath}\"`"
  let manifest = noteText notes.inManifest
  if notes.inHasManifest then
    "Add \{line} under `[dependencies]` in \{manifest}\{tail}"
  else
    "Create \{manifest} with \{line} under `[dependencies]`\{tail}"

-- The step that makes an import of [rest] from a package the importer's
-- manifest does not declare load: a line under the package's own name, when a
-- manifest accepts it as a key (`inRename` is `None`), else the package is
-- renamed.
packageStepText : String -> ImportNotes -> String
packageStepText rest notes = match notes.inRename
  Some rename => rename
  None =>
    addLineThen
      (noteText notes.inOwner)
      notes
      ", then write `import \{noteText notes.inOwner}.\{rest}`."

-- A note a fault's wording reads; the fault's own arm fills every note it reads.
noteText : Option String -> String
noteText note = optionOr "" note

-- The sentence naming the dependencies a package declares.
declaresText : String -> List String -> String
declaresText package [] = "`\{package}` declares no dependencies."
declaresText package names =
  let quoted = joinWith ", " (map (n => "`\{n}`") names)
  "`\{package}` declares: \{quoted}."

-- The sentence naming a package's modules, at most [modulesShown] of them.
modulesText : List String -> String
modulesText [] = "It has no modules."
modulesText ms =
  let shown = take modulesShown ms
  let more = length ms - length shown
  let names = joinWith ", " (map (m => "`\{m}`") shown)
  if more > 0 then
    "Its modules: \{names} and \{intToString more} more."
  else
    "Its modules: \{names}."

modulesShown : Int
modulesShown = 20

inImporter : String -> String
inImporter "" = ""
inImporter importer = " in \{importer}"

-- The diagnostic a load error that names an import stands for: its code, its message,
-- the file it belongs to (the importing module, else [target]), the source the loader
-- parsed for that file when it kept one, and the span of the import.  A package
-- fault belongs to [target], with no span.  `None` for `LoadMsg` and
-- `LoadParseFailed`, which every surface renders on its own.  Every surface that
-- renders the other failures reads this, so they cannot drift apart.
export
loadErrorSite : String ->
  LoadError ->
  Option (DiagCode, String, String, Option String, Option Loc)
loadErrorSite target (err@(LoadUnknownModule _ path site)) = Some (
  RModuleLoad,
  loadErrorMessage err,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadCycle m path site) = Some (
  RModuleLoad,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadTestImport m path site) = Some (
  RTestModuleImport,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadNotImportable m path site) = Some (
  RModuleLoad,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadImport written path target2 site notes) = Some (
  RModuleLoad,
  importErrorText written path target2 notes,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadPackages errs notes) = Some (
  RPackageManifest,
  loadErrorMessage (LoadPackages errs notes),
  optionOr target (faultManifest errs),
  None,
  None,
)
loadErrorSite _ _ = None

-- The manifest a list of package faults belongs to: the first fault's.  Its line is
-- in the message, and no span is given because the source of the manifest is not
-- the one the diagnostic would be rendered against.
faultManifest : List PackageError -> Option String
faultManifest errs = do
  err <- head errs
  head (faultManifests err)

siteFile : String -> String -> Option (String, Loc) -> String
siteFile _ path (Some _) = path
siteFile target _ None = target

-- ── read-callback variant (B.10.5: unsaved-editor-buffer overrides) ──
--
-- A `String -> Option String` callback keyed by FILE PATH (`read : string ->
-- string option`).  `Some src` shadows the
-- on-disk file with an editor buffer that has not been saved yet; `None` falls
-- back to `readFile`.  This lets the LSP analyse a project against the documents
-- the client currently holds rather than the (possibly stale) disk copies.  The
-- purely additive (`loadProgramFilesE` below threads the callback through the same
-- topo-sort, so there is no second graph-walk to keep in sync).  `loadProgram` is
-- now a projection of this walk too (see below) — there is exactly ONE DFS.

-- The path selects a parser or a saved tree. Both must describe the supplied
-- bytes, including when the source comes from an unsaved buffer.
export type ModuleParser = String -> String -> <IO> Result ParseError (List Decl)

-- The decls of the module at [path], consulting the override callback first (so
-- an unsaved buffer wins), then disk.  `read` is the path-keyed override;
-- `parseFn` is the non-panicking parser to apply (so the located variant can carry
-- real ELoc spans via parseLocatedResult while the plain variant uses
-- placeholder-loc parseResult).  A parse failure becomes a `LoadParseFailed`
-- tagged with this module's path and the exact source `parseFn` saw.
readModuleAt : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  <IO> Result LoadError (List Decl)
readModuleAt parseFn read path = match read path
  Some src => parsedModule parseFn path src
  None => match readTargetE path
    Err None => Err (LoadMsg (sourceNotUtf8Message path))
    Err (Some e) => Err (LoadMsg "\{path}: \{e}")
    Ok src => parsedModule parseFn path src

-- Parse one module's source, tagging a failure with the module it came from.
-- The single place a `ParseError` is promoted to a `LoadError`, so both the
-- buffer-override and the on-disk arm attribute identically.
parsedModule : ModuleParser ->
  String ->
  String ->
  <IO> Result LoadError (List Decl)
parsedModule parseFn path src =
  noteLoadedSource path src
  mapErr (LoadParseFailed path src) (parseFn path src)

-- ── loaded-source side table ───────────────────────────────────────────────
-- What the loader recorded for its most recent loads, in one cell:
--   * path -> the EXACT source the loader parsed for it most recently.  Read by
--     the typechecker's module-chain memo (driver/diagnostics.mdk
--     `moduleStepKey`), which keys a module's memoized check on the content the
--     loader actually parsed, and by `readDiagSrc`, which renders from it —
--     re-reading the file after the load could race an edit and key or render
--     the wrong content.
--   * module key -> (file, home root) of the module a load gave that key, so
--     the trust predicates (`judgedModsGo`) judge the file a module was read
--     from and the package the mint put it in, rather than whatever its key
--     resolves to.  Keys are injective over a load, so each key has one row.
--   * `names` holds, per module key, the name the project calls the module by
--     (`projectName`), which is what a capability policy writes in front of a
--     label the module declares.
-- A load that returns narrows both to that graph (`settleLoad`), so they are
-- bounded by the graph and no graph size evicts a module mid-load.
data LoadedText = { source : String, digest : Ref (Option String) }

data LoadRecords = {
  sources : OrdMap LoadedText,
  homes : OrdMap (String, String),
  names : OrdMap String,
}

loadedSourcesRef : Ref LoadRecords
loadedSourcesRef = Ref noLoadRecords

noLoadRecords : LoadRecords
noLoadRecords =
  LoadRecords { sources = omEmpty, homes = omEmpty, names = omEmpty }

export
clearLoadedSourceRecords : Unit -> Unit
clearLoadedSourceRecords () = loadedSourcesRef := noLoadRecords

noteLoadedSource : String -> String -> Unit
noteLoadedSource path src =
  let records = !loadedSourcesRef
  match omLookup path records.sources
    Some old if old.source == src => ()
    _ =>
      let row = LoadedText { source = src, digest = Ref None }
      loadedSourcesRef :=
        { records | sources = omInsert path row records.sources }

noteLoadedHome : String -> String -> String -> Unit
noteLoadedHome key path homeRoot =
  let records = !loadedSourcesRef
  loadedSourcesRef :=
    { records | homes = omInsert key (path, homeRoot) records.homes }

noteLoadedName : String -> String -> Unit
noteLoadedName key name =
  let records = !loadedSourcesRef
  loadedSourcesRef := { records | names = omInsert key name records.names }

-- The name the project calls the module keyed `key` by, as the last load
-- recorded it (`projectName`); the key itself for a module no load minted.
export
moduleNameOf : String -> String
moduleNameOf key = optionOr key (omLookup key (!loadedSourcesRef).names)

-- The source the loader last parsed for `path` (None if it never did).
export
loadedSourceOf : String -> Option String
loadedSourceOf path =
  map (row => row.source) (omLookup path (!loadedSourcesRef).sources)

-- The saved syntax, interface and package readers verify the same input bytes.
-- A caller holding an older load may still ask for its digest after an edit.
export
loadedSourceDigest : String -> String -> String
loadedSourceDigest path src = match omLookup path (!loadedSourcesRef).sources
  Some row if row.source == src => match !row.digest
    Some digest => digest
    None =>
      let digest = sha256Hex src
      row.digest := Some digest
      digest
  _ => sha256Hex src

loadedHomeOf : String -> Option (String, String)
loadedHomeOf key = omLookup key (!loadedSourcesRef).homes

-- A module as the loader hands it over: its id, its path and its declarations.
export type LoadedDecls = (String, String, List Decl)

-- The load returned `acc`: keep only the records of its modules, so what an
-- earlier load left behind is released while a later read of this graph still
-- finds every module.  A failed load settles nothing, because its caller keeps
-- rendering the last good graph.  Returns the sources kept.
settleLoad : List (String, String, List Decl) -> List String
settleLoad acc =
  let kept = loadedPairs acc
  loadedSourcesRef := LoadRecords {
    sources = omFromPairs kept omEmpty,
    homes = omFromPairs (loadedHomes acc) omEmpty,
    names =
      omFromPairs (map ((key, _, _) => (key, moduleNameOf key)) acc) omEmpty,
  }
  map ((_, row) => row.source) kept

loadedPairs : List (String, String, List Decl) -> List (String, LoadedText)
loadedPairs mods =
  let sources = (!loadedSourcesRef).sources
  filterMap
    ((_, path, _) => map (row => (path, row)) (omLookup path sources))
    mods

loadedHomes : List (String, String, List Decl) ->
  List (String, (String, String))
loadedHomes mods =
  flatMap
    ((key, _, _) => toList (map (home => (key, home)) (loadedHomeOf key)))
    mods

-- ── module ids: the mint and the import rewrite ─────────────────────────────
--
-- Which file an import reads is the package graph's answer: `resolveImport`
-- from the importing module's package context (`driver/package_graph.mdk`).
-- An import reaches a file only inside one package, so a dependency inside
-- the project tree is reached by its name only: its directory spelling passes
-- its root and is refused.
-- The walk follows each import to that file and mints the file's `ModuleId`
-- (`mintImported`) from the realpath of the file and the load's `MintScope`,
-- which is fixed before the walk starts.  The importing module, the import's
-- spelling and the root that resolved it do not enter, so a file has one id in
-- a load, the entry included (`mintEntry`), with one exception: a file whose
-- realpath leaves every root is named by the path its import resolved, so two
-- symlinks to it give it two ids.  The walk dedups, detects cycles and records
-- trust by that id, never by a string, and never resolves a key back to a file.
-- Each `DUse` is rewritten to the module's `moduleKey`, which is what resolve,
-- typecheck and eval key on.
--
-- A module keeps its dotted spelling as its key unless another module of the
-- load could have that spelling (`spellingTaken`); then it is `ModuleFile`
-- and its key is its path.  That covers a user module named like a stdlib
-- module, a dotted file or directory name, which `slashToDot` cannot tell
-- from a separator, a spelling the name of any dependency of the load
-- captures, two dependency packages declared under one name, and two
-- unrelated search roots holding one path.  The stdlib always keeps its
-- spelling, so adding a stdlib module re-keys a same-named user module.

splitDot : String -> List String
splitDot s = splitOnChar "." s

-- What a load mints ids against, fixed before the walk so that a file's id
-- does not depend on which module imported it, how the import spelled it or
-- the order of the roots: the canonical stdlib root (the last root the load
-- was given, none when it was given no root), the other roots
-- canonicalized, the load's dependency packages as (name, canonical root),
-- one per root, and every dependency name declared anywhere in the load.  A
-- load given one root takes it as the stdlib, so its files are `StdlibHome`
-- and `spellingTaken` rules (b) to (e) never apply to them.
data MintScope = {
  stdlibRoot : Option String,
  searchRoots : List String,
  packages : List (String, String),
  depNames : List String,
  -- The real paths the load has found: the walk asks through it.
  real : RealPaths,
}

mintScopeOf : List (String, String) -> List String -> <IO> MintScope
mintScopeOf = mintScopeIn (newRealPaths ())

-- `mintScopeOf` for a load that asks for real paths through [real].
mintScopeIn : RealPaths ->
  List (String, String) ->
  List String ->
  <IO> MintScope
mintScopeIn real deps roots =
  let decls = dependencyDecls deps
  let cStdlib = match reverseL roots
    [] => None
    r :: _ => Some (realPathIn real r)
  MintScope {
    stdlibRoot = cStdlib,
    searchRoots = filter (r => Some r /= cStdlib) (map (realPathIn real) roots),
    packages = firstNamePerRoot decls,
    depNames = sortUniqS (map fst decls),
    real = real,
  }

-- The search root a module's imports resolve from (`contextRootOf`): the last
-- entry of `roots` that physically contains the file (realpath-compared, with
-- the trailing `/` so `<r>/test` never claims `<r>/test.mdk`).  `None` = no
-- root contains it.
--
-- Last, because `roots` is ordered narrowest-project-scope-first with the
-- stdlib last: `[entryDir, projRoot, stdlibDir]` on check and run,
-- `inputRoots ++ [compilerDir, stdlibDir]` on build (`driver/build_cmd.mdk`).
-- Taking the last containing root picks `projRoot` over `entryDir` for a file
-- under both, so `src/util.mdk` resolves its imports in one context whether it
-- was imported as `util` or as `src.util`; and it picks the stdlib over
-- `projRoot` when the stdlib lies inside the project tree, so a stdlib module
-- resolves its imports in the stdlib.
canonRootFor : RealPaths -> List String -> String -> <IO> Option String
canonRootFor real roots cPath = go roots None
  where
    go [] best = best
    go (r :: rs) best =
      let cr = realPathIn real r
      if startsWith (stringConcat [cr, "/"]) cPath then
        go rs (Some cr)
      else
        go rs best

-- Every dependency declaration of a load as (name, canonical root): the entry
-- project's `deps`, then, breadth first, the manifest of each package reached
-- for the first time, each in declaration order.  These include a line the
-- entry's manifest overrides, which the package graph never follows, so the
-- mint's rules (`spellingTaken`) see every directory a name was declared for
-- and do not depend on which one the graph chose; they are read once, before
-- the walk.  Roots are compared by realpath, so the entry's
-- `parsec = "../parsec"` and a transitive `parsec = "../../lib/parsec"` that
-- names the same directory are one package.
dependencyDecls : List (String, String) -> <IO> List (String, String)
dependencyDecls deps = go omEmpty deps
  where
    go _ [] = []
    go seen ((name, root) :: rest) =
      let cRoot = canonicalOrSelf root
      match omLookup cRoot seen
        Some _ => (name, cRoot) :: go seen rest
        None =>
          (name, cRoot) :: go (omInsert cRoot name seen) (rest ++ readDeps root)

-- One row per canonical root, with the first name declared for it.  The
-- entry's declarations come first, so a package the entry declares is spelled
-- by the entry's name for it.
firstNamePerRoot : List (String, String) -> List (String, String)
firstNamePerRoot decls = go omEmpty decls
  where
    go _ [] = []
    go seen ((name, cRoot) :: rest) = match omLookup cRoot seen
      Some _ => go seen rest
      None => (name, cRoot) :: go (omInsert cRoot name seen) rest

-- `cPath` below the canonical root `cRoot` as segments, `.mdk` dropped: the
-- segments `moduleIdOfPath [cRoot] cPath` joins with dots.
segmentsUnder : String -> String -> List String
segmentsUnder cRoot cPath = segmentsBelow [cRoot] cPath

-- `path` below the first of `roots` containing it as segments, `.mdk` dropped.
segmentsBelow : List String -> String -> List String
segmentsBelow roots path =
  relUnderRoots roots path |> stripMdk |> splitOnChar "/"

-- The id of the file at `path`, which an import resolved under `owningRoot`,
-- and the canonical root of its home, which trust judges.  The id is read
-- from the file's realpath (`fileHome`), not from `owningRoot`.  A file whose
-- realpath leaves every root, through a symlinked directory or file, is named
-- by the path the import resolved with its root canonicalized, so it keeps
-- the spelling it was imported by.
mintImported : MintScope -> String -> String -> <IO> (ModuleId, String)
mintImported scope path owningRoot =
  let cPath = realPathIn scope.real path
  match mintAt scope cPath cPath
    Some minted => minted
    None =>
      optionOr
        (ModuleFile cPath, owningRoot)
        (mintSpelled scope cPath owningRoot path)

-- `mintAt` measured at `path`, the file at `cPath` as spelled below `root`,
-- with `root` canonicalized: the id of a file whose realpath leaves every root.
mintSpelled : MintScope ->
  String ->
  String ->
  String ->
  <IO> Option (ModuleId, String)
mintSpelled scope cPath root path =
  mintAt
    scope
    cPath
    "\{realPathIn scope.real root}/\{relUnderRoots [root] path}"

-- The id of the file at the canonical path `cPath`, measured at `at`, which
-- is `cPath` itself or an import's spelling of it, with the root of its home.
-- `None` when no root holds `at`.
mintAt : MintScope -> String -> String -> <IO> Option (ModuleId, String)
mintAt scope cPath at =
  map
    ((home, cRoot) => (
      spelledOrFile scope cPath (ModuleAt home (segmentsUnder cRoot at)),
      cRoot,
    ))
    (fileHome scope at)

-- The home of the file at `at` and the root its segments are measured from:
-- the stdlib's when it lies under the stdlib root; else the innermost
-- dependency package holding it, unless the outermost search root holding it
-- is that package's root or lies inside it; else that outermost search root.
-- Every root holding one file lies on its path, so neither the order of the
-- roots nor the root an import resolved under decides the home.  A dependency
-- inside the project tree is the dependency's, and an import reaches it by its
-- name only (`resolveImport`).  `src/util.mdk` under a project root is
-- `src.util` whether it was imported as `util` from `src/` or as `src.util`.
fileHome : MintScope -> String -> Option (ModuleHome, String)
fileHome scope at = match find (c => underDir c at) (toList scope.stdlibRoot)
  Some cStdlib => Some (StdlibHome, cStdlib)
  None =>
    let search = fold (outerOf at) None scope.searchRoots
    match fold (innerPackageOf at) None scope.packages
      Some (name, cRoot) =>
        if packageWins cRoot search then
          Some (DependencyHome name cRoot, cRoot)
        else
          map rootHome search
      None => map rootHome search

rootHome : String -> (ModuleHome, String)
rootHome r = (RootHome r, r)

-- Both roots hold the file, so the longer one lies inside the other.
packageWins : String -> Option String -> Bool
packageWins _ None = True
packageWins cRoot (Some r) = stringLength cRoot > stringLength r

outerOf : String -> Option String -> String -> Option String
outerOf cPath best r =
  if not (underDir r cPath) then
    best
  else match best
    Some b => if stringLength b <= stringLength r then best else Some r
    None => Some r

innerPackageOf : String ->
  Option (String, String) ->
  (String, String) ->
  Option (String, String)
innerPackageOf cPath best (name, cRoot) =
  if not (underDir cRoot cPath) then
    best
  else match best
    Some (_, b) =>
      if stringLength b >= stringLength cRoot then best else Some (name, cRoot)
    None => Some (name, cRoot)

-- The entry's id: the one an import of the file at `path` gets (`mintImported`),
-- `root` being the root that holds it.  Text with no file behind it keeps the id
-- it is spelled by, below the first root holding that spelling.
mintEntry : MintScope ->
  List String ->
  String ->
  String ->
  String ->
  <IO> ModuleId
mintEntry scope roots entry path root =
  if entry == stdinEntry || isNone (entryDirectory entry) then
    ModuleAt (entryHome scope roots entry) (segmentsBelow roots entry)
  else
    fst (mintImported scope path root)

-- The home of the entry, from the first root holding its path as typed
-- (`entryUnder`), so an entry typed relative to the working directory
-- (`x.mdk`, root `.`) is at home in the working directory's realpath, as an
-- import of the same file is.  An entry no root holds was read as an import
-- spelling (`walkFromEntry`) and is `RootHome ""`, which `spellingTaken` rule
-- (d) treats as holding every absolute root.
entryHome : MintScope -> List String -> String -> <IO> ModuleHome
entryHome scope roots0 entry = go roots0
  where
    go [] = RootHome ""
    go (r :: rs) =
      if entryUnder r entry then
        let cr = canonicalOrSelf r
        if Some cr == scope.stdlibRoot then StdlibHome else RootHome cr
      else
        go rs

-- `id` when its dotted spelling can name this module alone, else the file's
-- own path (see the section comment).
spelledOrFile : MintScope -> String -> ModuleId -> <IO> ModuleId
spelledOrFile scope cPath id =
  if spellingTaken scope cPath id then ModuleFile cPath else id

-- The name the project calls a module of the load by: its dotted spelling
-- where that names it alone among the project's modules and its dependencies',
-- else its file's path from the project's directory, which holds a `/` and so
-- is no module's spelling.  A project module spelled like a stdlib module has
-- another key than its spelling, and keeps the spelling as its name: the stdlib
-- declares nothing a policy names.  No name depends on where the project lies.
projectName : MintScope -> ModuleId -> <IO> String
projectName _ (id@(ModuleAt _ _)) = moduleKey id
projectName scope (ModuleFile cPath) =
  let byFile = relativeBetween (optionOr "" (last scope.searchRoots)) cPath
  match fileHome scope cPath
    None => byFile
    Some (home, cRoot) =>
      let id = ModuleAt home (segmentsUnder cRoot cPath)
      if spellingShared scope cPath id then byFile else moduleKey id

-- The module keyed `key` is a scratch copy of the file at `real`, a probe
-- `medaka test` built around its tests: the project calls it what it calls that
-- file.
export
noteStandIn : String -> String -> String -> <IO> Unit
noteStandIn stdlibDir key real =
  let deps = readDeps (findProjectRootOrSelf (entryDirOf stdlibDir real))
  let scope = mintScopeOf deps (targetSearchRoots stdlibDir real)
  let cPath = canonicalOrSelf real
  let id = optionOr (ModuleFile cPath) (map fst (mintAt scope cPath cPath))
  noteLoadedName key (projectName scope id)

-- Whether the dotted spelling of `id`, the module at `cPath`, cannot be its
-- key because another module of the load could be spelled that way: (a) a
-- segment holds a dot, or the dependency name it is spelled under is not a
-- plain name, so the spelling reads as another path; (b) the stdlib has a
-- module of that spelling and this is not it; (c) it is a search root's
-- module whose first segment names a dependency declared anywhere in the
-- load; (d) another search root, not inside this module's own root, holds a
-- different file at that path; (e) another dependency package spelled by the
-- same name holds a different file at that path.
spellingTaken : MintScope -> String -> ModuleId -> <IO> Bool
spellingTaken _ _ (ModuleFile _) = False
spellingTaken scope cPath (ModuleAt home segments) =
  home /= StdlibHome
      && stdlibHas scope.stdlibRoot (moduleKey (ModuleAt home segments))
    || spellingShared scope cPath (ModuleAt home segments)

-- `spellingTaken` but for rule (b).
spellingShared : MintScope -> String -> ModuleId -> <IO> Bool
spellingShared _ _ (ModuleFile _) = False
spellingShared scope cPath (ModuleAt home segments) =
  any (seg => Str.contains "." seg) segments
    || notPlainName home
    || homeSpellingTaken
      scope.searchRoots
      scope.packages
      scope.depNames
      cPath
      home
      segments

notPlainName : ModuleHome -> Bool
notPlainName (DependencyHome name _) =
  name == "" || Str.contains "." name || Str.contains "/" name
notPlainName _ = False

stdlibHas : Option String -> String -> <IO> Bool
stdlibHas None _ = False
stdlibHas (Some cStdlib) s = fileExists (fileOfModuleId cStdlib s)

-- Rules (c) to (e) of `spellingTaken`, which compare a module with the other
-- roots of its kind.
homeSpellingTaken : List String ->
  List (String, String) ->
  List String ->
  String ->
  ModuleHome ->
  List String ->
  <IO> Bool
homeSpellingTaken roots _ depNames cPath (RootHome own) segments =
  namesDependency depNames segments
    || any (otherRootHas own cPath (joinDot segments)) roots
homeSpellingTaken _ packages _ cPath (DependencyHome name own) segments =
  any (otherPackageHas name own cPath (joinDot segments)) packages
homeSpellingTaken _ _ _ _ StdlibHome _ = False

namesDependency : List String -> List String -> Bool
namesDependency depNames (first :: _ :: _) = contains first depNames
namesDependency _ _ = False

-- `r` is a search root other than `own` and not inside it, holding a file at
-- `s` other than `cPath`.
otherRootHas : String -> String -> String -> String -> <IO> Bool
otherRootHas own cPath s r =
  r /= own && not (underDir own r) && holdsOtherFile cPath s r

-- Whether the root `r` holds a file at `s` other than `cPath`.
holdsOtherFile : String -> String -> String -> <IO> Bool
holdsOtherFile cPath s r =
  let p = fileOfModuleId r s
  fileExists p && canonicalOrSelf p /= cPath

-- `(n, r)` is a dependency package other than `own` spelled `name`, holding a
-- file at `s` other than `cPath`.
otherPackageHas : String ->
  String ->
  String ->
  String ->
  (String, String) ->
  <IO> Bool
otherPackageHas name own cPath s (n, r) =
  n == name && r /= own && holdsOtherFile cPath s r

-- The key a load with `deps` and the search `roots` (the stdlib root last)
-- gives the module in the file at `path` when an import reaches it: the
-- mint's own answer, so a file whose dotted spelling names another module is
-- keyed by its path here as the walk keys it.  This is how a module outside
-- the loader turns a file into a key: a tool that enumerates files, and the
-- test driver for a single-file target.  A caller with one root and no
-- stdlib passes that root alone; its files then keep their dotted spellings,
-- except one with a dot in a segment.  A file whose realpath leaves every
-- root, through a symlinked directory or file, is named by `path` below the
-- first root it is spelled under, as `mintImported` names it by the path its
-- import resolved; so `path` must be spelled as an import reaches the file
-- (below a root, not resolved), and a caller that passes a realpath gets the
-- realpath's answer.  A file outside every root under both spellings is keyed
-- by its path.
export
canonicalPathId : List (String, String) -> List String -> String -> <IO> String
canonicalPathId deps roots path =
  let scope = mintScopeOf deps roots
  let cPath = canonicalOrSelf path
  let minted = match mintAt scope cPath cPath
    Some m => Some m
    None =>
      flatMap
        (root => mintSpelled scope cPath root path)
        (find (root => underDir root path) roots)
  moduleKey (optionOr (ModuleFile cPath) (map fst minted))

-- The file an `import` spelled `spelling` reads in a load with `deps` and the
-- search `roots`: a declared dependency's module when its first segment is a
-- declared name, else the first root holding it (`resolveImport`).  This is how a module outside the loader turns a module name
-- into a file.
export
moduleFileOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
moduleFileOf deps roots spelling =
  match resolveImport (declaredContext deps roots) spelling
    Found file _ => Some file
    _ => None

-- Whether an `import` spelled [mid], the id of a module of the stdlib, reads that
-- module in a load over the search [roots], whose last is the stdlib: a project's
-- own file of the spelling is read before it.  No dependency has such a name.
export
readsStdlib : List String -> String -> <IO> Bool
readsStdlib roots mid = match last roots
  Some stdlibDir =>
    map canonicalOrSelf (moduleFileOf [] roots mid)
      == Some (canonicalOrSelf (fileOfModuleId stdlibDir mid))
  None => False

-- The spelling an `import` in a load with `deps` and the search `roots` reaches
-- the file at `path` by: the first of its paths below a dependency's root
-- (prefixed by the dependency's name), then below a search root, written with
-- dots, whose segments are each one import identifier and which
-- `moduleFileOf` resolves back to that file, compared by realpath.  `Err`
-- says why there is none.  This is how a module outside the loader turns a
-- file into an import it can write.
export
importSpellingOf : List (String, String) ->
  List String ->
  String ->
  <IO> Result String String
importSpellingOf deps roots path =
  let cPath = canonicalOrSelf path
  let paths =
    flatMap (depSpelling cPath) deps ++ flatMap (rootSpelling cPath) roots
  match paths
    [] => Err "no search root holds it"
    first :: _ => match filter (all isImportSegment) paths
      [] =>
        let bad = optionOr "" (find (seg => not (isImportSegment seg)) first)
        Err
          "no import can write its path below a search root, because `\{bad}` is not one identifier"
      written@(shown :: _) =>
        match find (readsFile deps roots cPath) (map joinDot written)
          Some spelling => Ok spelling
          None => Err (readsOther deps roots (joinDot shown))

-- Why the import spelled `spelling` does not reach the file it spells.
readsOther : List (String, String) -> List String -> String -> <IO> String
readsOther deps roots spelling = match moduleFileOf deps roots spelling
  Some file =>
    "the import `\{spelling}` reads `\{canonicalOrSelf file}` instead"
  None => "the import `\{spelling}` reads no module"

depSpelling : String -> (String, String) -> <IO> List (List String)
depSpelling cPath (name, root) =
  let cRoot = canonicalOrSelf root
  if underDir cRoot cPath then [name :: segmentsUnder cRoot cPath] else []

rootSpelling : String -> String -> <IO> List (List String)
rootSpelling cPath root =
  let cRoot = canonicalOrSelf root
  if underDir cRoot cPath then [segmentsUnder cRoot cPath] else []

-- `seg` written alone as an import's module path parses back as that one
-- segment.
isImportSegment : String -> Bool
isImportSegment seg = match parseResult "import \{seg} as M"
  Ok [DUse _ (UseAlias [written] _) _] => written == seg
  _ => False

readsFile : List (String, String) ->
  List String ->
  String ->
  String ->
  <IO> Bool
readsFile deps roots cPath spelling =
  map canonicalOrSelf (moduleFileOf deps roots spelling) == Some cPath

-- The canonical directory [cr] as the load spells it: [found], the root a file
-- was found under, when it names [cr], else the first of [roots] that does.  A
-- load may name one directory twice, relatively and absolutely; the canonical
-- form decides which package a module is in, and the written form is the one
-- its own imports resolve under, so the paths they record keep the spelling of
-- the roots they were found under.
writtenRoot : RealPaths -> String -> List String -> String -> <IO> String
writtenRoot real found roots cr =
  if realPathIn real found == cr then found else firstNaming real cr roots

firstNaming : RealPaths -> String -> List String -> <IO> String
firstNaming real cr roots =
  optionOr cr (find (r => realPathIn real r == cr) roots)

-- Whether the dotted spelling [c] of the file [cPath] resolves back, from
-- [ctx], to that file.  `moduleIdOfPath` is lossy (`slashToDot` cannot tell a
-- `.` in a directory name from a separator), and read as an import a declared
-- dependency name comes first and every dot separates directories.  The
-- shapes it declines: a dependency named after the entry's own directory
-- (declared `src = "./other"`, entry `src/main.mdk`, `import util` spelled
-- `src.util`), and an entry in a dotted directory (`a.b/main.mdk`, `import
-- helper` spelled `a.b.helper`, read as `a/b/helper.mdk`).
canonRoundTrips : RealPaths -> PackageCtx -> String -> String -> <IO> Bool
canonRoundTrips real ctx c cPath = match resolveImport ctx c
  Found p2 _ => realPathIn real p2 == cPath
  _ => False

-- The root whose package's context the imports of the module at [path]
-- resolve in, for an import resolved under [found] to a file whose home has
-- the root [homeRoot] (`mintImported`).  It is read from the home, not from
-- the import that reached the file, because the file is one module however it
-- was spelled: [homeRoot] when it is a dependency package's root, as the load
-- writes it (`writtenRoot`); else the last load root that contains the file
-- (`canonRootFor`), as the load writes it, when the file's spelling under that
-- root resolves back to it from that root's own context (`canonRoundTrips`);
-- else, when a load root contains the file but its spelling there does not
-- resolve back, [found], the only context that reads the file's own siblings:
-- a file in a dotted directory (`a.b/helper.mdk`, spelled `a.b.helper`, which
-- reads back as `a/b/helper.mdk`);
-- else, when no load root contains it (a link to a file outside every root),
-- [homeRoot] as the load writes it, which is what the same file placed at its
-- home would resolve in.  A link into another package's directory reaches
-- none of these: `resolveImport` judges a file by its real path too, and
-- faults it.  So a dependency inside the project tree resolves its imports in
-- its own package.  A file under the entry's directory reached as `util` and
-- as `src.util` resolves its imports in one context.  Which context a
-- module resolves in is the package graph's rule; the module's key is the
-- mint's.
contextRootOf : PackageGraph ->
  List String ->
  String ->
  String ->
  String ->
  <IO> String
contextRootOf graph roots path found homeRoot =
  let real = realPathsOf graph
  match rootName graph homeRoot
    Some _ => writtenRoot real found roots homeRoot
    None =>
      let cPath = realPathIn real path
      match canonRootFor real roots cPath
        None => writtenRoot real found roots homeRoot
        Some cr =>
          let written = writtenRoot real found roots cr
          if canonRoundTrips
            real
            (contextOf graph written)
            (moduleIdOfPath [cr] cPath)
            cPath then
            written
          else
            found

-- The test-sibling relation: `path` is the sibling of the file `<dir>/<m>.mdk` exactly
-- when it is `<dir>/<m>_test.mdk`, `m` does not itself end in `_test` (one level only),
-- the subject exists, and both lie in one directory after `canonicalizePath` (so in
-- one project).  Answers the subject's key (`canonicalPathId`).  The relation is
-- physical, never a module-id comparison: stdlib ids are bare names, so a user root's
-- `net_test.mdk` is not the sibling of stdlib `net`.
export
siblingSubjectId : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
siblingSubjectId deps roots path =
  let cPath = canonicalOrSelf path
  let cDir = parentDir cPath
  flatMap
    (subject =>
      let subjectPath = stringConcat [cDir, "/", subject]
      if not (fileExists subjectPath) then
        None
      else
        let cSubject = canonicalOrSelf subjectPath
        if parentDir cSubject == cDir then
          Some (canonicalPathId deps roots cSubject)
        else
          None)
    (siblingSubjectName (dropPrefix (stringLength cDir + 1) cPath))

-- The graph's test sibling pairs: every module, wherever it
-- sits in the graph, whose file is the test sibling of a module the graph loaded
-- (`siblingSubjectId`, with the dependency roots the loader read for it).  They are
-- read here, apart from the drivers that check a graph, so that a tool which only
-- reads a graph's names (`tools/refindex.mdk`) imports no checker.
export
siblingPairsOf : List String ->
  List (String, String, List Decl) ->
  <IO> List SiblingPair
siblingPairsOf roots mods =
  flatMap ((mid, path, _) => siblingPairFor roots mods mid path) mods

-- Module [mid]'s pair when the file at [path] is a test sibling whose subject is
-- among [mods].  Only a `_test.mdk` file reads its project's dependency roots.
export
siblingPairFor : List String ->
  List (String, String, List Decl) ->
  String ->
  String ->
  <IO> List SiblingPair
siblingPairFor roots mods mid path =
  if endsWith "_test.mdk" (canonicalOrSelf path) then
    let home = entryDirOfRoots roots path
    let deps = readDeps (findProjectRootOrSelf home)
    match siblingSubjectId deps roots path
      Some subject =>
        if anyList ((m, _, _) => m == subject) mods then
          [SiblingPair { spSibling = mid, spSubject = subject }]
        else
          []
      None => []
  else
    []

-- `foo_test.mdk` → `foo.mdk`; a name without the `_test.mdk` suffix, or whose
-- subject would itself be a test file, has no subject.
siblingSubjectName : String -> Option String
siblingSubjectName file =
  Str.stripSuffix testFileSuffix file
    |> flatMap (stem =>
      if endsWith "_test" stem || stringLength stem == 0 then
        None
      else
        Some "\{stem}.mdk")

-- rewrite a UsePath so its `useModId` yields the canonical id `c`, preserving
-- the imported member list / wildcard / alias / single name.  (For UseName the
-- imported NAME is the last segment; the module path is the prefix — so appending
-- the original last segment onto `splitDot c` makes `useModId` recover `c`.)
-- A one-segment `UseName` is the module itself and names no member, so it
-- becomes the one segment `c`, dots included: `useModId` reads a single
-- segment whole.
rewriteUsePath : String -> UsePath -> UsePath
rewriteUsePath c (UseName [_]) = UseName [c]
rewriteUsePath c (UseName ns) = UseName (splitDot c ++ [lastOr "" ns])
rewriteUsePath c (UseGroup _ ms) = UseGroup (splitDot c) ms
rewriteUsePath c (UseWild _) = UseWild (splitDot c)
rewriteUsePath c (UseAlias _ a) = UseAlias (splitDot c) a

-- ── import edges ─────────────────────────────────────────────────────────────

-- "core" is the implicit prelude — its names are already in scope, so an
-- `import core.{…}` is a no-op the loader must skip (else it duplicates).
directImports : List Decl -> List ImportSpelling
directImports [] = []
directImports ((DUse _ path _) :: rest) =
  if namesPrelude path then
    directImports rest
  else
    importSpelling (useModId path) path :: directImports rest
directImports ((DAttrib _ d) :: rest) = directImports (d :: rest)
directImports (_ :: rest) = directImports rest

-- Whether [path] can name the prelude alone.  `import core.b` reads the module
-- `core.b` when there is one, as every `import a.b` does.
export
namesPrelude : UsePath -> Bool
namesPrelude (UseName (_ :: _ :: _)) = False
namesPrelude path = useModId path == "core"

-- The module an import may read.  `import a.b` reads the module `a.b` when
-- there is one, and otherwise takes the name `b` from the module `a`; every
-- other form names its one module.
data ImportSpelling = ReadsModule String | ModuleElseName String String

importSpelling : String -> UsePath -> ImportSpelling
importSpelling m (UseName (ns@(_ :: _ :: _))) = ModuleElseName (joinDot ns) m
importSpelling m _ = ReadsModule m

-- The modules each import of [prog] may read, as written: the first that exists is the
-- one it reads.  A tool that asks what a load would read without making one uses this.
export
importSpellings : List Decl -> List (List String)
importSpellings prog = map spelled (directImports prog)
  where
    spelled (ReadsModule m) = [m]
    spelled (ModuleElseName whole "core") = [whole]
    spelled (ModuleElseName whole m) = [whole, m]

-- One import of a module as the walk carries it, with the spelling it was
-- written with and whether that spelling is the whole of an `import a.b`
-- ([nested]): the module it resolved to, with its id, its file, the root
-- whose package's context the module's own imports resolve in
-- (`contextRootOf`) and the root of its home, which trust judges; or what it
-- resolved to instead, with the root of the importing module, which says
-- whose package it failed in.
data ImportEdge =
  | EdgeTo {
    written : String,
    nested : Bool,
    id : ModuleId,
    file : String,
    contextRoot : String,
    homeRoot : String,
  }
  | EdgeMissing String String ImportTarget
  -- an `import core.b` that names `b` of the prelude, which no load visits
  | EdgeToPrelude

-- The import edges of a module's decls, in import order, each resolved once
-- from [ctx], the context of the module's own root [ownRoot].
importEdges : MintScope ->
  PackageGraph ->
  List String ->
  String ->
  PackageCtx ->
  List Decl ->
  <IO> List ImportEdge
importEdges scope graph roots ownRoot ctx prog = map edgeOf (directImports prog)
  where
    edgeOf (ReadsModule m) = edgeTo False m (resolveImport ctx m)
    edgeOf (ModuleElseName whole m) = match resolveImport ctx whole
      target@(Found _ _) => edgeTo True whole target
      _ if m == "core" => EdgeToPrelude
      _ => edgeTo False m (resolveImport ctx m)
    edgeTo nested m (Found file found) =
      let (id, homeRoot) = mintImported scope file found
      EdgeTo {
        written = m,
        nested = nested,
        id = id,
        file = file,
        contextRoot = contextRootOf graph roots file found homeRoot,
        homeRoot = homeRoot,
      }
    edgeTo _ m target = EdgeMissing m ownRoot target

-- [prog] with each top-level `DUse` rewritten to the key of the module its
-- edge resolved to, unchanged when the key is its own spelling or the import
-- resolved to nothing.  An `import a.b` that read the module `a.b` becomes
-- the one-segment import of that module, the form `useModId` reads whole.
-- [edges] are `importEdges` of [prog], so they pair with its `DUse`s in order.
rewriteDecls : List ImportEdge -> List Decl -> List Decl
rewriteDecls edges prog =
  if any importKeyChanged edges then rewriteImports edges prog else prog

importKeyChanged : ImportEdge -> Bool
importKeyChanged (EdgeTo { written, nested, id }) =
  nested || moduleKey id /= written
importKeyChanged (EdgeMissing _ _ _ | EdgeToPrelude) = False

rewriteImports : List ImportEdge -> List Decl -> List Decl
rewriteImports [] prog = prog
rewriteImports _ [] = []
rewriteImports (edges@(e :: rest)) (d :: ds) = match bareDecl d
  DUse exported path loc if not (namesPrelude path) =>
    DUse exported (rewrittenPath e path) loc :: rewriteImports rest ds
  _ => d :: rewriteImports edges ds

rewrittenPath : ImportEdge -> UsePath -> UsePath
rewrittenPath (EdgeTo { nested = True, id }) _ = UseName [moduleKey id]
rewrittenPath (EdgeTo { written, id }) path =
  let key = moduleKey id
  if key == written then path else rewriteUsePath key path
rewrittenPath (EdgeMissing _ _ _ | EdgeToPrelude) path = path

-- [prog] with each import naming the key [keyOf] answers for the module it reads, by
-- the rules `importEdges` and `rewriteDecls` apply in a load: `import a.b` reads the
-- module `a.b` when there is one.  An import [keyOf] has no answer for is left as
-- written.  A tool that indexes files outside a load keys their imports with this.
export
rekeyImports : (String -> <IO> Option String) -> List Decl -> <IO> List Decl
rekeyImports keyOf prog = map rekeyed prog
  where
    rekeyed (DUse exported path loc) =
      let m = useModId path
      if namesPrelude path then
        DUse exported path loc
      else
        DUse exported (rekeyedPath (importSpelling m path) path) loc
    rekeyed d = d
    rekeyedPath (ReadsModule m) path = rewrittenTo (keyOf m) m path
    rekeyedPath (ModuleElseName whole m) path = match keyOf whole
      Some key => UseName [key]
      None => rewrittenTo (keyOf m) m path
    rewrittenTo None _ path = path
    rewrittenTo (Some key) m path =
      if key == m then path else rewriteUsePath key path

-- ── DFS topological sort (dependency-first; leaves before roots) ──
--
-- threads (visited, acc): visited = modules fully processed (Done); the stack
-- carries in-progress modules so a back-edge into one is reported as a cycle.
-- acc accumulates each module AFTER its dependencies → dependency-first order.

-- R2: build the full cycle chain from the in-progress stack when a back-edge to
-- `modId` is detected.  stack is most-recent-first (e.g. ["b","a"] when a→b→a).
-- We extract everything up to and including `modId`, reverse it, then append
-- `modId` again: ["b","a"] → take ["b","a"] → reverse ["a","b"] → + "a" = ["a","b","a"]
cycleChain : String -> List String -> List String
cycleChain modId stack = reverseL (takeTo modId stack) ++ [modId]

-- What to add to the cycle of a file that imports its own spelling, when
-- another search root holds a module of that name: the import was meant for
-- that one, and the nearer file took it.
selfImportClause : List String -> String -> String -> <IO> String
selfImportClause roots written file =
  match find (holdsOtherFile (canonicalOrSelf file) written) roots
    Some r =>
      "; `import \{written}` reads this file, not `\{fileOfModuleId r written}`: rename this file to import that module"
    None => ""

takeTo : String -> List String -> List String
takeTo _ [] = []
takeTo target (x :: xs) = if x == target then [x] else x :: takeTo target xs

joinArrow : List String -> String
joinArrow [] = ""
joinArrow [x] = x
joinArrow (x :: xs) = stringConcat [x, " → ", joinArrow xs]

-- ── internal-extern trust signal ──
--
-- The modIds among `mods` that are TRUSTED to reference internal-only externs
-- (arrayGetUnsafe, …).  `stdlibRoot` (where core.mdk/runtime.mdk live) is ALWAYS
-- trusted.  Additionally, when the entry belongs to a REAL PROJECT — i.e.
-- `findProjectRoot` from the entry's file (`entryFileOf`) returns `Some`,
-- distinct from `None` ("no medaka.toml found, gave up") — AND that project's
-- manifest carries the `allow-internal = true` opt-in, every module owned by one
-- of the entry's OWN search `roots` (the entry dir + that project root, per
-- `entrySearchRoots`) is trusted: it is part of an entry project that asked for
-- the privilege.  A DECLARED DEPENDENCY resolves to its own root, outside
-- `roots` (`driver/package_graph.mdk`), so it stays UNTRUSTED whatever its own
-- manifest says.
--
-- The boundary is therefore DECLARED, not inferred: the stdlib, plus a project
-- that wrote down that it wants unsafe array kernels.  A third-party dep may
-- not, and a LOOSE single file with no `medaka.toml` may not.  The error a
-- module outside the boundary gets names the remedy of where it stands
-- (`TrustClass`): the manifest key, a dependency's never-allowed, a manifest to
-- write.  `--allow-internal` lifts the guard on the verbs that take it.
--
-- [#42] Trusting ONLY `stdlibRoot` is not available: checking or building a
-- compiler-project file would flag its own sibling modules' legitimate kernel
-- calls as errors unless the flag was passed every time.  `compiler/` alone has
-- ~176 real internal-extern references across 25 files, `compiler/support/util.mdk`
-- 11 of them.  Hence the opt-in rather than a removal — `compiler/medaka.toml`
-- carries `allow-internal = true`, and cell 5 of #1713's probe (a bare
-- `medaka check compiler/support/util.mdk`) stays green.
--
-- [#1713] Trusting the entry project UNCONDITIONALLY — i.e. keying on manifest
-- PRESENCE — is also not available: it fails OPEN.  Every real user project has
-- a `medaka.toml`, so the guard evaporated exactly when a scratch file graduated
-- into a project, and `--allow-internal` was a documented no-op on that entire
-- path (the flag had nothing left to override).  Requiring the manifest to SAY
-- so keeps the privilege explicit, auditable, and reviewable in a checked-in
-- file, and restores the flag's meaning.  Note this is a declaration, not a
-- security boundary: a user who wants the kernels can write the key, exactly as
-- they can pass the flag.  The point is that they must do so on purpose.
--
-- Judges the file each module was read from and the root of its home, as the
-- load recorded them (`moduleHomeOf`), against the trusted set — never the
-- name: a user `array.mdk` and the stdlib's `array` are different files, and a
-- dependency inside the project tree is the dependency's whichever spelling
-- imported it.  Realpath-canonicalize BOTH sides (a `roots` entry may be
-- RELATIVE while the physical dir is absolute) so the comparison is
-- spelling-independent.
--
-- Also the class of each module that is not trusted, from the same judgement of
-- its home root: a module of the entry's own roots is the entry's class, a
-- module of any other root is a dependency's.
export
projectTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
projectTrust entry roots stdlibRoot mods = match entryProjectRoot roots entry
  Some projectRoot =>
    let trustedRoots =
      internalTrustedRoots (manifestAllowsInternal projectRoot) roots stdlibRoot
    trustAndClasses
      TrustOwnProject
      (judgedModsGo
        (readDeps projectRoot)
        roots
        stdlibRoot
        trustedRoots
        (map fst mods))
  None =>
    trustAndClasses
      (match entryDirectory entry
        None => TrustNoFile
        Some _ if entry == stdinEntry => TrustWorkingDirectory
        Some _ => TrustNoProject)
      (stdlibJudged [] roots stdlibRoot mods)

-- `projectTrust` for a program read for the claim its rows make: a run held
-- to a policy, `manifest`, `check-policy`.  An internal primitive performs
-- what no row records, and `allow-internal` is the program's own word, so the
-- key is not read: the stdlib's modules alone are trusted.
export
heldTrust : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (List String, TrustClasses)
heldTrust entry roots stdlibRoot mods =
  let deps = match entryProjectRoot roots entry
    Some projectRoot => readDeps projectRoot
    None => []
  trustAndClasses TrustHeld (stdlibJudged deps roots stdlibRoot mods)

-- The project root of the entry [entry] of a load over [roots], found from its
-- file (`entryFileOf`); none for an entry with no directory.
entryProjectRoot : List String -> String -> <IO> Option String
entryProjectRoot roots entry = do
  _ <- entryDirectory entry
  findProjectRoot (parentDir (entryFileOf roots entry))

trustAndClasses : TrustClass ->
  List ModuleJudgement ->
  (List String, TrustClasses)
trustAndClasses own judged = (
  trustedNames judged,
  TrustClasses
    own
    (omFromNames
      (map (j => j.mjMod) (filter (j => j.mjForeign) judged))
      omEmpty),
)

-- The modules a judgement trusts.
trustedNames : List ModuleJudgement -> List String
trustedNames judged = map (j => j.mjMod) (filter (j => j.mjTrusted) judged)

-- The roots whose modules may reference internal-only externs: `stdlibRoot`
-- always, and the entry's own search `roots` when its project granted
-- `allow-internal` ([granted]).  Realpath-canonicalized, as `judgedModsGo`
-- compares them.
internalTrustedRoots : Bool -> List String -> String -> <IO> List String
internalTrustedRoots granted roots stdlibRoot =
  if granted then
    map canonicalOrSelf (stdlibRoot :: roots)
  else
    [canonicalOrSelf stdlibRoot]

-- What the trust judgement says of one file: whether it may reference
-- internal-only externs, and the class of its project for the remedy of a refusal.
public export data EntryTrust = EntryTrust {
  etTrusted : Bool,
  etClass : TrustClass,
}

-- The judgement of the single file [file], read by no load: trusted when it
-- lies under `stdlibRoot`, or when the project holding it grants
-- `allow-internal` (a loose file with no `medaka.toml` is not granted); its
-- class is its project's, or no project's.  The judgement `projectTrust` makes
-- for the entry of a one-module graph, from one walk to the project root.
export
entryTrust : String -> String -> <IO> EntryTrust
entryTrust file stdlibRoot = entryTrustFrom findProjectRoot file stdlibRoot

-- `entryTrust` finding the project root of the file's directory with
-- [findRoot].
export
entryTrustFrom : (String -> <IO> Option String) ->
  String ->
  String ->
  <IO> EntryTrust
entryTrustFrom findRoot file stdlibRoot =
  let dir = parentDir file
  let (cls, granted) = match findRoot dir
    Some projectRoot => (TrustOwnProject, manifestAllowsInternal projectRoot)
    None => (TrustNoProject, False)
  EntryTrust {
    etTrusted =
      stdlibHolds stdlibRoot file
        || contains
          (canonicalOrSelf dir)
          (internalTrustedRoots granted [dir] stdlibRoot),
    etClass = cls,
  }

-- `entryTrust` for a file read as `heldTrust` reads a graph.
export
heldEntryTrust : String -> String -> <IO> EntryTrust
heldEntryTrust file stdlibRoot = EntryTrust {
  etTrusted = stdlibHolds stdlibRoot file,
  etClass = TrustHeld,
}

-- Which of `mods` does the loader own to `stdlibRoot`?
--
-- This is not `projectTrust` and must not be merged with it, even though both
-- walk the same home-root judgement.  They answer different questions and have
-- different opt-out surfaces:
--   `projectTrust` — "may module M REFERENCE an internal-only extern?"
--     Trusts `stdlibRoot` AND, when the entry project's manifest says
--     `allow-internal = true`, the entry project's own roots (#1713/#42).
--   `stdlibOwnedMods`    — "did the STDLIB write this module's `extern`
--     DECLARATIONS?"  `stdlibRoot` ONLY.  There is deliberately no project-level
--     opt-out: routing this through the manifest key would let a user exempt their
--     own externs from typecheck's `FFI` stamp by writing one line in their own
--     `medaka.toml`, i.e. an effect-system escape hatch reachable from a manifest.
--
-- The #42 pressure that forced the entry-project arm for CALL SITES does not exist
-- here: `compiler/` declares ZERO externs (derived: `grep -rn '^extern ' --include=*.mdk
-- compiler/ | wc -l` → 0), so stdlib-root-only trust puts no error in front of anyone
-- checking, building, or opening the compiler.
--
-- Same re-resolution and both-sides realpath canonicalization as
-- `projectTrust` above, for the same "two spellings, one physical dir" reason.
export
stdlibOwnedMods : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List String
stdlibOwnedMods entry roots stdlibRoot mods = match entryProjectRoot roots entry
  Some projectRoot =>
    stdlibTrustedMods (readDeps projectRoot) roots stdlibRoot mods
  None => stdlibTrustedMods [] roots stdlibRoot mods

-- The names `stdlibJudged` trusts.
stdlibTrustedMods : List (String, String) ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List String
stdlibTrustedMods deps roots stdlibRoot mods =
  trustedNames (stdlibJudged deps roots stdlibRoot mods)

-- The `judgedModsGo` walk trusting `stdlibRoot` alone.
stdlibJudged : List (String, String) ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List ModuleJudgement
stdlibJudged deps roots stdlibRoot mods =
  judgedModsGo deps roots stdlibRoot [canonicalOrSelf stdlibRoot] (map fst mods)

-- The pair every typecheck driver needs from `stdlibOwnedMods`, in one call:
-- (is the ENTRY module stdlib-owned?, the stdlib-owned modIds).  The first
-- component exists because typecheck's FLAT arm carries no module id at all, so
-- the entry's ownership has to travel separately from the per-module list — see
-- `driveInputsFor` (`types/typecheck.mdk`).  `mods` is dependency-first with
-- the ENTRY LAST, the order every `loadProgram*` returns.
export
stdlibOwnership : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (Bool, List String)
stdlibOwnership entry roots stdlibRoot mods =
  let owned = stdlibOwnedMods entry roots stdlibRoot mods
  (contains (entryModIdOf mods) owned, owned)

-- Does [file] lie under the stdlib at [stdlibRoot]?
export
stdlibHolds : String -> String -> <IO> Bool
stdlibHolds stdlibRoot file =
  underDir (canonicalOrSelf stdlibRoot) (canonicalOrSelf file)

-- Is [file] the prelude of the stdlib at [stdlibRoot]?  A load answers by the id
-- it mints; this is for a file read without one.
export
isPreludeFile : String -> String -> <IO> Bool
isPreludeFile stdlibRoot file =
  canonicalOrSelf file == canonicalOrSelf (joinPath stdlibRoot "core.mdk")

-- `stdlibOwnership` of the one file [file], checked under the module id [mid]
-- with no graph loaded.
export
fileOwnership : String -> String -> String -> <IO> (Bool, List String)
fileOwnership stdlibRoot file mid =
  if stdlibHolds stdlibRoot file then (True, [mid]) else (False, [])

-- The files of the modules a program reads from outside its own project: the stdlib's
-- and its dependencies'.  The entry, which the loader puts last, is the program's own
-- wherever it lies.
export
foreignFiles : String ->
  List String ->
  String ->
  List (String, String, List Decl) ->
  <IO> OrdMap Unit
foreignFiles entry roots stdlibRoot mods =
  let imported = reverseL (drop 1 (reverseL mods))
  let deps = match entryProjectRoot roots entry
    Some projectRoot => readDeps projectRoot
    None => []
  let judged = stdlibJudged deps roots stdlibRoot (map dropPathTriple imported)
  let outside =
    omFromNames
      (map (j => j.mjMod) (filter (j => j.mjTrusted || j.mjForeign) judged))
      omEmpty
  omFromNames
    (map
      ((_, path, _) => path)
      (filter ((mid, _, _) => omHasKey mid outside) imported))
    omEmpty

-- The ownership of a graph whose entry is a scratch copy standing for [real]: the
-- copy sits outside the stdlib root, so the loader's path test calls it a user
-- module, and it is the stdlib's exactly when the file it stands for is.
export
scratchOwnership : String ->
  Option String ->
  List (String, List Decl) ->
  (Bool, List String) ->
  <IO> (Bool, List String)
scratchOwnership _ None _ ownership = ownership
scratchOwnership stdlibRoot (Some real) loaded (flat, owned) =
  let standsForStdlib = stdlibHolds stdlibRoot real
  -- The loader returns modules dependency-first, the entry last.
  match last loaded
    Some (entryId, _) =>
      if standsForStdlib then (True, entryId :: owned) else (flat, owned)
    None => (flat, owned)

-- The ownership of a graph that holds scratch copies besides its entry: each of
-- [copies] (a module id, the file it stands for) is the stdlib's exactly when
-- that file is, as `scratchOwnership` says of an entry.
export
standInOwnership : String ->
  List (String, String) ->
  (Bool, List String) ->
  <IO> (Bool, List String)
standInOwnership _ [] ownership = ownership
standInOwnership stdlibRoot copies (flat, owned) =
  let below = canonicalOrSelf stdlibRoot ++ "/"
  (
    flat,
    filterMap
        ((mid, real) =>
          if startsWith below (canonicalOrSelf real) then Some mid else None)
        copies
      ++ owned,
  )

entryModIdOf : List (String, List Decl) -> String
entryModIdOf [] = ""
entryModIdOf [(m, _)] = m
entryModIdOf (_ :: rest) = entryModIdOf rest

-- The lines of `<root>/medaka.toml`; none when it is missing or unreadable, so
-- the readers below fall back to their defaults.
manifestLinesAt : String -> <IO> List ManifestLine
manifestLinesAt root = optionOr [] (readManifestAt root)

-- Does the project rooted at `root` OPT IN to internal-only externs
-- (`allowsInternalOf`)?  False when the manifest is missing or unreadable, or
-- its `allow-internal` is a fault the package graph reports, so each of those
-- fails CLOSED.
manifestAllowsInternal : String -> <IO> Bool
manifestAllowsInternal root =
  resultOr False (allowsInternalOf (manifestLinesAt root))

-- The directory a native build of the project at [root] writes its trap-site
-- file names relative to: `site-root = "<dir>"` in `<root>/medaka.toml`
-- (`siteRootOf`), read relative to [root].  A project that names none gets the
-- loader's spelling of each path, the one `medaka run` prints.  The compiler's
-- manifest names the repository root, so a compiler binary and the seed name
-- `compiler/...` and `stdlib/...` whichever directory built them.  A value the
-- reader refuses is an `Err` with the fault at its line, which the package
-- graph has already reported on any verb that loaded the project.
export
manifestSiteRoot : String -> <IO> Result String (Option String)
manifestSiteRoot root =
  mapErr
    (keyFaultText "\{root}/medaka.toml")
    (siteRootOf (manifestLinesAt root))

-- Does the project rooted at `root` switch on the linter's internal-scope rules
-- (`lintInternalOf`)?  Read like `allow-internal`: False when the manifest is
-- missing or unreadable, or its `[lint] internal` is a fault.
export
manifestLintInternal : String -> <IO> Bool
manifestLintInternal root =
  resultOr False (lintInternalOf (manifestLinesAt root))

-- One module's verdict from `judgedModsGo`: whether it is trusted, and whether
-- its home is a root of neither the entry nor the stdlib (a dependency's).
data ModuleJudgement = ModuleJudgement {
  mjMod : String,
  mjTrusted : Bool,
  mjForeign : Bool,
}

-- A module is trusted when the root of its home is a trusted root, or
-- when its file lies anywhere under `stdlibRoot`. The second arm is what
-- trusts a nested stdlib module (`stdlib/crypto/hmac.mdk`) checked as the
-- entry: its own directory comes first in `roots`, so it resolves under
-- `stdlib/crypto`, which is not itself a trusted root.  Each module's home is
-- judged against the entry's own `roots` as well, in the same pass; `trustedNames`
-- filters the result.  A module whose home is none of `roots`,
-- `stdlibRoot` or under it belongs to another package, unless it is an entry
-- with no directory, which belongs to none.
judgedModsGo : List (String, String) ->
  List String ->
  String ->
  List String ->
  List String ->
  <IO> List ModuleJudgement
judgedModsGo deps roots stdlibRoot trustedRoots xs0 = go xs0
  where
    ownRoots = map canonicalOrSelf (stdlibRoot :: roots)
    go [] = []
    go (m :: ms) =
      let rest = go ms
      match moduleHomeOf deps roots m
        Some (path, homeRoot) =>
          let home = canonicalOrSelf homeRoot
          let inStdlib =
            underDir (canonicalOrSelf stdlibRoot) (canonicalOrSelf path)
          ModuleJudgement {
              mjMod = m,
              mjTrusted = contains home trustedRoots || inStdlib,
              mjForeign =
                isSome (entryDirectory path)
                  && not (contains home ownRoots || inStdlib),
            }
            :: rest
        None => rest

-- The file the module keyed `key` was read from and the root of its home, as
-- the last load recorded them.  A key that load did not produce
-- (a graph the caller assembled some other way) is resolved as an import
-- spelling with `deps`/`roots`.
moduleHomeOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option (String, String)
moduleHomeOf deps roots key = match loadedHomeOf key
  Some home => Some home
  None => match resolveImport (declaredContext deps roots) key
    Found path root => Some (path, root)
    _ => None

underDir : String -> String -> Bool
underDir dir path = startsWith "\{dir}/" path

-- Load a root file + transitive deps, dependency-first, WITHOUT the file paths.
-- A projection of `loadProgramFilesE` (disk-only read, paths dropped) rather than a
-- second DFS: a separate DFS would be a twin of the walk below, which is
-- exactly the parallel-driver shape that lets a fix land in one copy and
-- silently miss the other.  Same order, same cycle detection — there is
-- only one implementation of either.
export
loadProgram : String ->
  List String ->
  <IO> Result String (List (String, List Decl))
loadProgram entry roots = mapErr loadErrorMessage (loadProgramE entry roots)

-- `loadProgram` with the structured error retained.  The check/--json drivers use
-- this so a `LoadParseFailed` can be attributed to the module that owns it; the
-- string-only callers keep the flattened `loadProgram` above.
export
loadProgramE : String ->
  List String ->
  <IO> Result LoadError (List (String, List Decl))
loadProgramE entry roots =
  map
    (mods => map dropPathTriple mods)
    (loadProgramFilesE (_ => None) entry roots)

-- Drop the file-path component of a located-loader triple back to the
-- (modId, decls) pair shape `loadProgram` returns.
export
dropPathTriple : (String, String, List Decl) -> (String, List Decl)
dropPathTriple (mid, _, decls) = (mid, decls)

-- The modId -> path map every located driver threads into its diagnostic
-- renderers, so an imported module's diagnostics report ITS own path (#41).
export
modIdToPath : (String, String, List Decl) -> (String, String)
modIdToPath (mid, path, _) = (mid, path)

-- ── path-carrying read-callback topo-sort (B.10.5) ──
--
-- The one dependency-first DFS: every read goes through the `read` override
-- callback (unsaved buffers win) and the accumulator carries the FILE PATH
-- alongside (modId, decls), so analyzeProject can bucket diagnostics by file.

-- Where an import edge points: the `import` written [written] inside the
-- module at [importer], as `(source, span)`.  The importer's source is
-- re-parsed with `parseLocated` because the plain loader's decls carry
-- placeholder locs.  `None` for the entry's own edge, or when no such import is
-- found.
importSiteOf : String -> String -> Option (String, Loc)
importSiteOf importer written = do
  src <- loadedSourceOf importer
  loc <- findImportLoc written (parseLocated src)
  Some (src, loc)

-- A module whose file is not `*_test.mdk` may not import one whose file is.
-- The decision reads the resolved files' real names, not the module id text,
-- so a symbolic link to a test file is a test file.  `importer` is "" only for
-- the entry's own visit, which has no importer.
testImportViolation : RealPaths -> String -> ImportEdge -> <IO> Option LoadError
testImportViolation real importer (EdgeTo { written, file }) =
  if importer == ""
    || not (isTestFile real file)
    || isTestFile real importer then
    None
  else
    Some
      (LoadTestImport
        "import `\{written}` in \{importer}: `\{written}` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file."
        importer
        (importSiteOf importer written))
testImportViolation _ _ (EdgeMissing _ _ _ | EdgeToPrelude) = None

isTestFile : RealPaths -> String -> <IO> Bool
isTestFile real path = endsWith testFileSuffix (realPathIn real path)

-- Visit one import edge of [importer].  The import was resolved, and is judged
-- here, before the walk asks whether its target is already loaded: an import
-- that does not resolve fails even when another module of the same id is.
visitModF : ModuleParser ->
  (String -> <FileRead> Option String) ->
  MintScope ->
  PackageGraph ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModF parseFn read scope graph roots stack visited acc importer edge =
  match testImportViolation scope.real importer edge
    Some e => Err e
    None =>
      visitModChecked
        parseFn
        read
        scope
        graph
        roots
        stack
        visited
        acc
        importer
        edge

-- What the wording of an import fault reads from the disk: the modules of the
-- package it names, or the packages involved when the importer does not declare
-- the one it names or reaches a file of another.  [stdlib] is the load's
-- stdlib root.
importNotes : Option String ->
  PackageGraph ->
  String ->
  String ->
  ImportTarget ->
  <IO> ImportNotes
importNotes _ _ _ _ (NotInPackage _ root) =
  { noImportNotes | inModules = sortUniqS (moduleIdsUnder [] root "") }
importNotes _ graph importer root (Undeclared l) =
  let dir = importingPackageDir graph importer root
  { importerNotes dir |
    inDeclarer = Some (packageNameIn (dirOf l.dlManifest)),
    inPath = Some (pathFromManifest dir l),
  }
importNotes stdlib graph importer root (OtherPackage _ boundary) =
  let dir = importingPackageDir graph importer root
  let cBoundary = canonicalOrSelf boundary
  let name = packageNameIn boundary
  let isStdlib = map canonicalOrSelf stdlib == Some cBoundary
  { importerNotes dir |
    inPath = Some (relativeBetween (canonicalOrSelf dir) cBoundary),
    inOwner = if isStdlib then None else Some name,
    inRename =
      if isStdlib then None else renameStep stdlib graph root dir boundary name,
    inRemedy =
      if isStdlib then
        NoRemedy
      else
        otherRemedy stdlib graph root dir boundary name,
  }
importNotes _ _ _ root NotFound = { noImportNotes |
  inImporter = Some (packageNameIn root),
  inRoot = Some root,
  inDeclares = uniqueNames (map (l => l.dlName) (readDepLines root)),
}
importNotes _ _ _ _ (Found _ _) = noImportNotes

-- The notes naming the importer's package at [dir]: its name, directory and
-- manifest, which only the root package may not have.
importerNotes : String -> <IO> ImportNotes
importerNotes dir = { noImportNotes |
  inImporter = Some (packageNameIn dir),
  inRootDir = Some dir,
  inManifest = Some "\{dir}/medaka.toml",
  inHasManifest = manifestThere dir,
}

-- The directory of the package that holds the module [importer], which the
-- load found under [root].  A dependency's package is [root], which holds its
-- manifest; the entry's is that of the nearest manifest, if any.
importingPackageDir : PackageGraph -> String -> String -> <IO> String
importingPackageDir graph importer root =
  if importer == "" then
    root
  else
    let found = packageDirOf importer
    if inDependency graph root
      && canonicalOrSelf found /= canonicalOrSelf root then
      root
    else
      found

-- What the reader does about a file of the package [name], rooted at
-- [boundary], that the module of the package at [dir] (found under [root])
-- imports.  The first of: the file is [dir]'s own; [dir] declares the package;
-- [dir] is a fetched copy; the package lies in a fetched copy; [dir]'s line is
-- replaced by the root manifest's; the name is [dir]'s own; the name is no key.
otherRemedy : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  String ->
  <IO> OtherRemedy
otherRemedy stdlib graph root dir boundary name =
  let cBoundary = canonicalOrSelf boundary
  let cDir = canonicalOrSelf dir
  let declared = declaredNamesOf (contextOf graph root)
  let declaredAs = find (kd => canonicalOrSelf (snd kd) == cBoundary) declared
  let cache = map canonicalOrSelf (packageCacheRoot ())
  let notKey = notKeyReason stdlib graph root dir boundary name
  if cDir == cBoundary then
    OwnPackage
  else match declaredAs
    Some (k, _) => DeclaredAs k
    None =>
      if inFetchedCache cache cDir then
        FetchedImporter notKey
      else if inFetchedCache cache cBoundary then
        FetchedBoundary (fetchedKey cache declared cBoundary)
      else match overriddenLine graph cDir cBoundary
        Some (k, by, path) => Overridden k by path
        None =>
          if name == packageNameIn dir then
            SameName
          else match notKey
            None => AddLine
            Some _ => RenamePackage

-- Why [name] is no key for the package at [boundary] in the manifest of the
-- package at [dir], whose imports the load of the root [root] reads: the
-- manifest declares it already, or does not accept it (`keyAccepted`).
notKeyReason : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  String ->
  <IO> Option String
notKeyReason stdlib graph root dir boundary name =
  let taken = map fst (declaredNamesOf (contextOf graph root))
  whyNotKey
    stdlib
    dir
    (rootPackageDir graph)
    (canonicalOrSelf boundary)
    name
    taken

-- The step that renames the package [name] at [boundary], when [name] is no
-- key the manifest at [dir] takes.  The package is renamed in its own manifest.
renameStep : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  String ->
  <IO> Option String
renameStep stdlib graph root dir boundary name =
  map
    (why =>
      "`\{name}` cannot be the key of that line: \{why}. Rename the package `\{name}` in \{boundary}/medaka.toml, then declare it under its new name.")
    (notKeyReason stdlib graph root dir boundary name)

-- Whether the canonical directory [c] lies in the package cache [cache].
inFetchedCache : Option String -> String -> Bool
inFetchedCache None _ = False
inFetchedCache (Some cache) c = startsWith "\{cache}/" c

-- The name a package declares for the fetched copy that holds the canonical
-- directory [c]: the entry is the first two segments of [c] below the cache.
fetchedKey : Option String ->
  List (String, String) ->
  String ->
  <IO> Option String
fetchedKey None _ _ = None
fetchedKey (Some cache) declared c =
  let below = optionOr c (Str.stripPrefix "\{cache}/" c)
  let entry = "\{cache}/\{joinWith "/" (take 2 (Str.split "/" below))}"
  map fst (find (kd => canonicalOrSelf (snd kd) == entry) declared)

-- The root manifest's replacement of the line that the package at the
-- canonical directory [cDir] wrote for [cBoundary]: the key that line has, the
-- name of the root package and the path it gives the key.
overriddenLine : PackageGraph ->
  String ->
  String ->
  <IO> Option (String, String, String)
overriddenLine graph cDir cBoundary =
  map
    (pair => (
      (fst pair).dlName,
      packageNameIn (dirOf (snd pair).dlManifest),
      (snd pair).dlPath,
    ))
    (find
      (pair =>
        canonicalOrSelf (fst pair).dlRoot == cBoundary
          && canonicalOrSelf (dirOf (fst pair).dlManifest) == cDir)
      (rootOverrides graph))

-- Whether [name] is a key a manifest at [dir] may declare the package at the
-- canonical directory [cBoundary] under: one import segment that shadows
-- nothing of [dir], of the root package at [rootDir] or of the stdlib
-- (`shadowedBy`).  A key the manifest declares already is taken (`otherRemedy`).
keyAccepted : Option String -> String -> String -> String -> String -> <IO> Bool
keyAccepted stdlib dir rootDir cBoundary name =
  isImportSegment name
    && isNone
      (shadowedBy (omFromNames [cBoundary] omEmpty) dir rootDir stdlib name)

-- The value to write in the manifest of the package at [dir] for the
-- dependency [l]: a git source as written, which names the same entry from any
-- manifest; the line's own path when it is absolute; else the way from [dir]
-- to the directory the line names.
pathFromManifest : String -> DepLine -> <IO> String
pathFromManifest dir l = match l.dlSource
  GitSource _ _ => l.dlPath
  _ =>
    if startsWith "/" l.dlPath then
      l.dlPath
    else
      relativeBetween (canonicalOrSelf dir) (canonicalOrSelf l.dlRoot)

-- [names] without repeats, each at its first place.
uniqueNames : List String -> List String
uniqueNames [] = []
uniqueNames (n :: ns) = n :: uniqueNames (filter (/= n) ns)

-- The directory of the package that holds the file [path]: that of the nearest
-- `medaka.toml` above it, else its own directory.
packageDirOf : String -> <IO> String
packageDirOf path =
  let dir = dirOf path
  optionOr dir (findManifestDir dir)

-- The name a package goes by: its `[package]` name, else its directory's.
packageNameIn : String -> <IO> String
packageNameIn dir = match readPackageName dir
  Some n => n
  None => baseOf (canonicalOrSelf dir)

-- What the wording of the faults [errs] of the load of [entry] reads from the
-- disk.
packageNotes : String -> List PackageError -> <IO> PackageNotes
packageNotes entry errs = PackageNotes {
  pnRootManifest = "\{packageDirOf entry}/medaka.toml",
  pnNames =
    map
      (m => (m, packageNameIn (dirOf m)))
      (sortUniqS (flatMap citedManifests errs)),
  pnNotKeys = [],
  pnLineNotes =
    flatMap (lineNotesIn (map canonicalOrSelf (packageCacheRoot ()))) errs,
}

-- What the fault [err] reads of its lines: whether the manifest of a line is a
-- fetched copy in the package cache [cache], and whether a line's path is no
-- directory.
lineNotesIn : Option String -> PackageError -> <IO> List (String, LineNote)
lineNotesIn cache (TwoRoots a b) = copyNote cache a ++ copyNote cache b
lineNotesIn cache (KeyNotName l _) = copyNote cache l
lineNotesIn cache (NamesNoPackage l _) = copyNote cache l
lineNotesIn cache (ShadowingName l _) = copyNote cache l
lineNotesIn _ (MissingDirectory l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ (NotADirectory l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ (LinkedEntry l) = [(lineRef l, DirectoryAbsent)]
lineNotesIn _ _ = []

-- `InFetchedCopy` for the line [l], when its manifest lies in the cache.
copyNote : Option String -> DepLine -> <IO> List (String, LineNote)
copyNote cache l =
  if inFetchedCache cache (canonicalOrSelf (dirOf l.dlManifest)) then
    [(lineRef l, InFetchedCopy)]
  else
    []

-- `KeyOfNeither`, on the line [a], when the key the lines [a] and [b] require
-- two directories under is the `[package] name` of neither, both of which are
-- read, with what each name is as the key of its line.
clashNote : Option String ->
  String ->
  DepLine ->
  DepLine ->
  <IO> List (String, LineNote)
clashNote stdlib rootDir a b = match (
  readPackageName a.dlRoot,
  readPackageName b.dlRoot,
)
  (Some nameA, Some nameB) =>
    if nameA == a.dlName || nameB == a.dlName then
      []
    else
      [
          (
            lineRef a,
            KeyOfNeither
              (OwnName nameA (ownKey stdlib rootDir a nameA))
              (OwnName nameB (ownKey stdlib rootDir b nameB)),
          ),
        ]
        ++ (if any (d => d.dlName == nameA) (readDepLines rootDir) then
          [(lineRef a, RootDeclares nameA)]
        else
          [])
  _ => []

-- What the package name [name] of the line [l] is as that line's key
-- (`whyNotKey`): no key, a key a line of the manifest declares already, or a key.
ownKey : Option String -> String -> DepLine -> String -> <IO> OwnKey
ownKey stdlib rootDir l name =
  let dir = dirOf l.dlManifest
  match whyNotKey stdlib dir rootDir (canonicalOrSelf l.dlRoot) name []
    Some why => OwnKeyRefused why
    None => match find (d => d.dlName == name) (readDepLines dir)
      Some held => OwnKeyTaken held
      None => OwnKeyFree

-- [notes] with the reason each key fault of [errs] has no line to write, and
-- the key each two-roots fault's packages are rewritten as, read from the
-- manifests of the load of the root package at [rootDir] over the stdlib
-- [stdlib].
withNotKeys : Option String ->
  String ->
  List PackageError ->
  PackageNotes ->
  <IO> PackageNotes
withNotKeys stdlib rootDir errs notes = { notes |
  pnNotKeys = flatMap (notKeyIn stdlib rootDir errs) errs,
  pnLineNotes = notes.pnLineNotes ++ flatMap (clashNotesIn stdlib rootDir) errs,
}

clashNotesIn : Option String ->
  String ->
  PackageError ->
  <IO> List (String, LineNote)
clashNotesIn stdlib rootDir (TwoRoots a b) = clashNote stdlib rootDir a b
clashNotesIn _ _ _ = []

-- Why the package name of a `KeyNotName` fault, or the key of a
-- `NamesNoPackage` one that names no stdlib, cannot be written as the key, when
-- it cannot (`whyNotKey`), and for a key fault the line that holds the key
-- already.  The key of a `NamesNoPackage` line is judged at the line's own
-- directory.  Every other fault carries no note.
notKeyIn : Option String ->
  String ->
  List PackageError ->
  PackageError ->
  <IO> List (String, NotKey)
notKeyIn stdlib rootDir errs (KeyNotName l name) =
  let dir = dirOf l.dlManifest
  let lines = readDepLines dir
  let holder = find (d => d.dlName == name) lines
  map
    (why => (
      lineRef l,
      NotKey { nkWhy = why, nkHolder = map (keyHolder errs l) holder },
    ))
    (toList
      (whyNotKey
        stdlib
        dir
        rootDir
        (canonicalOrSelf l.dlRoot)
        name
        (map (d => d.dlName) lines)))
notKeyIn stdlib rootDir _ (NamesNoPackage l what)
  | what /= TheStdlib =
    map
      (why => (lineRef l, NotKey { nkWhy = why, nkHolder = None }))
      (toList
        (whyNotKey
          stdlib
          (dirOf l.dlManifest)
          rootDir
          (canonicalOrSelf l.dlRoot)
          l.dlName
          []))
notKeyIn _ _ _ _ = []

-- What the line [held] of the manifest of [l] is to the fault of [l], which
-- needs the key [held] has.
keyHolder : List PackageError -> DepLine -> DepLine -> <IO> KeyHolder
keyHolder errs l held
  | canonicalOrSelf held.dlRoot == canonicalOrSelf l.dlRoot = HeldSame held
  | any (isKeyFaultAt held) errs =
    optionOr (HeldFaulted held) (map (HeldRing held) (keyRing errs l))
  | isNone (readPackageName held.dlRoot) = HeldUnnamed held
  | otherwise = HeldOther held

isKeyFaultAt : DepLine -> PackageError -> Bool
isKeyFaultAt held (KeyNotName l _) =
  l.dlManifest == held.dlManifest && l.dlLine == held.dlLine
isKeyFaultAt _ _ = False

-- The lines of the key faults that hold each other's keys in a ring through
-- the key fault at [l], from [l] on, each with the name its package needs as
-- its key: each line holds the key the line before it needs, and [l] the key
-- the last needs.  `None` when [l] is on no ring.
keyRing : List PackageError -> DepLine -> Option (List (DepLine, String))
keyRing errs start = go [] start (length errs)
  where
    go seen cur fuel = match find (isKeyFaultAt cur) errs
      Some (KeyNotName _ need) =>
        let seen2 = seen ++ [(cur, need)]
        match find (keyFaultDeclaring cur need) errs
          Some (KeyNotName next _) =>
            if next.dlManifest == start.dlManifest
              && next.dlLine == start.dlLine then
              Some seen2
            else if fuel <= 0 then
              None
            else
              go seen2 next (fuel - 1)
          _ => None
      _ => None

-- Whether [err] is a key fault in the manifest of [l] at a line that declares
-- the key [key].
keyFaultDeclaring : DepLine -> String -> PackageError -> Bool
keyFaultDeclaring l key (KeyNotName at _) =
  at.dlManifest == l.dlManifest && at.dlName == key
keyFaultDeclaring _ _ _ = False

-- Why [name] is no key the manifest at [dir] takes for the package at the
-- canonical directory [cBoundary], when it is none: the manifest declares it
-- already (it is one of the keys [taken]), or `keyAccepted` refuses it.
whyNotKey : Option String ->
  String ->
  String ->
  String ->
  String ->
  List String ->
  <IO> Option String
whyNotKey stdlib dir rootDir cBoundary name taken
  | contains name taken =
    Some "`\{name}` is a key this manifest declares already"
  | keyAccepted stdlib dir rootDir cBoundary name = None
  | otherwise = Some (notKeyWhy stdlib dir rootDir cBoundary name)

-- Why [name] is no key a manifest at [dir] takes for the package at the
-- canonical directory [boundary], as `keyAccepted` decides.
notKeyWhy : Option String -> String -> String -> String -> String -> <IO> String
notKeyWhy stdlib dir rootDir boundary name
  | not (isName name) = "a dependency name is one import segment"
  | not (isImportSegment name) =
    "`\{name}` is a reserved word of the language, so `import \{name}.x` cannot be written"
  | otherwise =
    match shadowedBy (omFromNames [boundary] omEmpty) dir rootDir stdlib name
      Some what =>
        "`\{name}` is also the name of \{shadowedText what}, so `import \{name}.x` could mean either"
      None => "it is not a name this manifest accepts"

-- A top-level entry a name shadows, worded without the root package's name.
shadowedText : Shadowed -> String
shadowedText (Shadowed StdlibPackage ShadowModule _) = "a module of the stdlib"
shadowedText (Shadowed StdlibPackage ShadowDirectory _) =
  "a directory of the stdlib"
shadowedText (Shadowed _ ShadowModule path) = "the module `\{path}`"
shadowedText (Shadowed _ ShadowDirectory path) = "the directory `\{path}`"

citedManifests : PackageError -> List String
citedManifests err =
  let atFaults = faultManifests err
  match err
    ShadowingName _ what => match what.shOwner
      RootPackage => atFaults ++ [shadowedManifest what.shPath]
      _ => atFaults
    _ => atFaults

-- A requirement of a package that the root manifest replaced, worded for every
-- surface that prints it: the manifest that holds the requirement and its
-- line, which a diagnostic is attributed to, and the whole note.
public export data OverrideNote = OverrideNote {
  onFile : String,
  onLine : Int,
  onText : String,
}

-- The notes of the requirements the root manifest of [graph] replaced.  The
-- package's name is read from its manifest, as the wording of a fault reads it.
export
overrideNotesOf : PackageGraph -> <IO> List OverrideNote
overrideNotesOf graph = map overrideNote (rootOverrides graph)

overrideNote : (DepLine, DepLine) -> <IO> OverrideNote
overrideNote (replaced, chosen) = OverrideNote {
  onFile = replaced.dlManifest,
  onLine = replaced.dlLine,
  onText =
    "\{lineRef replaced}: note: dependency `\{replaced.dlName}` of `\{packageNameIn (dirOf replaced.dlManifest)}` (`\{sourceText replaced}`) is replaced by the root manifest's `\{chosen.dlName} = \"\{chosen.dlPath}\"` (\{lineRef chosen}).",
}

-- `visitModF` after the test-import check, which runs on every import edge,
-- including edges to an already-visited module.  The module's own imports
-- resolve from the context of the package that owns the edge's context root.
visitModChecked : ModuleParser ->
  (String -> <FileRead> Option String) ->
  MintScope ->
  PackageGraph ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModChecked _ _ _ graph roots _ _ _ importer (EdgeMissing written root target) =
  Err (missingImport graph roots importer written root target)
visitModChecked _ _ _ _ _ _ visited acc _ EdgeToPrelude = Ok (visited, acc)
visitModChecked parseFn read scope graph roots stack visited acc importer (EdgeTo { written, id, file, contextRoot, homeRoot }) =
  let key = moduleKey id
  if elem id visited then
    Ok (visited, acc)
  else if elem id stack then
    let aside = match stack
      top :: _ if top == id => selfImportClause roots written file
      _ => ""
    Err
      (LoadCycle
        "cyclic dependency: \{joinArrow (cycleChain key (map moduleKey stack))}\{aside}"
        importer
        (importSiteOf importer written))
  else do
    prog <- readModuleAt parseFn read file
    let _ = noteLoadedHome key file homeRoot
    let _ = noteLoadedName key (projectName scope id)
    let ctx = contextOf graph contextRoot
    let edges = importEdges scope graph roots contextRoot ctx prog
    let prog2 = rewriteDecls edges prog
    map
      ((visited2, acc2) => (id :: visited2, acc2 ++ [(key, file, prog2)]))
      (visitModsF
        parseFn
        read
        scope
        graph
        roots
        (id :: stack)
        visited
        acc
        file
        edges)

-- The fault of the import [written] of [importer] that resolved to [target]
-- from the context of [root] rather than to a file.  An import from a module
-- of a dependency, or one that names a package, says in which package it
-- failed (`LoadImport`).  Otherwise a miss beside a file whose dotted name
-- spells the import says that file cannot be imported (`LoadNotImportable`),
-- and any other miss is an unknown module.
missingImport : PackageGraph ->
  List String ->
  String ->
  String ->
  String ->
  ImportTarget ->
  <IO> LoadError
missingImport graph roots importer written root NotFound =
  if inDependency graph root then
    packageImportFault (last roots) graph importer written root NotFound
  else match notImportableFile importer (root :: roots) written
    None => LoadUnknownModule written importer (importSiteOf importer written)
    Some file =>
      LoadNotImportable
        (notImportableMessage written file)
        importer
        (importSiteOf importer written)
missingImport graph roots importer written root target =
  packageImportFault (last roots) graph importer written root target

-- [stdlib] is the load's stdlib root, the last of its roots.
packageImportFault : Option String ->
  PackageGraph ->
  String ->
  String ->
  String ->
  ImportTarget ->
  <IO> LoadError
packageImportFault stdlib graph importer written root target =
  LoadImport
    written
    importer
    target
    (importSiteOf importer written)
    (importNotes stdlib graph importer root target)

-- An import of `m` that found no module, from a module (not the entry): the
-- first file under `roots` whose path spells `m` with a dot kept in a name,
-- such as `a.b.mdk` or `a.b/c.mdk` for `a.b.c`.  Such a file is never a
-- module an import can name, because a name with a dot in it is not an
-- identifier, so the miss says so instead of only that the module is unknown.
notImportableFile : String -> List String -> String -> <IO> Option String
notImportableFile "" _ _ = None
notImportableFile _ roots m = map (rel => "\{rel}.mdk") (start (splitDot m))
  where
    start [] = None
    start (first :: rest) = go first rest
    -- `path` is the spelling so far; each remaining dot is a directory step
    -- or a dot kept in a name.  A directory step is taken only from a
    -- directory some root holds, so the walk follows what exists, not every
    -- spelling of the import.
    go path [] =
      if Str.contains "." path && inSomeRoot "\{path}.mdk" then
        Some path
      else
        None
    go path (seg :: segs) =
      let viaDir = if inSomeRoot path then go "\{path}/\{seg}" segs else None
      match viaDir
        Some rel => Some rel
        None => go "\{path}.\{seg}" segs
    inSomeRoot rel = any (r => fileExists "\{r}/\{rel}") roots

notImportableMessage : String -> String -> String
notImportableMessage m file =
  let name = find (Str.contains ".") (splitOnChar "/" (stripMdk file))
  "unknown module `\{m}`: `\{file}` cannot be imported because `\{optionOr m name}` is not an identifier; move it to `\{joinSlash (splitDot m)}.mdk`"

visitModsF : ModuleParser ->
  (String -> <FileRead> Option String) ->
  MintScope ->
  PackageGraph ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  List ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModsF parseFn read scope graph roots stack seen0 a0 importer xs0 = go seen0 a0 xs0
  where
    go visited acc [] = Ok (visited, acc)
    go visited acc (e :: es) =
      match (visitModF
        parseFn
        read
        scope
        graph
        roots
        stack
        visited
        acc
        importer
        e)
        Err err => Err err
        Ok (v2, a2) => go v2 a2 es

-- The walk from the entry file over [roots]: the load's package graph first,
-- whose faults fail the load, then the entry's own edge.  The entry is the
-- file `entryFileOf` names, the file the user typed or its real file, so it is
-- read from that path when it lies under a root, even when its id reads as
-- another file (`probe.perm.mdk` is not `probe/perm.mdk`); otherwise its id is
-- resolved like an import from the entry's package.
walkFromEntry : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl), List OverrideNote)
walkFromEntry parseFn read typed roots =
  (walkJudged parseFn read typed roots).jwWalked

-- `walkFromEntry` beside the judgement of the load's package graph: the walk's
-- result has no graph when the walk fails after a valid one.
walkJudged : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> JudgedWalk
walkJudged parseFn read typed roots =
  let judged = judgeGraphOfTyped roots typed
  match judged.gjResult
    Err e => JudgedWalk { jwJudged = judged, jwWalked = Err e }
    Ok (entry, graph) => JudgedWalk {
      jwJudged = judged,
      jwWalked = match namelessFault entry
        Some e => Err e
        None => walkGraph parseFn read roots entry graph,
    }

-- The fault of an entry file named `.mdk`: the module it would be has no name.
export
namelessFault : String -> Option LoadError
namelessFault entry =
  if baseOf entry == ".mdk" then
    Some
      (LoadMsg
        "\{entry}: a source file needs a name before `.mdk`; rename it, for example to `main.mdk`")
  else
    None

walkGraph : ModuleParser ->
  (String -> <FileRead> Option String) ->
  List String ->
  String ->
  PackageGraph ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl), List OverrideNote)
walkGraph parseFn read roots entry graph =
  let deps = match entryDirectory entry
    Some dir => readDeps (findProjectRootOrSelf dir)
    None => []
  let scope = mintScopeIn (realPathsOf graph) deps roots
  let spelled = moduleIdOfPath roots entry
  -- An entry that is no file but that [read] serves lies where its path says.
  let held = match entryUnderRoots roots entry
    None => match find (r => entryUnder r entry) roots
      Some root if isSome (read entry) => Some (entry, root)
      _ => None
    found => found
  let target = match held
    Some (path, root) => Found path root
    None => match head roots
      Some first => resolveImport (contextOf graph first) spelled
      None => NotFound
  let edge = match target
    Found path root => EdgeTo {
      written = spelled,
      nested = False,
      id = mintEntry scope roots entry path root,
      file = path,
      contextRoot = root,
      homeRoot = match entryDirectory entry
        Some _ => root
        None => "",
    }
    _ => EdgeMissing spelled "" target
  map
    ((seen, acc) => (seen, acc, overrideNotesOf graph))
    (visitModF parseFn read scope graph roots [] [] [] "" edge)

-- The faults of the packages of the load of [entry] over [roots], as that load
-- reports them, or `None` when they are valid.  A load whose entry is a copy
-- outside its project asks this of the project's own entry, so the verdict and
-- the manifests it names are the project's.
export
packageFaultsOf : String -> List String -> <IO> Option LoadError
packageFaultsOf typed roots = match packageGraphOfTyped roots typed
  Ok _ => None
  Err e => Some e

-- The entry file `entryFileOf` names for [typed] and the package graph of the
-- load of that file over [roots], or the faults that fail the load.
export
packageGraphOfTyped : List String ->
  String ->
  <IO> Result LoadError (String, PackageGraph)
packageGraphOfTyped roots typed = (judgeGraphOfTyped roots typed).gjResult

-- What the judgement of a load's package graph made: what it read, and its
-- verdict as the load reports it.
public export data GraphJudged = GraphJudged {
  gjReading : GraphReading,
  gjResult : Result LoadError (String, PackageGraph),
}

-- A walk from the entry beside the judgement of the package graph it ran over.
data JudgedWalk = JudgedWalk {
  jwJudged : GraphJudged,
  jwWalked : Result LoadError (List ModuleId, List (String, String, List Decl), List OverrideNote),
}

-- What one load made: its result, the text of every file it read by the path it
-- named the file at, and the judgement of its package graph, whatever the walk
-- then did.
public export data JudgedLoad = JudgedLoad {
  jlResult : Result LoadError (List (String, String, List Decl), List OverrideNote),
  jlSources : OrdMap String,
  jlJudged : GraphJudged,
}

-- `packageGraphOfTyped` beside what the judgement read, on either outcome.  The
-- package of an entry with no directory is the stdlib root, which holds no
-- manifest.
export
judgeGraphOfTyped : List String -> String -> <IO> GraphJudged
judgeGraphOfTyped roots typed = match entryDirectory typed
  Some _ =>
    judgeGraphFrom (entryDirOfRoots roots typed) findProjectRoot roots typed
  None => judgeGraphFrom (dirOf typed) (_ => last roots) roots typed

-- `judgeGraphOfTyped` for the directory [home] the package of [typed] is found
-- from, finding a project root with [findRoot].
export
judgeGraphFrom : String ->
  (String -> <IO> Option String) ->
  List String ->
  String ->
  <IO> GraphJudged
judgeGraphFrom home findRoot roots typed =
  let entry = entryFileFrom home roots typed
  let (reading, verdict) = judgePackageGraphBy findRoot entry roots
  GraphJudged {
    gjReading = reading,
    gjResult = match verdict
      Err errs =>
        let rootDir = optionOrElse (_ => dirOf entry) (findRoot (dirOf entry))
        Err
          (LoadPackages
            errs
            (withNotKeys (last roots) rootDir errs (packageNotes entry errs)))
      Ok graph => Ok (entry, graph),
  }

-- A walk's result as the loaders return it: the modules, with the source records
-- narrowed to them, and the requirements the root manifest replaced.
finishLoad : Result LoadError (List ModuleId, List (String, String, List Decl), List OverrideNote) ->
  Result LoadError (List (String, String, List Decl), List OverrideNote)
finishLoad (Ok (_, acc, notes)) =
  let _ = settleLoad acc
  Ok (acc, notes)
finishLoad (Err e) = Err e

-- A load's result without its notes: what every loader that prints none returns.
withoutNotes : Result LoadError (List (String, String, List Decl), List OverrideNote) ->
  Result LoadError (List (String, String, List Decl))
withoutNotes = map fst

-- Load a root file + transitive deps, dependency-first, with an unsaved-buffer
-- override and FILE PATHS in the result, returning `(mod_id, file_path, prog)`
-- triples.
-- A `read` of `(_ => None)` is exactly `loadProgram` (disk-only) plus paths.
-- Uses placeholder-loc `parseResult`.
export
loadProgramFilesE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesE read entry roots =
  stageBump "load.plain"
  walkFromEntry (_ src => parseResult src) read entry roots
    |> finishLoad
    |> withoutNotes

-- Like loadProgramFilesE but parses every module with `parseLocatedResult`, so the
-- resulting decls carry REAL ELoc spans (B.10.2b) — the LSP project path uses
-- this so type-error diagnostics get expr-level ranges, mirroring the single-doc
-- `analyzeFrom` over `parseLocated`.
export
loadProgramFilesLocatedE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesLocatedE read entry roots =
  withoutNotes (loadProgramFilesLocatedNotesE read entry roots)

-- `loadProgramFilesLocatedE` also handing back the requirements the root
-- manifest replaced, for a surface that prints them.
export
loadProgramFilesLocatedNotesE : (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl), List OverrideNote)
loadProgramFilesLocatedNotesE read entry roots =
  loadProgramFilesUsing (_ src => parseLocatedResult src) read entry roots

export
loadProgramFilesUsing : ModuleParser ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl), List OverrideNote)
loadProgramFilesUsing parseModule read entry roots =
  stageBump "load.located"
  finishLoad (walkFromEntry parseModule read entry roots)

-- ── LSP latency: source-keyed parse memoization (per-keystroke dep reuse) ────
--
-- The LSP runs this whole loader on EVERY didChange.  Profiling showed the
-- `parseLocated` of the import graph is ~80% of an import-bearing keystroke's
-- cost: a buffer that `import json` re-parses json + list + array + string
-- (~2.3k lines) every keystroke even though ONLY the edited entry buffer
-- changed.  `parseCachedLocated` memoizes `parseLocated` by SOURCE STRING in a
-- session-lived Ref: identical dep source across keystrokes hits the cache, so
-- only the (changed) entry buffer actually re-parses.
--
-- Keying on source content (not path) is correct AND robust: `parseLocated` is a
-- pure function of its input, so equal source ⇒ equal located decls (same ELoc
-- line/col).  An edited buffer has new source ⇒ a miss ⇒ a fresh parse.  A load
-- that returns narrows the memo to that graph's sources (`retainParsed`), so it
-- is bounded by the graph and never evicts a module mid-load.

-- memoizing parseLocated: consult the cache by source, else parse + insert.
-- Only SUCCESSES are cached: a failure is cheap (the parse stopped early) and
-- caching it would widen the session-lived cache's type to a Result, which every
-- LSP caller's `Ref (OrdMap (List Decl))` signature would have to follow for
-- no gain.
export
parseCachedLocated : Ref (OrdMap (List Decl)) ->
  String ->
  Result ParseError (List Decl)
parseCachedLocated = parseCachedWith parseLocatedResult

-- The memo is keyed by exact source. Only a miss consults the caller's parser.
parseCachedWith : (String -> <e> Result ParseError (List Decl)) ->
  Ref (OrdMap (List Decl)) ->
  String ->
  <e> Result ParseError (List Decl)
parseCachedWith parseSource cacheRef src = match omLookup src !cacheRef
  Some decls => Ok decls
  None => do
    decls <- parseSource src
    let _ = cacheRef := omInsert src decls !cacheRef
    Ok decls

-- Narrow a parse memo to the entries whose source is in `srcs`: a caller that
-- parsed through the memo without loading a graph (a buffer with no imports)
-- names the sources it still needs.
export
retainParsed : Ref (OrdMap (List Decl)) -> List String -> Unit
retainParsed cacheRef srcs =
  let old = !cacheRef
  cacheRef := omFromPairs (retainedEntries old srcs) omEmpty

retainedEntries : OrdMap (List Decl) -> List String -> List (String, List Decl)
retainedEntries _ [] = []
retainedEntries old (src :: rest) = match omLookup src old
  Some decls => (src, decls) :: retainedEntries old rest
  None => retainedEntries old rest

-- Like loadProgramFilesLocatedE but parses each module through the source-keyed
-- memo `parseCacheRef`.  Behaviourally identical (same located decls per module);
-- only the cost differs (unchanged deps skip re-parsing).  The LSP threads a
-- session-lived cache so reuse spans didChange events.
-- `finishLoad` for a walk that parsed through the memo: the memo narrows to the
-- sources the returned modules were parsed from.
finishCachedLoad : Ref (OrdMap (List Decl)) ->
  Result LoadError (List ModuleId, List (String, String, List Decl), List OverrideNote) ->
  Result LoadError (List (String, String, List Decl), List OverrideNote)
finishCachedLoad parseCacheRef (Ok (_, acc, notes)) =
  retainParsed parseCacheRef (settleLoad acc)
  Ok (acc, notes)
finishCachedLoad _ (Err e) = Err e

export
loadProgramFilesLocatedCached : Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result String (List (String, String, List Decl))
loadProgramFilesLocatedCached parseCacheRef read entry roots =
  mapErr
    loadErrorMessage
    (loadProgramFilesLocatedCachedE parseCacheRef read entry roots)

export
loadProgramFilesLocatedCachedE : Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesLocatedCachedE parseCacheRef read entry roots =
  withoutNotes
    (loadProgramFilesLocatedCachedNotesE
      (_ src => parseLocatedResult src)
      parseCacheRef
      read
      entry
      roots)

-- `loadProgramFilesLocatedCachedE` also handing back the requirements the root
-- manifest replaced.
export
loadProgramFilesLocatedCachedNotesE : ModuleParser ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl), List OverrideNote)
loadProgramFilesLocatedCachedNotesE parser parseCacheRef read entry roots =
  stageBump "load.cached"
  finishCachedLoad
    parseCacheRef
    (walkFromEntry
      (path src => parseCachedWith (parser path) parseCacheRef src)
      read
      entry
      roots)

export
loadProgramFilesLocatedCachedSourcesE : Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> (Result LoadError (List (String, String, List Decl)), OrdMap String)
loadProgramFilesLocatedCachedSourcesE parseCacheRef read entry roots =
  let (result, sources) =
    loadProgramFilesLocatedCachedSourcesNotesE
      (_ src => parseLocatedResult src)
      parseCacheRef
      read
      entry
      roots
  (withoutNotes result, sources)

-- `loadProgramFilesLocatedCachedSourcesE` also handing back the requirements
-- the root manifest replaced.
export
loadProgramFilesLocatedCachedSourcesNotesE : ModuleParser ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> (Result LoadError (List (String, String, List Decl), List OverrideNote), OrdMap String)
loadProgramFilesLocatedCachedSourcesNotesE parser parseCacheRef read entry roots =
  let load =
    loadProgramFilesLocatedCachedSourcesJudgedE
      parser
      parseCacheRef
      read
      entry
      roots
  (load.jlResult, load.jlSources)

-- `loadProgramFilesLocatedCachedSourcesNotesE` also handing back the judgement
-- of the load's package graph, whatever the module walk then did.
export
loadProgramFilesLocatedCachedSourcesJudgedE : ModuleParser ->
  Ref (OrdMap (List Decl)) ->
  (String -> <FileRead> Option String) ->
  String ->
  List String ->
  <IO> JudgedLoad
loadProgramFilesLocatedCachedSourcesJudgedE parser parseCacheRef read entry roots =
  let sources = Ref omEmpty
  let parse =
    path src =>
      sources := omInsert path src !sources
      parseCachedWith (parser path) parseCacheRef src
  stageBump "load.cached"
  let walk = walkJudged parse read entry roots
  let result = finishCachedLoad parseCacheRef walk.jwWalked
  JudgedLoad {
    jlResult = result,
    jlSources = !sources,
    jlJudged = walk.jwJudged,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "relativeBetween" false) (mem "stripMdk" false) (mem "canonicalOrSelf" false) (mem "joinPath" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false) (mem "UsePath" true) (mem "Loc" false) (mem "ModuleHome" true) (mem "ModuleId" true) (mem "SiblingPair" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "TrustClass" true) (mem "TrustClasses" true) (mem "nearestAmong" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "FormFault" true) (mem "ImportTarget" true) (mem "PackageCtx" false) (mem "PackageError" true) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "ShadowKind" true) (mem "ShadowOwner" true) (mem "Shadowed" true) (mem "Unnamed" true) (mem "Unread" true) (mem "GraphReading" false) (mem "contextOf" false) (mem "declaredContext" false) (mem "declaredNamesOf" false) (mem "entryDirOf" false) (mem "entryDirOfRoots" false) (mem "faultManifests" false) (mem "findManifestDir" false) (mem "inDependency" false) (mem "isName" false) (mem "judgePackageGraphBy" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "readPackageName" false) (mem "resolveImport" false) (mem "rootName" false) (mem "rootOverrides" false) (mem "rootPackageDir" false) (mem "shadowedBy" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropEnd" false) (mem "head" false) (mem "last" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "Opener" true) (mem "codePointText" false) (mem "controlsEscaped" false) (mem "manifestThere" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "allowsInternalOf" false) (mem "keyFaultText" false) (mem "lintInternalOf" false) (mem "siteRootOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DTypeSig false "lastOr" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))
(DFunDef false "lastOr" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "lastOr" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOr" ((PVar "d") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "lastOr") (EVar "d")) (EVar "xs")))
(DTypeSig false "splitOnChar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "Str.split") (EVar "sep")) (EVar "s")))
(DTypeSig false "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PList)) (ELit (LString "")))
(DFunDef false "joinSlash" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinSlash" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString "/")) (EApp (EVar "joinSlash") (EVar "xs")))))
(DTypeSig false "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "dropPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "k") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig false "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "dropPrefix") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig false "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EILSEQ"))) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))))))
(DTypeSig true "readOnceFault" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readOnceFault" ((PVar "path")) (EBlock (DoLet false false (PVar "special") (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isRegular") PWild)) () (EBinOp "&&" (EApp (EVar "not") (EVar "isDirectory")) (EApp (EVar "not") (EVar "isRegular")))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "special") (EBinOp "==" (EVar "path") (EVar "stdinPath"))) (EApp (EApp (EVar "startsWith") (ELit (LString "/dev/fd/"))) (EVar "path"))) (EApp (EVar "Some") (ELit (LString "a pipe or another special file gives its text only once; save the program to a file"))) (EVar "None")))))
(DTypeSig true "stdinPath" (TyCon "String"))
(DFunDef false "stdinPath" () (ELit (LString "/dev/stdin")))
(DTypeSig true "readTargetE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readTargetE" ((PVar "path")) (EMatch (EApp (EVar "readOnceFault") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))) (arm (PCon "None") () (EApp (EVar "readSourceE") (EVar "path")))))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readSourceE") (EVar "path"))))
(DTypeSig true "readKeptTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readKeptTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readTargetE") (EVar "path"))))
(DTypeSig false "verbRead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "verbRead" (PWild PWild (PCon "Ok" (PVar "src"))) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "verbRead" (PWild (PVar "path") (PCon "Err" (PCon "None"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString "")))))
(DFunDef false "verbRead" ((PVar "verb") (PVar "path") (PCon "Err" (PCon "Some" (PVar "e")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EApp (EApp (EVar "searchRootsAt") (EVar "entryDir")) (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DTypeSig false "searchRootsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "searchRootsAt" ((PVar "entryDir") (PVar "projRoot")) (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "searchRootsAt") (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" () (EVar "dirOf"))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlName") (EFieldAccess (EVar "l") "dlRoot")))) (EApp (EVar "readDepLines") (EVar "root"))))
(DTypeSig true "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "nestedImportNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "nestedImportNote" ((PVar "roots") (PVar "mid") (PVar "decls")) (EMatch (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls")) (arm (PCon "Some" (PVar "ns")) ((GBool (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "roots")))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "joinDot") (EVar "ns"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "` reads the module `"))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "`, or else the name `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns")))) (ELit (LString "` from a module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`, and there is neither: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is a directory of modules")))))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "importWritten" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "importWritten" ((PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "option") (EVar "mid")) (EVar "joinDot")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls"))))
(DTypeSig false "dottedImportOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dottedImportOf" (PWild (PList)) (EVar "None"))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DUse" PWild (PAs "path" (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) PWild) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "ns")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest")))
(DTypeSig false "holdsModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsModules" (PWild (PList)) (EVar "False"))
(DFunDef false "holdsModules" ((PVar "mid") (PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "listDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "mid"))))) (ELit (LString "")))) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "rest")))))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig false "moduleIdsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleIdsUnder" ((PVar "hidden") (PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "hidden")) (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "entryModuleIds" ((PVar "hidden") (PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "mdkBaseName") (EVar "hidden")) (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EApp (EVar "moduleIdsUnder") (EVar "hidden")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mdkBaseName" ((PVar "hidden") (PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "base")) (EVar "hidden")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "missingModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "missingModuleHelp" ((PVar "projectRoot") (PVar "stdlibDir") (PVar "written")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "availableModuleIds")) (EVar "stdlibDir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "nearModule") (EVar "projectRoot")) (EVar "ids")) (EVar "written")) (arm (PCon "Some" (PVar "near")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "near"))) (ELit (LString "`?"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written")) (arm (PCons (PVar "top") (PCons PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "projectRoot")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "."))))) (EVar "ids")))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this project has no file `")) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written"))))) (ELit (LString ".mdk`, and no dependency `"))) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "` that holds one"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "nearModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModule" ((PVar "projectRoot") (PVar "ids") (PVar "written")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written"))) (DoLet false false (PVar "bare") (EApp (EVar "plainName") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments"))))) (DoLet false false (PVar "inside") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "segments"))) (DoLet false false (PVar "entries") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EApp (EVar "joinSlash") (EBinOp "::" (EVar "root") (EVar "inside"))))))) (DoLet false false (PVar "beside") (EApp (EApp (EVar "filterMap") (EApp (EVar "mdkBaseName") (EListLit))) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "entries")) (EVar "projectRoot"))))) (DoExpr (EMatch (EApp (EApp (EVar "nearName") (EVar "beside")) (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments")))) (arm (PCon "Some" (PVar "base")) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EBinOp "++" (EVar "inside") (EListLit (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "find") (ELam ((PVar "id")) (EBinOp "==" (EApp (EVar "plainName") (EVar "id")) (EVar "bare")))) (EVar "ids"))) (EApp (EApp (EVar "nearestAmong") (EVar "ids")) (EVar "written"))))))))
(DTypeSig false "nearName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearName" ((PVar "names") (PVar "written")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "find") (ELam ((PVar "n")) (EBinOp "==" (EApp (EVar "plainName") (EVar "n")) (EApp (EVar "plainName") (EVar "written"))))) (EVar "names"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "written"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "name")) (EApp (EVar "Str.toLower") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "name"))))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "textEntry" (TyCon "String"))
(DFunDef false "textEntry" () (ELit (LString "<source>")))
(DTypeSig true "typedFile" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typedFile" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig true "entryDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "entryDirectory" ((PVar "entry")) (EIf (EBinOp "==" (EVar "entry") (EVar "textEntry")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "parentDir") (EVar "entry")))))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": standard input is empty, so there is no program text to run")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Message") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "heldSourceOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "heldSourceOverride" ((PVar "held") (PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "held")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig false "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fileUnderRoots") (EVar "roots")) (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "entry") (EVar "r")))) (EApp (EVar "last") (EVar "roots"))))))
(DTypeSig false "fileUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "fileUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "fileUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "fileUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig false "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (EBinOp "&&" (EBinOp "==" (EVar "r") (ELit (LString "."))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry"))))))
(DTypeSig true "entryFileOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryFileOf" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "entryFileFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "entry")))
(DTypeSig true "entryFileFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "entryFileFrom" ((PVar "home") (PVar "roots") (PVar "entry")) (EIf (EBinOp "==" (EVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (EVar "entry") (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "entry"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "file")) (arm (PCon "Some" PWild) () (EVar "file")) (arm (PCon "None") () (EVar "entry")))))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadUnknownModule" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadPackages" (ConPos (TyApp (TyCon "List") (TyCon "PackageError")) (TyCon "PackageNotes"))) (variant "LoadImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "ImportNotes")))) ())
(DData Public "PackageNotes" () ((variant "PackageNotes" (ConNamed (field "pnRootManifest" (TyCon "String")) (field "pnNames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "pnNotKeys" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))) (field "pnLineNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))) ())
(DData Public "NotKey" () ((variant "NotKey" (ConNamed (field "nkWhy" (TyCon "String")) (field "nkHolder" (TyApp (TyCon "Option") (TyCon "KeyHolder")))))) ())
(DImpl true "Eq" ((TyCon "NotKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NotKey" ((rf "nkWhy" (PVar "$der$a0")) (rf "nkHolder" (PVar "$der$a1"))) false) (PRec "NotKey" ((rf "nkWhy" (PVar "$der$b0")) (rf "nkHolder" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NotKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NotKey" ((rf "nkWhy" (PVar "$der$a0")) (rf "nkHolder" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotKey {")) (ELit (LString " nkWhy = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", nkHolder = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "KeyHolder" () ((variant "HeldSame" (ConPos (TyCon "DepLine"))) (variant "HeldFaulted" (ConPos (TyCon "DepLine"))) (variant "HeldRing" (ConPos (TyCon "DepLine") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String"))))) (variant "HeldUnnamed" (ConPos (TyCon "DepLine"))) (variant "HeldOther" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "KeyHolder")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeldSame" (PVar "$der$a0")) (PCon "HeldSame" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldFaulted" (PVar "$der$a0")) (PCon "HeldFaulted" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldRing" (PVar "$der$a0") (PVar "$der$a1")) (PCon "HeldRing" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "HeldUnnamed" (PVar "$der$a0")) (PCon "HeldUnnamed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldOther" (PVar "$der$a0")) (PCon "HeldOther" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "KeyHolder")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeldSame" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldSame ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldFaulted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldFaulted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldRing" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeldRing ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "HeldUnnamed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldUnnamed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldOther" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldOther ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OwnKey" () ((variant "OwnKeyFree" (ConPos)) (variant "OwnKeyTaken" (ConPos (TyCon "DepLine"))) (variant "OwnKeyRefused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "OwnKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnKeyFree") (PCon "OwnKeyFree")) () (EVar "True")) (arm (PTuple (PCon "OwnKeyTaken" (PVar "$der$a0")) (PCon "OwnKeyTaken" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnKeyRefused" (PVar "$der$a0")) (PCon "OwnKeyRefused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OwnKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnKeyFree") () (ELit (LString "OwnKeyFree"))) (arm (PCon "OwnKeyTaken" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnKeyTaken ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnKeyRefused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnKeyRefused ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OwnName" () ((variant "OwnName" (ConPos (TyCon "String") (TyCon "OwnKey")))) ())
(DImpl true "Eq" ((TyCon "OwnName")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "OwnName")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "LineNote" () ((variant "InFetchedCopy" (ConPos)) (variant "DirectoryAbsent" (ConPos)) (variant "RootDeclares" (ConPos (TyCon "String"))) (variant "KeyOfNeither" (ConPos (TyCon "OwnName") (TyCon "OwnName")))) ())
(DImpl true "Eq" ((TyCon "LineNote")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InFetchedCopy") (PCon "InFetchedCopy")) () (EVar "True")) (arm (PTuple (PCon "DirectoryAbsent") (PCon "DirectoryAbsent")) () (EVar "True")) (arm (PTuple (PCon "RootDeclares" (PVar "$der$a0")) (PCon "RootDeclares" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "KeyOfNeither" (PVar "$der$a0") (PVar "$der$a1")) (PCon "KeyOfNeither" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LineNote")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InFetchedCopy") () (ELit (LString "InFetchedCopy"))) (arm (PCon "DirectoryAbsent") () (ELit (LString "DirectoryAbsent"))) (arm (PCon "RootDeclares" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RootDeclares ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "KeyOfNeither" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyOfNeither ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportNotes" () ((variant "ImportNotes" (ConNamed (field "inModules" (TyApp (TyCon "List") (TyCon "String"))) (field "inDeclarer" (TyApp (TyCon "Option") (TyCon "String"))) (field "inImporter" (TyApp (TyCon "Option") (TyCon "String"))) (field "inManifest" (TyApp (TyCon "Option") (TyCon "String"))) (field "inPath" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "inDeclares" (TyApp (TyCon "List") (TyCon "String"))) (field "inOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRootDir" (TyApp (TyCon "Option") (TyCon "String"))) (field "inHasManifest" (TyCon "Bool")) (field "inRemedy" (TyCon "OtherRemedy")) (field "inRename" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "OtherRemedy" () ((variant "NoRemedy" (ConPos)) (variant "DeclaredAs" (ConPos (TyCon "String"))) (variant "OwnPackage" (ConPos)) (variant "Overridden" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "FetchedImporter" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "FetchedBoundary" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "SameName" (ConPos)) (variant "RenamePackage" (ConPos)) (variant "AddLine" (ConPos))) ())
(DTypeSig false "noImportNotes" (TyCon "ImportNotes"))
(DFunDef false "noImportNotes" () (ERecordCreate "ImportNotes" ((fa "inModules" (EListLit)) (fa "inDeclarer" (EVar "None")) (fa "inImporter" (EVar "None")) (fa "inManifest" (EVar "None")) (fa "inPath" (EVar "None")) (fa "inRoot" (EVar "None")) (fa "inDeclares" (EListLit)) (fa "inOwner" (EVar "None")) (fa "inRootDir" (EVar "None")) (fa "inHasManifest" (EVar "True")) (fa "inRemedy" (EVar "NoRemedy")) (fa "inRename" (EVar "None")))))
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadUnknownModule" (PVar "written") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EVar "packageErrorText") (EVar "notes"))) (EVar "errs"))))
(DFunDef false "loadErrorMessage" ((PCon "LoadImport" (PVar "written") (PVar "importer") (PVar "target") PWild (PVar "notes"))) (EApp (EVar "controlsEscaped") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "importer")) (EVar "target")) (EVar "notes"))))
(DTypeSig false "packageErrorText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "PackageError") (TyCon "String"))))
(DFunDef false "packageErrorText" ((PVar "notes") (PVar "err")) (EApp (EVar "controlsEscaped") (EApp (EApp (EVar "packageErrorBody") (EVar "notes")) (EVar "err"))))
(DTypeSig false "packageErrorBody" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "PackageError") (TyCon "String"))))
(DFunDef false "packageErrorBody" (PWild (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EIf (EBinOp "==" (EFieldAccess (EVar "a") "dlManifest") (EFieldAccess (EVar "b") "dlManifest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` is declared twice in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlManifest"))) (ELit (LString " (lines "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "min") (EFieldAccess (EVar "a") "dlLine")) (EFieldAccess (EVar "b") "dlLine"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "max") (EFieldAccess (EVar "a") "dlLine")) (EFieldAccess (EVar "b") "dlLine"))))) (ELit (LString "): keep one."))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "clash") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` names two "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "twoWhat") (EVar "a")) (EVar "b")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "a")))) (ELit (LString "` (required by `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "a")))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "a")))) (ELit (LString ") and `"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "b")))) (ELit (LString "` (required by `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "b")))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "b")))) (ELit (LString ").")))) (DoExpr (EMatch (EApp (EVar "keyOfNeither") (EApp (EApp (EVar "lineNotes") (EVar "notes")) (EVar "a"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "clash"))) (ELit (LString " One name means one directory per build: declare `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` in the root manifest "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "notes") "pnRootManifest"))) (ELit (LString " to choose.")))) (arm (PCon "Some" (PTuple (PVar "ownA") (PVar "ownB"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "clash"))) (ELit (LString " One name means one directory per build, and the root manifest cannot choose: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` is the `[package] name` of neither package, and a dependency is declared under its package's own name. The two lines are the fault: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ownNameStep") (EVar "notes")) (EVar "a")) (EVar "ownA")))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ownNameStep") (EVar "notes")) (EVar "b")) (EVar "ownB")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "sameNameStep") (EVar "notes")) (EVar "a")) (EVar "ownA")) (EVar "ownB")))) (ELit (LString ""))))))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "ShadowingName" (PVar "l") (PVar "what"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` has the name of "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "shadowText") (EVar "notes")) (EFieldAccess (EVar "l") "dlName")) (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString ".x` could mean either, and a package named `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be declared here."))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "shadowRemedy") (EVar "notes")) (EVar "l")) (EVar "what")))) (ELit (LString ""))))
(DFunDef false "packageErrorBody" (PWild (PCon "MissingDirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names a directory that does not exist: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved)."))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NotADirectory" (PVar "l"))) (EIf (EApp (EVar "isGitLine") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a file where its cache entry belongs: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` is not a directory. Remove the file, and run `medaka fetch` in "))) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")))) (ELit (LString " to fetch the entry."))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "LinkedEntry" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a symbolic link where its cache entry belongs: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` is another directory. Remove the link, and run `medaka fetch` in "))) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")))) (ELit (LString " to fetch the entry; to build against a working copy, name its directory in the root manifest."))))
(DFunDef false "packageErrorBody" (PWild (PCon "NotADirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names a file, not a directory: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved). A dependency is the directory of a package."))))
(DFunDef false "packageErrorBody" (PWild (PCon "BadForm" (PVar "l") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "formFaultText") (EVar "l")) (EVar "why")))) (ELit (LString ""))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NotFetched" (PVar "l"))) (EBlock (DoLet false false (PVar "fetchPlace") (EMatch (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")) (arm (PLit (LString ".")) () (ELit (LString "here"))) (arm (PVar "dir") () (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) is not fetched: its cache entry `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` does not exist or is empty. Run `medaka fetch` "))) (EApp (EVar "$core.display") (EVar "fetchPlace"))) (ELit (LString " to fetch it."))))))
(DFunDef false "packageErrorBody" (PWild (PCon "NoCacheDirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) is a git source, and no cache directory applies to look for it in: set `MEDAKA_CACHE_DIR`, `XDG_CACHE_HOME` or `HOME`."))))
(DFunDef false "packageErrorBody" (PWild (PCon "LeavesEntry" (PVar "l") (PVar "entry"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved), outside the fetched repository `"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "` that declares it. A path dependency of a fetched package stays inside its repository."))))
(DFunDef false "packageErrorBody" (PWild (PCon "UnreadLine" (PVar "u"))) (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "urManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "urLine")))) (ELit (LString "")))) (DoExpr (EMatch (EFieldAccess (EVar "u") "urOpens") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": the line `"))) (EApp (EVar "$core.display") (EApp (EVar "Str.trimAscii") (EFieldAccess (EVar "u") "urText")))) (ELit (LString "` is not read ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "urReason"))) (ELit (LString "). Write it as `key = \"value\"`, an integer, `true`, `false` or an array of strings, on one line.")))) (arm (PCon "Some" (PVar "opens")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "openedKey") (EVar "opens")))) (ELit (LString "` opens a multi-line "))) (EApp (EVar "$core.display") (EApp (EVar "openedWhat") (EVar "opens")))) (ELit (LString ", which medaka.toml does not read; write it on one line. The lines after it are not read."))))))))
(DFunDef false "packageErrorBody" (PWild (PCon "ManifestUnread" (PVar "manifest") (PVar "line") (PVar "why"))) (EApp (EApp (EVar "keyFaultText") (EVar "manifest")) (ERecordCreate "KeyFault" ((fa "kfLine" (EVar "line")) (fa "kfReason" (EVar "why"))))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EApp (EApp (EApp (EVar "namesNoPackageText") (EVar "notes")) (EVar "l")) (EVar "what")))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "lead") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EApp (EVar "packageText") (EVar "name")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "), and a dependency is declared under its package's own name")))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "lineRef") (EVar "l"))) (EFieldAccess (EVar "notes") "pnNotKeys")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoLet false false (PVar "write") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Write ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ", then import it as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".<module>`.")))) (DoLet false false (PVar "copy") (EBinOp "++" (EBinOp "++" (ELit (LString "that holds ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "write")))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "nk")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "notKeyStep") (EVar "notes")) (EVar "l")) (EVar "name")) (EVar "nk")))) (ELit (LString ""))))))))
(DTypeSig false "packageText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "packageText" ((PLit (LString ""))) (ELit (LString "a package with an empty name")))
(DFunDef false "packageText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the package `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "cannotBeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cannotBeText" ((PLit (LString ""))) (ELit (LString "an empty name")))
(DFunDef false "cannotBeText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "notKeyStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "NotKey") (TyCon "String"))))))
(DFunDef false "notKeyStep" ((PVar "notes") (PVar "l") (PVar "name") (PVar "nk")) (EMatch (EFieldAccess (EVar "nk") "nkHolder") (arm (PCon "Some" (PCon "HeldSame" (PVar "held"))) () (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString " declares that directory as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` already")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (ELit (LString "that does not declare it twice"))) (ELit (LString "Remove this line."))))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldFaulted" (PVar "held"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Mend line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " first, which frees `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, then write "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " here.")))) (DoLet false false (PVar "copy") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is mended, and this one holds "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be yet: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "), and that line is itself refused. "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldRing" (PVar "held") (PVar "ring"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "map") (EVar "ringItem")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EFieldAccess (EApp (EVar "fst") (EVar "r")) "dlLine"))) (EVar "ring")))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Rewrite the lines at once, each as its package's name: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "items")))) (ELit (LString ".")))) (DoLet false false (PVar "copy") (ELit (LString "in which each of those lines holds its package's name as the key"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be yet: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "), and that line is itself refused: the refused lines hold each other's keys, so none is mended first. "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldUnnamed" (PVar "held"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " names no package, so there is none to rename there: remove or mend that line (its own fault is printed with it), or "))) (EApp (EVar "$core.display") (EApp (EVar "renameOwnStep") (EVar "l")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "). "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldOther" (PVar "held"))) () (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString ", for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "). "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EApp (EApp (EVar "renameEither") (EVar "l")) (EVar "held"))))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which ")) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString " cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EApp (EVar "renameOwn") (EVar "l"))))) (ELit (LString ""))))))
(DTypeSig false "renamed" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renamed" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has a name a dependency can have, declared under that name"))))
(DTypeSig false "renameOwn" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renameOwn" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Str.capitalize") (EApp (EVar "renameOwnStep") (EVar "l"))))) (ELit (LString "."))))
(DTypeSig false "renameOwnStep" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renameOwnStep" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (ELit (LString "use a commit of it whose `[package] name` is a name a dependency can have, then declare it under that name"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml, then declare it under its new name"))))))
(DTypeSig false "ringItem" (TyFun (TyTuple (TyCon "DepLine") (TyCon "String")) (TyCon "String")))
(DFunDef false "ringItem" ((PTuple (PVar "l") (PVar "need"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "l") "dlLine")))) (ELit (LString " as `"))) (EApp (EVar "$core.display") (EVar "need"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`"))))
(DTypeSig false "renameEither" (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "renameEither" ((PVar "l") (PVar "held")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose `[package] name` is a name a dependency can have, or rename the package line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString " names, then declare it under that name.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml, or the one in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))))
(DTypeSig false "copyStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "copyStep" ((PVar "notes") (PVar "l") (PVar "what") (PVar "edit")) (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That manifest is in a fetched copy of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "l")))) (ELit (LString "`, which is not edited: use another commit of it "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "."))) (EVar "edit")))
(DTypeSig false "lineNotes" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyApp (TyCon "List") (TyCon "LineNote")))))
(DFunDef false "lineNotes" ((PVar "notes") (PVar "l")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "kv")) (EBinOp "==" (EApp (EVar "fst") (EVar "kv")) (EApp (EVar "lineRef") (EVar "l"))))) (EFieldAccess (EVar "notes") "pnLineNotes"))))
(DTypeSig false "hasNote" (TyFun (TyCon "LineNote") (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyCon "Bool")))))
(DFunDef false "hasNote" ((PVar "note") (PVar "notes") (PVar "l")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "note")))) (EApp (EApp (EVar "lineNotes") (EVar "notes")) (EVar "l"))))
(DTypeSig false "keyOfNeither" (TyFun (TyApp (TyCon "List") (TyCon "LineNote")) (TyApp (TyCon "Option") (TyTuple (TyCon "OwnName") (TyCon "OwnName")))))
(DFunDef false "keyOfNeither" ((PList)) (EVar "None"))
(DFunDef false "keyOfNeither" ((PCons (PCon "KeyOfNeither" (PVar "a") (PVar "b")) PWild)) (EApp (EVar "Some") (ETuple (EVar "a") (EVar "b"))))
(DFunDef false "keyOfNeither" ((PCons PWild (PVar "rest"))) (EApp (EVar "keyOfNeither") (EVar "rest")))
(DTypeSig false "ownNameStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "OwnName") (TyCon "String")))))
(DFunDef false "ownNameStep" ((PVar "notes") (PVar "l") (PCon "OwnName" (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoExpr (EMatch (EVar "key") (arm (PCon "OwnKeyFree") () (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (ELit (LString "that declares the package under its own name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rewrite ")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (arm (PCon "OwnKeyTaken" (PVar "held")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is mended, and this one holds "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mend line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of that manifest, which declares `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` already (for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "), then rewrite "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))) (arm (PCon "OwnKeyRefused" (PVar "why")) () (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has a name a dependency can have, declared under that name ("))) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString " cannot be a key: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " has no line to write, as "))) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString ", the name of the package at "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString ", cannot be a key ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "renameOwnStep") (EVar "l")))) (ELit (LString "")))))))))
(DTypeSig false "sameNameStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "OwnName") (TyFun (TyCon "OwnName") (TyCon "String"))))))
(DFunDef false "sameNameStep" ((PVar "notes") (PVar "a") (PCon "OwnName" (PVar "nameA") (PVar "keyA")) (PCon "OwnName" (PVar "nameB") (PVar "keyB"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "nameA") (EVar "nameB")) (EApp (EVar "not") (EApp (EVar "isRefused") (EVar "keyA")))) (EApp (EVar "not") (EApp (EVar "isRefused") (EVar "keyB")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "hasNote") (EApp (EVar "RootDeclares") (EVar "nameA"))) (EVar "notes")) (EVar "a")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " Both packages are named `")) (EApp (EVar "$core.display") (EVar "nameA"))) (ELit (LString "`, so the two rewritten lines clash again under it: declare `"))) (EApp (EVar "$core.display") (EVar "nameA"))) (ELit (LString "` in the root manifest "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "notes") "pnRootManifest"))) (ELit (LString " to choose."))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isRefused" (TyFun (TyCon "OwnKey") (TyCon "Bool")))
(DFunDef false "isRefused" ((PCon "OwnKeyRefused" PWild)) (EVar "True"))
(DFunDef false "isRefused" (PWild) (EVar "False"))
(DTypeSig false "copyClause" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "copyClause" ((PVar "notes") (PVar "l") (PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " is in a fetched copy of `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "l")))) (ELit (LString "`, which is not edited: use another commit of it "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))
(DTypeSig false "namesNoPackageText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "Unnamed") (TyCon "String")))))
(DFunDef false "namesNoPackageText" (PWild (PVar "l") (PCon "TheStdlib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names the stdlib ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "), which is not a dependency: its modules are imported by their own names, such as `import list`. Remove the line."))))
(DFunDef false "namesNoPackageText" ((PVar "notes") (PVar "l") (PVar "what")) (EBlock (DoLet false false (PVar "lead") (EMatch (EVar "what") (arm (PCon "NoManifest") () (ELit (LString "has no medaka.toml"))) (arm PWild () (ELit (LString "has a medaka.toml with no `[package] name` the reader reads"))))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ", and a dependency is a package: a directory whose medaka.toml names it.")))) (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (ELit (LString "`name = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`")))) (DoLet false false (PVar "anyName") (ELit (LString "a `name` a dependency can have"))) (DoLet false false (PVar "ownStep") (EApp (EApp (EApp (EVar "nameStep") (EVar "l")) (EVar "what")) (EVar "own"))) (DoLet false false (PVar "anyStep") (EApp (EApp (EApp (EVar "nameStep") (EVar "l")) (EVar "what")) (EVar "anyName"))) (DoLet false false (PVar "ownCopy") (EApp (EApp (EVar "becomesPackage") (EVar "l")) (EVar "own"))) (DoLet false false (PVar "anyCopy") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "becomesPackage") (EVar "l")) (EVar "anyName")))) (ELit (LString ", declared under that name")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "lineRef") (EVar "l"))) (EFieldAccess (EVar "notes") "pnNotKeys")) (EFieldAccess (EVar "l") "dlSource")) (arm (PTuple (PCon "None") (PCon "GitSource" PWild PWild)) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose medaka.toml has `[package]` and ")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "ownCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "None") PWild) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ownStep"))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "ownCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "Some" (PVar "nk")) (PCon "GitSource" PWild PWild)) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose medaka.toml has ")) (EApp (EVar "$core.display") (EVar "anyName"))) (ELit (LString ", then declare it under that name.")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be its name: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "anyCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "Some" (PVar "nk")) PWild) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "anyStep"))) (ELit (LString ", then declare it under that name.")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be its name: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "anyCopy")) (EVar "edit")))) (ELit (LString ""))))))))))
(DTypeSig false "becomesPackage" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "becomesPackage" ((PVar "l") (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " is a package whose medaka.toml has `[package]` and "))) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString ""))))
(DTypeSig false "nameStep" (TyFun (TyCon "DepLine") (TyFun (TyCon "Unnamed") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "nameStep" ((PVar "l") (PCon "NoManifest") (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml with `[package]` and "))) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString ""))))
(DFunDef false "nameStep" ((PVar "l") PWild (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString " under `[package]` in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "openedKey" (TyFun (TyCon "Opener") (TyCon "String")))
(DFunDef false "openedKey" ((PCon "OpensString" (PVar "key"))) (EVar "key"))
(DFunDef false "openedKey" ((PCon "OpensArray" (PVar "key"))) (EVar "key"))
(DTypeSig false "openedWhat" (TyFun (TyCon "Opener") (TyCon "String")))
(DFunDef false "openedWhat" ((PCon "OpensString" PWild)) (ELit (LString "string")))
(DFunDef false "openedWhat" ((PCon "OpensArray" PWild)) (ELit (LString "array")))
(DTypeSig false "formFaultText" (TyFun (TyCon "DepLine") (TyFun (TyCon "FormFault") (TyCon "String"))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotAString" (PVar "opens"))) (EBlock (DoLet false false (PVar "stop") (EMatch (EVar "opens") (arm (PCon "Some" PWild) () (ELit (LString " The lines after it are not read."))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the value of dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a double-quoted string: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`. A dependency is a path, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`, or a git source, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))) (EApp (EVar "$core.display") (EVar "stop"))) (ELit (LString ""))))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "ControlChar" (PVar "code"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the value of dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a path cannot hold. Write the path without the escape."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "DottedName")) (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` has a dot in it, and a dependency name is one import segment: it is the first segment of every import from the package. The key is the package's own `[package] name`, and a package whose name has a dot cannot be declared: rename it in its own manifest."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotAName")) (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not one import segment: a dependency name is the first segment of every import from the package, a letter or `_`, then letters, digits and `_`; not `_` alone. The key is the package's own `[package] name`, and a package whose name is not one import segment cannot be declared: rename it in its own manifest."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "QuotedName" (PVar "written"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is quoted, and a dependency name is written bare, as imports write it. Write `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "TableHeader")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` declares dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` as a table, and a dependency is one line of the `[dependencies]` section. Write it there: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`, or `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NoEquals")) (EBinOp "++" (EBinOp "++" (ELit (LString "the line `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` of the `[dependencies]` section has no `=`. A dependency is `name = \"source\"`: the name, `=`, then a double-quoted path or git source, such as `json5 = \"../json5\"`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "OtherSpelling")) (EBlock (DoLet false false (PVar "example") (EIf (EBinOp "==" (EFieldAccess (EVar "l") "dlName") (ELit (LString "dependencies"))) (ELit (LString "name")) (EFieldAccess (EVar "l") "dlName"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` is a TOML spelling of the dependencies that is not read: only the lines of the `[dependencies]` section are. Write each dependency there: `"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "\"`, or `"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "QuotedHeader")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` is not the plain `[dependencies]` header, and the lines under it are read as if it were. Write the header as `[dependencies]`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "TransportNotAllowed" (PVar "url"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a git URL that does not start with `https://`, `ssh://` or `file://`: `"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "`. Only those transports are fetched; another can run a command."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotACommit" (PLit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) does not name a commit: a git source ends in `#` and the commit's full 40-digit hex id. Write the id; `git rev-parse <ref>` prints it."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotACommit" (PVar "commit"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) does not name a full commit: a git source ends in `#` and the commit's full 40-digit hex id, and `"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "` is not one. Write the id; `git rev-parse "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "` prints it."))))
(DTypeSig false "shadowRemedy" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "Shadowed") (TyCon "String")))))
(DFunDef false "shadowRemedy" ((PVar "notes") (PVar "l") (PVar "what")) (EBlock (DoLet false false (PVar "package") (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (ELit (LString "use a commit of the package whose `[package] name` is another name, and declare it under that name"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml and declare it under its new name")))))) (DoLet false false (PVar "renamedPackage") (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has another name, declared under that name")))) (DoLet false false (PVar "renamedThing") (EBinOp "++" (EBinOp "++" (ELit (LString "in which ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString " is renamed")))) (DoLet false false (PVar "renamedBoth") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "renamedThing"))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EVar "renamedPackage"))) (ELit (LString "")))) (DoLet false false (PVar "absent") (EApp (EApp (EApp (EVar "hasNote") (EVar "DirectoryAbsent")) (EVar "notes")) (EVar "l"))) (DoLet false false (PVar "copy") (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "what") "shOwner") (EVar "absent") (EVar "copy")) (arm (PTuple (PCon "StdlibPackage") (PCon "True") PWild) () (ELit (LString ""))) (arm (PTuple (PCon "StdlibPackage") (PCon "False") (PCon "False")) () (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, ")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString ".")))) (arm (PTuple (PCon "StdlibPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedPackage")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "DeclaringPackage") (PCon "True") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedThing")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "DeclaringPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedBoth")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "RootPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedPackage")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple PWild (PCon "True") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ".")))) (arm (PTuple PWild (PCon "False") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "."))))))))
(DTypeSig false "sourceText" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "sourceText" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "PathSource") () (EFieldAccess (EVar "l") "dlRoot")) (arm PWild () (EFieldAccess (EVar "l") "dlPath"))))
(DTypeSig false "twoWhat" (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "twoWhat" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EApp (EVar "isGitLine") (EVar "a")) (EApp (EVar "isGitLine") (EVar "b"))) (ELit (LString "sources")) (ELit (LString "directories"))))
(DTypeSig false "isGitLine" (TyFun (TyCon "DepLine") (TyCon "Bool")))
(DFunDef false "isGitLine" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "shadowText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "String") (TyFun (TyCon "Shadowed") (TyCon "String")))))
(DFunDef false "shadowText" (PWild (PVar "name") (PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowModule") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a module `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of the stdlib"))))
(DFunDef false "shadowText" (PWild (PVar "name") (PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowDirectory") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a directory `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of the stdlib"))))
(DFunDef false "shadowText" (PWild PWild (PCon "Shadowed" (PCon "DeclaringPackage") (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of this package"))))
(DFunDef false "shadowText" (PWild PWild (PCon "Shadowed" (PCon "DeclaringPackage") (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of this package"))))
(DFunDef false "shadowText" ((PVar "notes") PWild (PCon "Shadowed" (PCon "RootPackage") (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of the root package `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rootPackageOf") (EVar "notes")) (EVar "path")))) (ELit (LString "`"))))
(DFunDef false "shadowText" ((PVar "notes") PWild (PCon "Shadowed" (PCon "RootPackage") (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of the root package `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rootPackageOf") (EVar "notes")) (EVar "path")))) (ELit (LString "`"))))
(DTypeSig false "rootPackageOf" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPackageOf" ((PVar "notes") (PVar "path")) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "shadowedManifest") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "baseOf") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EVar "lookupAssoc") (EVar "manifest")) (EFieldAccess (EVar "notes") "pnNames"))))))
(DTypeSig false "shadowedManifest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shadowedManifest" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EVar "path")))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "packageOf" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "packageOf" ((PVar "notes") (PVar "l")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "l") "dlName")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "l") "dlManifest")) (EFieldAccess (EVar "notes") "pnNames"))))
(DTypeSig false "lineRef" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "lineRef" ((PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "l") "dlLine")))) (ELit (LString ""))))
(DTypeSig false "importErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyFun (TyCon "ImportNotes") (TyCon "String"))))))
(DFunDef false "importErrorText" ((PVar "written") PWild (PCon "NotInPackage" (PVar "name") PWild) (PVar "notes")) (EIf (EBinOp "==" (EVar "written") (EVar "name")) (EMatch (EFieldAccess (EVar "notes") "inModules") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module, and it has no modules.")))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module. Import one of its modules, for example `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`."))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "NotInPackage" (PVar "name") (PVar "root")) (PVar "notes")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ") has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "Undeclared" (PVar "l")) (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is a dependency of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inDeclarer")))) (ELit (LString "` (declared at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString " does not declare it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "addLineText") (EFieldAccess (EVar "l") "dlName")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OtherPackage" (PVar "file") (PVar "boundary")) (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "rest") (EApp (EVar "slashToDot") (EApp (EVar "stripMdk") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/")))) (EVar "file")))))) (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " belongs to")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inOwner") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " the stdlib, not to `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "Some" (PVar "name")) () (EMatch (EFieldAccess (EVar "notes") "inRemedy") (arm (PCon "OwnPackage") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " this package, `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), which a dependency on its parent reaches. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "SameName") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " a different package that is also named `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to the one that imports it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString "")))) (arm (PVar "remedy") () (EBlock (DoLet false false (PVar "first") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "otherRemedyText") (EVar "name")) (EVar "rest")) (EVar "notes")) (EVar "remedy")))) (ELit (LString ""))))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") PWild (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": no module `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in package `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRoot")))) (ELit (LString ") or the stdlib. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaresText") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (EFieldAccess (EVar "notes") "inDeclares")))) (ELit (LString ""))))
(DTypeSig false "ownText" (TyFun (TyCon "ImportNotes") (TyCon "String")))
(DFunDef false "ownText" ((PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRootDir")))) (ELit (LString ")")))))))
(DTypeSig false "otherRemedyText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "OtherRemedy") (TyCon "String"))))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "DeclaredAs" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`: write `import "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "Overridden" (PVar "k") (PVar "by") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString "` overrides `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "FetchedImporter" (PVar "why"))) (EBlock (DoLet false false (PVar "fetched") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` is a fetched, immutable copy, so its manifest is not edited here")))) (DoExpr (EMatch (EVar "why") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ": use a commit of it whose `[dependencies]` hold `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`.")))) (arm (PCon "Some" (PVar "reason")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". The package is renamed in its own manifest, and a commit of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it under its new name."))))))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "Some" (PVar "k")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside the fetched copy of `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` and is reached through `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source, or use what `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` offers."))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "RenamePackage")) (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "AddLine")) (EApp (EApp (EVar "addLineText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "notes")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "OwnPackage")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "SameName")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "NoRemedy")) (ELit (LString "")))
(DTypeSig false "addLineText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "addLineText" ((PVar "key") (PVar "notes")) (EApp (EApp (EApp (EVar "addLineThen") (EVar "key")) (EVar "notes")) (ELit (LString "."))))
(DTypeSig false "addLineThen" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "addLineThen" ((PVar "key") (PVar "notes") (PVar "tail")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`")))) (DoLet false false (PVar "manifest") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inManifest"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]` in "))) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]`"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))
(DTypeSig false "packageStepText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "packageStepText" ((PVar "rest") (PVar "notes")) (EMatch (EFieldAccess (EVar "notes") "inRename") (arm (PCon "Some" (PVar "rename")) () (EVar "rename")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "addLineThen") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner"))) (EVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", then write `import ")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))))))
(DTypeSig false "noteText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "noteText" ((PVar "note")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "note")))
(DTypeSig false "declaresText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "declaresText" ((PVar "package") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares no dependencies."))))
(DFunDef false "declaresText" ((PVar "package") (PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares: "))) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "."))))))
(DTypeSig false "modulesText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "modulesText" ((PList)) (ELit (LString "It has no modules.")))
(DFunDef false "modulesText" ((PVar "ms")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "modulesShown")) (EVar "ms"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "ms")) (EApp (EVar "length") (EVar "shown")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "shown")))) (DoExpr (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more."))) (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ".")))))))
(DTypeSig false "modulesShown" (TyCon "Int"))
(DFunDef false "modulesShown" () (ELit (LInt 20)))
(DTypeSig false "inImporter" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inImporter" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "inImporter" ((PVar "importer")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ""))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PAs "err" (PCon "LoadUnknownModule" PWild (PVar "path") (PVar "site")))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EApp (EVar "loadErrorMessage") (EVar "err")) (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RTestModuleImport") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadImport" (PVar "written") (PVar "path") (PVar "target2") (PVar "site") (PVar "notes"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "path")) (EVar "target2")) (EVar "notes")) (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EVar "Some") (ETuple (EVar "RPackageManifest") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))) (EApp (EApp (EVar "optionOr") (EVar "target")) (EApp (EVar "faultManifest") (EVar "errs"))) (EVar "None") (EVar "None"))))
(DFunDef false "loadErrorSite" (PWild PWild) (EVar "None"))
(DTypeSig false "faultManifest" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultManifest" ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "errs"))) (ELam ((PVar "err")) (EApp (EVar "head") (EApp (EVar "faultManifests") (EVar "err"))))))
(DTypeSig false "siteFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "String")))))
(DFunDef false "siteFile" (PWild (PVar "path") (PCon "Some" PWild)) (EVar "path"))
(DFunDef false "siteFile" ((PVar "target") PWild (PCon "None")) (EVar "target"))
(DTypeAlias true "ModuleParser" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig false "readModuleAt" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readTargetE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))
(DData Private "LoadedText" () ((variant "LoadedText" (ConNamed (field "source" (TyCon "String")) (field "digest" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "LoadedText"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (EVar "noLoadRecords")))
(DTypeSig false "noLoadRecords" (TyCon "LoadRecords"))
(DFunDef false "noLoadRecords" () (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty")) (fa "names" (EVar "omEmpty")))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (EVar "noLoadRecords")))
(DTypeSig false "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EVar "records") "sources")) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EVar "old") "source") (EVar "src")))) (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "row") (ERecordCreate "LoadedText" ((fa "source" (EVar "src")) (fa "digest" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "row")) (EFieldAccess (EVar "records") "sources")))))))))))))
(DTypeSig false "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig false "noteLoadedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedName" ((PVar "key") (PVar "name")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "records") "names")))))))))
(DTypeSig true "moduleNameOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleNameOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "names"))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "source"))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources"))))
(DTypeSig true "loadedSourceDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadedSourceDigest" ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (arm (PCon "Some" (PVar "row")) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "source") (EVar "src")))) (EMatch (EUnOp "!" (EFieldAccess (EVar "row") "digest")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "row") "digest")) (EApp (EVar "Some") (EVar "digest")))) (DoExpr (EVar "digest")))))) (arm PWild () (EApp (EVar "sha256Hex") (EVar "src")))))
(DTypeSig false "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DTypeAlias true "LoadedDecls" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DTypeSig false "settleLoad" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))) (fa "names" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") PWild PWild)) (ETuple (EVar "key") (EApp (EVar "moduleNameOf") (EVar "key"))))) (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "row"))) (EFieldAccess (EVar "row") "source"))) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LoadedText")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EVar "path") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EVar "mods")))))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") PWild PWild)) (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "home")) (ETuple (EVar "key") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EVar "key")))))) (EVar "mods")))
(DTypeSig false "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "s")))
(DData Private "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String"))) (field "real" (TyCon "RealPaths"))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" () (EApp (EVar "mintScopeIn") (EApp (EVar "newRealPaths") (ELit LUnit))))
(DTypeSig false "mintScopeIn" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope"))))))
(DFunDef false "mintScopeIn" ((PVar "real") (PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EVar "map") (EApp (EVar "realPathIn") (EVar "real"))) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "decls")))) (fa "real" (EVar "real")))))))
(DTypeSig false "canonRootFor" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonRootFor" ((PVar "real") (PVar "roots") (PVar "cPath")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best")) (EVar "best")) (clause ((PCons (PVar "r") (PVar "rs")) (PVar "best")) (EBlock (DoLet false false (PVar "cr") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "stringConcat") (EListLit (EVar "cr") (ELit (LString "/"))))) (EVar "cPath")) (EApp (EApp (EVar "go") (EVar "rs")) (EApp (EVar "Some") (EVar "cr"))) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "best")))))))) (EApp (EApp (EVar "go") (EVar "roots")) (EVar "None"))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig false "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig false "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "splitOnChar") (ELit (LString "/")))))
(DTypeSig false "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString "")))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EVar "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig false "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId"))))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path") (PVar "root")) (EIf (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "isNone") (EApp (EVar "entryDirectory") (EVar "entry")))) (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "path")) (EVar "root")))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalOrSelf") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig false "projectName" (TyFun (TyCon "MintScope") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectName" (PWild (PAs "id" (PCon "ModuleAt" PWild PWild))) (EApp (EVar "moduleKey") (EVar "id")))
(DFunDef false "projectName" ((PVar "scope") (PCon "ModuleFile" (PVar "cPath"))) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "relativeBetween") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EFieldAccess (EVar "scope") "searchRoots")))) (EVar "cPath"))) (DoExpr (EMatch (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "cPath")) (arm (PCon "None") () (EVar "byFile")) (arm (PCon "Some" (PTuple (PVar "home") (PVar "cRoot"))) () (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EVar "byFile") (EApp (EVar "moduleKey") (EVar "id"))))))))))
(DTypeSig true "noteStandIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noteStandIn" ((PVar "stdlibDir") (PVar "key") (PVar "real")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "real"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "real")))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "real"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath"))))) (DoExpr (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))))))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments"))))) (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))))
(DTypeSig false "spellingShared" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingShared" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingShared" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig false "holdsOtherFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "holdsOtherFile" ((PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EApp (EVar "fileExists") (EVar "p")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EVar "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "minted")))))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "spelling")) (arm (PCon "Found" (PVar "file") PWild) () (EApp (EVar "Some") (EVar "file"))) (arm PWild () (EVar "None"))))
(DTypeSig true "readsStdlib" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "readsStdlib" ((PVar "roots") (PVar "mid")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "mid"))) (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "fileOfModuleId") (EVar "stdlibDir")) (EVar "mid")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EVar "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
(DTypeSig false "writtenRoot" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "writtenRoot" ((PVar "real") (PVar "found") (PVar "roots") (PVar "cr")) (EIf (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "found")) (EVar "cr")) (EVar "found") (EApp (EApp (EApp (EVar "firstNaming") (EVar "real")) (EVar "cr")) (EVar "roots"))))
(DTypeSig false "firstNaming" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "firstNaming" ((PVar "real") (PVar "cr") (PVar "roots")) (EApp (EApp (EVar "optionOr") (EVar "cr")) (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")) (EVar "cr")))) (EVar "roots"))))
(DTypeSig false "canonRoundTrips" (TyFun (TyCon "RealPaths") (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "canonRoundTrips" ((PVar "real") (PVar "ctx") (PVar "c") (PVar "cPath")) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "c")) (arm (PCon "Found" (PVar "p2") PWild) () (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "p2")) (EVar "cPath"))) (arm PWild () (EVar "False"))))
(DTypeSig false "contextRootOf" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "contextRootOf" ((PVar "graph") (PVar "roots") (PVar "path") (PVar "found") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realPathsOf") (EVar "graph"))) (DoExpr (EMatch (EApp (EApp (EVar "rootName") (EVar "graph")) (EVar "homeRoot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "canonRootFor") (EVar "real")) (EVar "roots")) (EVar "cPath")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "Some" (PVar "cr")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "cr"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "canonRoundTrips") (EVar "real")) (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "written"))) (EApp (EApp (EVar "moduleIdOfPath") (EListLit (EVar "cr"))) (EVar "cPath"))) (EVar "cPath")) (EVar "written") (EVar "found")))))))))))))
(DTypeSig true "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "parentDir") (EVar "cPath"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalOrSelf") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "parentDir") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "dropPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig true "siblingPairsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsOf" ((PVar "roots") (PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EVar "path")))) (EVar "mods")))
(DTypeSig true "siblingPairFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))))
(DFunDef false "siblingPairFor" ((PVar "roots") (PVar "mods") (PVar "mid") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "siblingSubjectId") (EVar "deps")) (EVar "roots")) (EVar "path")) (arm (PCon "Some" (PVar "subject")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "m") PWild PWild)) (EBinOp "==" (EVar "m") (EVar "subject")))) (EVar "mods")) (EListLit (ERecordCreate "SiblingPair" ((fa "spSibling" (EVar "mid")) (fa "spSubject" (EVar "subject"))))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EListLit)))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EVar "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PList PWild))) (EApp (EVar "UseName") (EListLit (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns"))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DTypeSig false "directImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportSpelling"))))
(DFunDef false "directImports" ((PList)) (EListLit))
(DFunDef false "directImports" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EVar "directImports") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "importSpelling") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EApp (EVar "directImports") (EVar "rest")))))
(DFunDef false "directImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "directImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "directImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImports") (EVar "rest")))
(DTypeSig true "namesPrelude" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "namesPrelude" ((PCon "UseName" (PCons PWild (PCons PWild PWild)))) (EVar "False"))
(DFunDef false "namesPrelude" ((PVar "path")) (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))
(DData Private "ImportSpelling" () ((variant "ReadsModule" (ConPos (TyCon "String"))) (variant "ModuleElseName" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "importSpelling" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "ImportSpelling"))))
(DFunDef false "importSpelling" ((PVar "m") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EApp (EVar "ModuleElseName") (EApp (EVar "joinDot") (EVar "ns"))) (EVar "m")))
(DFunDef false "importSpelling" ((PVar "m") PWild) (EApp (EVar "ReadsModule") (EVar "m")))
(DTypeSig true "importSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importSpellings" ((PVar "prog")) (ELetGroup ((lgb "spelled" (clause ((PCon "ReadsModule" (PVar "m"))) (EListLit (EVar "m"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PLit (LString "core")))) (EListLit (EVar "whole"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EListLit (EVar "whole") (EVar "m"))))) (EApp (EApp (EVar "map") (EVar "spelled")) (EApp (EVar "directImports") (EVar "prog")))))
(DData Private "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "written" (TyCon "String")) (field "nested" (TyCon "Bool")) (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "contextRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget"))) (variant "EdgeToPrelude" (ConPos))) ())
(DTypeSig false "importEdges" (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ImportEdge"))))))))))
(DFunDef false "importEdges" ((PVar "scope") (PVar "graph") (PVar "roots") (PVar "ownRoot") (PVar "ctx") (PVar "prog")) (ELetGroup ((lgb "edgeOf" (clause ((PCon "ReadsModule" (PVar "m"))) (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m")))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "whole")) (arm (PAs "target" (PCon "Found" PWild PWild)) () (EApp (EApp (EApp (EVar "edgeTo") (EVar "True")) (EVar "whole")) (EVar "target"))) (arm PWild ((GBool (EBinOp "==" (EVar "m") (ELit (LString "core"))))) (EVar "EdgeToPrelude")) (arm PWild () (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m"))))))) (lgb "edgeTo" (clause ((PVar "nested") (PVar "m") (PCon "Found" (PVar "file") (PVar "found"))) (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "found"))) (DoExpr (ERecordCreate "EdgeTo" ((fa "written" (EVar "m")) (fa "nested" (EVar "nested")) (fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "contextRoot" (EApp (EApp (EApp (EApp (EApp (EVar "contextRootOf") (EVar "graph")) (EVar "roots")) (EVar "file")) (EVar "found")) (EVar "homeRoot"))) (fa "homeRoot" (EVar "homeRoot"))))))) (clause (PWild (PVar "m") (PVar "target")) (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "m")) (EVar "ownRoot")) (EVar "target"))))) (EApp (EApp (EVar "map") (EVar "edgeOf")) (EApp (EVar "directImports") (EVar "prog")))))
(DTypeSig false "rewriteDecls" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteDecls" ((PVar "edges") (PVar "prog")) (EIf (EApp (EApp (EVar "any") (EVar "importKeyChanged")) (EVar "edges")) (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "importKeyChanged" (TyFun (TyCon "ImportEdge") (TyCon "Bool")))
(DFunDef false "importKeyChanged" ((PRec "EdgeTo" ((rf "written" None) (rf "nested" None) (rf "id" None)) false)) (EBinOp "||" (EVar "nested") (EBinOp "/=" (EApp (EVar "moduleKey") (EVar "id")) (EVar "written"))))
(DFunDef false "importKeyChanged" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "False"))
(DTypeSig false "rewriteImports" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteImports" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "rewriteImports" (PWild (PList)) (EListLit))
(DFunDef false "rewriteImports" ((PAs "edges" (PCons (PVar "e") (PVar "rest"))) (PCons (PVar "d") (PVar "ds"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc")) ((GBool (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))))) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewrittenPath") (EVar "e")) (EVar "path"))) (EVar "loc")) (EApp (EApp (EVar "rewriteImports") (EVar "rest")) (EVar "ds")))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "ds"))))))
(DTypeSig false "rewrittenPath" (TyFun (TyCon "ImportEdge") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "nested" (PCon "True")) (rf "id" None)) false) PWild) (EApp (EVar "UseName") (EListLit (EApp (EVar "moduleKey") (EVar "id")))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "written" None) (rf "id" None)) false) (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EVar "written")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))))))
(DFunDef false "rewrittenPath" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude")) (PVar "path")) (EVar "path"))
(DTypeSig true "rekeyImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "rekeyImports" ((PVar "keyOf") (PVar "prog")) (ELetGroup ((lgb "rekeyed" (clause ((PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rekeyedPath") (EApp (EApp (EVar "importSpelling") (EVar "m")) (EVar "path"))) (EVar "path"))) (EVar "loc")))))) (clause ((PVar "d")) (EVar "d"))) (lgb "rekeyedPath" (clause ((PCon "ReadsModule" (PVar "m")) (PVar "path")) (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m")) (PVar "path")) (EMatch (EApp (EVar "keyOf") (EVar "whole")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "UseName") (EListLit (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path")))))) (lgb "rewrittenTo" (clause ((PCon "None") PWild (PVar "path")) (EVar "path")) (clause ((PCon "Some" (PVar "key")) (PVar "m") (PVar "path")) (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path")))))) (EApp (EApp (EVar "map") (EVar "rekeyed")) (EVar "prog"))))
(DTypeSig false "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig false "selfImportClause" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "selfImportClause" ((PVar "roots") (PVar "written") (PVar "file")) (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EVar "holdsOtherFile") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "written"))) (EVar "roots")) (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` reads this file, not `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "written")))) (ELit (LString "`: rename this file to import that module")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig false "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig true "projectTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "projectTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "trustedRoots") (EApp (EApp (EApp (EVar "internalTrustedRoots") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot"))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustOwnProject")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedModsGo") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))))) (arm (PCon "None") () (EApp (EApp (EVar "trustAndClasses") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "None") () (EVar "TrustNoFile")) (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "entry") (EVar "stdinEntry")))) (EVar "TrustWorkingDirectory")) (arm (PCon "Some" PWild) () (EVar "TrustNoProject")))) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig true "heldTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "heldTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EVar "readDeps") (EVar "projectRoot"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustHeld")) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig false "entryProjectRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryProjectRoot" ((PVar "roots") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entryDirectory") (EVar "entry"))) (ELam (PWild) (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EApp (EApp (EVar "entryFileOf") (EVar "roots")) (EVar "entry")))))))
(DTypeSig false "trustAndClasses" (TyFun (TyCon "TrustClass") (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))
(DFunDef false "trustAndClasses" ((PVar "own") (PVar "judged")) (ETuple (EApp (EVar "trustedNames") (EVar "judged")) (EApp (EApp (EVar "TrustClasses") (EVar "own")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjForeign"))) (EVar "judged")))) (EVar "omEmpty")))))
(DTypeSig false "trustedNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trustedNames" ((PVar "judged")) (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjTrusted"))) (EVar "judged"))))
(DTypeSig false "internalTrustedRoots" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "internalTrustedRoots" ((PVar "granted") (PVar "roots") (PVar "stdlibRoot")) (EIf (EVar "granted") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))))
(DData Public "EntryTrust" () ((variant "EntryTrust" (ConNamed (field "etTrusted" (TyCon "Bool")) (field "etClass" (TyCon "TrustClass"))))) ())
(DTypeSig true "entryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "entryTrust" ((PVar "file") (PVar "stdlibRoot")) (EApp (EApp (EApp (EVar "entryTrustFrom") (EVar "findProjectRoot")) (EVar "file")) (EVar "stdlibRoot")))
(DTypeSig true "entryTrustFrom" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))))
(DFunDef false "entryTrustFrom" ((PVar "findRoot") (PVar "file") (PVar "stdlibRoot")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "parentDir") (EVar "file"))) (DoLet false false (PTuple (PVar "cls") (PVar "granted")) (EMatch (EApp (EVar "findRoot") (EVar "dir")) (arm (PCon "Some" (PVar "projectRoot")) () (ETuple (EVar "TrustOwnProject") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")))) (arm (PCon "None") () (ETuple (EVar "TrustNoProject") (EVar "False"))))) (DoExpr (ERecordCreate "EntryTrust" ((fa "etTrusted" (EBinOp "||" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (EApp (EApp (EVar "contains") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EApp (EVar "internalTrustedRoots") (EVar "granted")) (EListLit (EVar "dir"))) (EVar "stdlibRoot"))))) (fa "etClass" (EVar "cls")))))))
(DTypeSig true "heldEntryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "heldEntryTrust" ((PVar "file") (PVar "stdlibRoot")) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file"))) (fa "etClass" (EVar "TrustHeld")))))
(DTypeSig true "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EApp (EApp (EApp (EVar "stdlibTrustedMods") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "stdlibTrustedMods") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods")))))
(DTypeSig false "stdlibTrustedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibTrustedMods" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EVar "trustedNames") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "stdlibJudged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement"))))))))
(DFunDef false "stdlibJudged" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedModsGo") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig true "stdlibHolds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHolds" ((PVar "stdlibRoot") (PVar "file")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "file"))))
(DTypeSig true "isPreludeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isPreludeFile" ((PVar "stdlibRoot") (PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "file")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "stdlibRoot")) (ELit (LString "core.mdk"))))))
(DTypeSig true "fileOwnership" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fileOwnership" ((PVar "stdlibRoot") (PVar "file") (PVar "mid")) (EIf (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (ETuple (EVar "True") (EListLit (EVar "mid"))) (ETuple (EVar "False") (EListLit))))
(DTypeSig true "foreignFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foreignFiles" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "reverseL") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "reverseL") (EVar "mods"))))) (DoLet false false (PVar "deps") (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EVar "readDeps") (EVar "projectRoot"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "imported")))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EVar "filter") (ELam ((PVar "j")) (EBinOp "||" (EFieldAccess (EVar "j") "mjTrusted") (EFieldAccess (EVar "j") "mjForeign")))) (EVar "judged")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "outside")))) (EVar "imported")))) (EVar "omEmpty")))))
(DTypeSig true "scratchOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "scratchOwnership" (PWild (PCon "None") PWild (PVar "ownership")) (EVar "ownership"))
(DFunDef false "scratchOwnership" ((PVar "stdlibRoot") (PCon "Some" (PVar "real")) (PVar "loaded") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "standsForStdlib") (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "real"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "loaded")) (arm (PCon "Some" (PTuple (PVar "entryId") PWild)) () (EIf (EVar "standsForStdlib") (ETuple (EVar "True") (EBinOp "::" (EVar "entryId") (EVar "owned"))) (ETuple (EVar "flat") (EVar "owned")))) (arm (PCon "None") () (ETuple (EVar "flat") (EVar "owned")))))))
(DTypeSig true "standInOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "standInOwnership" (PWild (PList) (PVar "ownership")) (EVar "ownership"))
(DFunDef false "standInOwnership" ((PVar "stdlibRoot") (PVar "copies") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")) (ELit (LString "/")))) (DoExpr (ETuple (EVar "flat") (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "real"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "below")) (EApp (EVar "canonicalOrSelf") (EVar "real"))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "copies")) (EVar "owned"))))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DTypeSig false "manifestLinesAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ManifestLine")))))
(DFunDef false "manifestLinesAt" ((PVar "root")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "root"))))
(DTypeSig false "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "allowsInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EApp (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "siteRootOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "lintInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DData Private "ModuleJudgement" () ((variant "ModuleJudgement" (ConNamed (field "mjMod" (TyCon "String")) (field "mjTrusted" (TyCon "Bool")) (field "mjForeign" (TyCon "Bool"))))) ())
(DTypeSig false "judgedModsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement")))))))))
(DFunDef false "judgedModsGo" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "ownRoots" (clause () (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EBlock (DoLet false false (PVar "home") (EApp (EVar "canonicalOrSelf") (EVar "homeRoot"))) (DoLet false false (PVar "inStdlib") (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "path")))) (DoExpr (EBinOp "::" (ERecordCreate "ModuleJudgement" ((fa "mjMod" (EVar "m")) (fa "mjTrusted" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "trustedRoots")) (EVar "inStdlib"))) (fa "mjForeign" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "entryDirectory") (EVar "path"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "ownRoots")) (EVar "inStdlib"))))))) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "key")) (arm (PCon "Found" (PVar "path") (PVar "root")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "root")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "map") (ELam ((PVar "mods")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "dropPathTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropPathTriple" ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))
(DTypeSig true "modIdToPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "modIdToPath" ((PTuple (PVar "mid") (PVar "path") PWild)) (ETuple (EVar "mid") (EVar "path")))
(DTypeSig false "importSiteOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSiteOf" ((PVar "importer") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "importer"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findImportLoc") (EVar "written")) (EApp (EVar "parseLocated") (EVar "src")))) (ELam ((PVar "loc")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))))))
(DTypeSig false "testImportViolation" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))
(DFunDef false "testImportViolation" ((PVar "real") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "file")))) (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "importer"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))))
(DFunDef false "testImportViolation" (PWild PWild (POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isTestFile" ((PVar "real") (PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))))
(DTypeSig false "visitModF" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EVar "testImportViolation") (EFieldAccess (EVar "scope") "real")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "importNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "ImportNotes"))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild (PCon "NotInPackage" PWild (PVar "root"))) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "root")) (ELit (LString ""))))))))
(DFunDef false "importNotes" (PWild (PVar "graph") (PVar "importer") (PVar "root") (PCon "Undeclared" (PVar "l"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inDeclarer" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))))) (fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "pathFromManifest") (EVar "dir")) (EVar "l")))))))))
(DFunDef false "importNotes" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "root") (PCon "OtherPackage" PWild (PVar "boundary"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "name") (EApp (EVar "packageNameIn") (EVar "boundary"))) (DoLet false false (PVar "isStdlib") (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EVar "stdlib")) (EApp (EVar "Some") (EVar "cBoundary")))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "cBoundary")))) (fa "inOwner" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "Some") (EVar "name")))) (fa "inRename" (EIf (EVar "isStdlib") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renameStep") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name")))) (fa "inRemedy" (EIf (EVar "isStdlib") (EVar "NoRemedy") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "otherRemedy") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name")))))))))
(DFunDef false "importNotes" (PWild PWild PWild (PVar "root") (PCon "NotFound")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "root")))) (fa "inRoot" (EApp (EVar "Some") (EVar "root"))) (fa "inDeclares" (EApp (EVar "uniqueNames") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlName"))) (EApp (EVar "readDepLines") (EVar "root"))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild (PCon "Found" PWild PWild)) (EVar "noImportNotes"))
(DTypeSig false "importerNotes" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportNotes"))))
(DFunDef false "importerNotes" ((PVar "dir")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "dir")))) (fa "inRootDir" (EApp (EVar "Some") (EVar "dir"))) (fa "inManifest" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (fa "inHasManifest" (EApp (EVar "manifestThere") (EVar "dir"))))))
(DTypeSig false "importingPackageDir" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "importingPackageDir" ((PVar "graph") (PVar "importer") (PVar "root")) (EIf (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EVar "root") (EBlock (DoLet false false (PVar "found") (EApp (EVar "packageDirOf") (EVar "importer"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "found")) (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EVar "root") (EVar "found"))))))
(DTypeSig false "otherRemedy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OtherRemedy")))))))))
(DFunDef false "otherRemedy" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EBlock (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "cDir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "declared") (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root")))) (DoLet false false (PVar "declaredAs") (EApp (EApp (EVar "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "cBoundary")))) (EVar "declared"))) (DoLet false false (PVar "cache") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "notKey") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "notKeyReason") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "cDir") (EVar "cBoundary")) (EVar "OwnPackage") (EMatch (EVar "declaredAs") (arm (PCon "Some" (PTuple (PVar "k") PWild)) () (EApp (EVar "DeclaredAs") (EVar "k"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cDir")) (EApp (EVar "FetchedImporter") (EVar "notKey")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cBoundary")) (EApp (EVar "FetchedBoundary") (EApp (EApp (EApp (EVar "fetchedKey") (EVar "cache")) (EVar "declared")) (EVar "cBoundary"))) (EMatch (EApp (EApp (EApp (EVar "overriddenLine") (EVar "graph")) (EVar "cDir")) (EVar "cBoundary")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "by") (PVar "path"))) () (EApp (EApp (EApp (EVar "Overridden") (EVar "k")) (EVar "by")) (EVar "path"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (EApp (EVar "packageNameIn") (EVar "dir"))) (EVar "SameName") (EMatch (EVar "notKey") (arm (PCon "None") () (EVar "AddLine")) (arm (PCon "Some" PWild) () (EVar "RenamePackage"))))))))))))))
(DTypeSig false "notKeyReason" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "notKeyReason" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EApp (EVar "rootPackageDir") (EVar "graph"))) (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (EVar "name")) (EVar "taken")))))
(DTypeSig false "renameStep" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "renameStep" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Rename the package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "notKeyReason") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name"))))
(DTypeSig false "inFetchedCache" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inFetchedCache" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "inFetchedCache" ((PCon "Some" (PVar "cache")) (PVar "c")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))
(DTypeSig false "fetchedKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "fetchedKey" ((PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "fetchedKey" ((PCon "Some" (PVar "cache")) (PVar "declared") (PVar "c")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))) (DoLet false false (PVar "entry") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "entry")))) (EVar "declared"))))))
(DTypeSig false "overriddenLine" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "overriddenLine" ((PVar "graph") (PVar "cDir") (PVar "cBoundary")) (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (ETuple (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlName") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlManifest"))) (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlPath")))) (EApp (EApp (EVar "find") (ELam ((PVar "pair")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlRoot")) (EVar "cBoundary")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlManifest"))) (EVar "cDir"))))) (EApp (EVar "rootOverrides") (EVar "graph")))))
(DTypeSig false "keyAccepted" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "keyAccepted" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name")) (EBinOp "&&" (EApp (EVar "isImportSegment") (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "cBoundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")))))
(DTypeSig false "pathFromManifest" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "pathFromManifest" ((PVar "dir") (PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EFieldAccess (EVar "l") "dlPath")) (arm PWild () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "l") "dlPath")) (EFieldAccess (EVar "l") "dlPath") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")))))))
(DTypeSig false "uniqueNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uniqueNames" ((PList)) (EListLit))
(DFunDef false "uniqueNames" ((PCons (PVar "n") (PVar "ns"))) (EBinOp "::" (EVar "n") (EApp (EVar "uniqueNames") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "n")))) (EVar "ns")))))
(DTypeSig false "packageDirOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageDirOf" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EVar "findManifestDir") (EVar "dir"))))))
(DTypeSig false "packageNameIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageNameIn" ((PVar "dir")) (EMatch (EApp (EVar "readPackageName") (EVar "dir")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))
(DTypeSig false "packageNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyEffect ("IO") None (TyCon "PackageNotes")))))
(DFunDef false "packageNotes" ((PVar "entry") (PVar "errs")) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "packageDirOf") (EVar "entry")))) (ELit (LString "/medaka.toml")))) (fa "pnNames" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EVar "m")))))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EVar "citedManifests")) (EVar "errs"))))) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EApp (EApp (EVar "flatMap") (EApp (EVar "lineNotesIn") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))))) (EVar "errs"))))))
(DTypeSig false "lineNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "a")) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "b"))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "KeyNotName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "NamesNoPackage" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "ShadowingName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" (PWild (PCon "MissingDirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "NotADirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "LinkedEntry" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild PWild) (EListLit))
(DTypeSig false "copyNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "copyNote" ((PVar "cache") (PVar "l")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest")))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "InFetchedCopy"))) (EListLit)))
(DTypeSig false "clashNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))))
(DFunDef false "clashNote" ((PVar "stdlib") (PVar "rootDir") (PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "readPackageName") (EFieldAccess (EVar "a") "dlRoot")) (EApp (EVar "readPackageName") (EFieldAccess (EVar "b") "dlRoot"))) (arm (PTuple (PCon "Some" (PVar "nameA")) (PCon "Some" (PVar "nameB"))) () (EIf (EBinOp "||" (EBinOp "==" (EVar "nameA") (EFieldAccess (EVar "a") "dlName")) (EBinOp "==" (EVar "nameB") (EFieldAccess (EVar "a") "dlName"))) (EListLit) (EBinOp "++" (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EApp (EVar "KeyOfNeither") (EApp (EApp (EVar "OwnName") (EVar "nameA")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "nameA")))) (EApp (EApp (EVar "OwnName") (EVar "nameB")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "b")) (EVar "nameB")))))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "nameA")))) (EApp (EVar "readDepLines") (EVar "rootDir"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EVar "RootDeclares") (EVar "nameA")))) (EListLit))))) (arm PWild () (EListLit))))
(DTypeSig false "ownKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OwnKey")))))))
(DFunDef false "ownKey" ((PVar "stdlib") (PVar "rootDir") (PVar "l") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "OwnKeyRefused") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EApp (EVar "readDepLines") (EVar "dir"))) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "OwnKeyTaken") (EVar "held"))) (arm (PCon "None") () (EVar "OwnKeyFree"))))))))
(DTypeSig false "withNotKeys" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageNotes") (TyEffect ("IO") None (TyCon "PackageNotes")))))))
(DFunDef false "withNotKeys" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PVar "notes")) (ERecordUpdate (EVar "notes") ((fa "pnNotKeys" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "notKeyIn") (EVar "stdlib")) (EVar "rootDir")) (EVar "errs"))) (EVar "errs"))) (fa "pnLineNotes" (EBinOp "++" (EFieldAccess (EVar "notes") "pnLineNotes") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "clashNotesIn") (EVar "stdlib")) (EVar "rootDir"))) (EVar "errs")))))))
(DTypeSig false "clashNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))))
(DFunDef false "clashNotesIn" ((PVar "stdlib") (PVar "rootDir") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "clashNote") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "b")))
(DFunDef false "clashNotesIn" (PWild PWild PWild) (EListLit))
(DTypeSig false "notKeyIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoLet false false (PVar "lines") (EApp (EVar "readDepLines") (EVar "dir"))) (DoLet false false (PVar "holder") (EApp (EApp (EVar "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EVar "lines"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EApp (EApp (EVar "map") (EApp (EApp (EVar "keyHolder") (EVar "errs")) (EVar "l"))) (EVar "holder")))))))) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlName"))) (EVar "lines"))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") PWild (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EIf (EBinOp "/=" (EVar "what") (EVar "TheStdlib")) (EApp (EApp (EVar "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EVar "None"))))))) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EFieldAccess (EVar "l") "dlName")) (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notKeyIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "keyHolder" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "KeyHolder"))))))
(DFunDef false "keyHolder" ((PVar "errs") (PVar "l") (PVar "held")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "held") "dlRoot")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EApp (EVar "HeldSame") (EVar "held")) (EIf (EApp (EApp (EVar "any") (EApp (EVar "isKeyFaultAt") (EVar "held"))) (EVar "errs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "HeldFaulted") (EVar "held"))) (EApp (EApp (EVar "map") (EApp (EVar "HeldRing") (EVar "held"))) (EApp (EApp (EVar "keyRing") (EVar "errs")) (EVar "l")))) (EIf (EApp (EVar "isNone") (EApp (EVar "readPackageName") (EFieldAccess (EVar "held") "dlRoot"))) (EApp (EVar "HeldUnnamed") (EVar "held")) (EIf (EVar "otherwise") (EApp (EVar "HeldOther") (EVar "held")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isKeyFaultAt" (TyFun (TyCon "DepLine") (TyFun (TyCon "PackageError") (TyCon "Bool"))))
(DFunDef false "isKeyFaultAt" ((PVar "held") (PCon "KeyNotName" (PVar "l") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "held") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "l") "dlLine") (EFieldAccess (EVar "held") "dlLine"))))
(DFunDef false "isKeyFaultAt" (PWild PWild) (EVar "False"))
(DTypeSig false "keyRing" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String")))))))
(DFunDef false "keyRing" ((PVar "errs") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "cur") (PVar "fuel")) (EMatch (EApp (EApp (EVar "find") (EApp (EVar "isKeyFaultAt") (EVar "cur"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" PWild (PVar "need"))) () (EBlock (DoLet false false (PVar "seen2") (EBinOp "++" (EVar "seen") (EListLit (ETuple (EVar "cur") (EVar "need"))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EVar "keyFaultDeclaring") (EVar "cur")) (EVar "need"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" (PVar "next") PWild)) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "next") "dlManifest") (EFieldAccess (EVar "start") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "next") "dlLine") (EFieldAccess (EVar "start") "dlLine"))) (EApp (EVar "Some") (EVar "seen2")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "next")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "start")) (EApp (EVar "length") (EVar "errs")))))
(DTypeSig false "keyFaultDeclaring" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "keyFaultDeclaring" ((PVar "l") (PVar "key") (PCon "KeyNotName" (PVar "at") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "at") "dlManifest") (EFieldAccess (EVar "l") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "at") "dlName") (EVar "key"))))
(DFunDef false "keyFaultDeclaring" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "whyNotKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "whyNotKey" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name") (PVar "taken")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "taken")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a key this manifest declares already")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "keyAccepted") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "notKeyWhy") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "notKeyWhy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "notKeyWhy" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "boundary") (PVar "name")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "name"))) (ELit (LString "a dependency name is one import segment")) (EIf (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a reserved word of the language, so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` cannot be written"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "boundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")) (arm (PCon "Some" (PVar "what")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is also the name of "))) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` could mean either")))) (arm (PCon "None") () (ELit (LString "it is not a name this manifest accepts")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "shadowedText" (TyFun (TyCon "Shadowed") (TyCon "String")))
(DFunDef false "shadowedText" ((PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowModule") PWild)) (ELit (LString "a module of the stdlib")))
(DFunDef false "shadowedText" ((PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowDirectory") PWild)) (ELit (LString "a directory of the stdlib")))
(DFunDef false "shadowedText" ((PCon "Shadowed" PWild (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))
(DFunDef false "shadowedText" ((PCon "Shadowed" PWild (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))
(DTypeSig false "citedManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "citedManifests" ((PVar "err")) (EBlock (DoLet false false (PVar "atFaults") (EApp (EVar "faultManifests") (EVar "err"))) (DoExpr (EMatch (EVar "err") (arm (PCon "ShadowingName" PWild (PVar "what")) () (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "RootPackage") () (EBinOp "++" (EVar "atFaults") (EListLit (EApp (EVar "shadowedManifest") (EFieldAccess (EVar "what") "shPath"))))) (arm PWild () (EVar "atFaults")))) (arm PWild () (EVar "atFaults"))))))
(DData Public "OverrideNote" () ((variant "OverrideNote" (ConNamed (field "onFile" (TyCon "String")) (field "onLine" (TyCon "Int")) (field "onText" (TyCon "String"))))) ())
(DTypeSig true "overrideNotesOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "OverrideNote")))))
(DFunDef false "overrideNotesOf" ((PVar "graph")) (EApp (EApp (EVar "map") (EVar "overrideNote")) (EApp (EVar "rootOverrides") (EVar "graph"))))
(DTypeSig false "overrideNote" (TyFun (TyTuple (TyCon "DepLine") (TyCon "DepLine")) (TyEffect ("IO") None (TyCon "OverrideNote"))))
(DFunDef false "overrideNote" ((PTuple (PVar "replaced") (PVar "chosen"))) (ERecordCreate "OverrideNote" ((fa "onFile" (EFieldAccess (EVar "replaced") "dlManifest")) (fa "onLine" (EFieldAccess (EVar "replaced") "dlLine")) (fa "onText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "replaced")))) (ELit (LString ": note: dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "replaced") "dlName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "replaced") "dlManifest"))))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "replaced")))) (ELit (LString "`) is replaced by the root manifest's `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlPath"))) (ELit (LString "\"` ("))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "chosen")))) (ELit (LString ").")))))))
(DTypeSig false "visitModChecked" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModChecked" (PWild PWild PWild (PVar "graph") (PVar "roots") PWild PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "written") (PVar "root") (PVar "target"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingImport") (EVar "graph")) (EVar "roots")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target"))))
(DFunDef false "visitModChecked" (PWild PWild PWild PWild PWild PWild (PVar "visited") (PVar "acc") PWild (PCon "EdgeToPrelude")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))))
(DFunDef false "visitModChecked" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "id" None) (rf "file" None) (rf "contextRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "id")) (EVar "visited")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))) (EIf (EApp (EApp (EVar "elem") (EVar "id")) (EVar "stack")) (EBlock (DoLet false false (PVar "aside") (EMatch (EVar "stack") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "==" (EVar "top") (EVar "id")))) (EApp (EApp (EApp (EVar "selfImportClause") (EVar "roots")) (EVar "written")) (EVar "file"))) (arm PWild () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EVar "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "aside"))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EVar "parseFn")) (EVar "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false PWild (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))) (ELet false (PVar "ctx") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "contextRoot")) (ELet false (PVar "edges") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importEdges") (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "contextRoot")) (EVar "ctx")) (EVar "prog")) (ELet false (PVar "prog2") (EApp (EApp (EVar "rewriteDecls") (EVar "edges")) (EVar "prog")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "visited2") (PVar "acc2"))) (ETuple (EBinOp "::" (EVar "id") (EVar "visited2")) (EBinOp "++" (EVar "acc2") (EListLit (ETuple (EVar "key") (EVar "file") (EVar "prog2"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "visited")) (EVar "acc")) (EVar "file")) (EVar "edges")))))))))))))))
(DTypeSig false "missingImport" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PCon "NotFound")) (EIf (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "NotFound")) (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EBinOp "::" (EVar "root") (EVar "roots"))) (EVar "written")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "LoadUnknownModule") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "written")) (EVar "file"))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target")))
(DTypeSig false "packageImportFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "packageImportFault" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EVar "target")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))) (EApp (EApp (EApp (EApp (EApp (EVar "importNotes") (EVar "stdlib")) (EVar "graph")) (EVar "importer")) (EVar "root")) (EVar "target"))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
(DTypeSig false "visitModsF" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModsF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "seen0") (PVar "a0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "visited") (PVar "acc") (PList)) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc")))) (clause ((PVar "visited") (PVar "acc") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PTuple (PVar "v2") (PVar "a2"))) () (EApp (EApp (EApp (EVar "go") (EVar "v2")) (EVar "a2")) (EVar "es"))))))) (EApp (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "a0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parseFn")) (EVar "read")) (EVar "typed")) (EVar "roots")) "jwWalked"))
(DTypeSig false "walkJudged" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedWalk")))))))
(DFunDef false "walkJudged" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed"))) (DoExpr (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" (PVar "e")) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EApp (EVar "Err") (EVar "e")))))) (arm (PCon "Ok" (PTuple (PVar "entry") (PVar "graph"))) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EMatch (EApp (EVar "namelessFault") (EVar "entry")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walkGraph") (EVar "parseFn")) (EVar "read")) (EVar "roots")) (EVar "entry")) (EVar "graph"))))))))))))
(DTypeSig true "namelessFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LoadError"))))
(DFunDef false "namelessFault" ((PVar "entry")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "entry")) (ELit (LString ".mdk"))) (EApp (EVar "Some") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString ": a source file needs a name before `.mdk`; rename it, for example to `main.mdk`"))))) (EVar "None")))
(DTypeSig false "walkGraph" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "walkGraph" ((PVar "parseFn") (PVar "read") (PVar "roots") (PVar "entry") (PVar "graph")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "mintScopeIn") (EApp (EVar "realPathsOf") (EVar "graph"))) (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "held") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")))) (EVar "roots")) (arm (PCon "Some" (PVar "root")) ((GBool (EApp (EVar "isSome") (EApp (EVar "read") (EVar "entry"))))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "root")))) (arm PWild () (EVar "None")))) (arm (PVar "found") () (EVar "found")))) (DoLet false false (PVar "target") (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root"))) (arm (PCon "None") () (EMatch (EApp (EVar "head") (EVar "roots")) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "first"))) (EVar "spelled"))) (arm (PCon "None") () (EVar "NotFound")))))) (DoLet false false (PVar "edge") (EMatch (EVar "target") (arm (PCon "Found" (PVar "path") (PVar "root")) () (ERecordCreate "EdgeTo" ((fa "written" (EVar "spelled")) (fa "nested" (EVar "False")) (fa "id" (EApp (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path")) (EVar "root"))) (fa "file" (EVar "path")) (fa "contextRoot" (EVar "root")) (fa "homeRoot" (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EVar "root")) (arm (PCon "None") () (ELit (LString "")))))))) (arm PWild () (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "spelled")) (ELit (LString ""))) (EVar "target"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "seen") (PVar "acc"))) (ETuple (EVar "seen") (EVar "acc") (EApp (EVar "overrideNotesOf") (EVar "graph"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EListLit)) (EListLit)) (EListLit)) (ELit (LString ""))) (EVar "edge"))))))
(DTypeSig true "packageFaultsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "packageFaultsOf" ((PVar "typed") (PVar "roots")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EVar "roots")) (EVar "typed")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig true "packageGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph")))))))
(DFunDef false "packageGraphOfTyped" ((PVar "roots") (PVar "typed")) (EFieldAccess (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed")) "gjResult"))
(DData Public "GraphJudged" () ((variant "GraphJudged" (ConNamed (field "gjReading" (TyCon "GraphReading")) (field "gjResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph"))))))) ())
(DData Private "JudgedWalk" () ((variant "JudgedWalk" (ConNamed (field "jwJudged" (TyCon "GraphJudged")) (field "jwWalked" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))) ())
(DData Public "JudgedLoad" () ((variant "JudgedLoad" (ConNamed (field "jlResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))) (field "jlSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "jlJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig true "judgeGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))
(DFunDef false "judgeGraphOfTyped" ((PVar "roots") (PVar "typed")) (EMatch (EApp (EVar "entryDirectory") (EVar "typed")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "typed"))) (EVar "findProjectRoot")) (EVar "roots")) (EVar "typed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EVar "dirOf") (EVar "typed"))) (ELam (PWild) (EApp (EVar "last") (EVar "roots")))) (EVar "roots")) (EVar "typed")))))
(DTypeSig true "judgeGraphFrom" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))))
(DFunDef false "judgeGraphFrom" ((PVar "home") (PVar "findRoot") (PVar "roots") (PVar "typed")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "entryFileFrom") (EVar "home")) (EVar "roots")) (EVar "typed"))) (DoLet false false (PTuple (PVar "reading") (PVar "verdict")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))) (DoExpr (ERecordCreate "GraphJudged" ((fa "gjReading" (EVar "reading")) (fa "gjResult" (EMatch (EVar "verdict") (arm (PCon "Err" (PVar "errs")) () (EBlock (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "dirOf") (EVar "entry")))) (EApp (EVar "findRoot") (EApp (EVar "dirOf") (EVar "entry"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "withNotKeys") (EApp (EVar "last") (EVar "roots"))) (EVar "rootDir")) (EVar "errs")) (EApp (EApp (EVar "packageNotes") (EVar "entry")) (EVar "errs")))))))) (arm (PCon "Ok" (PVar "graph")) () (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "graph")))))))))))
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple PWild (PVar "acc") (PVar "notes")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig false "withoutNotes" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "withoutNotes" () (EApp (EVar "map") (EVar "fst")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "finishLoad")) (EVar "withoutNotes")))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedNotesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))
(DFunDef false "loadProgramFilesLocatedNotesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "loadProgramFilesUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "loadProgramFilesUsing" ((PVar "parseModule") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parseModule")) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" () (EApp (EVar "parseCachedWith") (EVar "parseLocatedResult")))
(DTypeSig false "parseCachedWith" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseCachedWith" ((PVar "parseSource") (PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSource") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "srcs"))) (EVar "omEmpty"))))))
(DTypeSig false "retainedEntries" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "retainedEntries" (PWild (PList)) (EListLit))
(DFunDef false "retainedEntries" ((PVar "old") (PCons (PVar "src") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "src") (EVar "decls")) (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple PWild (PVar "acc") (PVar "notes")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCached" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCached" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "sources")) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoExpr (ETuple (EApp (EVar "withoutNotes") (EVar "result")) (EVar "sources")))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EVar "parser")) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoExpr (ETuple (EFieldAccess (EVar "load") "jlResult") (EFieldAccess (EVar "load") "jlSources")))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesJudgedE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedLoad"))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesJudgedE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EFieldAccess (EVar "walk") "jwWalked"))) (DoExpr (ERecordCreate "JudgedLoad" ((fa "jlResult" (EVar "result")) (fa "jlSources" (EUnOp "!" (EVar "sources"))) (fa "jlJudged" (EFieldAccess (EVar "walk") "jwJudged")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "baseOf" false) (mem "relativeBetween" false) (mem "stripMdk" false) (mem "canonicalOrSelf" false) (mem "joinPath" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("fs") ((mem "errCode" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "bareDecl" false) (mem "UsePath" true) (mem "Loc" false) (mem "ModuleHome" true) (mem "ModuleId" true) (mem "SiblingPair" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "TrustClass" true) (mem "TrustClasses" true) (mem "nearestAmong" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "FormFault" true) (mem "ImportTarget" true) (mem "PackageCtx" false) (mem "PackageError" true) (mem "PackageGraph" false) (mem "realPathsOf" false) (mem "ShadowKind" true) (mem "ShadowOwner" true) (mem "Shadowed" true) (mem "Unnamed" true) (mem "Unread" true) (mem "GraphReading" false) (mem "contextOf" false) (mem "declaredContext" false) (mem "declaredNamesOf" false) (mem "entryDirOf" false) (mem "entryDirOfRoots" false) (mem "faultManifests" false) (mem "findManifestDir" false) (mem "inDependency" false) (mem "isName" false) (mem "judgePackageGraphBy" false) (mem "packageCacheRoot" false) (mem "readDepLines" false) (mem "readPackageName" false) (mem "resolveImport" false) (mem "rootName" false) (mem "rootOverrides" false) (mem "rootPackageDir" false) (mem "shadowedBy" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropEnd" false) (mem "head" false) (mem "last" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "Opener" true) (mem "codePointText" false) (mem "controlsEscaped" false) (mem "manifestThere" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "allowsInternalOf" false) (mem "keyFaultText" false) (mem "lintInternalOf" false) (mem "siteRootOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DTypeSig false "lastOr" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))
(DFunDef false "lastOr" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "lastOr" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOr" ((PVar "d") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "lastOr") (EVar "d")) (EVar "xs")))
(DTypeSig false "splitOnChar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "Str.split") (EVar "sep")) (EVar "s")))
(DTypeSig false "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PList)) (ELit (LString "")))
(DFunDef false "joinSlash" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinSlash" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString "/")) (EApp (EVar "joinSlash") (EVar "xs")))))
(DTypeSig false "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "dropPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "k") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig false "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "dropPrefix") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig false "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EILSEQ"))) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))))))
(DTypeSig true "readOnceFault" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readOnceFault" ((PVar "path")) (EBlock (DoLet false false (PVar "special") (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PVar "isDirectory") (PVar "isRegular") PWild)) () (EBinOp "&&" (EApp (EVar "not") (EVar "isDirectory")) (EApp (EVar "not") (EVar "isRegular")))) (arm (PCon "Err" PWild) () (EVar "False")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "special") (EBinOp "==" (EVar "path") (EVar "stdinPath"))) (EApp (EApp (EVar "startsWith") (ELit (LString "/dev/fd/"))) (EVar "path"))) (EApp (EVar "Some") (ELit (LString "a pipe or another special file gives its text only once; save the program to a file"))) (EVar "None")))))
(DTypeSig true "stdinPath" (TyCon "String"))
(DFunDef false "stdinPath" () (ELit (LString "/dev/stdin")))
(DTypeSig true "readTargetE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readTargetE" ((PVar "path")) (EMatch (EApp (EVar "readOnceFault") (EVar "path")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))) (arm (PCon "None") () (EApp (EVar "readSourceE") (EVar "path")))))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readSourceE") (EVar "path"))))
(DTypeSig true "readKeptTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readKeptTarget" ((PVar "verb") (PVar "path")) (EApp (EApp (EApp (EVar "verbRead") (EVar "verb")) (EVar "path")) (EApp (EVar "readTargetE") (EVar "path"))))
(DTypeSig false "verbRead" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "verbRead" (PWild PWild (PCon "Ok" (PVar "src"))) (EApp (EVar "Ok") (EVar "src")))
(DFunDef false "verbRead" (PWild (PVar "path") (PCon "Err" (PCon "None"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString "")))))
(DFunDef false "verbRead" ((PVar "verb") (PVar "path") (PCon "Err" (PCon "Some" (PVar "e")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findManifestDir") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "projectRootOfPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectRootOfPath" ((PVar "stdlibDir") (PVar "path")) (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "path")))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EApp (EApp (EVar "searchRootsAt") (EVar "entryDir")) (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))))
(DTypeSig false "searchRootsAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "searchRootsAt" ((PVar "entryDir") (PVar "projRoot")) (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))
(DData Public "DerivedProject" () ((variant "DerivedProject" (ConNamed (field "dpHome" (TyCon "String")) (field "dpRoot" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "deriveProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "DerivedProject")))))
(DFunDef false "deriveProject" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (DoExpr (ERecordCreate "DerivedProject" ((fa "dpHome" (EVar "home")) (fa "dpRoot" (EApp (EVar "findProjectRoot") (EVar "home"))))))))
(DTypeSig true "projectRootFrom" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "projectRootFrom" ((PVar "project") (PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot") (EApp (EVar "findProjectRoot") (EVar "dir"))))
(DTypeSig true "projectDirOf" (TyFun (TyCon "DerivedProject") (TyCon "String")))
(DFunDef false "projectDirOf" ((PVar "project")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "project") "dpHome")) (EFieldAccess (EVar "project") "dpRoot")))
(DTypeSig true "targetSearchRootsOf" (TyFun (TyCon "DerivedProject") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "targetSearchRootsOf" ((PVar "project") (PVar "stdlibDir")) (EBinOp "++" (EApp (EApp (EVar "searchRootsAt") (EFieldAccess (EVar "project") "dpHome")) (EApp (EVar "projectDirOf") (EVar "project"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig true "targetEntryRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetEntryRoots" ((PVar "stdlibDir") (PVar "target")) (EApp (EVar "entrySearchRoots") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "target"))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EApp (EVar "targetEntryRoots") (EVar "stdlibDir")) (EVar "target")) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" () (EVar "dirOf"))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlName") (EFieldAccess (EVar "l") "dlRoot")))) (EApp (EVar "readDepLines") (EVar "root"))))
(DTypeSig true "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "nestedImportNote" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "nestedImportNote" ((PVar "roots") (PVar "mid") (PVar "decls")) (EMatch (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls")) (arm (PCon "Some" (PVar "ns")) ((GBool (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "roots")))) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "joinDot") (EVar "ns"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "` reads the module `"))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "`, or else the name `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns")))) (ELit (LString "` from a module `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "`, and there is neither: `"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "` is a directory of modules")))))) (arm PWild () (ELit (LString "")))))
(DTypeSig true "importWritten" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))
(DFunDef false "importWritten" ((PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EVar "option") (EVar "mid")) (EVar "joinDot")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "decls"))))
(DTypeSig false "dottedImportOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "dottedImportOf" (PWild (PList)) (EVar "None"))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DUse" PWild (PAs "path" (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) PWild) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "ns")) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dottedImportOf" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "dottedImportOf") (EVar "mid")) (EVar "rest")))
(DTypeSig false "holdsModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "holdsModules" (PWild (PList)) (EVar "False"))
(DFunDef false "holdsModules" ((PVar "mid") (PCons (PVar "root") (PVar "rest"))) (EMatch (EApp (EVar "listDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "mid"))))) (ELit (LString "")))) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "holdsModules") (EVar "mid")) (EVar "rest")))))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit (ELit (LString "core")) (ELit (LString "runtime")))) (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig false "moduleIdsUnder" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "moduleIdsUnder" ((PVar "hidden") (PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "hidden")) (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "entryModuleIds" ((PVar "hidden") (PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "mdkBaseName") (EVar "hidden")) (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EApp (EVar "moduleIdsUnder") (EVar "hidden")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "mdkBaseName" ((PVar "hidden") (PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "base")) (EVar "hidden")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "missingModuleHelp" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "missingModuleHelp" ((PVar "projectRoot") (PVar "stdlibDir") (PVar "written")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "availableModuleIds")) (EVar "stdlibDir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "nearModule") (EVar "projectRoot")) (EVar "ids")) (EVar "written")) (arm (PCon "Some" (PVar "near")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "did you mean `")) (EApp (EVar "$core.display") (EVar "near"))) (ELit (LString "`?"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written")) (arm (PCons (PVar "top") (PCons PWild PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isSome") (EVar "projectRoot")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "."))))) (EVar "ids")))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "this project has no file `")) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written"))))) (ELit (LString ".mdk`, and no dependency `"))) (EApp (EVar "$core.display") (EVar "top"))) (ELit (LString "` that holds one"))))) (arm PWild () (EVar "None"))))))))
(DTypeSig false "nearModule" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "nearModule" ((PVar "projectRoot") (PVar "ids") (PVar "written")) (EBlock (DoLet false false (PVar "segments") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "written"))) (DoLet false false (PVar "bare") (EApp (EVar "plainName") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments"))))) (DoLet false false (PVar "inside") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "segments"))) (DoLet false false (PVar "entries") (ELam ((PVar "root")) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EApp (EVar "joinSlash") (EBinOp "::" (EVar "root") (EVar "inside"))))))) (DoLet false false (PVar "beside") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "mdkBaseName") (EListLit))) (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "entries")) (EVar "projectRoot"))))) (DoExpr (EMatch (EApp (EApp (EVar "nearName") (EVar "beside")) (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EVar "segments")))) (arm (PCon "Some" (PVar "base")) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EBinOp "++" (EVar "inside") (EListLit (EVar "base")))))) (arm (PCon "None") () (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EDictApp "find") (ELam ((PVar "id")) (EBinOp "==" (EApp (EVar "plainName") (EVar "id")) (EVar "bare")))) (EVar "ids"))) (EApp (EApp (EVar "nearestAmong") (EVar "ids")) (EVar "written"))))))))
(DTypeSig false "nearName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "nearName" ((PVar "names") (PVar "written")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EDictApp "find") (ELam ((PVar "n")) (EBinOp "==" (EApp (EVar "plainName") (EVar "n")) (EApp (EVar "plainName") (EVar "written"))))) (EVar "names"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "written"))))
(DTypeSig false "plainName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "plainName" ((PVar "name")) (EApp (EVar "Str.toLower") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EVar "name"))))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "textEntry" (TyCon "String"))
(DFunDef false "textEntry" () (ELit (LString "<source>")))
(DTypeSig true "typedFile" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typedFile" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig true "entryDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "entryDirectory" ((PVar "entry")) (EIf (EBinOp "==" (EVar "entry") (EVar "textEntry")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "parentDir") (EVar "entry")))))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": standard input is empty, so there is no program text to run")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Message") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "heldSourceOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "heldSourceOverride" ((PVar "held") (PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "held")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig false "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fileUnderRoots") (EVar "roots")) (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "entry") (EVar "r")))) (EApp (EVar "last") (EVar "roots"))))))
(DTypeSig false "fileUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "fileUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "fileUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "fileUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig false "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (EBinOp "&&" (EBinOp "==" (EVar "r") (ELit (LString "."))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry"))))))
(DTypeSig true "entryFileOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryFileOf" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "entryFileFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "entry")))
(DTypeSig true "entryFileFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "entryFileFrom" ((PVar "home") (PVar "roots") (PVar "entry")) (EIf (EBinOp "==" (EVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (EVar "entry") (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "entry"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "file")) (arm (PCon "Some" PWild) () (EVar "file")) (arm (PCon "None") () (EVar "entry")))))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadUnknownModule" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadPackages" (ConPos (TyApp (TyCon "List") (TyCon "PackageError")) (TyCon "PackageNotes"))) (variant "LoadImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "ImportNotes")))) ())
(DData Public "PackageNotes" () ((variant "PackageNotes" (ConNamed (field "pnRootManifest" (TyCon "String")) (field "pnNames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "pnNotKeys" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))) (field "pnLineNotes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))) ())
(DData Public "NotKey" () ((variant "NotKey" (ConNamed (field "nkWhy" (TyCon "String")) (field "nkHolder" (TyApp (TyCon "Option") (TyCon "KeyHolder")))))) ())
(DImpl true "Eq" ((TyCon "NotKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NotKey" ((rf "nkWhy" (PVar "$der$a0")) (rf "nkHolder" (PVar "$der$a1"))) false) (PRec "NotKey" ((rf "nkWhy" (PVar "$der$b0")) (rf "nkHolder" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NotKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NotKey" ((rf "nkWhy" (PVar "$der$a0")) (rf "nkHolder" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotKey {")) (ELit (LString " nkWhy = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", nkHolder = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "KeyHolder" () ((variant "HeldSame" (ConPos (TyCon "DepLine"))) (variant "HeldFaulted" (ConPos (TyCon "DepLine"))) (variant "HeldRing" (ConPos (TyCon "DepLine") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String"))))) (variant "HeldUnnamed" (ConPos (TyCon "DepLine"))) (variant "HeldOther" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "KeyHolder")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "HeldSame" (PVar "$der$a0")) (PCon "HeldSame" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldFaulted" (PVar "$der$a0")) (PCon "HeldFaulted" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldRing" (PVar "$der$a0") (PVar "$der$a1")) (PCon "HeldRing" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "HeldUnnamed" (PVar "$der$a0")) (PCon "HeldUnnamed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "HeldOther" (PVar "$der$a0")) (PCon "HeldOther" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "KeyHolder")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "HeldSame" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldSame ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldFaulted" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldFaulted ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldRing" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "HeldRing ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "HeldUnnamed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldUnnamed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "HeldOther" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "HeldOther ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OwnKey" () ((variant "OwnKeyFree" (ConPos)) (variant "OwnKeyTaken" (ConPos (TyCon "DepLine"))) (variant "OwnKeyRefused" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "OwnKey")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnKeyFree") (PCon "OwnKeyFree")) () (EVar "True")) (arm (PTuple (PCon "OwnKeyTaken" (PVar "$der$a0")) (PCon "OwnKeyTaken" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OwnKeyRefused" (PVar "$der$a0")) (PCon "OwnKeyRefused" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OwnKey")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnKeyFree") () (ELit (LString "OwnKeyFree"))) (arm (PCon "OwnKeyTaken" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnKeyTaken ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OwnKeyRefused" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OwnKeyRefused ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "OwnName" () ((variant "OwnName" (ConPos (TyCon "String") (TyCon "OwnKey")))) ())
(DImpl true "Eq" ((TyCon "OwnName")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "OwnName")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "LineNote" () ((variant "InFetchedCopy" (ConPos)) (variant "DirectoryAbsent" (ConPos)) (variant "RootDeclares" (ConPos (TyCon "String"))) (variant "KeyOfNeither" (ConPos (TyCon "OwnName") (TyCon "OwnName")))) ())
(DImpl true "Eq" ((TyCon "LineNote")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InFetchedCopy") (PCon "InFetchedCopy")) () (EVar "True")) (arm (PTuple (PCon "DirectoryAbsent") (PCon "DirectoryAbsent")) () (EVar "True")) (arm (PTuple (PCon "RootDeclares" (PVar "$der$a0")) (PCon "RootDeclares" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "KeyOfNeither" (PVar "$der$a0") (PVar "$der$a1")) (PCon "KeyOfNeither" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "LineNote")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "InFetchedCopy") () (ELit (LString "InFetchedCopy"))) (arm (PCon "DirectoryAbsent") () (ELit (LString "DirectoryAbsent"))) (arm (PCon "RootDeclares" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RootDeclares ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "KeyOfNeither" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyOfNeither ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportNotes" () ((variant "ImportNotes" (ConNamed (field "inModules" (TyApp (TyCon "List") (TyCon "String"))) (field "inDeclarer" (TyApp (TyCon "Option") (TyCon "String"))) (field "inImporter" (TyApp (TyCon "Option") (TyCon "String"))) (field "inManifest" (TyApp (TyCon "Option") (TyCon "String"))) (field "inPath" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "inDeclares" (TyApp (TyCon "List") (TyCon "String"))) (field "inOwner" (TyApp (TyCon "Option") (TyCon "String"))) (field "inRootDir" (TyApp (TyCon "Option") (TyCon "String"))) (field "inHasManifest" (TyCon "Bool")) (field "inRemedy" (TyCon "OtherRemedy")) (field "inRename" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "OtherRemedy" () ((variant "NoRemedy" (ConPos)) (variant "DeclaredAs" (ConPos (TyCon "String"))) (variant "OwnPackage" (ConPos)) (variant "Overridden" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "FetchedImporter" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "FetchedBoundary" (ConPos (TyApp (TyCon "Option") (TyCon "String")))) (variant "SameName" (ConPos)) (variant "RenamePackage" (ConPos)) (variant "AddLine" (ConPos))) ())
(DTypeSig false "noImportNotes" (TyCon "ImportNotes"))
(DFunDef false "noImportNotes" () (ERecordCreate "ImportNotes" ((fa "inModules" (EListLit)) (fa "inDeclarer" (EVar "None")) (fa "inImporter" (EVar "None")) (fa "inManifest" (EVar "None")) (fa "inPath" (EVar "None")) (fa "inRoot" (EVar "None")) (fa "inDeclares" (EListLit)) (fa "inOwner" (EVar "None")) (fa "inRootDir" (EVar "None")) (fa "inHasManifest" (EVar "True")) (fa "inRemedy" (EVar "NoRemedy")) (fa "inRename" (EVar "None")))))
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadUnknownModule" (PVar "written") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "packageErrorText") (EVar "notes"))) (EVar "errs"))))
(DFunDef false "loadErrorMessage" ((PCon "LoadImport" (PVar "written") (PVar "importer") (PVar "target") PWild (PVar "notes"))) (EApp (EVar "controlsEscaped") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "importer")) (EVar "target")) (EVar "notes"))))
(DTypeSig false "packageErrorText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "PackageError") (TyCon "String"))))
(DFunDef false "packageErrorText" ((PVar "notes") (PVar "err")) (EApp (EVar "controlsEscaped") (EApp (EApp (EVar "packageErrorBody") (EVar "notes")) (EVar "err"))))
(DTypeSig false "packageErrorBody" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "PackageError") (TyCon "String"))))
(DFunDef false "packageErrorBody" (PWild (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EIf (EBinOp "==" (EFieldAccess (EVar "a") "dlManifest") (EFieldAccess (EVar "b") "dlManifest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` is declared twice in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlManifest"))) (ELit (LString " (lines "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EMethodRef "min") (EFieldAccess (EVar "a") "dlLine")) (EFieldAccess (EVar "b") "dlLine"))))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EMethodRef "max") (EFieldAccess (EVar "a") "dlLine")) (EFieldAccess (EVar "b") "dlLine"))))) (ELit (LString "): keep one."))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "clash") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` names two "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "twoWhat") (EVar "a")) (EVar "b")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "a")))) (ELit (LString "` (required by `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "a")))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "a")))) (ELit (LString ") and `"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "b")))) (ELit (LString "` (required by `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "b")))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "b")))) (ELit (LString ").")))) (DoExpr (EMatch (EApp (EVar "keyOfNeither") (EApp (EApp (EVar "lineNotes") (EVar "notes")) (EVar "a"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "clash"))) (ELit (LString " One name means one directory per build: declare `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` in the root manifest "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "notes") "pnRootManifest"))) (ELit (LString " to choose.")))) (arm (PCon "Some" (PTuple (PVar "ownA") (PVar "ownB"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "clash"))) (ELit (LString " One name means one directory per build, and the root manifest cannot choose: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "a") "dlName"))) (ELit (LString "` is the `[package] name` of neither package, and a dependency is declared under its package's own name. The two lines are the fault: "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ownNameStep") (EVar "notes")) (EVar "a")) (EVar "ownA")))) (ELit (LString ", and "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "ownNameStep") (EVar "notes")) (EVar "b")) (EVar "ownB")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "sameNameStep") (EVar "notes")) (EVar "a")) (EVar "ownA")) (EVar "ownB")))) (ELit (LString ""))))))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "ShadowingName" (PVar "l") (PVar "what"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` has the name of "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "shadowText") (EVar "notes")) (EFieldAccess (EVar "l") "dlName")) (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString ".x` could mean either, and a package named `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be declared here."))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "shadowRemedy") (EVar "notes")) (EVar "l")) (EVar "what")))) (ELit (LString ""))))
(DFunDef false "packageErrorBody" (PWild (PCon "MissingDirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names a directory that does not exist: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved)."))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NotADirectory" (PVar "l"))) (EIf (EApp (EVar "isGitLine") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a file where its cache entry belongs: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` is not a directory. Remove the file, and run `medaka fetch` in "))) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")))) (ELit (LString " to fetch the entry."))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "LinkedEntry" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a symbolic link where its cache entry belongs: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` is another directory. Remove the link, and run `medaka fetch` in "))) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")))) (ELit (LString " to fetch the entry; to build against a working copy, name its directory in the root manifest."))))
(DFunDef false "packageErrorBody" (PWild (PCon "NotADirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names a file, not a directory: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved). A dependency is the directory of a package."))))
(DFunDef false "packageErrorBody" (PWild (PCon "BadForm" (PVar "l") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "formFaultText") (EVar "l")) (EVar "why")))) (ELit (LString ""))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NotFetched" (PVar "l"))) (EBlock (DoLet false false (PVar "fetchPlace") (EMatch (EApp (EVar "dirOf") (EFieldAccess (EVar "notes") "pnRootManifest")) (arm (PLit (LString ".")) () (ELit (LString "here"))) (arm (PVar "dir") () (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) is not fetched: its cache entry `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` does not exist or is empty. Run `medaka fetch` "))) (EApp (EVar "$core.display") (EVar "fetchPlace"))) (ELit (LString " to fetch it."))))))
(DFunDef false "packageErrorBody" (PWild (PCon "NoCacheDirectory" (PVar "l"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) is a git source, and no cache directory applies to look for it in: set `MEDAKA_CACHE_DIR`, `XDG_CACHE_HOME` or `HOME`."))))
(DFunDef false "packageErrorBody" (PWild (PCon "LeavesEntry" (PVar "l") (PVar "entry"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` (as written), `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "` (resolved), outside the fetched repository `"))) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "` that declares it. A path dependency of a fetched package stays inside its repository."))))
(DFunDef false "packageErrorBody" (PWild (PCon "UnreadLine" (PVar "u"))) (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "urManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "u") "urLine")))) (ELit (LString "")))) (DoExpr (EMatch (EFieldAccess (EVar "u") "urOpens") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": the line `"))) (EApp (EVar "$core.display") (EApp (EVar "Str.trimAscii") (EFieldAccess (EVar "u") "urText")))) (ELit (LString "` is not read ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "u") "urReason"))) (ELit (LString "). Write it as `key = \"value\"`, an integer, `true`, `false` or an array of strings, on one line.")))) (arm (PCon "Some" (PVar "opens")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EApp (EVar "openedKey") (EVar "opens")))) (ELit (LString "` opens a multi-line "))) (EApp (EVar "$core.display") (EApp (EVar "openedWhat") (EVar "opens")))) (ELit (LString ", which medaka.toml does not read; write it on one line. The lines after it are not read."))))))))
(DFunDef false "packageErrorBody" (PWild (PCon "ManifestUnread" (PVar "manifest") (PVar "line") (PVar "why"))) (EApp (EApp (EVar "keyFaultText") (EVar "manifest")) (ERecordCreate "KeyFault" ((fa "kfLine" (EVar "line")) (fa "kfReason" (EVar "why"))))))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EApp (EApp (EApp (EVar "namesNoPackageText") (EVar "notes")) (EVar "l")) (EVar "what")))
(DFunDef false "packageErrorBody" ((PVar "notes") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "lead") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EApp (EVar "packageText") (EVar "name")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "), and a dependency is declared under its package's own name")))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "lineRef") (EVar "l"))) (EFieldAccess (EVar "notes") "pnNotKeys")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoLet false false (PVar "write") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Write ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ", then import it as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".<module>`.")))) (DoLet false false (PVar "copy") (EBinOp "++" (EBinOp "++" (ELit (LString "that holds ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "write")))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "nk")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "notKeyStep") (EVar "notes")) (EVar "l")) (EVar "name")) (EVar "nk")))) (ELit (LString ""))))))))
(DTypeSig false "packageText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "packageText" ((PLit (LString ""))) (ELit (LString "a package with an empty name")))
(DFunDef false "packageText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the package `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "cannotBeText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cannotBeText" ((PLit (LString ""))) (ELit (LString "an empty name")))
(DFunDef false "cannotBeText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DTypeSig false "notKeyStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "NotKey") (TyCon "String"))))))
(DFunDef false "notKeyStep" ((PVar "notes") (PVar "l") (PVar "name") (PVar "nk")) (EMatch (EFieldAccess (EVar "nk") "nkHolder") (arm (PCon "Some" (PCon "HeldSame" (PVar "held"))) () (EBlock (DoLet false false (PVar "said") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString " declares that directory as `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` already")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (ELit (LString "that does not declare it twice"))) (ELit (LString "Remove this line."))))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldFaulted" (PVar "held"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Mend line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " first, which frees `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, then write "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " here.")))) (DoLet false false (PVar "copy") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is mended, and this one holds "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be yet: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "), and that line is itself refused. "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldRing" (PVar "held") (PVar "ring"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "items") (EApp (EApp (EMethodRef "map") (EVar "ringItem")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EFieldAccess (EApp (EVar "fst") (EVar "r")) "dlLine"))) (EVar "ring")))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Rewrite the lines at once, each as its package's name: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "items")))) (ELit (LString ".")))) (DoLet false false (PVar "copy") (ELit (LString "in which each of those lines holds its package's name as the key"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be yet: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "), and that line is itself refused: the refused lines hold each other's keys, so none is mended first. "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "copy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldUnnamed" (PVar "held"))) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " names no package, so there is none to rename there: remove or mend that line (its own fault is printed with it), or "))) (EApp (EVar "$core.display") (EApp (EVar "renameOwnStep") (EVar "l")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " (line "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "). "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EVar "edit")))) (ELit (LString "")))))) (arm (PCon "Some" (PCon "HeldOther" (PVar "held"))) () (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString ", for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "). "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EApp (EApp (EVar "renameEither") (EVar "l")) (EVar "held"))))) (ELit (LString "")))))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", which ")) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString " cannot be: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EApp (EVar "renamed") (EVar "l"))) (EApp (EVar "renameOwn") (EVar "l"))))) (ELit (LString ""))))))
(DTypeSig false "renamed" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renamed" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has a name a dependency can have, declared under that name"))))
(DTypeSig false "renameOwn" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renameOwn" ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Str.capitalize") (EApp (EVar "renameOwnStep") (EVar "l"))))) (ELit (LString "."))))
(DTypeSig false "renameOwnStep" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "renameOwnStep" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (ELit (LString "use a commit of it whose `[package] name` is a name a dependency can have, then declare it under that name"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml, then declare it under its new name"))))))
(DTypeSig false "ringItem" (TyFun (TyTuple (TyCon "DepLine") (TyCon "String")) (TyCon "String")))
(DFunDef false "ringItem" ((PTuple (PVar "l") (PVar "need"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "l") "dlLine")))) (ELit (LString " as `"))) (EApp (EVar "$core.display") (EVar "need"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`"))))
(DTypeSig false "renameEither" (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "renameEither" ((PVar "l") (PVar "held")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose `[package] name` is a name a dependency can have, or rename the package line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine")))) (ELit (LString " names, then declare it under that name.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml, or the one in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))))
(DTypeSig false "copyStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "copyStep" ((PVar "notes") (PVar "l") (PVar "what") (PVar "edit")) (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That manifest is in a fetched copy of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "l")))) (ELit (LString "`, which is not edited: use another commit of it "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "."))) (EVar "edit")))
(DTypeSig false "lineNotes" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyApp (TyCon "List") (TyCon "LineNote")))))
(DFunDef false "lineNotes" ((PVar "notes") (PVar "l")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "kv")) (EBinOp "==" (EApp (EVar "fst") (EVar "kv")) (EApp (EVar "lineRef") (EVar "l"))))) (EFieldAccess (EVar "notes") "pnLineNotes"))))
(DTypeSig false "hasNote" (TyFun (TyCon "LineNote") (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyCon "Bool")))))
(DFunDef false "hasNote" ((PVar "note") (PVar "notes") (PVar "l")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "note")))) (EApp (EApp (EVar "lineNotes") (EVar "notes")) (EVar "l"))))
(DTypeSig false "keyOfNeither" (TyFun (TyApp (TyCon "List") (TyCon "LineNote")) (TyApp (TyCon "Option") (TyTuple (TyCon "OwnName") (TyCon "OwnName")))))
(DFunDef false "keyOfNeither" ((PList)) (EVar "None"))
(DFunDef false "keyOfNeither" ((PCons (PCon "KeyOfNeither" (PVar "a") (PVar "b")) PWild)) (EApp (EVar "Some") (ETuple (EVar "a") (EVar "b"))))
(DFunDef false "keyOfNeither" ((PCons PWild (PVar "rest"))) (EApp (EVar "keyOfNeither") (EVar "rest")))
(DTypeSig false "ownNameStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "OwnName") (TyCon "String")))))
(DFunDef false "ownNameStep" ((PVar "notes") (PVar "l") (PCon "OwnName" (PVar "name") (PVar "key"))) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`")))) (DoExpr (EMatch (EVar "key") (arm (PCon "OwnKeyFree") () (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (ELit (LString "that declares the package under its own name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "rewrite ")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (arm (PCon "OwnKeyTaken" (PVar "held")) () (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EFieldAccess (EVar "held") "dlLine"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is mended, and this one holds "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mend line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " of that manifest, which declares `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` already (for "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "held") "dlRoot"))) (ELit (LString "), then rewrite "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))))) (arm (PCon "OwnKeyRefused" (PVar "why")) () (EIf (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l")) (EApp (EApp (EApp (EVar "copyClause") (EVar "notes")) (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has a name a dependency can have, declared under that name ("))) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString " cannot be a key: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " has no line to write, as "))) (EApp (EVar "$core.display") (EApp (EVar "cannotBeText") (EVar "name")))) (ELit (LString ", the name of the package at "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString ", cannot be a key ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "renameOwnStep") (EVar "l")))) (ELit (LString "")))))))))
(DTypeSig false "sameNameStep" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "OwnName") (TyFun (TyCon "OwnName") (TyCon "String"))))))
(DFunDef false "sameNameStep" ((PVar "notes") (PVar "a") (PCon "OwnName" (PVar "nameA") (PVar "keyA")) (PCon "OwnName" (PVar "nameB") (PVar "keyB"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "nameA") (EVar "nameB")) (EApp (EVar "not") (EApp (EVar "isRefused") (EVar "keyA")))) (EApp (EVar "not") (EApp (EVar "isRefused") (EVar "keyB")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "hasNote") (EApp (EVar "RootDeclares") (EVar "nameA"))) (EVar "notes")) (EVar "a")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " Both packages are named `")) (EApp (EVar "$core.display") (EVar "nameA"))) (ELit (LString "`, so the two rewritten lines clash again under it: declare `"))) (EApp (EVar "$core.display") (EVar "nameA"))) (ELit (LString "` in the root manifest "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "notes") "pnRootManifest"))) (ELit (LString " to choose."))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isRefused" (TyFun (TyCon "OwnKey") (TyCon "Bool")))
(DFunDef false "isRefused" ((PCon "OwnKeyRefused" PWild)) (EVar "True"))
(DFunDef false "isRefused" (PWild) (EVar "False"))
(DTypeSig false "copyClause" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "copyClause" ((PVar "notes") (PVar "l") (PVar "what")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString " is in a fetched copy of `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageOf") (EVar "notes")) (EVar "l")))) (ELit (LString "`, which is not edited: use another commit of it "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ""))))
(DTypeSig false "namesNoPackageText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "Unnamed") (TyCon "String")))))
(DFunDef false "namesNoPackageText" (PWild (PVar "l") (PCon "TheStdlib")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` names the stdlib ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "), which is not a dependency: its modules are imported by their own names, such as `import list`. Remove the line."))))
(DFunDef false "namesNoPackageText" ((PVar "notes") (PVar "l") (PVar "what")) (EBlock (DoLet false false (PVar "lead") (EMatch (EVar "what") (arm (PCon "NoManifest") () (ELit (LString "has no medaka.toml"))) (arm PWild () (ELit (LString "has a medaka.toml with no `[package] name` the reader reads"))))) (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString ": dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ", and a dependency is a package: a directory whose medaka.toml names it.")))) (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (ELit (LString "`name = \"")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`")))) (DoLet false false (PVar "anyName") (ELit (LString "a `name` a dependency can have"))) (DoLet false false (PVar "ownStep") (EApp (EApp (EApp (EVar "nameStep") (EVar "l")) (EVar "what")) (EVar "own"))) (DoLet false false (PVar "anyStep") (EApp (EApp (EApp (EVar "nameStep") (EVar "l")) (EVar "what")) (EVar "anyName"))) (DoLet false false (PVar "ownCopy") (EApp (EApp (EVar "becomesPackage") (EVar "l")) (EVar "own"))) (DoLet false false (PVar "anyCopy") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "becomesPackage") (EVar "l")) (EVar "anyName")))) (ELit (LString ", declared under that name")))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "lineRef") (EVar "l"))) (EFieldAccess (EVar "notes") "pnNotKeys")) (EFieldAccess (EVar "l") "dlSource")) (arm (PTuple (PCon "None") (PCon "GitSource" PWild PWild)) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose medaka.toml has `[package]` and ")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "ownCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "None") PWild) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ownStep"))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "ownCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "Some" (PVar "nk")) (PCon "GitSource" PWild PWild)) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "Use a commit of it whose medaka.toml has ")) (EApp (EVar "$core.display") (EVar "anyName"))) (ELit (LString ", then declare it under that name.")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be its name: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "anyCopy")) (EVar "edit")))) (ELit (LString "")))))) (arm (PTuple (PCon "Some" (PVar "nk")) PWild) () (EBlock (DoLet false false (PVar "edit") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "anyStep"))) (ELit (LString ", then declare it under that name.")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` cannot be its name: "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "nk") "nkWhy"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "anyCopy")) (EVar "edit")))) (ELit (LString ""))))))))))
(DTypeSig false "becomesPackage" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "becomesPackage" ((PVar "l") (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "in which ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " is a package whose medaka.toml has `[package]` and "))) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString ""))))
(DTypeSig false "nameStep" (TyFun (TyCon "DepLine") (TyFun (TyCon "Unnamed") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "nameStep" ((PVar "l") (PCon "NoManifest") (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml with `[package]` and "))) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString ""))))
(DFunDef false "nameStep" ((PVar "l") PWild (PVar "nameText")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "nameText"))) (ELit (LString " under `[package]` in "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "openedKey" (TyFun (TyCon "Opener") (TyCon "String")))
(DFunDef false "openedKey" ((PCon "OpensString" (PVar "key"))) (EVar "key"))
(DFunDef false "openedKey" ((PCon "OpensArray" (PVar "key"))) (EVar "key"))
(DTypeSig false "openedWhat" (TyFun (TyCon "Opener") (TyCon "String")))
(DFunDef false "openedWhat" ((PCon "OpensString" PWild)) (ELit (LString "string")))
(DFunDef false "openedWhat" ((PCon "OpensArray" PWild)) (ELit (LString "array")))
(DTypeSig false "formFaultText" (TyFun (TyCon "DepLine") (TyFun (TyCon "FormFault") (TyCon "String"))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotAString" (PVar "opens"))) (EBlock (DoLet false false (PVar "stop") (EMatch (EVar "opens") (arm (PCon "Some" PWild) () (ELit (LString " The lines after it are not read."))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the value of dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a double-quoted string: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`. A dependency is a path, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`, or a git source, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))) (EApp (EVar "$core.display") (EVar "stop"))) (ELit (LString ""))))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "ControlChar" (PVar "code"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the value of dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` holds a control character ("))) (EApp (EVar "$core.display") (EApp (EVar "codePointText") (EVar "code")))) (ELit (LString "), which a path cannot hold. Write the path without the escape."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "DottedName")) (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` has a dot in it, and a dependency name is one import segment: it is the first segment of every import from the package. The key is the package's own `[package] name`, and a package whose name has a dot cannot be declared: rename it in its own manifest."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotAName")) (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not one import segment: a dependency name is the first segment of every import from the package, a letter or `_`, then letters, digits and `_`; not `_` alone. The key is the package's own `[package] name`, and a package whose name is not one import segment cannot be declared: rename it in its own manifest."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "QuotedName" (PVar "written"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency name `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is quoted, and a dependency name is written bare, as imports write it. Write `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "\"`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "TableHeader")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` declares dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` as a table, and a dependency is one line of the `[dependencies]` section. Write it there: `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "\"`, or `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NoEquals")) (EBinOp "++" (EBinOp "++" (ELit (LString "the line `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` of the `[dependencies]` section has no `=`. A dependency is `name = \"source\"`: the name, `=`, then a double-quoted path or git source, such as `json5 = \"../json5\"`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "OtherSpelling")) (EBlock (DoLet false false (PVar "example") (EIf (EBinOp "==" (EFieldAccess (EVar "l") "dlName") (ELit (LString "dependencies"))) (ELit (LString "name")) (EFieldAccess (EVar "l") "dlName"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` is a TOML spelling of the dependencies that is not read: only the lines of the `[dependencies]` section are. Write each dependency there: `"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString " = \"../"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString "\"`, or `"))) (EApp (EVar "$core.display") (EVar "example"))) (ELit (LString " = \"git+https://host/repo#<commit>\"` with the commit's full 40-digit hex id."))))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "QuotedHeader")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "` is not the plain `[dependencies]` header, and the lines under it are read as if it were. Write the header as `[dependencies]`."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "TransportNotAllowed" (PVar "url"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) has a git URL that does not start with `https://`, `ssh://` or `file://`: `"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "`. Only those transports are fetched; another can run a command."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotACommit" (PLit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) does not name a commit: a git source ends in `#` and the commit's full 40-digit hex id. Write the id; `git rev-parse <ref>` prints it."))))
(DFunDef false "formFaultText" ((PVar "l") (PCon "NotACommit" (PVar "commit"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "dependency `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString "`) does not name a full commit: a git source ends in `#` and the commit's full 40-digit hex id, and `"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "` is not one. Write the id; `git rev-parse "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "` prints it."))))
(DTypeSig false "shadowRemedy" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyFun (TyCon "Shadowed") (TyCon "String")))))
(DFunDef false "shadowRemedy" ((PVar "notes") (PVar "l") (PVar "what")) (EBlock (DoLet false false (PVar "package") (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (ELit (LString "use a commit of the package whose `[package] name` is another name, and declare it under that name"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "rename the package in ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString "/medaka.toml and declare it under its new name")))))) (DoLet false false (PVar "renamedPackage") (EBinOp "++" (EBinOp "++" (ELit (LString "in which the package at ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlRoot"))) (ELit (LString " has another name, declared under that name")))) (DoLet false false (PVar "renamedThing") (EBinOp "++" (EBinOp "++" (ELit (LString "in which ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString " is renamed")))) (DoLet false false (PVar "renamedBoth") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "renamedThing"))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EVar "renamedPackage"))) (ELit (LString "")))) (DoLet false false (PVar "absent") (EApp (EApp (EApp (EVar "hasNote") (EVar "DirectoryAbsent")) (EVar "notes")) (EVar "l"))) (DoLet false false (PVar "copy") (EApp (EApp (EApp (EVar "hasNote") (EVar "InFetchedCopy")) (EVar "notes")) (EVar "l"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "what") "shOwner") (EVar "absent") (EVar "copy")) (arm (PTuple (PCon "StdlibPackage") (PCon "True") PWild) () (ELit (LString ""))) (arm (PTuple (PCon "StdlibPackage") (PCon "False") (PCon "False")) () (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, ")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString ".")))) (arm (PTuple (PCon "StdlibPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedPackage")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "DeclaringPackage") (PCon "True") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedThing")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "DeclaringPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedBoth")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple (PCon "RootPackage") (PCon "False") (PCon "True")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "copyStep") (EVar "notes")) (EVar "l")) (EVar "renamedPackage")) (ELit (LString ""))))) (ELit (LString "")))) (arm (PTuple PWild (PCon "True") PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ".")))) (arm (PTuple PWild (PCon "False") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " To declare it, rename ")) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", or "))) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "."))))))))
(DTypeSig false "sourceText" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "sourceText" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "PathSource") () (EFieldAccess (EVar "l") "dlRoot")) (arm PWild () (EFieldAccess (EVar "l") "dlPath"))))
(DTypeSig false "twoWhat" (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "twoWhat" ((PVar "a") (PVar "b")) (EIf (EBinOp "||" (EApp (EVar "isGitLine") (EVar "a")) (EApp (EVar "isGitLine") (EVar "b"))) (ELit (LString "sources")) (ELit (LString "directories"))))
(DTypeSig false "isGitLine" (TyFun (TyCon "DepLine") (TyCon "Bool")))
(DFunDef false "isGitLine" ((PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "shadowText" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "String") (TyFun (TyCon "Shadowed") (TyCon "String")))))
(DFunDef false "shadowText" (PWild (PVar "name") (PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowModule") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a module `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of the stdlib"))))
(DFunDef false "shadowText" (PWild (PVar "name") (PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowDirectory") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "a directory `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of the stdlib"))))
(DFunDef false "shadowText" (PWild PWild (PCon "Shadowed" (PCon "DeclaringPackage") (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of this package"))))
(DFunDef false "shadowText" (PWild PWild (PCon "Shadowed" (PCon "DeclaringPackage") (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of this package"))))
(DFunDef false "shadowText" ((PVar "notes") PWild (PCon "Shadowed" (PCon "RootPackage") (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of the root package `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rootPackageOf") (EVar "notes")) (EVar "path")))) (ELit (LString "`"))))
(DFunDef false "shadowText" ((PVar "notes") PWild (PCon "Shadowed" (PCon "RootPackage") (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` of the root package `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "rootPackageOf") (EVar "notes")) (EVar "path")))) (ELit (LString "`"))))
(DTypeSig false "rootPackageOf" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPackageOf" ((PVar "notes") (PVar "path")) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "shadowedManifest") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "baseOf") (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EVar "lookupAssoc") (EVar "manifest")) (EFieldAccess (EVar "notes") "pnNames"))))))
(DTypeSig false "shadowedManifest" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shadowedManifest" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EVar "path")))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "packageOf" (TyFun (TyCon "PackageNotes") (TyFun (TyCon "DepLine") (TyCon "String"))))
(DFunDef false "packageOf" ((PVar "notes") (PVar "l")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "l") "dlName")) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "l") "dlManifest")) (EFieldAccess (EVar "notes") "pnNames"))))
(DTypeSig false "lineRef" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "lineRef" ((PVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlManifest"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "l") "dlLine")))) (ELit (LString ""))))
(DTypeSig false "importErrorText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyFun (TyCon "ImportNotes") (TyCon "String"))))))
(DFunDef false "importErrorText" ((PVar "written") PWild (PCon "NotInPackage" (PVar "name") PWild) (PVar "notes")) (EIf (EBinOp "==" (EVar "written") (EVar "name")) (EMatch (EFieldAccess (EVar "notes") "inModules") (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module, and it has no modules.")))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a package, not a module. Import one of its modules, for example `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`."))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "NotInPackage" (PVar "name") (PVar "root")) (PVar "notes")) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))) (EVar "written")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ") has no module `"))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EVar "modulesText") (EFieldAccess (EVar "notes") "inModules")))) (ELit (LString ""))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "Undeclared" (PVar "l")) (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is a dependency of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inDeclarer")))) (ELit (LString "` (declared at "))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "l")))) (ELit (LString "); "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString " does not declare it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "addLineText") (EFieldAccess (EVar "l") "dlName")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") (PCon "OtherPackage" (PVar "file") (PVar "boundary")) (PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoLet false false (PVar "rest") (EApp (EVar "slashToDot") (EApp (EVar "stripMdk") (EApp (EApp (EVar "optionOr") (EVar "file")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/")))) (EVar "file")))))) (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " belongs to")))) (DoExpr (EMatch (EFieldAccess (EVar "notes") "inOwner") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " the stdlib, not to `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "Some" (PVar "name")) () (EMatch (EFieldAccess (EVar "notes") "inRemedy") (arm (PCon "OwnPackage") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " this package, `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), which a dependency on its parent reaches. Write `import "))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))) (arm (PCon "SameName") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " a different package that is also named `"))) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to the one that imports it. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString "")))) (arm (PVar "remedy") () (EBlock (DoLet false false (PVar "first") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "), not to "))) (EApp (EVar "$core.display") (EApp (EVar "ownText") (EVar "notes")))) (ELit (LString ".")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EVar "otherRemedyText") (EVar "name")) (EVar "rest")) (EVar "notes")) (EVar "remedy")))) (ELit (LString ""))))))))))))
(DFunDef false "importErrorText" ((PVar "written") (PVar "importer") PWild (PVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EVar "inImporter") (EVar "importer")))) (ELit (LString ": no module `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in package `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRoot")))) (ELit (LString ") or the stdlib. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "declaresText") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (EFieldAccess (EVar "notes") "inDeclares")))) (ELit (LString ""))))
(DTypeSig false "ownText" (TyFun (TyCon "ImportNotes") (TyCon "String")))
(DFunDef false "ownText" ((PVar "notes")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "`"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "own"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inRootDir")))) (ELit (LString ")")))))))
(DTypeSig false "otherRemedyText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "OtherRemedy") (TyCon "String"))))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "DeclaredAs" (PVar "k"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`: write `import "))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "Overridden" (PVar "k") (PVar "by") (PVar "path"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it as `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`, but `"))) (EApp (EVar "$core.display") (EVar "by"))) (ELit (LString "` overrides `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))) (ELit (LString ""))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "FetchedImporter" (PVar "why"))) (EBlock (DoLet false false (PVar "fetched") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` is a fetched, immutable copy, so its manifest is not edited here")))) (DoExpr (EMatch (EVar "why") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ": use a commit of it whose `[dependencies]` hold `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`.")))) (arm (PCon "Some" (PVar "reason")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fetched"))) (ELit (LString ", and `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". The package is renamed in its own manifest, and a commit of `"))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inImporter")))) (ELit (LString "` declares it under its new name."))))))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "Some" (PVar "k")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside the fetched copy of `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` and is reached through `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "`; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source, or use what `"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` offers."))))
(DFunDef false "otherRemedyText" ((PVar "name") PWild PWild (PCon "FetchedBoundary" (PCon "None"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is inside a fetched copy of a package; a path into the cache is not a line to commit. Depend on `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` from its own source."))))
(DFunDef false "otherRemedyText" (PWild (PVar "rest") (PVar "notes") (PCon "RenamePackage")) (EApp (EApp (EVar "packageStepText") (EVar "rest")) (EVar "notes")))
(DFunDef false "otherRemedyText" ((PVar "name") PWild (PVar "notes") (PCon "AddLine")) (EApp (EApp (EVar "addLineText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "notes")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "OwnPackage")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "SameName")) (ELit (LString "")))
(DFunDef false "otherRemedyText" (PWild PWild PWild (PCon "NoRemedy")) (ELit (LString "")))
(DTypeSig false "addLineText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "addLineText" ((PVar "key") (PVar "notes")) (EApp (EApp (EApp (EVar "addLineThen") (EVar "key")) (EVar "notes")) (ELit (LString "."))))
(DTypeSig false "addLineThen" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "addLineThen" ((PVar "key") (PVar "notes") (PVar "tail")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inPath")))) (ELit (LString "\"`")))) (DoLet false false (PVar "manifest") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inManifest"))) (DoExpr (EIf (EFieldAccess (EVar "notes") "inHasManifest") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Add ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]` in "))) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Create ")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString " under `[dependencies]`"))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))))))
(DTypeSig false "packageStepText" (TyFun (TyCon "String") (TyFun (TyCon "ImportNotes") (TyCon "String"))))
(DFunDef false "packageStepText" ((PVar "rest") (PVar "notes")) (EMatch (EFieldAccess (EVar "notes") "inRename") (arm (PCon "Some" (PVar "rename")) () (EVar "rename")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "addLineThen") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner"))) (EVar "notes")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", then write `import ")) (EApp (EVar "$core.display") (EApp (EVar "noteText") (EFieldAccess (EVar "notes") "inOwner")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "`.")))))))
(DTypeSig false "noteText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "noteText" ((PVar "note")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EVar "note")))
(DTypeSig false "declaresText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "declaresText" ((PVar "package") (PList)) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares no dependencies."))))
(DFunDef false "declaresText" ((PVar "package") (PVar "names")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "package"))) (ELit (LString "` declares: "))) (EApp (EVar "$core.display") (EVar "quoted"))) (ELit (LString "."))))))
(DTypeSig false "modulesText" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "modulesText" ((PList)) (ELit (LString "It has no modules.")))
(DFunDef false "modulesText" ((PVar "ms")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "modulesShown")) (EVar "ms"))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "ms")) (EApp (EMethodRef "length") (EVar "shown")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`"))))) (EVar "shown")))) (DoExpr (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more."))) (EBinOp "++" (EBinOp "++" (ELit (LString "Its modules: ")) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ".")))))))
(DTypeSig false "modulesShown" (TyCon "Int"))
(DFunDef false "modulesShown" () (ELit (LInt 20)))
(DTypeSig false "inImporter" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "inImporter" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "inImporter" ((PVar "importer")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ""))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PAs "err" (PCon "LoadUnknownModule" PWild (PVar "path") (PVar "site")))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EApp (EVar "loadErrorMessage") (EVar "err")) (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RTestModuleImport") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadImport" (PVar "written") (PVar "path") (PVar "target2") (PVar "site") (PVar "notes"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "path")) (EVar "target2")) (EVar "notes")) (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EVar "Some") (ETuple (EVar "RPackageManifest") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))) (EApp (EApp (EVar "optionOr") (EVar "target")) (EApp (EVar "faultManifest") (EVar "errs"))) (EVar "None") (EVar "None"))))
(DFunDef false "loadErrorSite" (PWild PWild) (EVar "None"))
(DTypeSig false "faultManifest" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultManifest" ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "errs"))) (ELam ((PVar "err")) (EApp (EVar "head") (EApp (EVar "faultManifests") (EVar "err"))))))
(DTypeSig false "siteFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "String")))))
(DFunDef false "siteFile" (PWild (PVar "path") (PCon "Some" PWild)) (EVar "path"))
(DFunDef false "siteFile" ((PVar "target") PWild (PCon "None")) (EVar "target"))
(DTypeAlias true "ModuleParser" () (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DTypeSig false "readModuleAt" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readTargetE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyCon "ModuleParser") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))
(DData Private "LoadedText" () ((variant "LoadedText" (ConNamed (field "source" (TyCon "String")) (field "digest" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "LoadedText"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String")))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (EVar "noLoadRecords")))
(DTypeSig false "noLoadRecords" (TyCon "LoadRecords"))
(DFunDef false "noLoadRecords" () (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty")) (fa "names" (EVar "omEmpty")))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (EVar "noLoadRecords")))
(DTypeSig false "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EVar "records") "sources")) (arm (PCon "Some" (PVar "old")) ((GBool (EBinOp "==" (EFieldAccess (EVar "old") "source") (EVar "src")))) (ELit LUnit)) (arm PWild () (EBlock (DoLet false false (PVar "row") (ERecordCreate "LoadedText" ((fa "source" (EVar "src")) (fa "digest" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "row")) (EFieldAccess (EVar "records") "sources")))))))))))))
(DTypeSig false "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig false "noteLoadedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedName" ((PVar "key") (PVar "name")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "name")) (EFieldAccess (EVar "records") "names")))))))))
(DTypeSig true "moduleNameOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleNameOf" ((PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "names"))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EVar "row") "source"))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources"))))
(DTypeSig true "loadedSourceDigest" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "loadedSourceDigest" ((PVar "path") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (arm (PCon "Some" (PVar "row")) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "source") (EVar "src")))) (EMatch (EUnOp "!" (EFieldAccess (EVar "row") "digest")) (arm (PCon "Some" (PVar "digest")) () (EVar "digest")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "digest") (EApp (EVar "sha256Hex") (EVar "src"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "row") "digest")) (EApp (EVar "Some") (EVar "digest")))) (DoExpr (EVar "digest")))))) (arm PWild () (EApp (EVar "sha256Hex") (EVar "src")))))
(DTypeSig false "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DTypeAlias true "LoadedDecls" () (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))
(DTypeSig false "settleLoad" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))) (fa "names" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") PWild PWild)) (ETuple (EVar "key") (EApp (EVar "moduleNameOf") (EVar "key"))))) (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "row"))) (EFieldAccess (EVar "row") "source"))) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LoadedText")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EBlock (DoLet false false (PVar "sources") (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EVar "path") (EVar "row")))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EVar "mods")))))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") PWild PWild)) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "home")) (ETuple (EVar "key") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EVar "key")))))) (EVar "mods")))
(DTypeSig false "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "s")))
(DData Private "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String"))) (field "real" (TyCon "RealPaths"))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" () (EApp (EVar "mintScopeIn") (EApp (EVar "newRealPaths") (ELit LUnit))))
(DTypeSig false "mintScopeIn" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope"))))))
(DFunDef false "mintScopeIn" ((PVar "real") (PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "realPathIn") (EVar "real"))) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "decls")))) (fa "real" (EVar "real")))))))
(DTypeSig false "canonRootFor" (TyFun (TyCon "RealPaths") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonRootFor" ((PVar "real") (PVar "roots") (PVar "cPath")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "best")) (EVar "best")) (clause ((PCons (PVar "r") (PVar "rs")) (PVar "best")) (EBlock (DoLet false false (PVar "cr") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EApp (EVar "stringConcat") (EListLit (EVar "cr") (ELit (LString "/"))))) (EVar "cPath")) (EApp (EApp (EVar "go") (EVar "rs")) (EApp (EVar "Some") (EVar "cr"))) (EApp (EApp (EVar "go") (EVar "rs")) (EVar "best")))))))) (EApp (EApp (EVar "go") (EVar "roots")) (EVar "None"))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig false "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig false "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "splitOnChar") (ELit (LString "/")))))
(DTypeSig false "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "scope") "real")) (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString "")))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig false "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId"))))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path") (PVar "root")) (EIf (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "isNone") (EApp (EVar "entryDirectory") (EVar "entry")))) (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "path")) (EVar "root")))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalOrSelf") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig false "projectName" (TyFun (TyCon "MintScope") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "projectName" (PWild (PAs "id" (PCon "ModuleAt" PWild PWild))) (EApp (EVar "moduleKey") (EVar "id")))
(DFunDef false "projectName" ((PVar "scope") (PCon "ModuleFile" (PVar "cPath"))) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "relativeBetween") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EFieldAccess (EVar "scope") "searchRoots")))) (EVar "cPath"))) (DoExpr (EMatch (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "cPath")) (arm (PCon "None") () (EVar "byFile")) (arm (PCon "Some" (PTuple (PVar "home") (PVar "cRoot"))) () (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (DoExpr (EIf (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EVar "byFile") (EApp (EVar "moduleKey") (EVar "id"))))))))))
(DTypeSig true "noteStandIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "noteStandIn" ((PVar "stdlibDir") (PVar "key") (PVar "real")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "real"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "real")))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "real"))) (DoLet false false (PVar "id") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath"))))) (DoExpr (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))))))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments"))))) (EApp (EApp (EApp (EVar "spellingShared") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))))
(DTypeSig false "spellingShared" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingShared" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingShared" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig false "holdsOtherFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "holdsOtherFile" ((PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EApp (EVar "fileExists") (EVar "p")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EApp (EApp (EVar "holdsOtherFile") (EVar "cPath")) (EVar "s")) (EVar "r"))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "minted")))))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "spelling")) (arm (PCon "Found" (PVar "file") PWild) () (EApp (EVar "Some") (EVar "file"))) (arm PWild () (EVar "None"))))
(DTypeSig true "readsStdlib" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "readsStdlib" ((PVar "roots") (PVar "mid")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EListLit)) (EVar "roots")) (EVar "mid"))) (EApp (EVar "Some") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "fileOfModuleId") (EVar "stdlibDir")) (EVar "mid")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EDictApp "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EDictApp "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
(DTypeSig false "writtenRoot" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "writtenRoot" ((PVar "real") (PVar "found") (PVar "roots") (PVar "cr")) (EIf (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "found")) (EVar "cr")) (EVar "found") (EApp (EApp (EApp (EVar "firstNaming") (EVar "real")) (EVar "cr")) (EVar "roots"))))
(DTypeSig false "firstNaming" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "firstNaming" ((PVar "real") (PVar "cr") (PVar "roots")) (EApp (EApp (EVar "optionOr") (EVar "cr")) (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "r")) (EVar "cr")))) (EVar "roots"))))
(DTypeSig false "canonRoundTrips" (TyFun (TyCon "RealPaths") (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "canonRoundTrips" ((PVar "real") (PVar "ctx") (PVar "c") (PVar "cPath")) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "c")) (arm (PCon "Found" (PVar "p2") PWild) () (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "p2")) (EVar "cPath"))) (arm PWild () (EVar "False"))))
(DTypeSig false "contextRootOf" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "contextRootOf" ((PVar "graph") (PVar "roots") (PVar "path") (PVar "found") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "realPathsOf") (EVar "graph"))) (DoExpr (EMatch (EApp (EApp (EVar "rootName") (EVar "graph")) (EVar "homeRoot")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "canonRootFor") (EVar "real")) (EVar "roots")) (EVar "cPath")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "homeRoot"))) (arm (PCon "Some" (PVar "cr")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "writtenRoot") (EVar "real")) (EVar "found")) (EVar "roots")) (EVar "cr"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "canonRoundTrips") (EVar "real")) (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "written"))) (EApp (EApp (EVar "moduleIdOfPath") (EListLit (EVar "cr"))) (EVar "cPath"))) (EVar "cPath")) (EVar "written") (EVar "found")))))))))))))
(DTypeSig true "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "parentDir") (EVar "cPath"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalOrSelf") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "parentDir") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "dropPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig true "siblingPairsOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))
(DFunDef false "siblingPairsOf" ((PVar "roots") (PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EVar "siblingPairFor") (EVar "roots")) (EVar "mods")) (EVar "mid")) (EVar "path")))) (EVar "mods")))
(DTypeSig true "siblingPairFor" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "SiblingPair"))))))))
(DFunDef false "siblingPairFor" ((PVar "roots") (PVar "mods") (PVar "mid") (PVar "path")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EApp (EVar "canonicalOrSelf") (EVar "path"))) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "path"))) (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "home")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "siblingSubjectId") (EVar "deps")) (EVar "roots")) (EVar "path")) (arm (PCon "Some" (PVar "subject")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "m") PWild PWild)) (EBinOp "==" (EVar "m") (EVar "subject")))) (EVar "mods")) (EListLit (ERecordCreate "SiblingPair" ((fa "spSibling" (EVar "mid")) (fa "spSubject" (EVar "subject"))))) (EListLit))) (arm (PCon "None") () (EListLit))))) (EListLit)))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EDictApp "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PList PWild))) (EApp (EVar "UseName") (EListLit (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns"))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DTypeSig false "directImports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportSpelling"))))
(DFunDef false "directImports" ((PList)) (EListLit))
(DFunDef false "directImports" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EVar "directImports") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "importSpelling") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EApp (EVar "directImports") (EVar "rest")))))
(DFunDef false "directImports" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "directImports") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "directImports" ((PCons PWild (PVar "rest"))) (EApp (EVar "directImports") (EVar "rest")))
(DTypeSig true "namesPrelude" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "namesPrelude" ((PCon "UseName" (PCons PWild (PCons PWild PWild)))) (EVar "False"))
(DFunDef false "namesPrelude" ((PVar "path")) (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))
(DData Private "ImportSpelling" () ((variant "ReadsModule" (ConPos (TyCon "String"))) (variant "ModuleElseName" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "importSpelling" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "ImportSpelling"))))
(DFunDef false "importSpelling" ((PVar "m") (PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EApp (EVar "ModuleElseName") (EApp (EVar "joinDot") (EVar "ns"))) (EVar "m")))
(DFunDef false "importSpelling" ((PVar "m") PWild) (EApp (EVar "ReadsModule") (EVar "m")))
(DTypeSig true "importSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importSpellings" ((PVar "prog")) (ELetGroup ((lgb "spelled" (clause ((PCon "ReadsModule" (PVar "m"))) (EListLit (EVar "m"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PLit (LString "core")))) (EListLit (EVar "whole"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EListLit (EVar "whole") (EVar "m"))))) (EApp (EApp (EMethodRef "map") (EVar "spelled")) (EApp (EVar "directImports") (EVar "prog")))))
(DData Private "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "written" (TyCon "String")) (field "nested" (TyCon "Bool")) (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "contextRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget"))) (variant "EdgeToPrelude" (ConPos))) ())
(DTypeSig false "importEdges" (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ImportEdge"))))))))))
(DFunDef false "importEdges" ((PVar "scope") (PVar "graph") (PVar "roots") (PVar "ownRoot") (PVar "ctx") (PVar "prog")) (ELetGroup ((lgb "edgeOf" (clause ((PCon "ReadsModule" (PVar "m"))) (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m")))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m"))) (EMatch (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "whole")) (arm (PAs "target" (PCon "Found" PWild PWild)) () (EApp (EApp (EApp (EVar "edgeTo") (EVar "True")) (EVar "whole")) (EVar "target"))) (arm PWild ((GBool (EBinOp "==" (EVar "m") (ELit (LString "core"))))) (EVar "EdgeToPrelude")) (arm PWild () (EApp (EApp (EApp (EVar "edgeTo") (EVar "False")) (EVar "m")) (EApp (EApp (EVar "resolveImport") (EVar "ctx")) (EVar "m"))))))) (lgb "edgeTo" (clause ((PVar "nested") (PVar "m") (PCon "Found" (PVar "file") (PVar "found"))) (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "found"))) (DoExpr (ERecordCreate "EdgeTo" ((fa "written" (EVar "m")) (fa "nested" (EVar "nested")) (fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "contextRoot" (EApp (EApp (EApp (EApp (EApp (EVar "contextRootOf") (EVar "graph")) (EVar "roots")) (EVar "file")) (EVar "found")) (EVar "homeRoot"))) (fa "homeRoot" (EVar "homeRoot"))))))) (clause (PWild (PVar "m") (PVar "target")) (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "m")) (EVar "ownRoot")) (EVar "target"))))) (EApp (EApp (EMethodRef "map") (EVar "edgeOf")) (EApp (EVar "directImports") (EVar "prog")))))
(DTypeSig false "rewriteDecls" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteDecls" ((PVar "edges") (PVar "prog")) (EIf (EApp (EApp (EDictApp "any") (EVar "importKeyChanged")) (EVar "edges")) (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "importKeyChanged" (TyFun (TyCon "ImportEdge") (TyCon "Bool")))
(DFunDef false "importKeyChanged" ((PRec "EdgeTo" ((rf "written" None) (rf "nested" None) (rf "id" None)) false)) (EBinOp "||" (EVar "nested") (EBinOp "/=" (EApp (EVar "moduleKey") (EVar "id")) (EVar "written"))))
(DFunDef false "importKeyChanged" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "False"))
(DTypeSig false "rewriteImports" (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rewriteImports" ((PList) (PVar "prog")) (EVar "prog"))
(DFunDef false "rewriteImports" (PWild (PList)) (EListLit))
(DFunDef false "rewriteImports" ((PAs "edges" (PCons (PVar "e") (PVar "rest"))) (PCons (PVar "d") (PVar "ds"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc")) ((GBool (EApp (EVar "not") (EApp (EVar "namesPrelude") (EVar "path"))))) (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewrittenPath") (EVar "e")) (EVar "path"))) (EVar "loc")) (EApp (EApp (EVar "rewriteImports") (EVar "rest")) (EVar "ds")))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EVar "rewriteImports") (EVar "edges")) (EVar "ds"))))))
(DTypeSig false "rewrittenPath" (TyFun (TyCon "ImportEdge") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "nested" (PCon "True")) (rf "id" None)) false) PWild) (EApp (EVar "UseName") (EListLit (EApp (EVar "moduleKey") (EVar "id")))))
(DFunDef false "rewrittenPath" ((PRec "EdgeTo" ((rf "written" None) (rf "id" None)) false) (PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EBinOp "==" (EVar "key") (EVar "written")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))))))
(DFunDef false "rewrittenPath" ((POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude")) (PVar "path")) (EVar "path"))
(DTypeSig true "rekeyImports" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "rekeyImports" ((PVar "keyOf") (PVar "prog")) (ELetGroup ((lgb "rekeyed" (clause ((PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EApp (EVar "namesPrelude") (EVar "path")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rekeyedPath") (EApp (EApp (EVar "importSpelling") (EVar "m")) (EVar "path"))) (EVar "path"))) (EVar "loc")))))) (clause ((PVar "d")) (EVar "d"))) (lgb "rekeyedPath" (clause ((PCon "ReadsModule" (PVar "m")) (PVar "path")) (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path"))) (clause ((PCon "ModuleElseName" (PVar "whole") (PVar "m")) (PVar "path")) (EMatch (EApp (EVar "keyOf") (EVar "whole")) (arm (PCon "Some" (PVar "key")) () (EApp (EVar "UseName") (EListLit (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "rewrittenTo") (EApp (EVar "keyOf") (EVar "m"))) (EVar "m")) (EVar "path")))))) (lgb "rewrittenTo" (clause ((PCon "None") PWild (PVar "path")) (EVar "path")) (clause ((PCon "Some" (PVar "key")) (PVar "m") (PVar "path")) (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EVar "path") (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path")))))) (EApp (EApp (EMethodRef "map") (EVar "rekeyed")) (EVar "prog"))))
(DTypeSig false "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig false "selfImportClause" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "selfImportClause" ((PVar "roots") (PVar "written") (PVar "file")) (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "holdsOtherFile") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (EVar "written"))) (EVar "roots")) (arm (PCon "Some" (PVar "r")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; `import ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` reads this file, not `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "written")))) (ELit (LString "`: rename this file to import that module")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig false "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig true "projectTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "projectTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "trustedRoots") (EApp (EApp (EApp (EVar "internalTrustedRoots") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot"))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustOwnProject")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedModsGo") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))))) (arm (PCon "None") () (EApp (EApp (EVar "trustAndClasses") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "None") () (EVar "TrustNoFile")) (arm (PCon "Some" PWild) ((GBool (EBinOp "==" (EVar "entry") (EVar "stdinEntry")))) (EVar "TrustWorkingDirectory")) (arm (PCon "Some" PWild) () (EVar "TrustNoProject")))) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig true "heldTrust" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses"))))))))
(DFunDef false "heldTrust" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EVar "readDeps") (EVar "projectRoot"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "trustAndClasses") (EVar "TrustHeld")) (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))))
(DTypeSig false "entryProjectRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryProjectRoot" ((PVar "roots") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "entryDirectory") (EVar "entry"))) (ELam (PWild) (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EApp (EApp (EVar "entryFileOf") (EVar "roots")) (EVar "entry")))))))
(DTypeSig false "trustAndClasses" (TyFun (TyCon "TrustClass") (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "TrustClasses")))))
(DFunDef false "trustAndClasses" ((PVar "own") (PVar "judged")) (ETuple (EApp (EVar "trustedNames") (EVar "judged")) (EApp (EApp (EVar "TrustClasses") (EVar "own")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjForeign"))) (EVar "judged")))) (EVar "omEmpty")))))
(DTypeSig false "trustedNames" (TyFun (TyApp (TyCon "List") (TyCon "ModuleJudgement")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "trustedNames" ((PVar "judged")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjTrusted"))) (EVar "judged"))))
(DTypeSig false "internalTrustedRoots" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "internalTrustedRoots" ((PVar "granted") (PVar "roots") (PVar "stdlibRoot")) (EIf (EVar "granted") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))))
(DData Public "EntryTrust" () ((variant "EntryTrust" (ConNamed (field "etTrusted" (TyCon "Bool")) (field "etClass" (TyCon "TrustClass"))))) ())
(DTypeSig true "entryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "entryTrust" ((PVar "file") (PVar "stdlibRoot")) (EApp (EApp (EApp (EVar "entryTrustFrom") (EVar "findProjectRoot")) (EVar "file")) (EVar "stdlibRoot")))
(DTypeSig true "entryTrustFrom" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust"))))))
(DFunDef false "entryTrustFrom" ((PVar "findRoot") (PVar "file") (PVar "stdlibRoot")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "parentDir") (EVar "file"))) (DoLet false false (PTuple (PVar "cls") (PVar "granted")) (EMatch (EApp (EVar "findRoot") (EVar "dir")) (arm (PCon "Some" (PVar "projectRoot")) () (ETuple (EVar "TrustOwnProject") (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")))) (arm (PCon "None") () (ETuple (EVar "TrustNoProject") (EVar "False"))))) (DoExpr (ERecordCreate "EntryTrust" ((fa "etTrusted" (EBinOp "||" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (EApp (EApp (EVar "contains") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EApp (EApp (EVar "internalTrustedRoots") (EVar "granted")) (EListLit (EVar "dir"))) (EVar "stdlibRoot"))))) (fa "etClass" (EVar "cls")))))))
(DTypeSig true "heldEntryTrust" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "EntryTrust")))))
(DFunDef false "heldEntryTrust" ((PVar "file") (PVar "stdlibRoot")) (ERecordCreate "EntryTrust" ((fa "etTrusted" (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file"))) (fa "etClass" (EVar "TrustHeld")))))
(DTypeSig true "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EApp (EApp (EApp (EVar "stdlibTrustedMods") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "stdlibTrustedMods") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods")))))
(DTypeSig false "stdlibTrustedMods" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibTrustedMods" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EVar "trustedNames") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))))
(DTypeSig false "stdlibJudged" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement"))))))))
(DFunDef false "stdlibJudged" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "judgedModsGo") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig true "stdlibHolds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHolds" ((PVar "stdlibRoot") (PVar "file")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "file"))))
(DTypeSig true "isPreludeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isPreludeFile" ((PVar "stdlibRoot") (PVar "file")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "file")) (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "joinPath") (EVar "stdlibRoot")) (ELit (LString "core.mdk"))))))
(DTypeSig true "fileOwnership" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "fileOwnership" ((PVar "stdlibRoot") (PVar "file") (PVar "mid")) (EIf (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "file")) (ETuple (EVar "True") (EListLit (EVar "mid"))) (ETuple (EVar "False") (EListLit))))
(DTypeSig true "foreignFiles" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))))
(DFunDef false "foreignFiles" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "imported") (EApp (EVar "reverseL") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "reverseL") (EVar "mods"))))) (DoLet false false (PVar "deps") (EMatch (EApp (EApp (EVar "entryProjectRoot") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EVar "readDeps") (EVar "projectRoot"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "judged") (EApp (EApp (EApp (EApp (EVar "stdlibJudged") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "imported")))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "j")) (EFieldAccess (EVar "j") "mjMod"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "j")) (EBinOp "||" (EFieldAccess (EVar "j") "mjTrusted") (EFieldAccess (EVar "j") "mjForeign")))) (EVar "judged")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "path") PWild)) (EVar "path"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "outside")))) (EVar "imported")))) (EVar "omEmpty")))))
(DTypeSig true "scratchOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "scratchOwnership" (PWild (PCon "None") PWild (PVar "ownership")) (EVar "ownership"))
(DFunDef false "scratchOwnership" ((PVar "stdlibRoot") (PCon "Some" (PVar "real")) (PVar "loaded") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "standsForStdlib") (EApp (EApp (EVar "stdlibHolds") (EVar "stdlibRoot")) (EVar "real"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "loaded")) (arm (PCon "Some" (PTuple (PVar "entryId") PWild)) () (EIf (EVar "standsForStdlib") (ETuple (EVar "True") (EBinOp "::" (EVar "entryId") (EVar "owned"))) (ETuple (EDictApp "flat") (EVar "owned")))) (arm (PCon "None") () (ETuple (EDictApp "flat") (EVar "owned")))))))
(DTypeSig true "standInOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "standInOwnership" (PWild (PList) (PVar "ownership")) (EVar "ownership"))
(DFunDef false "standInOwnership" ((PVar "stdlibRoot") (PVar "copies") (PTuple (PVar "flat") (PVar "owned"))) (EBlock (DoLet false false (PVar "below") (EBinOp "++" (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot")) (ELit (LString "/")))) (DoExpr (ETuple (EDictApp "flat") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "real"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "below")) (EApp (EVar "canonicalOrSelf") (EVar "real"))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "copies")) (EVar "owned"))))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DTypeSig false "manifestLinesAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ManifestLine")))))
(DFunDef false "manifestLinesAt" ((PVar "root")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "root"))))
(DTypeSig false "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "allowsInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EApp (EApp (EVar "mapErr") (EApp (EVar "keyFaultText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml"))))) (EApp (EVar "siteRootOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EApp (EApp (EVar "resultOr") (EVar "False")) (EApp (EVar "lintInternalOf") (EApp (EVar "manifestLinesAt") (EVar "root")))))
(DData Private "ModuleJudgement" () ((variant "ModuleJudgement" (ConNamed (field "mjMod" (TyCon "String")) (field "mjTrusted" (TyCon "Bool")) (field "mjForeign" (TyCon "Bool"))))) ())
(DTypeSig false "judgedModsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "ModuleJudgement")))))))))
(DFunDef false "judgedModsGo" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "ownRoots" (clause () (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))))) (lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EBlock (DoLet false false (PVar "home") (EApp (EVar "canonicalOrSelf") (EVar "homeRoot"))) (DoLet false false (PVar "inStdlib") (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalOrSelf") (EVar "stdlibRoot"))) (EApp (EVar "canonicalOrSelf") (EVar "path")))) (DoExpr (EBinOp "::" (ERecordCreate "ModuleJudgement" ((fa "mjMod" (EVar "m")) (fa "mjTrusted" (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "trustedRoots")) (EVar "inStdlib"))) (fa "mjForeign" (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "entryDirectory") (EVar "path"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "home")) (EVar "ownRoots")) (EVar "inStdlib"))))))) (EVar "rest"))))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "declaredContext") (EVar "deps")) (EVar "roots"))) (EVar "key")) (arm (PCon "Found" (PVar "path") (PVar "root")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "root")))) (arm PWild () (EVar "None"))))))
(DTypeSig false "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mods")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "dropPathTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropPathTriple" ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))
(DTypeSig true "modIdToPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "modIdToPath" ((PTuple (PVar "mid") (PVar "path") PWild)) (ETuple (EVar "mid") (EVar "path")))
(DTypeSig false "importSiteOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))
(DFunDef false "importSiteOf" ((PVar "importer") (PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "loadedSourceOf") (EVar "importer"))) (ELam ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "findImportLoc") (EVar "written")) (EApp (EVar "parseLocated") (EVar "src")))) (ELam ((PVar "loc")) (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))))))
(DTypeSig false "testImportViolation" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))
(DFunDef false "testImportViolation" ((PVar "real") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "file")))) (EApp (EApp (EVar "isTestFile") (EVar "real")) (EVar "importer"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))))))
(DFunDef false "testImportViolation" (PWild PWild (POr (PCon "EdgeMissing" PWild PWild PWild) (PCon "EdgeToPrelude"))) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "RealPaths") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isTestFile" ((PVar "real") (PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EApp (EVar "realPathIn") (EVar "real")) (EVar "path"))))
(DTypeSig false "visitModF" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EVar "testImportViolation") (EFieldAccess (EVar "scope") "real")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "importNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "ImportNotes"))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild (PCon "NotInPackage" PWild (PVar "root"))) (ERecordUpdate (EVar "noImportNotes") ((fa "inModules" (EApp (EVar "sortUniqS") (EApp (EApp (EApp (EVar "moduleIdsUnder") (EListLit)) (EVar "root")) (ELit (LString ""))))))))
(DFunDef false "importNotes" (PWild (PVar "graph") (PVar "importer") (PVar "root") (PCon "Undeclared" (PVar "l"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inDeclarer" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))))) (fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "pathFromManifest") (EVar "dir")) (EVar "l")))))))))
(DFunDef false "importNotes" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "root") (PCon "OtherPackage" PWild (PVar "boundary"))) (EBlock (DoLet false false (PVar "dir") (EApp (EApp (EApp (EVar "importingPackageDir") (EVar "graph")) (EVar "importer")) (EVar "root"))) (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "name") (EApp (EVar "packageNameIn") (EVar "boundary"))) (DoLet false false (PVar "isStdlib") (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EVar "stdlib")) (EApp (EVar "Some") (EVar "cBoundary")))) (DoExpr (ERecordUpdate (EApp (EVar "importerNotes") (EVar "dir")) ((fa "inPath" (EApp (EVar "Some") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EVar "cBoundary")))) (fa "inOwner" (EIf (EVar "isStdlib") (EVar "None") (EApp (EVar "Some") (EVar "name")))) (fa "inRename" (EIf (EVar "isStdlib") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "renameStep") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name")))) (fa "inRemedy" (EIf (EVar "isStdlib") (EVar "NoRemedy") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "otherRemedy") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name")))))))))
(DFunDef false "importNotes" (PWild PWild PWild (PVar "root") (PCon "NotFound")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "root")))) (fa "inRoot" (EApp (EVar "Some") (EVar "root"))) (fa "inDeclares" (EApp (EVar "uniqueNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlName"))) (EApp (EVar "readDepLines") (EVar "root"))))))))
(DFunDef false "importNotes" (PWild PWild PWild PWild (PCon "Found" PWild PWild)) (EVar "noImportNotes"))
(DTypeSig false "importerNotes" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportNotes"))))
(DFunDef false "importerNotes" ((PVar "dir")) (ERecordUpdate (EVar "noImportNotes") ((fa "inImporter" (EApp (EVar "Some") (EApp (EVar "packageNameIn") (EVar "dir")))) (fa "inRootDir" (EApp (EVar "Some") (EVar "dir"))) (fa "inManifest" (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml"))))) (fa "inHasManifest" (EApp (EVar "manifestThere") (EVar "dir"))))))
(DTypeSig false "importingPackageDir" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "importingPackageDir" ((PVar "graph") (PVar "importer") (PVar "root")) (EIf (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EVar "root") (EBlock (DoLet false false (PVar "found") (EApp (EVar "packageDirOf") (EVar "importer"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EVar "found")) (EApp (EVar "canonicalOrSelf") (EVar "root")))) (EVar "root") (EVar "found"))))))
(DTypeSig false "otherRemedy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OtherRemedy")))))))))
(DFunDef false "otherRemedy" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EBlock (DoLet false false (PVar "cBoundary") (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (DoLet false false (PVar "cDir") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (DoLet false false (PVar "declared") (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root")))) (DoLet false false (PVar "declaredAs") (EApp (EApp (EDictApp "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "cBoundary")))) (EVar "declared"))) (DoLet false false (PVar "cache") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "notKey") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "notKeyReason") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name"))) (DoExpr (EIf (EBinOp "==" (EVar "cDir") (EVar "cBoundary")) (EVar "OwnPackage") (EMatch (EVar "declaredAs") (arm (PCon "Some" (PTuple (PVar "k") PWild)) () (EApp (EVar "DeclaredAs") (EVar "k"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cDir")) (EApp (EVar "FetchedImporter") (EVar "notKey")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EVar "cBoundary")) (EApp (EVar "FetchedBoundary") (EApp (EApp (EApp (EVar "fetchedKey") (EVar "cache")) (EVar "declared")) (EVar "cBoundary"))) (EMatch (EApp (EApp (EApp (EVar "overriddenLine") (EVar "graph")) (EVar "cDir")) (EVar "cBoundary")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "by") (PVar "path"))) () (EApp (EApp (EApp (EVar "Overridden") (EVar "k")) (EVar "by")) (EVar "path"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (EApp (EVar "packageNameIn") (EVar "dir"))) (EVar "SameName") (EMatch (EVar "notKey") (arm (PCon "None") () (EVar "AddLine")) (arm (PCon "Some" PWild) () (EVar "RenamePackage"))))))))))))))
(DTypeSig false "notKeyReason" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "notKeyReason" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EBlock (DoLet false false (PVar "taken") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "declaredNamesOf") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "root"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EApp (EVar "rootPackageDir") (EVar "graph"))) (EApp (EVar "canonicalOrSelf") (EVar "boundary"))) (EVar "name")) (EVar "taken")))))
(DTypeSig false "renameStep" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "renameStep" ((PVar "stdlib") (PVar "graph") (PVar "root") (PVar "dir") (PVar "boundary") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` cannot be the key of that line: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Rename the package `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "boundary"))) (ELit (LString "/medaka.toml, then declare it under its new name."))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "notKeyReason") (EVar "stdlib")) (EVar "graph")) (EVar "root")) (EVar "dir")) (EVar "boundary")) (EVar "name"))))
(DTypeSig false "inFetchedCache" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inFetchedCache" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "inFetchedCache" ((PCon "Some" (PVar "cache")) (PVar "c")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))
(DTypeSig false "fetchedKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "fetchedKey" ((PCon "None") PWild PWild) (EVar "None"))
(DFunDef false "fetchedKey" ((PCon "Some" (PVar "cache")) (PVar "declared") (PVar "c")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/")))) (EVar "c")))) (DoLet false false (PVar "entry") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "below")))))) (ELit (LString "")))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EDictApp "find") (ELam ((PVar "kd")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "snd") (EVar "kd"))) (EVar "entry")))) (EVar "declared"))))))
(DTypeSig false "overriddenLine" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String"))))))))
(DFunDef false "overriddenLine" ((PVar "graph") (PVar "cDir") (PVar "cBoundary")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (ETuple (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlName") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlManifest"))) (EFieldAccess (EApp (EVar "snd") (EVar "pair")) "dlPath")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "pair")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlRoot")) (EVar "cBoundary")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EApp (EVar "fst") (EVar "pair")) "dlManifest"))) (EVar "cDir"))))) (EApp (EVar "rootOverrides") (EVar "graph")))))
(DTypeSig false "keyAccepted" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "keyAccepted" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name")) (EBinOp "&&" (EApp (EVar "isImportSegment") (EVar "name")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "cBoundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")))))
(DTypeSig false "pathFromManifest" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "pathFromManifest" ((PVar "dir") (PVar "l")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" PWild PWild) () (EFieldAccess (EVar "l") "dlPath")) (arm PWild () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EFieldAccess (EVar "l") "dlPath")) (EFieldAccess (EVar "l") "dlPath") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (EVar "dir"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")))))))
(DTypeSig false "uniqueNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "uniqueNames" ((PList)) (EListLit))
(DFunDef false "uniqueNames" ((PCons (PVar "n") (PVar "ns"))) (EBinOp "::" (EVar "n") (EApp (EVar "uniqueNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "n")))) (EVar "ns")))))
(DTypeSig false "packageDirOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageDirOf" ((PVar "path")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EVar "findManifestDir") (EVar "dir"))))))
(DTypeSig false "packageNameIn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "packageNameIn" ((PVar "dir")) (EMatch (EApp (EVar "readPackageName") (EVar "dir")) (arm (PCon "Some" (PVar "n")) () (EVar "n")) (arm (PCon "None") () (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "dir"))))))
(DTypeSig false "packageNotes" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyEffect ("IO") None (TyCon "PackageNotes")))))
(DFunDef false "packageNotes" ((PVar "entry") (PVar "errs")) (ERecordCreate "PackageNotes" ((fa "pnRootManifest" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "packageDirOf") (EVar "entry")))) (ELit (LString "/medaka.toml")))) (fa "pnNames" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "m") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EVar "m")))))) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EVar "citedManifests")) (EVar "errs"))))) (fa "pnNotKeys" (EListLit)) (fa "pnLineNotes" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "lineNotesIn") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit))))) (EVar "errs"))))))
(DTypeSig false "lineNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "a")) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "b"))))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "KeyNotName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "NamesNoPackage" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" ((PVar "cache") (PCon "ShadowingName" (PVar "l") PWild)) (EApp (EApp (EVar "copyNote") (EVar "cache")) (EVar "l")))
(DFunDef false "lineNotesIn" (PWild (PCon "MissingDirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "NotADirectory" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild (PCon "LinkedEntry" (PVar "l"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "DirectoryAbsent"))))
(DFunDef false "lineNotesIn" (PWild PWild) (EListLit))
(DTypeSig false "copyNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))
(DFunDef false "copyNote" ((PVar "cache") (PVar "l")) (EIf (EApp (EApp (EVar "inFetchedCache") (EVar "cache")) (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest")))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "l")) (EVar "InFetchedCopy"))) (EListLit)))
(DTypeSig false "clashNote" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote")))))))))
(DFunDef false "clashNote" ((PVar "stdlib") (PVar "rootDir") (PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "readPackageName") (EFieldAccess (EVar "a") "dlRoot")) (EApp (EVar "readPackageName") (EFieldAccess (EVar "b") "dlRoot"))) (arm (PTuple (PCon "Some" (PVar "nameA")) (PCon "Some" (PVar "nameB"))) () (EIf (EBinOp "||" (EBinOp "==" (EVar "nameA") (EFieldAccess (EVar "a") "dlName")) (EBinOp "==" (EVar "nameB") (EFieldAccess (EVar "a") "dlName"))) (EListLit) (EBinOp "++" (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EApp (EVar "KeyOfNeither") (EApp (EApp (EVar "OwnName") (EVar "nameA")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "nameA")))) (EApp (EApp (EVar "OwnName") (EVar "nameB")) (EApp (EApp (EApp (EApp (EVar "ownKey") (EVar "stdlib")) (EVar "rootDir")) (EVar "b")) (EVar "nameB")))))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "nameA")))) (EApp (EVar "readDepLines") (EVar "rootDir"))) (EListLit (ETuple (EApp (EVar "lineRef") (EVar "a")) (EApp (EVar "RootDeclares") (EVar "nameA")))) (EListLit))))) (arm PWild () (EListLit))))
(DTypeSig false "ownKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OwnKey")))))))
(DFunDef false "ownKey" ((PVar "stdlib") (PVar "rootDir") (PVar "l") (PVar "name")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "OwnKeyRefused") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EApp (EVar "readDepLines") (EVar "dir"))) (arm (PCon "Some" (PVar "held")) () (EApp (EVar "OwnKeyTaken") (EVar "held"))) (arm (PCon "None") () (EVar "OwnKeyFree"))))))))
(DTypeSig false "withNotKeys" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageNotes") (TyEffect ("IO") None (TyCon "PackageNotes")))))))
(DFunDef false "withNotKeys" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PVar "notes")) (ERecordUpdate (EVar "notes") ((fa "pnNotKeys" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "notKeyIn") (EVar "stdlib")) (EVar "rootDir")) (EVar "errs"))) (EVar "errs"))) (fa "pnLineNotes" (EBinOp "++" (EFieldAccess (EVar "notes") "pnLineNotes") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "clashNotesIn") (EVar "stdlib")) (EVar "rootDir"))) (EVar "errs")))))))
(DTypeSig false "clashNotesIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "LineNote"))))))))
(DFunDef false "clashNotesIn" ((PVar "stdlib") (PVar "rootDir") (PCon "TwoRoots" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "clashNote") (EVar "stdlib")) (EVar "rootDir")) (EVar "a")) (EVar "b")))
(DFunDef false "clashNotesIn" (PWild PWild PWild) (EListLit))
(DTypeSig false "notKeyIn" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "PackageError") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NotKey")))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") (PVar "errs") (PCon "KeyNotName" (PVar "l") (PVar "name"))) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (DoLet false false (PVar "lines") (EApp (EVar "readDepLines") (EVar "dir"))) (DoLet false false (PVar "holder") (EApp (EApp (EDictApp "find") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "name")))) (EVar "lines"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "keyHolder") (EVar "errs")) (EVar "l"))) (EVar "holder")))))))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlName"))) (EVar "lines"))))))))
(DFunDef false "notKeyIn" ((PVar "stdlib") (PVar "rootDir") PWild (PCon "NamesNoPackage" (PVar "l") (PVar "what"))) (EIf (EBinOp "/=" (EVar "what") (EVar "TheStdlib")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (ETuple (EApp (EVar "lineRef") (EVar "l")) (ERecordCreate "NotKey" ((fa "nkWhy" (EVar "why")) (fa "nkHolder" (EVar "None"))))))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "whyNotKey") (EVar "stdlib")) (EApp (EVar "dirOf") (EFieldAccess (EVar "l") "dlManifest"))) (EVar "rootDir")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EFieldAccess (EVar "l") "dlName")) (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "notKeyIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "keyHolder" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "KeyHolder"))))))
(DFunDef false "keyHolder" ((PVar "errs") (PVar "l") (PVar "held")) (EIf (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "held") "dlRoot")) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (EApp (EVar "HeldSame") (EVar "held")) (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "isKeyFaultAt") (EVar "held"))) (EVar "errs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "HeldFaulted") (EVar "held"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "HeldRing") (EVar "held"))) (EApp (EApp (EVar "keyRing") (EVar "errs")) (EVar "l")))) (EIf (EApp (EVar "isNone") (EApp (EVar "readPackageName") (EFieldAccess (EVar "held") "dlRoot"))) (EApp (EVar "HeldUnnamed") (EVar "held")) (EIf (EVar "otherwise") (EApp (EVar "HeldOther") (EVar "held")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isKeyFaultAt" (TyFun (TyCon "DepLine") (TyFun (TyCon "PackageError") (TyCon "Bool"))))
(DFunDef false "isKeyFaultAt" ((PVar "held") (PCon "KeyNotName" (PVar "l") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "held") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "l") "dlLine") (EFieldAccess (EVar "held") "dlLine"))))
(DFunDef false "isKeyFaultAt" (PWild PWild) (EVar "False"))
(DTypeSig false "keyRing" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyFun (TyCon "DepLine") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "String")))))))
(DFunDef false "keyRing" ((PVar "errs") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "seen") (PVar "cur") (PVar "fuel")) (EMatch (EApp (EApp (EDictApp "find") (EApp (EVar "isKeyFaultAt") (EVar "cur"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" PWild (PVar "need"))) () (EBlock (DoLet false false (PVar "seen2") (EBinOp "++" (EVar "seen") (EListLit (ETuple (EVar "cur") (EVar "need"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EVar "keyFaultDeclaring") (EVar "cur")) (EVar "need"))) (EVar "errs")) (arm (PCon "Some" (PCon "KeyNotName" (PVar "next") PWild)) () (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "next") "dlManifest") (EFieldAccess (EVar "start") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "next") "dlLine") (EFieldAccess (EVar "start") "dlLine"))) (EApp (EVar "Some") (EVar "seen2")) (EIf (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "seen2")) (EVar "next")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "start")) (EApp (EMethodRef "length") (EVar "errs")))))
(DTypeSig false "keyFaultDeclaring" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "keyFaultDeclaring" ((PVar "l") (PVar "key") (PCon "KeyNotName" (PVar "at") PWild)) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "at") "dlManifest") (EFieldAccess (EVar "l") "dlManifest")) (EBinOp "==" (EFieldAccess (EVar "at") "dlName") (EVar "key"))))
(DFunDef false "keyFaultDeclaring" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "whyNotKey" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))))
(DFunDef false "whyNotKey" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "cBoundary") (PVar "name") (PVar "taken")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EVar "taken")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a key this manifest declares already")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "keyAccepted") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "notKeyWhy") (EVar "stdlib")) (EVar "dir")) (EVar "rootDir")) (EVar "cBoundary")) (EVar "name"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "notKeyWhy" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))))
(DFunDef false "notKeyWhy" ((PVar "stdlib") (PVar "dir") (PVar "rootDir") (PVar "boundary") (PVar "name")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "name"))) (ELit (LString "a dependency name is one import segment")) (EIf (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a reserved word of the language, so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` cannot be written"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "boundary"))) (EVar "omEmpty"))) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "name")) (arm (PCon "Some" (PVar "what")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is also the name of "))) (EApp (EVar "$core.display") (EApp (EVar "shadowedText") (EVar "what")))) (ELit (LString ", so `import "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".x` could mean either")))) (arm (PCon "None") () (ELit (LString "it is not a name this manifest accepts")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "shadowedText" (TyFun (TyCon "Shadowed") (TyCon "String")))
(DFunDef false "shadowedText" ((PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowModule") PWild)) (ELit (LString "a module of the stdlib")))
(DFunDef false "shadowedText" ((PCon "Shadowed" (PCon "StdlibPackage") (PCon "ShadowDirectory") PWild)) (ELit (LString "a directory of the stdlib")))
(DFunDef false "shadowedText" ((PCon "Shadowed" PWild (PCon "ShadowModule") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the module `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))
(DFunDef false "shadowedText" ((PCon "Shadowed" PWild (PCon "ShadowDirectory") (PVar "path"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the directory `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`"))))
(DTypeSig false "citedManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "citedManifests" ((PVar "err")) (EBlock (DoLet false false (PVar "atFaults") (EApp (EVar "faultManifests") (EVar "err"))) (DoExpr (EMatch (EVar "err") (arm (PCon "ShadowingName" PWild (PVar "what")) () (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "RootPackage") () (EBinOp "++" (EVar "atFaults") (EListLit (EApp (EVar "shadowedManifest") (EFieldAccess (EVar "what") "shPath"))))) (arm PWild () (EVar "atFaults")))) (arm PWild () (EVar "atFaults"))))))
(DData Public "OverrideNote" () ((variant "OverrideNote" (ConNamed (field "onFile" (TyCon "String")) (field "onLine" (TyCon "Int")) (field "onText" (TyCon "String"))))) ())
(DTypeSig true "overrideNotesOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "OverrideNote")))))
(DFunDef false "overrideNotesOf" ((PVar "graph")) (EApp (EApp (EMethodRef "map") (EVar "overrideNote")) (EApp (EVar "rootOverrides") (EVar "graph"))))
(DTypeSig false "overrideNote" (TyFun (TyTuple (TyCon "DepLine") (TyCon "DepLine")) (TyEffect ("IO") None (TyCon "OverrideNote"))))
(DFunDef false "overrideNote" ((PTuple (PVar "replaced") (PVar "chosen"))) (ERecordCreate "OverrideNote" ((fa "onFile" (EFieldAccess (EVar "replaced") "dlManifest")) (fa "onLine" (EFieldAccess (EVar "replaced") "dlLine")) (fa "onText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "replaced")))) (ELit (LString ": note: dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "replaced") "dlName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "replaced") "dlManifest"))))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "replaced")))) (ELit (LString "`) is replaced by the root manifest's `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlPath"))) (ELit (LString "\"` ("))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "chosen")))) (ELit (LString ").")))))))
(DTypeSig false "visitModChecked" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModChecked" (PWild PWild PWild (PVar "graph") (PVar "roots") PWild PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "written") (PVar "root") (PVar "target"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingImport") (EVar "graph")) (EVar "roots")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target"))))
(DFunDef false "visitModChecked" (PWild PWild PWild PWild PWild PWild (PVar "visited") (PVar "acc") PWild (PCon "EdgeToPrelude")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))))
(DFunDef false "visitModChecked" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PRec "EdgeTo" ((rf "written" None) (rf "id" None) (rf "file" None) (rf "contextRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "visited")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "stack")) (EBlock (DoLet false false (PVar "aside") (EMatch (EVar "stack") (arm (PCons (PVar "top") PWild) ((GBool (EBinOp "==" (EVar "top") (EVar "id")))) (EApp (EApp (EApp (EVar "selfImportClause") (EVar "roots")) (EVar "written")) (EVar "file"))) (arm PWild () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "aside"))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EVar "parseFn")) (EVar "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false PWild (EApp (EApp (EVar "noteLoadedName") (EVar "key")) (EApp (EApp (EVar "projectName") (EVar "scope")) (EVar "id"))) (ELet false (PVar "ctx") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "contextRoot")) (ELet false (PVar "edges") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "importEdges") (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "contextRoot")) (EVar "ctx")) (EVar "prog")) (ELet false (PVar "prog2") (EApp (EApp (EVar "rewriteDecls") (EVar "edges")) (EVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "visited2") (PVar "acc2"))) (ETuple (EBinOp "::" (EVar "id") (EVar "visited2")) (EBinOp "++" (EVar "acc2") (EListLit (ETuple (EVar "key") (EVar "file") (EVar "prog2"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "visited")) (EVar "acc")) (EVar "file")) (EVar "edges")))))))))))))))
(DTypeSig false "missingImport" (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PCon "NotFound")) (EIf (EApp (EApp (EVar "inDependency") (EVar "graph")) (EVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "NotFound")) (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EBinOp "::" (EVar "root") (EVar "roots"))) (EVar "written")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "LoadUnknownModule") (EVar "written")) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))) (arm (PCon "Some" (PVar "file")) () (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "written")) (EVar "file"))) (EVar "importer")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written")))))))
(DFunDef false "missingImport" ((PVar "graph") (PVar "roots") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "packageImportFault") (EApp (EVar "last") (EVar "roots"))) (EVar "graph")) (EVar "importer")) (EVar "written")) (EVar "root")) (EVar "target")))
(DTypeSig false "packageImportFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "ImportTarget") (TyEffect ("IO") None (TyCon "LoadError")))))))))
(DFunDef false "packageImportFault" ((PVar "stdlib") (PVar "graph") (PVar "importer") (PVar "written") (PVar "root") (PVar "target")) (EApp (EApp (EApp (EApp (EApp (EVar "LoadImport") (EVar "written")) (EVar "importer")) (EVar "target")) (EApp (EApp (EVar "importSiteOf") (EVar "importer")) (EVar "written"))) (EApp (EApp (EApp (EApp (EApp (EVar "importNotes") (EVar "stdlib")) (EVar "graph")) (EVar "importer")) (EVar "root")) (EVar "target"))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EDictApp "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
(DTypeSig false "visitModsF" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "MintScope") (TyFun (TyCon "PackageGraph") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModsF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "graph") (PVar "roots") (PVar "stack") (PVar "seen0") (PVar "a0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "visited") (PVar "acc") (PList)) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc")))) (clause ((PVar "visited") (PVar "acc") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PTuple (PVar "v2") (PVar "a2"))) () (EApp (EApp (EApp (EVar "go") (EVar "v2")) (EVar "a2")) (EVar "es"))))))) (EApp (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "a0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EFieldAccess (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parseFn")) (EVar "read")) (EVar "typed")) (EVar "roots")) "jwWalked"))
(DTypeSig false "walkJudged" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedWalk")))))))
(DFunDef false "walkJudged" ((PVar "parseFn") (PVar "read") (PVar "typed") (PVar "roots")) (EBlock (DoLet false false (PVar "judged") (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed"))) (DoExpr (EMatch (EFieldAccess (EVar "judged") "gjResult") (arm (PCon "Err" (PVar "e")) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EApp (EVar "Err") (EVar "e")))))) (arm (PCon "Ok" (PTuple (PVar "entry") (PVar "graph"))) () (ERecordCreate "JudgedWalk" ((fa "jwJudged" (EVar "judged")) (fa "jwWalked" (EMatch (EApp (EVar "namelessFault") (EVar "entry")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "walkGraph") (EVar "parseFn")) (EVar "read")) (EVar "roots")) (EVar "entry")) (EVar "graph"))))))))))))
(DTypeSig true "namelessFault" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "LoadError"))))
(DFunDef false "namelessFault" ((PVar "entry")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "entry")) (ELit (LString ".mdk"))) (EApp (EVar "Some") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString ": a source file needs a name before `.mdk`; rename it, for example to `main.mdk`"))))) (EVar "None")))
(DTypeSig false "walkGraph" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "walkGraph" ((PVar "parseFn") (PVar "read") (PVar "roots") (PVar "entry") (PVar "graph")) (EBlock (DoLet false false (PVar "deps") (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" (PVar "dir")) () (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EVar "dir")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "mintScopeIn") (EApp (EVar "realPathsOf") (EVar "graph"))) (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "held") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")))) (EVar "roots")) (arm (PCon "Some" (PVar "root")) ((GBool (EApp (EVar "isSome") (EApp (EVar "read") (EVar "entry"))))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "root")))) (arm PWild () (EVar "None")))) (arm (PVar "found") () (EVar "found")))) (DoLet false false (PVar "target") (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root"))) (arm (PCon "None") () (EMatch (EApp (EVar "head") (EVar "roots")) (arm (PCon "Some" (PVar "first")) () (EApp (EApp (EVar "resolveImport") (EApp (EApp (EVar "contextOf") (EVar "graph")) (EVar "first"))) (EVar "spelled"))) (arm (PCon "None") () (EVar "NotFound")))))) (DoLet false false (PVar "edge") (EMatch (EVar "target") (arm (PCon "Found" (PVar "path") (PVar "root")) () (ERecordCreate "EdgeTo" ((fa "written" (EVar "spelled")) (fa "nested" (EVar "False")) (fa "id" (EApp (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path")) (EVar "root"))) (fa "file" (EVar "path")) (fa "contextRoot" (EVar "root")) (fa "homeRoot" (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EVar "root")) (arm (PCon "None") () (ELit (LString "")))))))) (arm PWild () (EApp (EApp (EApp (EVar "EdgeMissing") (EVar "spelled")) (ELit (LString ""))) (EVar "target"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "seen") (PVar "acc"))) (ETuple (EVar "seen") (EVar "acc") (EApp (EVar "overrideNotesOf") (EVar "graph"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "graph")) (EVar "roots")) (EListLit)) (EListLit)) (EListLit)) (ELit (LString ""))) (EVar "edge"))))))
(DTypeSig true "packageFaultsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "packageFaultsOf" ((PVar "typed") (PVar "roots")) (EMatch (EApp (EApp (EVar "packageGraphOfTyped") (EVar "roots")) (EVar "typed")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EVar "e")))))
(DTypeSig true "packageGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph")))))))
(DFunDef false "packageGraphOfTyped" ((PVar "roots") (PVar "typed")) (EFieldAccess (EApp (EApp (EVar "judgeGraphOfTyped") (EVar "roots")) (EVar "typed")) "gjResult"))
(DData Public "GraphJudged" () ((variant "GraphJudged" (ConNamed (field "gjReading" (TyCon "GraphReading")) (field "gjResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyCon "String") (TyCon "PackageGraph"))))))) ())
(DData Private "JudgedWalk" () ((variant "JudgedWalk" (ConNamed (field "jwJudged" (TyCon "GraphJudged")) (field "jwWalked" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))) ())
(DData Public "JudgedLoad" () ((variant "JudgedLoad" (ConNamed (field "jlResult" (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))) (field "jlSources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "jlJudged" (TyCon "GraphJudged"))))) ())
(DTypeSig true "judgeGraphOfTyped" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))
(DFunDef false "judgeGraphOfTyped" ((PVar "roots") (PVar "typed")) (EMatch (EApp (EVar "entryDirectory") (EVar "typed")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "typed"))) (EVar "findProjectRoot")) (EVar "roots")) (EVar "typed"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "judgeGraphFrom") (EApp (EVar "dirOf") (EVar "typed"))) (ELam (PWild) (EApp (EVar "last") (EVar "roots")))) (EVar "roots")) (EVar "typed")))))
(DTypeSig true "judgeGraphFrom" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "GraphJudged")))))))
(DFunDef false "judgeGraphFrom" ((PVar "home") (PVar "findRoot") (PVar "roots") (PVar "typed")) (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "entryFileFrom") (EVar "home")) (EVar "roots")) (EVar "typed"))) (DoLet false false (PTuple (PVar "reading") (PVar "verdict")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))) (DoExpr (ERecordCreate "GraphJudged" ((fa "gjReading" (EVar "reading")) (fa "gjResult" (EMatch (EVar "verdict") (arm (PCon "Err" (PVar "errs")) () (EBlock (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "dirOf") (EVar "entry")))) (EApp (EVar "findRoot") (EApp (EVar "dirOf") (EVar "entry"))))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EApp (EApp (EApp (EApp (EVar "withNotKeys") (EApp (EVar "last") (EVar "roots"))) (EVar "rootDir")) (EVar "errs")) (EApp (EApp (EVar "packageNotes") (EVar "entry")) (EVar "errs")))))))) (arm (PCon "Ok" (PVar "graph")) () (EApp (EVar "Ok") (ETuple (EVar "entry") (EVar "graph")))))))))))
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple PWild (PVar "acc") (PVar "notes")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig false "withoutNotes" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "withoutNotes" () (EApp (EMethodRef "map") (EVar "fst")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")) (EVar "finishLoad")) (EVar "withoutNotes")))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EVar "loadProgramFilesLocatedNotesE") (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedNotesE" (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))
(DFunDef false "loadProgramFilesLocatedNotesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesUsing") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "loadProgramFilesUsing" (TyFun (TyCon "ModuleParser") (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote"))))))))))
(DFunDef false "loadProgramFilesUsing" ((PVar "parseModule") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parseModule")) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" () (EApp (EVar "parseCachedWith") (EVar "parseLocatedResult")))
(DTypeSig false "parseCachedWith" (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "parseCachedWith" ((PVar "parseSource") (PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseSource") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "srcs"))) (EVar "omEmpty"))))))
(DTypeSig false "retainedEntries" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "retainedEntries" (PWild (PList)) (EListLit))
(DFunDef false "retainedEntries" ((PVar "old") (PCons (PVar "src") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "src") (EVar "decls")) (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple PWild (PVar "acc") (PVar "notes")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "acc") (EVar "notes"))))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCached" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCached" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EVar "withoutNotes") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PTuple (PVar "result") (PVar "sources")) (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesNotesE") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoExpr (ETuple (EApp (EVar "withoutNotes") (EVar "result")) (EVar "sources")))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesNotesE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "OverrideNote")))) (TyApp (TyCon "OrdMap") (TyCon "String"))))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesNotesE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "load") (EApp (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedSourcesJudgedE") (EVar "parser")) (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoExpr (ETuple (EFieldAccess (EVar "load") "jlResult") (EFieldAccess (EVar "load") "jlSources")))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesJudgedE" (TyFun (TyCon "ModuleParser") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "JudgedLoad"))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesJudgedE" ((PVar "parser") (PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EApp (EVar "parseCachedWith") (EApp (EVar "parser") (EVar "path"))) (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "walk") (EApp (EApp (EApp (EApp (EVar "walkJudged") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EFieldAccess (EVar "walk") "jwWalked"))) (DoExpr (ERecordCreate "JudgedLoad" ((fa "jlResult" (EVar "result")) (fa "jlSources" (EUnOp "!" (EVar "sources"))) (fa "jlJudged" (EFieldAccess (EVar "walk") "jwJudged")))))))
