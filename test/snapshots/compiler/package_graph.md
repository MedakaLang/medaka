# META
source_lines=2172
stages=DESUGAR,MARK
# SOURCE
-- The packages of one load and what each may import.
--
-- A load starts at an entry file and a list of search roots, the stdlib root
-- last.  The entry's package is the directory of the nearest `medaka.toml`
-- above the entry; its search roots are every root but the last (or the one
-- root, when there is only one).  Each `[dependencies]` line names a package by
-- a directory, or by a commit of a git repository whose directory is that
-- commit's entry in the package cache, and the graph is every package
-- reachable through those lines.  Nothing here fetches; a git line's entry is
-- known, and judged, before it is fetched.  The rules it enforces:
--
--   * A module's imports resolve against its own package alone: the package's
--     declared dependency names, then its search roots, then the stdlib.
--     Nothing is inherited from the module that imported it.
--   * In one load a dependency name means one directory.  Two packages that
--     require one name at two directories are rejected, unless the entry's
--     manifest declares that name too: its choice then holds for every package.
--   * An import whose first segment is a declared name resolves in that
--     package or fails.  A declared name that is also a top-level module or
--     directory of the declaring package, of the root package (the directory
--     of the entry's manifest) or of the stdlib is rejected.
--   * Every declared directory exists and is a directory, and every git
--     line's entry is fetched.
--   * A manifest is read as `toml.parse` reads it (`support/manifest.mdk`).
--     A line it refuses is a fault at its line, and after a line that opens a
--     multi-line string or array no line is read.
--   * A dependency is a line `name = value`, under `[dependencies]` and not in
--     a `[dependencies.<name>]` table.  A value is a string, a path or
--     `git+<url>#<commit>`, the URL's transport `https://`, `ssh://` or
--     `file://` and the commit a full id; a name is a TOML bare key and one
--     import segment.
--   * A path line of a package that lies in a cache entry names a directory
--     inside that entry.
--   * A dependency is a package: its directory holds a `medaka.toml` that
--     states a `[package] name`, and is not the stdlib's or inside it.
--   * A dependency is declared under its package's own name: a line whose
--     key is not the `[package] name` of the directory it names is the one
--     fault of that line.
--
-- Reading the disk (`readFacts`) is kept apart from deciding (`decide`), so
-- the decision is a function of what was read and not of the order it was read
-- in.  Faults are returned as data; the loader words them.

import list.{insertAt, last, sortOn, take}
import support.char.{isControlChar, isHexDigit, isSpace}
import support.path.{
  baseOf, cacheRootOf, canonicalOrSelf, dirOf, hostTextAt, relativeBetween,
  RealPaths, newRealPaths, realPathIn
}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import string as Str
import char as Char
import support.manifest.{
  ManifestLine(..),
  Opener,
  controlIn,
  isDependenciesSection,
  lineKey,
  manifestThere,
  readManifestAt,
  readManifestText,
  tryReadManifestAt,
  withoutBom,
}
import support.util.{
  joinWith, reverseL, splitNl, splitOnChar, startsWith, sortUniqS
}
import toml.{TomlValue(..)}
import driver.manifest_keys.{
  KeyFault(..), packageKeyFaults, packageNameOf, rootKeyFaults
}

-- ── the dependency lines of a manifest ───────────────────────────────────────

-- One `name = "source"` line of a `[dependencies]` section.  `dlPath` is the
-- value as written and `dlSource` what it names.  `dlRoot` is the directory:
-- a path joined onto the manifest's directory, or a git source's cache entry.
-- A line that names nothing, or a git line when no cache directory applies,
-- keeps the value joined onto the manifest's directory, which the graph
-- rejects.
public export data DepLine = DepLine {
  dlManifest : String,
  dlLine : Int,
  dlName : String,
  dlPath : String,
  dlSource : DepSource,
  dlRoot : String,
} deriving (Eq, Debug)

-- What a dependency line names: a directory by its path; a commit of a git
-- repository, by the URL written after `git+` and the commit; or nothing the
-- reader can mean, and why.
public export data DepSource =
  | PathSource
  | GitSource String String
  | BadSource FormFault
  deriving (Eq, Debug)

-- Why a dependency line names nothing: its value is not a double-quoted
-- string (with the multi-line value it opens, after which no line is read);
-- its value holds a control character (its code point carried); its name has
-- a dot, or is otherwise not an identifier, so it is not one import segment;
-- its name is quoted (the key as written carried); it is a
-- `[dependencies.<name>]` table header; it has no `=`; it is another TOML
-- spelling of the dependencies, a top-level key `dependencies` or
-- `dependencies.<name>`, or a `[[dependencies]]` header; it is the quoted
-- header `["dependencies"]`, whose lines are read as those of `[dependencies]`;
-- its git URL (carried) does not start with an allowed transport; or what
-- stands where the commit goes (carried) is not a full commit id.
public export data FormFault =
  | NotAString (Option Opener)
  | ControlChar Int
  | DottedName
  | NotAName
  | QuotedName String
  | TableHeader
  | NoEquals
  | OtherSpelling
  | QuotedHeader
  | TransportNotAllowed String
  | NotACommit String
  deriving (Eq, Debug)

-- The nearest directory at or above [cur] holding a `medaka.toml`, spelled as
-- `nearestAbove` spells it.
export
findManifestDir : String -> <IO> Option String
findManifestDir cur = nearestAbove manifestThere cur

-- The nearest directory at or above [cur] that [isRoot] holds for.  A relative
-- [cur] is walked past the working directory (`.`, then `..`, then `../..`) and
-- the answer keeps that spelling, so a path printed under it reads as it was
-- named.  The walk ends at the filesystem root, where `..` is the directory
-- itself.
export
nearestAbove : (String -> <IO> Bool) -> String -> <IO> Option String
nearestAbove isRoot cur =
  if isRoot cur then
    Some cur
  else
    let p = parentSpelling cur
    if p == cur || stringLength p == 0 then
      None
    else if baseOf p == ".." && canonicalOrSelf p == canonicalOrSelf cur then
      None
    else
      nearestAbove isRoot p

-- The directory the package of the entry file [entry] is found from: the
-- entry's own directory, unless the entry's real path lies in another package
-- than that directory does; then the real path's directory, spelled relative
-- to the working directory when [entry] is relative and absolute otherwise.
-- A package root here is a directory that holds a `medaka.toml`, or
-- [stdlibDir]: the graph is not decided before the entry is.  An entry with no
-- real path, or whose real path lies under no package root, keeps its
-- directory, and so does one whose two package roots are one directory.
export
entryDirOf : String -> String -> <IO> String
entryDirOf stdlibDir entry =
  let dir = dirOf entry
  match canonicalizePath entry
    Err _ => dir
    Ok real =>
      let cStdlib = canonicalOrSelf stdlibDir
      let isRoot = d => manifestThere d || canonicalOrSelf d == cStdlib
      let realDir = dirOf real
      match nearestAbove isRoot realDir
        None => dir
        Some realRoot =>
          if map canonicalOrSelf (nearestAbove isRoot dir) == Some realRoot then
            dir
          else
            spelledAs entry realDir

-- `entryDirOf` over the stdlib directory of a load's [roots], the last one by
-- the order `targetSearchRoots` builds them in.  No roots name no stdlib, and
-- the entry keeps its own directory.
export
entryDirOfRoots : List String -> String -> <IO> String
entryDirOfRoots roots entry = match last roots
  Some stdlibDir => entryDirOf stdlibDir entry
  None => dirOf entry

-- The absolute directory [dir] spelled as [entry] is: as it is when [entry] is
-- absolute, else relative to the working directory.
spelledAs : String -> String -> <IO> String
spelledAs entry dir =
  if startsWith "/" entry then
    dir
  else
    let rel = relativeBetween (canonicalOrSelf ".") dir
    optionOr rel (Str.stripPrefix "./" rel)

-- The spelling of the directory above [dir].  `dirOf` alone reads the parent
-- of `.` or of a name ending in `..` as a child, so those two step upward by
-- adding a `..`; a trailing `/` or `/.` names the directory it follows.
parentSpelling : String -> String
parentSpelling dir =
  if dir == "" then
    ""
  else if dir == "." then
    ".."
  else if baseOf dir == ".." then
    "\{dir}/.."
  else if dir /= "/" && (baseOf dir == "" || baseOf dir == ".") then
    parentSpelling (dirOf dir)
  else
    dirOf dir

-- The manifest of the package whose directory is [dir].
export
manifestPath : String -> String
manifestPath dir = stringConcat [dir, "/medaka.toml"]

-- A line of a manifest that the reader refuses outside `[dependencies]`: the
-- manifest, the line's number and text, the reader's reason, and the value the
-- line opens, after which no line of the manifest is read.
public export data Unread = Unread {
  urManifest : String,
  urLine : Int,
  urText : String,
  urReason : String,
  urOpens : Option Opener,
} deriving (Eq, Debug)

-- What a line of a manifest says to the graph: a dependency line, or a line the
-- reader refuses outside `[dependencies]`.  Neither is a failure of the other.
-- lint-disable-next-line rule-clone-type
data Said = SaysDep DepLine | SaysUnread Unread

-- The dependency lines of [said] and its unread lines, each in order.
partitionSaid : List Said -> (List DepLine, List Unread)
partitionSaid [] = ([], [])
partitionSaid ((SaysDep d) :: rest) =
  let (deps, unread) = partitionSaid rest
  (d :: deps, unread)
partitionSaid ((SaysUnread u) :: rest) =
  let (deps, unread) = partitionSaid rest
  (deps, u :: unread)

-- The lines of [deps] for the dependency [key].
depsNamed : String -> List DepLine -> List DepLine
depsNamed key = filter (d => d.dlName == key)

-- What the lines of `<dir>/medaka.toml` say, git sources placed under the
-- package cache; nothing when there is no manifest.
readSaid : String -> <IO> List Said
readSaid dir = match readManifestAt dir
  Some ls => scanDeps (packageCacheRoot ()) dir ls
  None => []

-- The `[dependencies]` lines of `<dir>/medaka.toml`, or [] when there is none.
export
readDepLines : String -> <IO> List DepLine
readDepLines dir = fst (partitionSaid (readSaid dir))

-- The `name` of `<dir>/medaka.toml`'s `[package]` section, if it states one
-- that the graph does not fault.
export
readPackageName : String -> <IO> Option String
readPackageName dir = do
  ls <- readManifestAt dir
  resultOr None (packageNameOf ls)

-- What the lines [ls] of the manifest of [dir] say.  A line that names nothing
-- is still a dependency line, so that the graph rejects it at its line number:
-- a header that spells the dependencies another way, a key that does before
-- any header, and a line of the section that the reader refuses, whose text
-- stands as its value when it has no `=`.
scanDeps : Option String -> String -> List ManifestLine -> List Said
scanDeps cache dir ls = go "" ls
  where
    depLine n name written source = SaysDep DepLine {
      dlManifest = manifestPath dir,
      dlLine = n,
      dlName = name,
      dlPath = written,
      dlSource = source,
      dlRoot = sourceDir cache dir written source,
    }
    go _ [] = []
    go section (l :: rest) = match l
      HeaderLine n opened isArray text =>
        let headerFault =
          depsHeaderFault
            HeaderWriting {
              hwArray = isArray,
              hwQuoted = isQuoted (codeOf text),
            }
            (headerName isArray opened)
        let said = match headerFault
          Some (name, fault) => [depLine n name (codeOf text) (BadSource fault)]
          None => []
        said ++ go opened rest
      KeyLine n s key value text =>
        let said =
          if isDependenciesSection s then
            [
              depLine
                n
                key
                (writtenOf value text)
                (sourceOf (leadingQuote text) key value),
            ]
          else if s == "" then
            topLevel n key text
          else
            []
        said ++ go section rest
      RefusedLine n text why opens =>
        let code = codeOf text
        let key = lineKeyOf text code
        let said =
          if isDependenciesSection section
            && not (Str.contains "=" code)
            && isNone (lineKey text) then
            [depLine n code code (BadSource NoEquals)]
          else if isDependenciesSection section then
            let (name, fault) = refusedName text code
            [
              depLine
                n
                name
                (refusedValue (Str.trimAscii text))
                (BadSource (refusedFault opens fault)),
            ]
          else if section == "" && isSome (depsKeyName key) then
            topLevel n key text
          else
            [
              SaysUnread Unread {
                urManifest = manifestPath dir,
                urLine = n,
                urText = text,
                urReason = why,
                urOpens = opens,
              },
            ]
        said ++ go section rest
    topLevel n key text = match depsKeyName key
      Some name =>
        [depLine n name (Str.trimAscii text) (BadSource OtherSpelling)]
      None => []

-- The name of the table a header opens: its section, or for an element of an
-- array of tables the section without the element's index.
headerName : Bool -> String -> String
headerName False opened = opened
headerName True opened = match Str.lastIndexOf "." opened
  Some i => stringSlice 0 i opened
  None => opened

-- How a header is written: as an element of an array of tables (`[[x]]`), and
-- with quotes around its name.
data HeaderWriting = HeaderWriting { hwArray : Bool, hwQuoted : Bool }

-- A header that names the dependencies and does not open `[dependencies]`,
-- whatever its quotes and spaces, with the dependency name it names: TOML's
-- table of one dependency, `[dependencies.<name>]`, or another spelling of the
-- dependencies, `[[dependencies]]` or `["dependencies"]` ([quoted]: the header
-- is written with quotes), naming `dependencies`.
depsHeaderFault : HeaderWriting -> String -> Option (String, FormFault)
depsHeaderFault writing name
  | writing.hwArray = map (n => (n, OtherSpelling)) (depsKeyName name)
  | isDependenciesSection name =
    if writing.hwQuoted then Some ("dependencies", QuotedHeader) else None
  | otherwise = do
    rest <- Str.stripPrefix "dependencies" (squeezed name)
    if rest == "" then
      Some ("dependencies", OtherSpelling)
    else
      map (key => (key, TableHeader)) (Str.stripPrefix "." rest)

-- A dependency value as written: the string the reader reads, or the text of
-- a value of another type.
writtenOf : TomlValue -> String -> String
writtenOf (TString s) _ = s
writtenOf _ text = depValue (Str.trimAscii text)

-- The value of a refused line of the section as written: from its quote to the
-- line's end when it starts with one, else as `depValue` reads it.
refusedValue : String -> String
refusedValue t =
  let raw = rawValAfterEq t
  if startsWith "\"" raw then raw else depValue t

-- What `setDependencyLine` did: the new text, the line written (1-based) and
-- how that line changed.
public export data DepEdit = DepEdit {
  deText : String,
  deLine : Int,
  deChange : DepChange,
} deriving (Eq, Debug)

-- How the written line changed: a new line; a line whose old value, as
-- `depValue` reads it, is replaced; or a line already holding the value.
public export data DepChange =
  | Added
  | Replaced String
  | Unchanged
  deriving (Eq, Debug)

-- Why nothing is written: the key has two or more lines (their line numbers);
-- the value holds a quote, a backslash or a control character; the key is not
-- one import segment; the reader refuses the manifest's dependency lines; or
-- the line to replace (its number) has text after its value (that text,
-- trimmed) that is neither blank nor a comment.
public export data DepEditFault =
  | DuplicateKey (List Int)
  | BadValue
  | BadKey
  | ReaderFault
  | TailAfterValue Int String
  deriving (Eq, Debug)

-- The dependency `setDependencyLine` writes: its name, and its value (a path,
-- or `git+<url>#<commit>`).  Two records of one type would let the two
-- strings be swapped unseen.
public export data NewDep = NewDep {
  ndName : String,
  ndValue : String,
} deriving (Eq, Debug)

-- Writes `key = "value"` into the manifest text [text], the one writer of a
-- `[dependencies]` line.  The section is the last one the reader reads as
-- `[dependencies]`, and the result is read back: it must read as one line for
-- [key] holding [value].  A line of [key] whose value the reader faults is
-- replaced, unless the line opens a multi-line value; any other line the
-- reader refuses, in the section or not, refuses the edit, so the editor never
-- writes into a manifest the reader would reject.
export
setDependencyLine : String -> NewDep -> Result DepEditFault DepEdit
setDependencyLine text dep
  | not (isName dep.ndName) = Err BadKey
  | badValue dep.ndValue = Err BadValue
  | otherwise = editDependency text dep.ndName dep.ndValue

-- Whether [value] cannot be held between the quotes of a line: it has a `"`, a
-- backslash or a control character.
export
badValue : String -> Bool
badValue value =
  Str.contains "\"" value
    || Str.contains "\\" value
    || any isControlChar (Str.toChars value)

editDependency : String -> String -> String -> Result DepEditFault DepEdit
editDependency text key value =
  let body = withoutBom text
  let bom = optionOr "" (Str.stripSuffix body text)
  let read = readManifestText body
  let said = scanDeps None "." read
  let (deps, _) = partitionSaid said
  let mine = depsNamed key deps
  if refusesAny key said then
    Err ReaderFault
  else match mine
    [] => readBack key value (insertDependency bom body read deps key value)
    [d] => do
      edit <- writtenOver (replaceValue bom text body value d) (splitNl body)
      readBack key value edit
    _ => Err (DuplicateKey (map (d => d.dlLine) mine))

-- Whether what the lines of a manifest say refuses an edit of [key]: a line
-- the reader refuses outside `[dependencies]`, or a dependency line that
-- `refusesEdit`.
refusesAny : String -> List Said -> Bool
refusesAny key said =
  let (deps, unread) = partitionSaid said
  not (isEmpty unread) || any (refusesEdit key) deps

-- [edit] when the reader reads its text as one line for [key] holding [value]
-- and refuses nothing an edit of [key] would refuse.
readBack : String -> String -> DepEdit -> Result DepEditFault DepEdit
readBack key value edit =
  let said = scanDeps None "." (readManifestText edit.deText)
  let mine = depsNamed key (fst (partitionSaid said))
  match mine
    [d] if isGoodSource d.dlSource
      && d.dlPath == value
      && not (refusesAny key said) => Ok edit
    _ => Err ReaderFault

-- Whether the reader refuses [d] for an edit of [key]: a table-form, quoted,
-- top-level or no-`=` fault, a line that opens a multi-line value, or any fault
-- on a line for another name.  Another fault on a line for [key] is not a
-- refusal, because that line's value is replaced; an opener's value runs onto
-- the lines after it, which replacing the line would leave as lines of their
-- own.
refusesEdit : String -> DepLine -> Bool
refusesEdit key d = match d.dlSource
  BadSource TableHeader => True
  BadSource OtherSpelling => True
  BadSource QuotedHeader => True
  BadSource (QuotedName _) => True
  BadSource NoEquals => True
  BadSource (NotAString (Some _)) => True
  BadSource _ => d.dlName /= key
  _ => False

-- [edit] unless it rewrites a line that has text after its value token which is
-- neither blank nor a comment.  The reader took the token's end for the value's
-- end, so that text is not what the file means, and the editor leaves such a
-- manifest to the user.
writtenOver : DepEdit -> List String -> Result DepEditFault DepEdit
writtenOver edit ls
  | edit.deChange == Unchanged = Ok edit
  | otherwise = match tailOf (lineAt edit.deLine ls)
    Some t => Err (TailAfterValue edit.deLine t)
    None => Ok edit

-- The 1-based line [n] of [ls], or "" when there is none.
lineAt : Int -> List String -> String
lineAt n ls = go 1 ls
  where
    go _ [] = ""
    go i (l :: rest) = if i == n then l else go (i + 1) rest

-- The text of [line] after its value token, trimmed, when it is neither blank
-- nor a comment.  The token is read as `depValue` reads it, so a `"` escaped by
-- a backslash ends it.
tailOf : String -> Option String
tailOf line = do
  (_, _, tail) <- valueParts line
  let t = Str.trimAscii tail
  if t /= "" && not (startsWith "#" t) then Some t else None

-- The manifest with [d]'s line holding [value].  A line already holding [value]
-- as a readable source is left as it is.
replaceValue : String -> String -> String -> String -> DepLine -> DepEdit
replaceValue bom text body value d =
  if isGoodSource d.dlSource && d.dlPath == value then
    DepEdit { deText = text, deLine = d.dlLine, deChange = Unchanged }
  else
    DepEdit {
      deText =
        bom
          ++ joinWith "\n" (mapLine d.dlLine (writeValue value) (splitNl body)),
      deLine = d.dlLine,
      deChange = Replaced d.dlPath,
    }

isGoodSource : DepSource -> Bool
isGoodSource (BadSource _) = False
isGoodSource _ = True

-- `key = "value"` as a new line where [key] has none: after the last line of
-- the last `[dependencies]` section (its header when it holds no line), or else
-- a new section at the end of the text.
insertDependency : String ->
  String ->
  List ManifestLine ->
  List DepLine ->
  String ->
  String ->
  DepEdit
insertDependency bom body read deps key value =
  let line = "\{key} = \"\{value}\""
  match lastDepsHeader read
    Some h => insertInSection bom body (nextHeaderAfter h read) deps h line
    None => newSection bom body line

-- [after] is a line of the text (the section's header or its last dependency
-- line), so `insertAt` never runs past the end, where it would append.  The
-- section ends before [stop], if it ends.
insertInSection : String ->
  String ->
  Option Int ->
  List DepLine ->
  Int ->
  String ->
  DepEdit
insertInSection bom body stop deps h line =
  let eol = eolOf body
  let ls = splitNl body
  let after = lastKeyLine h stop deps
  let whole =
    if after == length ls && not (endsNl body) then body ++ eol else body
  DepEdit {
    deText =
      bom ++ joinWith "\n" (insertAt after (line ++ crOf eol) (splitNl whole)),
    deLine = after + 1,
    deChange = Added,
  }

-- A new `[dependencies]` section at the end of [body]: a blank line between it
-- and a non-empty text, and the text's final line ended first when it lacks one.
newSection : String -> String -> String -> DepEdit
newSection bom body line =
  let eol = eolOf body
  let whole = if body == "" || endsNl body then body else body ++ eol
  let blank = if body == "" then "" else eol
  DepEdit {
    deText = "\{bom}\{whole}\{blank}[dependencies]\{eol}\{line}\{eol}",
    deLine = if body == "" then 2 else length (splitNl whole) + 2,
    deChange = Added,
  }

-- The number of the last header of [ls] that opens `[dependencies]`, if there
-- is one.
lastDepsHeader : List ManifestLine -> Option Int
lastDepsHeader ls = ls |> flatMap depsHeaderAt |> last

depsHeaderAt : ManifestLine -> List Int
depsHeaderAt (HeaderLine n section False _)
  | isDependenciesSection section = [n]
depsHeaderAt _ = []

-- The number of the first header of [ls] after line [h], if there is one.
nextHeaderAfter : Int -> List ManifestLine -> Option Int
nextHeaderAfter _ [] = None
nextHeaderAfter h ((HeaderLine n _ _ _) :: rest) =
  if n > h then Some n else nextHeaderAfter h rest
nextHeaderAfter h (_ :: rest) = nextHeaderAfter h rest

-- The line of the last dependency line of the section that opens at [h] and
-- ends before [stop] (`None`: it does not end), or [h] when the section has
-- none.
lastKeyLine : Int -> Option Int -> List DepLine -> Int
lastKeyLine h stop deps =
  deps |> filter (inSection h stop) |> map (d => d.dlLine) |> last |> optionOr h

-- Whether [d] lies after the header at [h] and before [stop], if there is one.
inSection : Int -> Option Int -> DepLine -> Bool
inSection h (Some s) d = d.dlLine > h && d.dlLine < s
inSection h None d = d.dlLine > h

-- [ls] with its 1-based line [n] replaced by [f] applied to that line.
mapLine : Int -> (String -> String) -> List String -> List String
mapLine n f ls = go 1 ls
  where
    go _ [] = []
    go i (l :: rest) = (if i == n then f l else l) :: go (i + 1) rest

-- [line] with the value token after its `=` written as `"value"`.  The token is
-- what `depValue` reads; the indentation, key, spacing and comment stay.
writeValue : String -> String -> String
writeValue value line = match valueParts line
  None => line
  Some (before, _, tail) => "\{before}\"\{value}\"\{tail}"

-- [line] cut into the text up to the value token, the token, and the text after
-- it, or `None` when it has no `=`.
valueParts : String -> Option (String, String, String)
valueParts line = do
  i <- stringIndexOf "=" line
  let rest = stringSlice (i + 1) (stringLength line) line
  let lead = stringSlice 0 (leadingBlanks rest) rest
  let after = stringSlice (stringLength lead) (stringLength rest) rest
  let token = valueToken after
  Some (
    "\{stringSlice 0 (i + 1) line}\{lead}",
    token,
    stringSlice (stringLength token) (stringLength after) after,
  )

-- The number of spaces and tabs at the start of [s].
leadingBlanks : String -> Int
leadingBlanks s = go 0
  where
    cs = Str.toChars s
    go i =
      if i < arrayLength cs && isSpace (arrayGetUnsafe i cs) then
        go (i + 1)
      else
        i

-- The value token at the start of [s], as `depValue` reads it: a double-quoted
-- string through its closing quote, or else the text up to a `#`, trimmed.
valueToken : String -> String
valueToken s
  | startsWith "\"" s = quotedToken s
  | otherwise = Str.trimAscii (beforeComment s)

quotedToken : String -> String
quotedToken s = match stringIndexOf "\"" (stringSlice 1 (stringLength s) s)
  Some j => stringSlice 0 (j + 2) s
  None => Str.trimAscii s

-- The line ending a new line takes: CRLF when the text has CRLF, else LF.
eolOf : String -> String
eolOf body = if Str.contains "\r\n" body then "\r\n" else "\n"

-- The carriage return a line joined by LF needs before its newline.
crOf : String -> String
crOf eol = if eol == "\r\n" then "\r" else ""

endsNl : String -> Bool
endsNl s = Str.endsWith "\n" s

-- The dependency name a key spells when it is `dependencies` or
-- `dependencies.<name>`, whatever its quotes and spaces: `dependencies` for
-- the first, which names no dependency.
depsKeyName : String -> Option String
depsKeyName key = do
  rest <- Str.stripPrefix "dependencies" (squeezed key)
  match rest
    "" => Some "dependencies"
    dotted => do
      name <- Str.stripPrefix "." dotted
      Some (if name == "" then "dependencies" else name)

-- [s] without its quotes and spaces, so that `"dependencies" . 'json5'` and
-- `dependencies.json5` are one key path.
squeezed : String -> String
squeezed s =
  s
    |> Str.toChars
    |> toList
    |> filter (c => c /= '"' && c /= '\'' && c /= ' ' && c /= '\t')
    |> Str.fromChars

-- Whether [code] holds a quote character: a header or key written quoted.
isQuoted : String -> Bool
isQuoted code = Str.contains "\"" code || Str.contains "'" code

-- The quote character a line starts with, when it opens with a quoted key.
leadingQuote : String -> Option String
leadingQuote text =
  let first = stringSlice 0 1 (Str.trimAscii text)
  if first == "\"" || first == "'" then Some first else None

-- The name of a refused `[dependencies]` line and why it is no dependency name,
-- if it is not.  The key is the one the reader reads from the line; for a line
-- whose key it cannot read, the text before the first `=`, without the quotes
-- that wrap it.
refusedName : String -> String -> (String, Option FormFault)
refusedName text code = match lineKey text
  Some k => (k, keyFault (leadingQuote text) k)
  None =>
    let raw = keyBeforeEq code
    let key = bareKey raw
    (key, keyFault (quoteOf raw) key)

-- The fault of a refused `[dependencies]` line: an opener is worded as one,
-- whatever its key, since its value runs onto the lines after it; any other
-- line by its key's fault when it has one, else by its value.
refusedFault : Option Opener -> Option FormFault -> FormFault
refusedFault (Some opens) _ = NotAString (Some opens)
refusedFault None fault = optionOr (NotAString None) fault

-- The key of a refused line: the reader's, else the text before its first `=`.
lineKeyOf : String -> String -> String
lineKeyOf text code = optionOrElse (_ => keyBeforeEq code) (lineKey text)

-- A key without the quotes of a TOML quoted key: the name a quoted key means.
bareKey : String -> String
bareKey k = match quoteOf k
  Some _ => stringSlice 1 (stringLength k - 1) k
  None => k

-- The quote character around [k], when it is a quoted key.
quoteOf : String -> Option String
quoteOf k =
  let n = stringLength k
  let first = stringSlice 0 1 k
  if n >= 2
    && (first == "\"" || first == "'")
    && stringSlice (n - 1) n k == first then
    Some first
  else
    None

-- What the dependency line of [key] holding [value] names, [quote] the quote
-- character the line wrote its key in, if any.  A value holding a control
-- character names nothing: the system reads a path up to its first NUL, and
-- a newline would print as a line of its own.  That fault comes before the
-- key's, since the key's wording (`QuotedName`) prints the value.
sourceOf : Option String -> String -> TomlValue -> DepSource
sourceOf quote key value = match (value, keyFault quote key)
  (TString s, fault) => match (controlIn s, fault, Str.stripPrefix "git+" s)
    (Some code, _, _) => BadSource (ControlChar code)
    (None, Some f, _) => BadSource f
    (None, None, None) => PathSource
    (None, None, Some rest) => gitSourceOf rest
  (_, Some f) => BadSource f
  (_, None) => BadSource (NotAString None)

-- Why [key], as the reader returns it, is no dependency name, if it is not:
-- it has a dot, is otherwise not a name (`isName`), or is a name written in
-- [quote].  A dependency name has one spelling, the bare one; a quoted key
-- that is no name is faulted for that, as an unquoted one is.
keyFault : Option String -> String -> Option FormFault
keyFault quote key
  | Str.contains "." key = Some DottedName
  | not (isName key) = Some NotAName
  | otherwise = map (q => QuotedName "\{q}\{key}\{q}") quote

-- Whether [key] can be a dependency name: a TOML bare key that is the first
-- segment of an import, so a letter or `_` and then letters, digits and `_`,
-- and not `_` alone.
export
isName : String -> Bool
isName key = match toList (Str.toChars key)
  first :: rest =>
    (Char.isAlphaAscii first || first == '_')
      && all (c => Char.isAlphaNumAscii c || c == '_') rest
      && key /= "_"
  [] => False

-- A git source from the text after `git+`: a URL, `#`, then a commit.  Only
-- `https://`, `ssh://` and `file://` reach `git`; another transport, such as
-- `ext::`, can run a command.  A branch, a tag or a shortened id is not a
-- commit: the commit names the content, and a full id cannot move.
gitSourceOf : String -> DepSource
gitSourceOf rest = match Str.lastIndexOf "#" rest
  Some i =>
    gitSourceAt
      (stringSlice 0 i rest)
      (stringSlice (i + 1) (stringLength rest) rest)
  None =>
    if allowedTransport rest then
      BadSource (NotACommit "")
    else
      BadSource (TransportNotAllowed rest)

gitSourceAt : String -> String -> DepSource
gitSourceAt url commit
  | not (allowedTransport url) = BadSource (TransportNotAllowed url)
  | not (isCommitId commit) = BadSource (NotACommit commit)
  | otherwise = GitSource url commit

export
allowedTransport : String -> Bool
allowedTransport url =
  any (s => startsWith s url) ["https://", "ssh://", "file://"]

-- Whether [s] is a full commit id: 40 lowercase hex digits, the form
-- `git rev-parse` prints, so that one commit has one spelling.
export
isCommitId : String -> Bool
isCommitId s =
  stringLength s == 40
    && all (c => isHexDigit c && not (Char.isUpperAscii c)) (Str.toChars s)

-- The directory a line names: a git source's cache entry when the package
-- cache [cache] is known, else the value joined onto [dir].
sourceDir : Option String -> String -> String -> DepSource -> String
sourceDir (Some cache) _ _ (GitSource url commit) =
  gitCacheEntry cache url commit
sourceDir _ dir written _ = joinPathL dir written

-- The cache entry of a commit of the repository at [url], under the package
-- cache [cache] (`packageCacheRoot`): `<cache>/<repo>/<commit>`.  `<repo>` is
-- the last segment of the URL's path, or the one before it when the last is
-- `.git` (the repository of a working copy), without a trailing `.git`, each
-- character outside `[A-Za-z0-9._-]` replaced by `_`, and `_` put before one
-- that is empty or all dots, so an entry never leaves the cache.  The commit
-- is the content's key; the URL only makes the entry readable.
export
gitCacheEntry : String -> String -> String -> String
gitCacheEntry cache url commit = "\{cache}/\{repoSegment url}/\{commit}"

repoSegment : String -> String
repoSegment url =
  let path = dropTrailingSlashes url
  let repo = optionOr path (Str.stripSuffix "/.git" path)
  let last = baseOf (dropTrailingSlashes repo)
  let name = optionOr last (Str.stripSuffix ".git" last)
  let safe = name |> Str.toChars |> toList |> map safeChar |> Str.fromChars
  if all (== '.') (Str.toChars safe) then "_\{safe}" else safe

dropTrailingSlashes : String -> String
dropTrailingSlashes s = match Str.stripSuffix "/" s
  Some shorter => dropTrailingSlashes shorter
  None => s

safeChar : Char -> Char
safeChar c =
  if Char.isAlphaNumAscii c || c == '.' || c == '_' || c == '-' then c else '_'

-- The package cache, `pkg` under the medaka cache directory, absolute; `None`
-- when no cache directory applies.  The one place a git source's directory is
-- found from, with `gitCacheEntry`.
export
packageCacheRoot : Unit -> <IO> Option String
packageCacheRoot _ = do
  root <- cacheRootOf
    (getEnv "MEDAKA_CACHE_DIR")
    (getEnv "XDG_CACHE_HOME")
    (getEnv "HOME")
  if startsWith "/" root then
    Some "\{root}/pkg"
  else
    Some "\{canonicalOrSelf "."}/\{root}/pkg"

-- A manifest line without its surrounding whitespace and its `#` comment.
codeOf : String -> String
codeOf line = line |> Str.trimAscii |> beforeComment |> Str.trimAscii

-- The text before the first `#`.
beforeComment : String -> String
beforeComment t = match stringIndexOf "#" t
  Some i => stringSlice 0 i t
  None => t

-- A dependency value: the text of a quoted string up to its closing quote, or
-- an unquoted value up to a comment.  Any `key = value` line of a manifest is
-- read this way, so a `#` after the closing quote is a comment, not part of it.
depValue : String -> String
depValue t =
  let raw = rawValAfterEq t
  let n = stringLength raw
  if startsWith "\"" raw then match stringIndexOf "\"" (stringSlice 1 n raw)
    Some i => stringSlice 1 (i + 1) raw
    None => unquote raw
  else
    Str.trimAscii (beforeComment raw)

-- Surrounding ASCII double quotes stripped from a trimmed value, if present.
unquote : String -> String
unquote s =
  let n = stringLength s
  if n >= 2 && stringSlice 0 1 s == "\"" && stringSlice (n - 1) n s == "\"" then
    stringSlice 1 (n - 1) s
  else
    s

-- The trimmed text before the first `=`; "" if there is no `=`.
keyBeforeEq : String -> String
keyBeforeEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice 0 i line)
  None => ""

-- The trimmed but still quoted text after the first `=`; "" if there is no `=`.
rawValAfterEq : String -> String
rawValAfterEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice (i + 1) (stringLength line) line)
  None => ""

-- A manifest path joined onto its manifest's directory [root].  An absolute
-- path is kept.  A `.` segment names no directory and is dropped, so a message
-- spells the joined path one way; `..` is left for the operating system to resolve.
-- `rule-stdlib-reimpl` matches on the declared signature alone, which
-- `path.joinPath` shares; that one appends an absolute [p] under [root].
export
joinPathL : String -> String -> String
-- lint-disable-next-line rule-stdlib-reimpl
joinPathL root p =
  if startsWith "/" p then
    p
  else
    let start = if root == "" then [] else [root]
    match start ++ filter (/= ".") (splitOnChar '/' p)
      [] => "."
      steps => joinWith "/" steps

-- ── faults ───────────────────────────────────────────────────────────────────

-- Whose top-level module or directory a dependency name is also the name of.
-- The root package's modules are, like the stdlib's, known by unprefixed ids,
-- so a name any package declares must not be one of theirs.
public export data ShadowOwner =
  | DeclaringPackage
  | RootPackage
  | StdlibPackage
  deriving (Eq, Debug)

-- Whether what a dependency name shadows is a `.mdk` file or a directory.
public export data ShadowKind =
  | ShadowModule
  | ShadowDirectory
  deriving (Eq, Debug)

-- A top-level module file or directory that a dependency name is also the name
-- of: `shOwner` says whose, `shKind` which of the two it is, `shPath` where it
-- is.
public export data Shadowed = Shadowed {
  shOwner : ShadowOwner,
  shKind : ShadowKind,
  shPath : String,
} deriving (Eq, Debug)

-- What makes a load's packages invalid.  `TwoRoots` carries two lines that
-- require one name at two directories; `ShadowingName` a line whose name is
-- also the module file or directory it carries; `MissingDirectory` a path line
-- whose directory does not exist; `NotADirectory` one that names a file, or a
-- git line whose cache entry is a file; `LinkedEntry` a git line whose cache
-- entry is reached through a symbolic link; `BadForm` a line that names nothing;
-- `NotFetched` a git line whose cache entry does not exist or is an empty
-- directory; `NoCacheDirectory` a git line when no cache directory
-- applies; `LeavesEntry` a path line of a package inside a cache entry (the
-- one carried) whose directory is outside it; `UnreadLine` a line the reader
-- refuses outside `[dependencies]`; `ManifestUnread manifest line reason` a
-- key of the manifest whose value its reader refuses (`driver.manifest_keys`),
-- at its line, or a manifest that exists and cannot be read, which has no line;
-- `KeyNotName line name` a line whose key is not the `[package] name` of the
-- package it names; `NamesNoPackage line unnamed` a line whose directory is not
-- a package a dependency can be, `unnamed` saying why; `NamesItself` a line
-- whose directory is the package that declares it.
public export data PackageError =
  | TwoRoots DepLine DepLine
  | ShadowingName DepLine Shadowed
  | MissingDirectory DepLine
  | NotADirectory DepLine
  | LinkedEntry DepLine
  | BadForm DepLine FormFault
  | NotFetched DepLine
  | NoCacheDirectory DepLine
  | LeavesEntry DepLine String
  | UnreadLine Unread
  | ManifestUnread String (Option Int) String
  | KeyNotName DepLine String
  | NamesNoPackage DepLine Unnamed
  | NamesItself DepLine
  deriving (Eq, Debug)

-- Why a directory a dependency line names is no package: it holds no
-- `medaka.toml`, its `medaka.toml` states no `[package] name` the reader reads,
-- or it is the stdlib, whose modules are imported by their own names.
public export data Unnamed =
  | NoManifest
  | NoName
  | TheStdlib
  deriving (Eq, Debug)

-- The (manifest, line) of each line [err] is at.
export
faultSites : PackageError -> List (String, Int)
faultSites (TwoRoots a b) = [siteOf a, siteOf b]
faultSites (ShadowingName l _) = [siteOf l]
faultSites (MissingDirectory l) = [siteOf l]
faultSites (NotADirectory l) = [siteOf l]
faultSites (LinkedEntry l) = [siteOf l]
faultSites (BadForm l _) = [siteOf l]
faultSites (NotFetched l) = [siteOf l]
faultSites (NoCacheDirectory l) = [siteOf l]
faultSites (LeavesEntry l _) = [siteOf l]
faultSites (UnreadLine u) = [(u.urManifest, u.urLine)]
faultSites (ManifestUnread manifest (Some n) _) = [(manifest, n)]
faultSites (ManifestUnread _ None _) = []
faultSites (KeyNotName l _) = [siteOf l]
faultSites (NamesNoPackage l _) = [siteOf l]
faultSites (NamesItself l) = [siteOf l]

-- The manifests [err] is in, one for each line it is at; a fault of a key or of
-- an unreadable manifest is in its manifest whether or not it has a line.
export
faultManifests : PackageError -> List String
faultManifests (ManifestUnread manifest _ _) = [manifest]
faultManifests err = map fst (faultSites err)

-- Whether what [err] says of its manifest depends on the root whose graph
-- judged it, so that a graph from another root reading the same manifest can
-- say otherwise.  A fault that does not is the manifest's alone.
export
rootDependent : PackageError -> Bool
-- the root's graph decides which packages require one name, and where
rootDependent (TwoRoots _ _) = True
rootDependent (ShadowingName _ what) = match what.shOwner
  DeclaringPackage => False
  -- the root package's top-level entries are searched
  RootPackage => True
  -- found only when the root package has no entry of that name
  StdlibPackage => True
-- a dependency's line the root names too is replaced, and not judged
rootDependent (MissingDirectory _) = True
-- replaced when the root names it too; a git line clashing in the root's graph is not judged
rootDependent (NotADirectory _) = True
rootDependent (LinkedEntry _) = True
-- a named line is replaced when the root names it too; one whose name is only guessed never is
rootDependent (BadForm l _) = not (guessesName l)
-- replaced when the root names it too; a git line clashing in the root's graph is not judged
rootDependent (NotFetched _) = True
-- a dependency's line the root names too is replaced, and not judged
rootDependent (NoCacheDirectory _) = True
-- a dependency's line the root names too is replaced, and not judged
rootDependent (LeavesEntry _ _) = True
rootDependent (UnreadLine _) = False
rootDependent (ManifestUnread _ _ _) = False
-- a dependency's line the root names too is replaced, and not judged
rootDependent (KeyNotName _ _) = True
-- a dependency's line the root names too is replaced, and not judged
rootDependent (NamesNoPackage _ _) = True
-- a dependency's line the root names too is replaced, and not judged
rootDependent (NamesItself _) = True

siteOf : DepLine -> (String, Int)
siteOf l = (l.dlManifest, l.dlLine)

-- ── what the disk says ───────────────────────────────────────────────────────

-- What is at a line's directory.  `ALink` is a git line's alone: a cache entry
-- under a symbolic link is another directory's files, and is not read.
data OnDisk = Absent | AFile | ALink | ADirectory deriving (Eq, Debug)

-- One dependency line, with its directory's identity, whether the graph can
-- place it, what is there, and the module or directory its name shadows.  The
-- identity of a path line is its directory's canonical spelling; that of a git
-- line its cache entry under the canonical package cache, whether or not the
-- entry exists.  A line is placed when it has an identity: a path line whose
-- directory exists, or a git line when the package cache is known.  A line
-- that names nothing is never placed, and nothing is read at its directory.
data LineFact = LineFact {
  lfLine : DepLine,
  lfCanon : String,
  lfPlaced : Bool,
  lfOnDisk : OnDisk,
  lfShadows : Option Shadowed,
} deriving (Eq, Debug)

-- Everything the graph is decided from.  `fCanon` holds the canonical spelling
-- of each load root; `fCachePkg` the canonical package cache, when one applies;
-- `fPackages` holds the dependency lines, in manifest order, of every package
-- any line names, keyed by its identity, the entry's package under
-- `fRootCanon`; `fUnread` the lines of each of their manifests that the reader
-- refuses outside `[dependencies]`, keyed alike; `fKeyFaults` the faults of
-- the keys each manifest states (`ManifestUnread`), in line order, or the one
-- fault of a manifest that cannot be read; `fDirs` the directory each was
-- read from, spelled as its manifest's faults spell it; `fHeld` the packages
-- whose directory holds a manifest (read, whether or not it could be);
-- `fRootOnly` the faults of the keys the entry's manifest alone is judged for;
-- `fNames` the `[package] name` each package states, keyed alike; `fUnnamed`
-- each package whose directory holds no manifest, or whose manifest was read
-- and states no `[package] name`, keyed alike.
data Facts = Facts {
  fRoots : List String,
  fStdlib : Option String,
  fCanon : OrdMap String,
  fRootCanon : String,
  fCachePkg : Option String,
  fPackages : OrdMap (List LineFact),
  fUnread : OrdMap (List Unread),
  fKeyFaults : OrdMap (List PackageError),
  fDirs : OrdMap String,
  fHeld : OrdMap Unit,
  fRootOnly : List PackageError,
  fNames : OrdMap String,
  fUnnamed : OrdMap Unnamed,
}

readFacts : (String -> <IO> Option String) ->
  String ->
  List String ->
  <IO> Facts
readFacts findRoot entry roots =
  let stdlib = lastRoot roots
  let entryDir = dirOf entry
  let rootDir = optionOr entryDir (findRoot entryDir)
  let rootCanon = canonicalOrSelf rootDir
  let cachePkg = map canonicalOrSelf (packageCacheRoot ())
  let read = readPackages cachePkg rootDir rootCanon stdlib
  Facts {
    fRoots = roots,
    fStdlib = stdlib,
    fCanon = omFromPairs (map (r => (r, canonicalOrSelf r)) roots) omEmpty,
    fRootCanon = rootCanon,
    fCachePkg = cachePkg,
    fPackages = read.rpLines,
    fUnread = read.rpUnread,
    fKeyFaults = read.rpKeyFaults,
    fDirs = read.rpDirs,
    fHeld = read.rpHeld,
    fRootOnly = read.rpRootOnly,
    fNames = read.rpNames,
    fUnnamed = read.rpUnnamed,
  }

-- The stdlib is the last root of a load; every caller orders its roots so.  A
-- single root is both the stdlib and the entry's package.
lastRoot : List String -> Option String
lastRoot roots = match reverseL roots
  r :: _ => Some r
  [] => None

-- What `readPackages` read, each map keyed by a package's identity: its
-- dependency lines, the lines of its manifest the reader refuses outside
-- `[dependencies]`, the faults of its manifest's keys, and the directory it
-- was read from, the packages whose directory holds a manifest, the faults
-- of the keys only the root package's manifest is judged for, the name each
-- package states, and why each package that states none has none.
data ReadPackages = ReadPackages {
  rpLines : OrdMap (List LineFact),
  rpUnread : OrdMap (List Unread),
  rpKeyFaults : OrdMap (List PackageError),
  rpDirs : OrdMap String,
  rpHeld : OrdMap Unit,
  rpRootOnly : List PackageError,
  rpNames : OrdMap String,
  rpUnnamed : OrdMap Unnamed,
}

-- Every package reachable through any line from the root package's directory
-- [rootDir] (canonically [rootCanon]), each read once, at the spelling it was
-- first reached by.  The root package's manifest is also judged for the keys
-- read from the entry project's alone.  [cachePkg] is the canonical package
-- cache.
readPackages : Option String ->
  String ->
  String ->
  Option String ->
  <IO> ReadPackages
readPackages cachePkg rootDir rootCanon stdlib = go [(rootCanon, rootDir)] noneRead
  where
    noneRead = ReadPackages {
      rpLines = omEmpty,
      rpUnread = omEmpty,
      rpKeyFaults = omEmpty,
      rpDirs = omEmpty,
      rpHeld = omEmpty,
      rpRootOnly = [],
      rpNames = omEmpty,
      rpUnnamed = omEmpty,
    }
    go [] acc = acc
    go ((c, dir) :: rest) acc =
      if omHasKey c acc.rpLines then
        go rest acc
      else
        let read = readPackage (c == rootCanon) dir
        let (deps, unreads) = partitionSaid read.prSaid
        let roots = canonicalSet (map (l => l.dlRoot) deps ++ toList stdlib)
        let lines = map (lineFact cachePkg dir rootDir stdlib roots) deps
        go (lineTargets lines ++ rest) ReadPackages {
          rpLines = omInsert c lines acc.rpLines,
          rpUnread = omInsert c unreads acc.rpUnread,
          rpKeyFaults = omInsert c read.prKeyFaults acc.rpKeyFaults,
          rpDirs = omInsert c dir acc.rpDirs,
          rpHeld = if read.prHeld then omInsert c () acc.rpHeld else acc.rpHeld,
          rpRootOnly = acc.rpRootOnly ++ read.prRootOnly,
          rpNames = match read.prName
            Some n => omInsert c n acc.rpNames
            None => acc.rpNames,
          rpUnnamed = match read.prUnnamed
            Some why => omInsert c why acc.rpUnnamed
            None => acc.rpUnnamed,
        }

-- What one manifest says: its dependency lines, the faults of the keys it
-- states, those of them that only the root package's manifest is judged for,
-- whether the directory holds a manifest at all, and the `[package] name` it
-- states, when the reader takes it, and why it states none when it does not
-- (`prUnnamed`: no manifest, or a manifest the reader read that has no
-- `[package] name`; an unreadable manifest, or a `name` of another type, is a
-- fault of its own and has no reason here).
data PackageRead = PackageRead {
  prSaid : List Said,
  prKeyFaults : List PackageError,
  prRootOnly : List PackageError,
  prHeld : Bool,
  prName : Option String,
  prUnnamed : Option Unnamed,
}

-- What the lines of `<dir>/medaka.toml` say, git sources placed under the
-- package cache, and the faults of the keys [isRoot] says are read in them;
-- nothing when there is no manifest, and one fault with no line when it exists
-- and cannot be read.
readPackage : Bool -> String -> <IO> PackageRead
readPackage isRoot dir =
  let manifest = manifestPath dir
  let faultOfKey = f => ManifestUnread manifest f.kfLine f.kfReason
  match tryReadManifestAt dir
    Ok (Some ls) =>
      let shared = packageKeyFaults ls
      let judged = if isRoot then rootKeyFaults ls else shared
      PackageRead {
        prSaid = scanDeps (packageCacheRoot ()) dir ls,
        prKeyFaults = map faultOfKey judged,
        prRootOnly = map faultOfKey (filter (f => not (elem f shared)) judged),
        prHeld = True,
        prName = resultOr None (packageNameOf ls),
        prUnnamed = match packageNameOf ls
          Ok None => Some NoName
          _ => None,
      }
    Ok None => PackageRead {
      prSaid = [],
      prKeyFaults = [],
      prRootOnly = [],
      prHeld = False,
      prName = None,
      prUnnamed = Some NoManifest,
    }
    Err why => PackageRead {
      prSaid = [],
      prKeyFaults = [
        ManifestUnread
          manifest
          None
          "cannot read the manifest: \{hostTextAt manifest why}",
      ],
      prRootOnly = [],
      prHeld = True,
      prName = None,
      prUnnamed = None,
    }

-- The canonical spellings of [dirs], as a set.
canonicalSet : List String -> <IO> OrdMap Unit
canonicalSet dirs = omFromNames (map canonicalOrSelf dirs) omEmpty

-- [roots] are the canonical package roots a top-level directory of the
-- declaring package may be (`shadowedBy`).
lineFact : Option String ->
  String ->
  String ->
  Option String ->
  OrdMap Unit ->
  DepLine ->
  <IO> LineFact
lineFact cachePkg dir rootDir stdlib roots l =
  let shadows =
    if guessesName l then None else shadowedBy roots dir rootDir stdlib l.dlName
  match (l.dlSource, cachePkg)
    (BadSource _, _) => unplaced l shadows
    (GitSource _ _, None) => unplaced l shadows
    (GitSource url commit, Some pkg) =>
      let entry = gitCacheEntry pkg url commit
      LineFact {
        lfLine = l,
        lfCanon = entry,
        lfPlaced = True,
        lfOnDisk = match entryOnDisk l.dlRoot
          ADirectory if canonicalOrSelf l.dlRoot /= entry => ALink
          other => other,
        lfShadows = shadows,
      }
    (PathSource, _) =>
      let onDisk = onDiskAt l.dlRoot
      LineFact {
        lfLine = l,
        lfCanon = canonicalOrSelf l.dlRoot,
        lfPlaced = onDisk == ADirectory,
        lfOnDisk = onDisk,
        lfShadows = shadows,
      }

-- Whether a line's name is no name its author wrote: an empty key, or the
-- whole of a line with no `=`.  Such a line is judged by its form alone, as
-- nothing it says can shadow or be replaced.
guessesName : DepLine -> Bool
guessesName l = l.dlName == "" || l.dlSource == BadSource NoEquals

unplaced : DepLine -> Option Shadowed -> LineFact
unplaced l shadows = LineFact {
  lfLine = l,
  lfCanon = l.dlRoot,
  lfPlaced = False,
  lfOnDisk = Absent,
  lfShadows = shadows,
}

onDiskAt : String -> <IO> OnDisk
onDiskAt path = match statFile path
  Ok (_, True, _, _) => ADirectory
  Ok _ => AFile
  Err _ => Absent

-- What is at a git line's cache entry.  An entry holds a commit's tree, so an
-- empty directory there holds no commit: it counts as absent, and a fetch
-- fills it.
entryOnDisk : String -> <IO> OnDisk
entryOnDisk path = match onDiskAt path
  ADirectory => match listDir path
    Ok [] => Absent
    _ => ADirectory
  other => other

-- Whether the cache entry at [path] is fetched, as the graph judges it.
export
entryFetched : String -> <IO> Bool
entryFetched path = entryOnDisk path == ADirectory

-- Whether [lf]'s directory exists, so that its package can be read.
present : LineFact -> Bool
present lf = lf.lfOnDisk == ADirectory

lineTargets : List LineFact -> List (String, String)
lineTargets lines =
  map (lf => (lf.lfCanon, lf.lfLine.dlRoot)) (filter present lines)

-- The top-level module or directory named [name] in the declaring package's
-- directory [dir], else in the root package's directory [rootDir], else in the
-- stdlib.  A directory of the declaring or the root package that is a package
-- root (`packageRootAt` over [roots]) is another package, not one of theirs,
-- so an import cannot reach it by its name and it shadows nothing.
export
shadowedBy : OrdMap Unit ->
  String ->
  String ->
  Option String ->
  String ->
  <IO> Option Shadowed
shadowedBy roots dir rootDir stdlib name =
  firstEntry
    roots
    name
    ([(DeclaringPackage, dir), (RootPackage, rootDir)]
      ++ map (s => (StdlibPackage, s)) (toList stdlib))

-- The first of the (owner, directory) pairs whose directory has a top-level
-- entry [name]; a directory of "" has none.  A `match` and not `orElse`: each
-- later directory is read from the disk only when the earlier ones have no
-- such entry, and `orElse` would read them all.
firstEntry : OrdMap Unit ->
  String ->
  List (ShadowOwner, String) ->
  <IO> Option Shadowed
firstEntry roots name owners = go owners
  where
    go [] = None
    go ((owner, dir) :: rest) =
      let found = if dir == "" then None else topLevelEntry roots owner dir name
      match found
        Some p => Some p
        None => go rest

topLevelEntry : OrdMap Unit ->
  ShadowOwner ->
  String ->
  String ->
  <IO> Option Shadowed
topLevelEntry roots owner dir name =
  let file = "\{dir}/\{name}.mdk"
  let sub = "\{dir}/\{name}"
  if fileExists file then
    Some Shadowed { shOwner = owner, shKind = ShadowModule, shPath = file }
  else match listDir sub
    Ok _ =>
      if owner /= StdlibPackage
        && packageRootAt roots sub (canonicalOrSelf sub) then
        None
      else
        Some Shadowed {
          shOwner = owner,
          shKind = ShadowDirectory,
          shPath = sub,
        }
    Err _ => None

-- Whether the directory [dir], canonically [c], is a package root: one of the
-- canonical [roots] a load names (a dependency's root, the stdlib's), or a
-- directory holding a `medaka.toml`.
packageRootAt : OrdMap Unit -> String -> String -> <IO> Bool
packageRootAt roots dir c = omHasKey c roots || manifestThere dir

-- ── the graph ────────────────────────────────────────────────────────────────

-- The packages of one load.  `pgEntryCanon` is the set of the entry package's
-- canonical roots; `pgPackages` maps each other package's canonical directory to
-- its declared names; `pgCanon` the canonical spelling of every root the graph
-- hands out; `pgPackageRoots` the canonical roots of every package of the load
-- but the entry's: each dependency's and the stdlib's; `pgRootCanon` the
-- canonical directory of the root package; `pgDirs` the directory of each
-- package, in reach order, as its manifest's faults spell it; `pgNames` the
-- `[package] name` each package states, by its canonical directory.
export data PackageGraph = PackageGraph {
  pgRoots : List String,
  pgRootCanon : String,
  pgStdlib : Option String,
  pgStdlibCanon : Option String,
  pgEntryCanon : OrdMap Unit,
  pgPackageRoots : OrdMap Unit,
  pgEntryNames : OrdMap String,
  pgPackages : OrdMap (OrdMap String),
  pgCanon : OrdMap String,
  pgRootNames : OrdMap String,
  pgDeclarers : OrdMap DepLine,
  pgOverrides : List (DepLine, DepLine),
  pgDirs : List String,
  pgNames : OrdMap String,
  -- The real paths the load of this graph has found (`support.path.RealPaths`).
  pgReal : RealPaths,
}

-- The real paths the load of [g] asks through.
export
realPathsOf : PackageGraph -> RealPaths
realPathsOf g = g.pgReal

-- What a graph's judgement read, whether or not it found a fault: `grManifests`
-- the manifests it read, the root package's first and then in reach order,
-- spelled as its faults spell them (one that cannot be read is among them, a
-- package directory without a manifest is not), and `grRootFaults` the faults
-- of the keys the entry project's manifest alone is judged for.
public export data GraphReading = GraphReading {
  grManifests : List String,
  grRootFaults : List PackageError,
} deriving (Eq, Debug)

-- The packages of the load of [entry] over [roots] (the stdlib root last), or
-- every fault in them.
export
packageGraphOf : String ->
  List String ->
  <IO> Result (List PackageError) PackageGraph
packageGraphOf entry roots = snd (judgePackageGraph entry roots)

-- `packageGraphOf` beside what the judgement read, on either outcome.
judgePackageGraph : String ->
  List String ->
  <IO> (GraphReading, Result (List PackageError) PackageGraph)
judgePackageGraph entry roots = judgePackageGraphBy findManifestDir entry roots

-- `judgePackageGraph` finding the project root of the entry's directory with
-- [findRoot], for a caller that has already walked to it.
export
judgePackageGraphBy : (String -> <IO> Option String) ->
  String ->
  List String ->
  <IO> (GraphReading, Result (List PackageError) PackageGraph)
judgePackageGraphBy findRoot entry roots =
  decide (readFacts findRoot entry roots)

decide : Facts -> (GraphReading, Result (List PackageError) PackageGraph)
decide facts =
  let choice = rootChoice facts
  let order = reachOrder facts choice
  let byName = requirements facts choice order
  let lineErrs = lineErrors facts choice order (conflicted byName)
  let twoRoots = twoRootErrors byName
  let verdict = match lineErrs ++ twoRoots
    [] => Ok (graphOf facts choice order)
    errs => Err errs
  (readingOf facts order, verdict)

-- The manifests of the packages of [order] whose directory holds one, and the
-- root-only faults.  A held package has its directory in `fDirs`, both written
-- under one key; a package without one would list no manifest.
readingOf : Facts -> List String -> GraphReading
readingOf facts order = GraphReading {
  grManifests =
    filterMap
      (c =>
        if omHasKey c facts.fHeld then
          map manifestPath (omLookup c facts.fDirs)
        else
          None)
      order,
  grRootFaults = facts.fRootOnly,
}

-- The entry manifest's line for each name it declares; the first line wins.
rootChoice : Facts -> OrdMap LineFact
rootChoice facts =
  omFromFirst
    (map (lf => (lf.lfLine.dlName, lf)) (linesOf facts facts.fRootCanon))

-- The map of [pairs] in which the first pair of a key wins.  `omFromPairs` lets
-- the last win, so the pairs go in reversed.
omFromFirst : List (String, a) -> OrdMap a
omFromFirst pairs = omFromPairs (reverseL pairs) omEmpty

linesOf : Facts -> String -> List LineFact
linesOf facts c = optionOr [] (omLookup c facts.fPackages)

-- The line that decides where [lf] of package [c] points: the entry manifest's
-- line for the same name, when there is one and [c] is not the entry package.
effectiveLine : Facts -> OrdMap LineFact -> String -> LineFact -> LineFact
effectiveLine facts choice c lf =
  if c == facts.fRootCanon then
    lf
  else
    optionOr lf (omLookup lf.lfLine.dlName choice)

-- The packages reachable through effective lines, nearest the entry's package
-- first, each distance in canonical order.  The order depends only on the
-- edges, never on the order lines or packages were read in.
reachOrder : Facts -> OrdMap LineFact -> List String
reachOrder facts choice = go (omFromNames [root] omEmpty) [root]
  where
    root = facts.fRootCanon
    -- [frontier] is one distance, [seen] every package of it and nearer.
    go _ [] = []
    go seen frontier =
      let next =
        newTargets seen (sortUniqS (flatMap (childrenOf facts choice) frontier))
      frontier ++ go (omFromNames next seen) next

childrenOf : Facts -> OrdMap LineFact -> String -> List String
childrenOf facts choice c =
  linesOf facts c
    |> map (effectiveLine facts choice c)
    |> filter present
    |> map (lf => lf.lfCanon)

newTargets : OrdMap Unit -> List String -> List String
newTargets seen cs = filter (c => not (omHasKey c seen)) cs

-- Whether [lf] of package [c] was replaced by the entry manifest's line.
replaced : Facts -> OrdMap LineFact -> String -> LineFact -> Bool
replaced facts choice c lf =
  c /= facts.fRootCanon
    && not (guessesName lf.lfLine)
    && omHasKey lf.lfLine.dlName choice

-- The faults of single lines, package by package in reach order and each
-- package's in line order: its refused lines, its keys' faults and its
-- dependency lines' faults.  A line the entry manifest replaced is not judged;
-- [clashing] holds the names a two-roots fault reports, whose git lines get no
-- not-fetched fault.
lineErrors : Facts ->
  OrdMap LineFact ->
  List String ->
  OrdMap Unit ->
  List PackageError
lineErrors facts choice order clashing =
  flatMap
    (c =>
      inLineOrder
        (sortOn
          fst
          (map
              (u => (u.urLine, [UnreadLine u]))
              (optionOr [] (omLookup c facts.fUnread))
            ++ map
              (e => (optionOr 0 (faultLine e), [e]))
              (optionOr [] (omLookup c facts.fKeyFaults))))
        (map
          (lf => (lf.lfLine.dlLine, lineFaults facts choice clashing c lf))
          (linesOf facts c)))
    order

-- The line [err] is at in its manifest, none when it is at none.
faultLine : PackageError -> Option Int
faultLine err = match faultSites err
  (_, n) :: _ => Some n
  [] => None

-- The faults of two lists each in line order, merged in line order.
inLineOrder : List (Int, List PackageError) ->
  List (Int, List PackageError) ->
  List PackageError
inLineOrder [] ys = flatMap snd ys
inLineOrder xs [] = flatMap snd xs
inLineOrder ((n, x) :: xs) ((m, y) :: ys) =
  if n <= m then
    x ++ inLineOrder xs ((m, y) :: ys)
  else
    y ++ inLineOrder ((n, x) :: xs) ys

lineFaults : Facts ->
  OrdMap LineFact ->
  OrdMap Unit ->
  String ->
  LineFact ->
  List PackageError
lineFaults facts choice clashing c lf =
  let shadow = match lf.lfShadows
    Some what => [ShadowingName lf.lfLine what]
    None => []
  if replaced facts choice c lf then
    shadow
  else
    let own = sourceFaults facts clashing c lf
    if any isNamingFault own then own else shadow ++ own

isNamingFault : PackageError -> Bool
isNamingFault (KeyNotName _ _) = True
isNamingFault (NamesNoPackage _ _) = True
isNamingFault (NamesItself _) = True
isNamingFault _ = False

sourceFaults : Facts -> OrdMap Unit -> String -> LineFact -> List PackageError
sourceFaults facts clashing c lf =
  let l = lf.lfLine
  match l.dlSource
    BadSource why => [BadForm l why]
    GitSource _ _ =>
      if not lf.lfPlaced then
        [NoCacheDirectory l]
      else if present lf then
        namingFault facts clashing c lf
      else if omHasKey l.dlName clashing then
        []
      else if lf.lfOnDisk == AFile then
        [NotADirectory l]
      else if lf.lfOnDisk == ALink then
        [LinkedEntry l]
      else
        [NotFetched l]
    PathSource => match entryLeft facts c lf
      Some entry => [LeavesEntry l entry]
      None => match lf.lfOnDisk
        ADirectory => namingFault facts clashing c lf
        AFile => [NotADirectory l]
        ALink => [LinkedEntry l]
        Absent => [MissingDirectory l]

-- The fault of the line [lf] of the package [c] whose directory is no package a
-- dependency can be ([c] itself, the stdlib, a directory with no manifest, a
-- manifest with no `[package] name`), or whose key is not the `[package] name` of
-- the package it names.  A name two directories require is the two-roots fault's.
-- A manifest with refused lines is faulted for them alone, and a manifest the
-- reader cannot read, or whose `name` is of another type, has a fault of its own.
namingFault : Facts -> OrdMap Unit -> String -> LineFact -> List PackageError
namingFault facts clashing c lf
  | omHasKey lf.lfLine.dlName clashing = []
  | lf.lfCanon == c = [NamesItself lf.lfLine]
  | isStdlibDir facts lf.lfCanon = [NamesNoPackage lf.lfLine TheStdlib]
  | otherwise = match omLookup lf.lfCanon facts.fNames
    Some name =>
      if name /= lf.lfLine.dlName then [KeyNotName lf.lfLine name] else []
    None => match omLookup lf.lfCanon facts.fUnnamed
      Some NoName =>
        if hasUnread facts lf.lfCanon then
          []
        else
          [NamesNoPackage lf.lfLine NoName]
      Some why => [NamesNoPackage lf.lfLine why]
      None => []

-- Whether the canonical directory [c] is the stdlib's or lies inside it.
isStdlibDir : Facts -> String -> Bool
isStdlibDir facts c = match facts.fStdlib
  Some s =>
    let root = optionOr s (omLookup s facts.fCanon)
    c == root || startsWith "\{root}/" c
  None => False

-- Whether the manifest of the package [c] has a line the reader refuses.
hasUnread : Facts -> String -> Bool
hasUnread facts c = not (isEmpty (optionOr [] (omLookup c facts.fUnread)))

-- The cache entry holding the package [c], when [lf], one of its path lines,
-- names a directory outside that entry.  Judged by where the package lies, not
-- by the line that reached it, so a package named by a plain path into the
-- cache is held to its entry too.
entryLeft : Facts -> String -> LineFact -> Option String
entryLeft facts c lf = do
  entry <- entryHolding facts.fCachePkg c
  if lf.lfCanon == entry || startsWith "\{entry}/" lf.lfCanon then
    None
  else
    Some entry

-- The cache entry `<cachePkg>/<repo>/<commit>` that the canonical directory
-- [c] is or lies in.
entryHolding : Option String -> String -> Option String
entryHolding None _ = None
entryHolding (Some pkg) c = do
  rest <- Str.stripPrefix "\{pkg}/" c
  match Str.split "/" rest
    repo :: commit :: _ =>
      if repo == "" || commit == "" then
        None
      else
        Some "\{pkg}/\{repo}/\{commit}"
    _ => None

-- The names required at two or more directories.
conflicted : OrdMap (OrdMap LineFact) -> OrdMap Unit
conflicted byName =
  omFromNames
    (filter
      (n => length (omKeys (optionOr omEmpty (omLookup n byName))) > 1)
      (omKeys byName))
    omEmpty

-- One fault per name and per directory beyond the first that the name is
-- required at.  The first directory is the least in canonical order, and each
-- directory is represented by its first requiring line in reach order.
twoRootErrors : OrdMap (OrdMap LineFact) -> List PackageError
twoRootErrors byName =
  flatMap (n => namedTwoRoots (omLookup n byName)) (omKeys byName)

namedTwoRoots : Option (OrdMap LineFact) -> List PackageError
namedTwoRoots None = []
namedTwoRoots (Some byRoot) = match map (r => omLookup r byRoot) (omKeys byRoot)
  (Some first) :: rest => flatMap (twoRootsWith first) rest
  _ => []

twoRootsWith : LineFact -> Option LineFact -> List PackageError
twoRootsWith first (Some other) = [TwoRoots first.lfLine other.lfLine]
twoRootsWith _ None = []

-- name -> identity -> its first requiring line, over the lines that were not
-- replaced and are placed: a git line counts whether or not it is fetched, so
-- one name at two commits is rejected before either is.
requirements : Facts ->
  OrdMap LineFact ->
  List String ->
  OrdMap (OrdMap LineFact)
requirements facts choice order =
  fold
    (acc lf => addRequirement lf acc)
    omEmpty
    (flatMap (standing facts choice) order)

standing : Facts -> OrdMap LineFact -> String -> List LineFact
standing facts choice c =
  filter
    (lf => lf.lfPlaced && not (replaced facts choice c lf))
    (linesOf facts c)

addRequirement : LineFact ->
  OrdMap (OrdMap LineFact) ->
  OrdMap (OrdMap LineFact)
addRequirement lf acc =
  let name = lf.lfLine.dlName
  let byRoot = optionOr omEmpty (omLookup name acc)
  if omHasKey lf.lfCanon byRoot then
    acc
  else
    omInsert name (omInsert lf.lfCanon lf byRoot) acc

graphOf : Facts -> OrdMap LineFact -> List String -> PackageGraph
graphOf facts choice order =
  let others = filter (/= facts.fRootCanon) order
  let effective =
    flatMap (c => map (effectiveLine facts choice c) (linesOf facts c)) order
  let stdlibCanon =
    map (s => optionOr s (omLookup s facts.fCanon)) facts.fStdlib
  PackageGraph {
    pgRoots = facts.fRoots,
    pgRootCanon = facts.fRootCanon,
    pgStdlib = facts.fStdlib,
    pgStdlibCanon = stdlibCanon,
    pgPackageRoots = omFromNames (others ++ toList stdlibCanon) omEmpty,
    pgEntryCanon =
      omFromNames
        (map
          (r => optionOr r (omLookup r facts.fCanon))
          (entryRoots facts.fRoots))
        omEmpty,
    pgEntryNames = namesOf (linesOf facts facts.fRootCanon),
    pgPackages = packageNames facts choice others,
    pgCanon =
      omFromPairs
        (map (lf => (lf.lfLine.dlRoot, lf.lfCanon)) effective)
        facts.fCanon,
    pgRootNames =
      omFromFirst (map (lf => (lf.lfCanon, lf.lfLine.dlName)) effective),
    pgDeclarers =
      flatMap (linesOf facts) order
        |> map (lf => (lf.lfLine.dlName, lf.lfLine))
        |> omFromFirst,
    pgOverrides = overrides facts choice others,
    pgDirs = map (c => optionOr c (omLookup c facts.fDirs)) order,
    pgNames = facts.fNames,
    pgReal = newRealPaths (),
  }

-- The roots of the entry's package: every root but the stdlib, or the one root.
entryRoots : List String -> List String
entryRoots roots = match reverseL roots
  _ :: rest@(_ :: _) => reverseL rest
  _ => roots

-- A package's declared names, each to the directory its effective line names.
namesOf : List LineFact -> OrdMap String
namesOf lines =
  omFromFirst (map (lf => (lf.lfLine.dlName, lf.lfLine.dlRoot)) lines)

packageNames : Facts -> OrdMap LineFact -> List String -> OrdMap (OrdMap String)
packageNames facts choice cs =
  fold
    (acc c =>
      omInsert
        c
        (namesOf (map (effectiveLine facts choice c) (linesOf facts c)))
        acc)
    omEmpty
    cs

overrides : Facts -> OrdMap LineFact -> List String -> List (DepLine, DepLine)
overrides facts choice others =
  flatMap (c => flatMap (overrideOf facts choice c) (linesOf facts c)) others

overrideOf : Facts ->
  OrdMap LineFact ->
  String ->
  LineFact ->
  List (DepLine, DepLine)
overrideOf facts choice c lf = match omLookup lf.lfLine.dlName choice
  Some chosen =>
    if c /= facts.fRootCanon
      && (chosen.lfCanon /= lf.lfCanon || not (present lf)) then
      [(lf.lfLine, chosen.lfLine)]
    else
      []
  None => []

-- The dependency name a package directory is known by in this load: the name
-- nearest the entry's manifest, and the first of a manifest's names for it.
export
rootName : PackageGraph -> String -> Option String
rootName g root = omLookup (canonOf g root) g.pgRootNames

-- The canonical directory of the root package, whose top-level names an import
-- of any package of the load may mean (`shadowedBy`).
export
rootPackageDir : PackageGraph -> String
rootPackageDir g = g.pgRootCanon

-- The directory of each package of [g]: the root package's, then every other
-- in reach order, each spelled as the faults of its manifest spell it.
export
graphPackages : PackageGraph -> List String
graphPackages g = g.pgDirs

-- The requirements the entry manifest replaced: each package's line, then the
-- entry manifest's line that holds instead.
export
rootOverrides : PackageGraph -> List (DepLine, DepLine)
rootOverrides g = g.pgOverrides

-- Whether [root], the root a module was found under, is a dependency's: a
-- package of the load other than the entry's.  The entry's package may itself
-- be named by a manifest (a dependency cycle), and is still not one.
export
inDependency : PackageGraph -> String -> Bool
inDependency g root =
  let c = canonOf g root
  not (omHasKey c g.pgEntryCanon) && omHasKey c g.pgPackages

canonOf : PackageGraph -> String -> String
canonOf g root = optionOr root (omLookup root g.pgCanon)

-- ── contexts and resolution ──────────────────────────────────────────────────

-- What one package's modules may import: its search roots, the stdlib last,
-- and its declared names, each to its directory.  `pcDeclarers` names, for
-- each dependency name of the load, a line that declares it.  `pcEntry` holds
-- the canonical roots of the entry's package and `pcBounds` those of the
-- load's other packages, which bound every package's files (`boundaryBelow`).
-- `pcCanon` maps a root as the load spells it to its canonical directory, so
-- that judging an import canonicalizes the file and not its root again.
-- `pcOwn` is the package's own name, when its manifest states one, and its
-- directory: a name its modules do not import each other by.
export data PackageCtx = PackageCtx {
  pcRoots : List String,
  pcNames : OrdMap String,
  pcDeclarers : OrdMap DepLine,
  pcEntry : OrdMap Unit,
  pcBounds : OrdMap Unit,
  pcCanon : OrdMap String,
  pcOwn : Option (String, String),
  pcReal : RealPaths,
}

-- The context of the package that owns [root], the root a module was found
-- under.  The entry's package searches [root] first, then the load's roots in
-- their order: a module's own imports resolve against its own root first, so
-- a user file named `list.mdk` beside the entry cannot stand in for the
-- stdlib's `list` inside the stdlib, and the load's order, stdlib last, is
-- kept behind it.  The stdlib's modules see the stdlib alone; a dependency's
-- see its own directory, then the stdlib.
export
contextOf : PackageGraph -> String -> PackageCtx
contextOf g root =
  let c = canonOf g root
  let entryCtx = PackageCtx {
    pcRoots = g.pgRoots,
    pcNames = g.pgEntryNames,
    pcDeclarers = g.pgDeclarers,
    pcEntry = g.pgEntryCanon,
    pcBounds = g.pgPackageRoots,
    pcCanon = g.pgCanon,
    pcOwn =
      map (n => (n, rootPackageSpelled g)) (omLookup g.pgRootCanon g.pgNames),
    pcReal = g.pgReal,
  }
  if omHasKey c g.pgEntryCanon then
    { entryCtx | pcRoots = ownRootFirst root g.pgRoots }
  else if Some c == g.pgStdlibCanon then
    { entryCtx |
      pcRoots = ownRootFirst root (toList g.pgStdlib),
      pcNames = omEmpty,
      pcOwn = None,
    }
  else match omLookup c g.pgPackages
    Some names => { entryCtx |
      pcRoots = ownRootFirst root (toList g.pgStdlib),
      pcNames = names,
      pcOwn = map (n => (n, root)) (omLookup c g.pgNames),
    }
    None => entryCtx

-- The directory of the root package as the load's roots spell it, else its
-- canonical one.
rootPackageSpelled : PackageGraph -> String
rootPackageSpelled g =
  optionOr g.pgRootCanon (find (r => canonOf g r == g.pgRootCanon) g.pgRoots)

-- The names [ctx]'s package declares, each with the directory its effective
-- line names.
export
declaredNamesOf : PackageCtx -> List (String, String)
declaredNamesOf ctx =
  map
    (name => (name, optionOr "" (omLookup name ctx.pcNames)))
    (omKeys ctx.pcNames)

-- [root] ahead of [roots], unless it already leads them.  Its later place in
-- [roots] is kept, because a module id is measured from the last root that
-- contains the file.
ownRootFirst : String -> List String -> List String
ownRootFirst root [] = [root]
ownRootFirst root (r :: rs) = if r == root then r :: rs else root :: r :: rs

-- The context of one project's own declared list [deps] over [roots]: the
-- roots but the last are the project's, the last is the stdlib.
export
declaredContext : List (String, String) -> List String -> <IO> PackageCtx
declaredContext deps roots = PackageCtx {
  pcRoots = roots,
  pcNames = omFromFirst deps,
  pcDeclarers = omEmpty,
  pcEntry = canonicalSet (entryRoots roots),
  pcBounds = canonicalSet (map snd deps ++ toList (lastRoot roots)),
  pcCanon =
    omFromPairs
      (map (r => (r, canonicalOrSelf r)) (map snd deps ++ roots))
      omEmpty,
  pcOwn = None,
  pcReal = newRealPaths (),
}

-- What an import resolved to: a file and the root it was found under; a
-- declared package that has no such module (its name and directory); a name
-- that another package of the load declares and the importing package does
-- not (that package's line); a file of another package, whose root lies
-- between the root the import was spelled under and the file, or above the
-- file's real path (the file and that package's root, both as that root
-- spells them); a module of the importing package, spelled with the package's own
-- name first (that name and the package's directory); nothing at all.
public export data ImportTarget =
  | Found String String
  | NotInPackage String String
  | Undeclared DepLine
  | OtherPackage String String
  | OwnName String String
  | NotFound
  deriving (Eq, Debug)

-- Resolve the import [modId] from [ctx].  A first segment that the package
-- declares resolves inside that package or not at all.  Otherwise the first
-- root holding the file decides: a file that belongs to another package
-- there is that package's, and no later root is tried.  The package's own name
-- is asked before the names other packages declare, one of which may be this
-- package's (a dependency cycle).
export
resolveImport : PackageCtx -> String -> <IO> ImportTarget
resolveImport ctx modId = match Str.split "." modId
  [] => NotFound
  segs@(seg0 :: rest) => match omLookup seg0 ctx.pcNames
    Some root => inPackage ctx seg0 root rest
    None => match firstUnder ctx ctx.pcRoots segs
      Some found => found
      None => match ctx.pcOwn
        Some (name, dir) if name == seg0 => OwnName name dir
        _ => match omLookup seg0 ctx.pcDeclarers
          Some l => Undeclared l
          None => NotFound

inPackage : PackageCtx -> String -> String -> List String -> <IO> ImportTarget
inPackage _ name root [] = NotInPackage name root
inPackage ctx name root segs =
  let path = modulePath root segs
  if fileExists path then
    reachedUnder ctx root segs path
  else
    NotInPackage name root

firstUnder : PackageCtx ->
  List String ->
  List String ->
  <IO> Option ImportTarget
firstUnder ctx roots segs = go roots
  where
    go [] = None
    go (r :: rs) =
      let path = modulePath r segs
      if fileExists path then Some (reachedUnder ctx r segs path) else go rs

-- The file [path], which [segs] spell below [root]: found there, unless it
-- belongs to another package by its spelling or by its real path.
reachedUnder : PackageCtx ->
  String ->
  List String ->
  String ->
  <IO> ImportTarget
reachedUnder ctx root segs path = match boundaryBelow ctx root segs
  Some boundary => OtherPackage path boundary
  None => match linkedPackage ctx root segs path
    Some (file, boundary) => OtherPackage file boundary
    None => Found path root

-- The file [path] and the root of its package, both as [root] spells them,
-- when the real path of [path] lies in a package other than [root]'s: a link
-- on the way, the file itself included, can lead into another package's
-- directory.  A real path that is the spelling below [root]'s real path has
-- no link on the way, so the spelling alone decides; that costs one
-- `canonicalOrSelf` call (the root's is in the context) and no walk.  A real
-- path under no package root is judged by its spelling too.
linkedPackage : PackageCtx ->
  String ->
  List String ->
  String ->
  <IO> Option (String, String)
linkedPackage ctx root segs path =
  let cRoot = canonicalRoot ctx root
  let cPath = realPathIn ctx.pcReal path
  if cPath == modulePath cRoot segs then
    None
  else do
    pkg <- packageAbove ctx (dirOf cPath)
    if samePackage ctx pkg (packageAbove ctx cRoot) then
      None
    else
      let written = spelledFrom ctx root cRoot pkg
      let below = optionOr cPath (Str.stripPrefix "\{pkg}/" cPath)
      Some ("\{written}/\{below}", written)

-- The nearest package root at or above the canonical directory [dir]: a root
-- of the entry's package, or a package root (`packageRootAt`).
packageAbove : PackageCtx -> String -> <IO> Option String
packageAbove ctx dir =
  if dir == "" || dir == "/" || dir == "." then
    None
  else if omHasKey dir ctx.pcEntry || packageRootAt ctx.pcBounds dir dir then
    Some dir
  else
    packageAbove ctx (dirOf dir)

-- Whether the package root [pkg] and [own] are one package; the roots of the
-- entry's package are one.
samePackage : PackageCtx -> String -> Option String -> Bool
samePackage _ _ None = False
samePackage ctx pkg (Some own) =
  pkg == own || omHasKey pkg ctx.pcEntry && omHasKey own ctx.pcEntry

-- The canonical directory [c] as a load spells it: a root of [ctx] that
-- names it, else its way from [root], whose real path is [cRoot].
spelledFrom : PackageCtx -> String -> String -> String -> <IO> String
spelledFrom ctx root cRoot c =
  match find (r => realPathIn ctx.pcReal r == c) ctx.pcRoots
    Some r => r
    None =>
      let way = relativeBetween cRoot c
      "\{root}/\{optionOr way (Str.stripPrefix "./" way)}"

-- The innermost package root strictly between [root] and the file [segs]
-- spell below it, as [root] spells it: a directory on the way, the file's own
-- included, that is a package root (`packageRootAt`).  The roots of the
-- entry's package are one package, so one of them that is a package root
-- bounds only a search from a root outside it.  A file at a root's top level
-- stats nothing.
boundaryBelow : PackageCtx -> String -> List String -> <IO> Option String
boundaryBelow ctx root segs = go root (take (length segs - 1) segs) None
  where
    go _ [] innermost = innermost
    go dir (seg :: rest) innermost =
      let sub = "\{dir}/\{seg}"
      let c = realPathIn ctx.pcReal sub
      let bounds =
        packageRootAt ctx.pcBounds sub c
          && not
            (omHasKey c ctx.pcEntry
              && omHasKey (canonicalRoot ctx root) ctx.pcEntry)
      go sub rest (if bounds then Some sub else innermost)

-- The canonical directory of [root]: the context's own record of it, else its
-- real path.
canonicalRoot : PackageCtx -> String -> <IO> String
canonicalRoot ctx root = match omLookup root ctx.pcCanon
  Some c => c
  None => realPathIn ctx.pcReal root

modulePath : String -> List String -> String
modulePath root segs = stringConcat [root, "/", joinWith "/" segs, ".mdk"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "insertAt" false) (mem "last" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "char") ((mem "isControlChar" false) (mem "isHexDigit" false) (mem "isSpace" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "cacheRootOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false) (mem "relativeBetween" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "Opener" false) (mem "controlIn" false) (mem "isDependenciesSection" false) (mem "lineKey" false) (mem "manifestThere" false) (mem "readManifestAt" false) (mem "readManifestText" false) (mem "tryReadManifestAt" false) (mem "withoutBom" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "packageKeyFaults" false) (mem "packageNameOf" false) (mem "rootKeyFaults" false))))
(DData Public "DepLine" () ((variant "DepLine" (ConNamed (field "dlManifest" (TyCon "String")) (field "dlLine" (TyCon "Int")) (field "dlName" (TyCon "String")) (field "dlPath" (TyCon "String")) (field "dlSource" (TyCon "DepSource")) (field "dlRoot" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "DepLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlSource" (PVar "$der$a4")) (rf "dlRoot" (PVar "$der$a5"))) false) (PRec "DepLine" ((rf "dlManifest" (PVar "$der$b0")) (rf "dlLine" (PVar "$der$b1")) (rf "dlName" (PVar "$der$b2")) (rf "dlPath" (PVar "$der$b3")) (rf "dlSource" (PVar "$der$b4")) (rf "dlRoot" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "DepLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlSource" (PVar "$der$a4")) (rf "dlRoot" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepLine {")) (ELit (LString " dlManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dlLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dlName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", dlPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dlSource = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", dlRoot = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "DepSource" () ((variant "PathSource" (ConPos)) (variant "GitSource" (ConPos (TyCon "String") (TyCon "String"))) (variant "BadSource" (ConPos (TyCon "FormFault")))) ())
(DImpl true "Eq" ((TyCon "DepSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PathSource") (PCon "PathSource")) () (EVar "True")) (arm (PTuple (PCon "GitSource" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GitSource" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BadSource" (PVar "$der$a0")) (PCon "BadSource" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepSource")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PathSource") () (ELit (LString "PathSource"))) (arm (PCon "GitSource" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GitSource ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "BadSource" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BadSource ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FormFault" () ((variant "NotAString" (ConPos (TyApp (TyCon "Option") (TyCon "Opener")))) (variant "ControlChar" (ConPos (TyCon "Int"))) (variant "DottedName" (ConPos)) (variant "NotAName" (ConPos)) (variant "QuotedName" (ConPos (TyCon "String"))) (variant "TableHeader" (ConPos)) (variant "NoEquals" (ConPos)) (variant "OtherSpelling" (ConPos)) (variant "QuotedHeader" (ConPos)) (variant "TransportNotAllowed" (ConPos (TyCon "String"))) (variant "NotACommit" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FormFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotAString" (PVar "$der$a0")) (PCon "NotAString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ControlChar" (PVar "$der$a0")) (PCon "ControlChar" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DottedName") (PCon "DottedName")) () (EVar "True")) (arm (PTuple (PCon "NotAName") (PCon "NotAName")) () (EVar "True")) (arm (PTuple (PCon "QuotedName" (PVar "$der$a0")) (PCon "QuotedName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TableHeader") (PCon "TableHeader")) () (EVar "True")) (arm (PTuple (PCon "NoEquals") (PCon "NoEquals")) () (EVar "True")) (arm (PTuple (PCon "OtherSpelling") (PCon "OtherSpelling")) () (EVar "True")) (arm (PTuple (PCon "QuotedHeader") (PCon "QuotedHeader")) () (EVar "True")) (arm (PTuple (PCon "TransportNotAllowed" (PVar "$der$a0")) (PCon "TransportNotAllowed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotACommit" (PVar "$der$a0")) (PCon "NotACommit" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FormFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotAString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotAString ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ControlChar" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ControlChar ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DottedName") () (ELit (LString "DottedName"))) (arm (PCon "NotAName") () (ELit (LString "NotAName"))) (arm (PCon "QuotedName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "QuotedName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TableHeader") () (ELit (LString "TableHeader"))) (arm (PCon "NoEquals") () (ELit (LString "NoEquals"))) (arm (PCon "OtherSpelling") () (ELit (LString "OtherSpelling"))) (arm (PCon "QuotedHeader") () (ELit (LString "QuotedHeader"))) (arm (PCon "TransportNotAllowed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TransportNotAllowed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotACommit" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotACommit ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "findManifestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findManifestDir" ((PVar "cur")) (EApp (EApp (EVar "nearestAbove") (EVar "manifestThere")) (EVar "cur")))
(DTypeSig true "nearestAbove" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nearestAbove" ((PVar "isRoot") (PVar "cur")) (EIf (EApp (EVar "isRoot") (EVar "cur")) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "parentSpelling") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "p")) (ELit (LString ".."))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EApp (EVar "canonicalOrSelf") (EVar "cur")))) (EVar "None") (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "p"))))))))
(DTypeSig true "entryDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryDirOf" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "entry"))) (DoExpr (EMatch (EApp (EVar "canonicalizePath") (EVar "entry")) (arm (PCon "Err" PWild) () (EVar "dir")) (arm (PCon "Ok" (PVar "real")) () (EBlock (DoLet false false (PVar "cStdlib") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "isRoot") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "manifestThere") (EVar "d")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "d")) (EVar "cStdlib"))))) (DoLet false false (PVar "realDir") (EApp (EVar "dirOf") (EVar "real"))) (DoExpr (EMatch (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "realDir")) (arm (PCon "None") () (EVar "dir")) (arm (PCon "Some" (PVar "realRoot")) () (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "dir"))) (EApp (EVar "Some") (EVar "realRoot"))) (EVar "dir") (EApp (EApp (EVar "spelledAs") (EVar "entry")) (EVar "realDir"))))))))))))
(DTypeSig true "entryDirOfRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryDirOfRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "dirOf") (EVar "entry")))))
(DTypeSig false "spelledAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "spelledAs" ((PVar "entry") (PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry")) (EVar "dir") (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "./"))) (EVar "rel")))))))
(DTypeSig false "parentSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentSpelling" ((PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (ELit (LString "..")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString ".."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.."))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString "/"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString "."))))) (EApp (EVar "parentSpelling") (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "dirOf") (EVar "dir")))))))
(DTypeSig true "manifestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestPath" ((PVar "dir")) (EApp (EVar "stringConcat") (EListLit (EVar "dir") (ELit (LString "/medaka.toml")))))
(DData Public "Unread" () ((variant "Unread" (ConNamed (field "urManifest" (TyCon "String")) (field "urLine" (TyCon "Int")) (field "urText" (TyCon "String")) (field "urReason" (TyCon "String")) (field "urOpens" (TyApp (TyCon "Option") (TyCon "Opener")))))) ())
(DImpl true "Eq" ((TyCon "Unread")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Unread" ((rf "urManifest" (PVar "$der$a0")) (rf "urLine" (PVar "$der$a1")) (rf "urText" (PVar "$der$a2")) (rf "urReason" (PVar "$der$a3")) (rf "urOpens" (PVar "$der$a4"))) false) (PRec "Unread" ((rf "urManifest" (PVar "$der$b0")) (rf "urLine" (PVar "$der$b1")) (rf "urText" (PVar "$der$b2")) (rf "urReason" (PVar "$der$b3")) (rf "urOpens" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Unread")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Unread" ((rf "urManifest" (PVar "$der$a0")) (rf "urLine" (PVar "$der$a1")) (rf "urText" (PVar "$der$a2")) (rf "urReason" (PVar "$der$a3")) (rf "urOpens" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Unread {")) (ELit (LString " urManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", urLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", urText = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", urReason = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", urOpens = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Private "Said" () ((variant "SaysDep" (ConPos (TyCon "DepLine"))) (variant "SaysUnread" (ConPos (TyCon "Unread")))) ())
(DTypeSig false "partitionSaid" (TyFun (TyApp (TyCon "List") (TyCon "Said")) (TyTuple (TyApp (TyCon "List") (TyCon "DepLine")) (TyApp (TyCon "List") (TyCon "Unread")))))
(DFunDef false "partitionSaid" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "partitionSaid" ((PCons (PCon "SaysDep" (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "d") (EVar "deps")) (EVar "unread")))))
(DFunDef false "partitionSaid" ((PCons (PCon "SaysUnread" (PVar "u")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "rest"))) (DoExpr (ETuple (EVar "deps") (EBinOp "::" (EVar "u") (EVar "unread"))))))
(DTypeSig false "depsNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "depsNamed" ((PVar "key")) (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "key")))))
(DTypeSig false "readSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Said")))))
(DFunDef false "readSaid" ((PVar "dir")) (EMatch (EApp (EVar "readManifestAt") (EVar "dir")) (arm (PCon "Some" (PVar "ls")) () (EApp (EApp (EApp (EVar "scanDeps") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (EVar "dir")) (EVar "ls"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "readDepLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "readDepLines" ((PVar "dir")) (EApp (EVar "fst") (EApp (EVar "partitionSaid") (EApp (EVar "readSaid") (EVar "dir")))))
(DTypeSig true "readPackageName" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readPackageName" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readManifestAt") (EVar "dir"))) (ELam ((PVar "ls")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "packageNameOf") (EVar "ls"))))))
(DTypeSig false "scanDeps" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "Said"))))))
(DFunDef false "scanDeps" ((PVar "cache") (PVar "dir") (PVar "ls")) (ELetGroup ((lgb "depLine" (clause ((PVar "n") (PVar "name") (PVar "written") (PVar "source")) (EApp (EVar "SaysDep") (ERecordCreate "DepLine" ((fa "dlManifest" (EApp (EVar "manifestPath") (EVar "dir"))) (fa "dlLine" (EVar "n")) (fa "dlName" (EVar "name")) (fa "dlPath" (EVar "written")) (fa "dlSource" (EVar "source")) (fa "dlRoot" (EApp (EApp (EApp (EApp (EVar "sourceDir") (EVar "cache")) (EVar "dir")) (EVar "written")) (EVar "source")))))))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "section") (PCons (PVar "l") (PVar "rest"))) (EMatch (EVar "l") (arm (PCon "HeaderLine" (PVar "n") (PVar "opened") (PVar "isArray") (PVar "text")) () (EBlock (DoLet false false (PVar "headerFault") (EApp (EApp (EVar "depsHeaderFault") (ERecordCreate "HeaderWriting" ((fa "hwArray" (EVar "isArray")) (fa "hwQuoted" (EApp (EVar "isQuoted") (EApp (EVar "codeOf") (EVar "text"))))))) (EApp (EApp (EVar "headerName") (EVar "isArray")) (EVar "opened")))) (DoLet false false (PVar "said") (EMatch (EVar "headerFault") (arm (PCon "Some" (PTuple (PVar "name") (PVar "fault"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "codeOf") (EVar "text"))) (EApp (EVar "BadSource") (EVar "fault"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "opened")) (EVar "rest")))))) (arm (PCon "KeyLine" (PVar "n") (PVar "s") (PVar "key") (PVar "value") (PVar "text")) () (EBlock (DoLet false false (PVar "said") (EIf (EApp (EVar "isDependenciesSection") (EVar "s")) (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "key")) (EApp (EApp (EVar "writtenOf") (EVar "value")) (EVar "text"))) (EApp (EApp (EApp (EVar "sourceOf") (EApp (EVar "leadingQuote") (EVar "text"))) (EVar "key")) (EVar "value")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EApp (EVar "topLevel") (EVar "n")) (EVar "key")) (EVar "text")) (EListLit)))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))))) (arm (PCon "RefusedLine" (PVar "n") (PVar "text") (PVar "why") (PVar "opens")) () (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "text"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "lineKeyOf") (EVar "text")) (EVar "code"))) (DoLet false false (PVar "said") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDependenciesSection") (EVar "section")) (EApp (EVar "not") (EApp (EApp (EVar "Str.contains") (ELit (LString "="))) (EVar "code")))) (EApp (EVar "isNone") (EApp (EVar "lineKey") (EVar "text")))) (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "code")) (EVar "code")) (EApp (EVar "BadSource") (EVar "NoEquals")))) (EIf (EApp (EVar "isDependenciesSection") (EVar "section")) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "fault")) (EApp (EApp (EVar "refusedName") (EVar "text")) (EVar "code"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "refusedValue") (EApp (EVar "Str.trimAscii") (EVar "text")))) (EApp (EVar "BadSource") (EApp (EApp (EVar "refusedFault") (EVar "opens")) (EVar "fault"))))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "section") (ELit (LString ""))) (EApp (EVar "isSome") (EApp (EVar "depsKeyName") (EVar "key")))) (EApp (EApp (EApp (EVar "topLevel") (EVar "n")) (EVar "key")) (EVar "text")) (EListLit (EApp (EVar "SaysUnread") (ERecordCreate "Unread" ((fa "urManifest" (EApp (EVar "manifestPath") (EVar "dir"))) (fa "urLine" (EVar "n")) (fa "urText" (EVar "text")) (fa "urReason" (EVar "why")) (fa "urOpens" (EVar "opens")))))))))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest"))))))))) (lgb "topLevel" (clause ((PVar "n") (PVar "key") (PVar "text")) (EMatch (EApp (EVar "depsKeyName") (EVar "key")) (arm (PCon "Some" (PVar "name")) () (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "Str.trimAscii") (EVar "text"))) (EApp (EVar "BadSource") (EVar "OtherSpelling"))))) (arm (PCon "None") () (EListLit)))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "ls"))))
(DTypeSig false "headerName" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headerName" ((PCon "False") (PVar "opened")) (EVar "opened"))
(DFunDef false "headerName" ((PCon "True") (PVar "opened")) (EMatch (EApp (EApp (EVar "Str.lastIndexOf") (ELit (LString "."))) (EVar "opened")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "opened"))) (arm (PCon "None") () (EVar "opened"))))
(DData Private "HeaderWriting" () ((variant "HeaderWriting" (ConNamed (field "hwArray" (TyCon "Bool")) (field "hwQuoted" (TyCon "Bool"))))) ())
(DTypeSig false "depsHeaderFault" (TyFun (TyCon "HeaderWriting") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "FormFault"))))))
(DFunDef false "depsHeaderFault" ((PVar "writing") (PVar "name")) (EIf (EFieldAccess (EVar "writing") "hwArray") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "OtherSpelling")))) (EApp (EVar "depsKeyName") (EVar "name"))) (EIf (EApp (EVar "isDependenciesSection") (EVar "name")) (EIf (EFieldAccess (EVar "writing") "hwQuoted") (EApp (EVar "Some") (ETuple (ELit (LString "dependencies")) (EVar "QuotedHeader"))) (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "dependencies"))) (EApp (EVar "squeezed") (EVar "name")))) (ELam ((PVar "rest")) (EIf (EBinOp "==" (EVar "rest") (ELit (LString ""))) (EApp (EVar "Some") (ETuple (ELit (LString "dependencies")) (EVar "OtherSpelling"))) (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "TableHeader")))) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "."))) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writtenOf" (TyFun (TyCon "TomlValue") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "writtenOf" ((PCon "TString" (PVar "s")) PWild) (EVar "s"))
(DFunDef false "writtenOf" (PWild (PVar "text")) (EApp (EVar "depValue") (EApp (EVar "Str.trimAscii") (EVar "text"))))
(DTypeSig false "refusedValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refusedValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EVar "raw") (EApp (EVar "depValue") (EVar "t"))))))
(DData Public "DepEdit" () ((variant "DepEdit" (ConNamed (field "deText" (TyCon "String")) (field "deLine" (TyCon "Int")) (field "deChange" (TyCon "DepChange"))))) ())
(DImpl true "Eq" ((TyCon "DepEdit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepEdit" ((rf "deText" (PVar "$der$a0")) (rf "deLine" (PVar "$der$a1")) (rf "deChange" (PVar "$der$a2"))) false) (PRec "DepEdit" ((rf "deText" (PVar "$der$b0")) (rf "deLine" (PVar "$der$b1")) (rf "deChange" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "DepEdit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepEdit" ((rf "deText" (PVar "$der$a0")) (rf "deLine" (PVar "$der$a1")) (rf "deChange" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepEdit {")) (ELit (LString " deText = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", deLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", deChange = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "DepChange" () ((variant "Added" (ConPos)) (variant "Replaced" (ConPos (TyCon "String"))) (variant "Unchanged" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DepChange")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Added") (PCon "Added")) () (EVar "True")) (arm (PTuple (PCon "Replaced" (PVar "$der$a0")) (PCon "Replaced" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unchanged") (PCon "Unchanged")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepChange")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Added") () (ELit (LString "Added"))) (arm (PCon "Replaced" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Replaced ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unchanged") () (ELit (LString "Unchanged")))))))
(DData Public "DepEditFault" () ((variant "DuplicateKey" (ConPos (TyApp (TyCon "List") (TyCon "Int")))) (variant "BadValue" (ConPos)) (variant "BadKey" (ConPos)) (variant "ReaderFault" (ConPos)) (variant "TailAfterValue" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DepEditFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateKey" (PVar "$der$a0")) (PCon "DuplicateKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BadValue") (PCon "BadValue")) () (EVar "True")) (arm (PTuple (PCon "BadKey") (PCon "BadKey")) () (EVar "True")) (arm (PTuple (PCon "ReaderFault") (PCon "ReaderFault")) () (EVar "True")) (arm (PTuple (PCon "TailAfterValue" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TailAfterValue" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepEditFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateKey" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BadValue") () (ELit (LString "BadValue"))) (arm (PCon "BadKey") () (ELit (LString "BadKey"))) (arm (PCon "ReaderFault") () (ELit (LString "ReaderFault"))) (arm (PCon "TailAfterValue" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TailAfterValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "NewDep" () ((variant "NewDep" (ConNamed (field "ndName" (TyCon "String")) (field "ndValue" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NewDep")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NewDep" ((rf "ndName" (PVar "$der$a0")) (rf "ndValue" (PVar "$der$a1"))) false) (PRec "NewDep" ((rf "ndName" (PVar "$der$b0")) (rf "ndValue" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NewDep")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NewDep" ((rf "ndName" (PVar "$der$a0")) (rf "ndValue" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NewDep {")) (ELit (LString " ndName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", ndValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "setDependencyLine" (TyFun (TyCon "String") (TyFun (TyCon "NewDep") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit")))))
(DFunDef false "setDependencyLine" ((PVar "text") (PVar "dep")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EFieldAccess (EVar "dep") "ndName"))) (EApp (EVar "Err") (EVar "BadKey")) (EIf (EApp (EVar "badValue") (EFieldAccess (EVar "dep") "ndValue")) (EApp (EVar "Err") (EVar "BadValue")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "editDependency") (EVar "text")) (EFieldAccess (EVar "dep") "ndName")) (EFieldAccess (EVar "dep") "ndValue")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "badValue" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "badValue" ((PVar "value")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "Str.contains") (ELit (LString "\""))) (EVar "value")) (EApp (EApp (EVar "Str.contains") (ELit (LString "\\"))) (EVar "value"))) (EApp (EApp (EVar "any") (EVar "isControlChar")) (EApp (EVar "Str.toChars") (EVar "value")))))
(DTypeSig false "editDependency" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit"))))))
(DFunDef false "editDependency" ((PVar "text") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "withoutBom") (EVar "text"))) (DoLet false false (PVar "bom") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "Str.stripSuffix") (EVar "body")) (EVar "text")))) (DoLet false false (PVar "read") (EApp (EVar "readManifestText") (EVar "body"))) (DoLet false false (PVar "said") (EApp (EApp (EApp (EVar "scanDeps") (EVar "None")) (ELit (LString "."))) (EVar "read"))) (DoLet false false (PTuple (PVar "deps") PWild) (EApp (EVar "partitionSaid") (EVar "said"))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "depsNamed") (EVar "key")) (EVar "deps"))) (DoExpr (EIf (EApp (EApp (EVar "refusesAny") (EVar "key")) (EVar "said")) (EApp (EVar "Err") (EVar "ReaderFault")) (EMatch (EVar "mine") (arm (PList) () (EApp (EApp (EApp (EVar "readBack") (EVar "key")) (EVar "value")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "insertDependency") (EVar "bom")) (EVar "body")) (EVar "read")) (EVar "deps")) (EVar "key")) (EVar "value")))) (arm (PList (PVar "d")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writtenOver") (EApp (EApp (EApp (EApp (EApp (EVar "replaceValue") (EVar "bom")) (EVar "text")) (EVar "body")) (EVar "value")) (EVar "d"))) (EApp (EVar "splitNl") (EVar "body")))) (ELam ((PVar "edit")) (EApp (EApp (EApp (EVar "readBack") (EVar "key")) (EVar "value")) (EVar "edit"))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "DuplicateKey") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlLine"))) (EVar "mine"))))))))))
(DTypeSig false "refusesAny" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Said")) (TyCon "Bool"))))
(DFunDef false "refusesAny" ((PVar "key") (PVar "said")) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "said"))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "unread"))) (EApp (EApp (EVar "any") (EApp (EVar "refusesEdit") (EVar "key"))) (EVar "deps"))))))
(DTypeSig false "readBack" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit"))))))
(DFunDef false "readBack" ((PVar "key") (PVar "value") (PVar "edit")) (EBlock (DoLet false false (PVar "said") (EApp (EApp (EApp (EVar "scanDeps") (EVar "None")) (ELit (LString "."))) (EApp (EVar "readManifestText") (EFieldAccess (EVar "edit") "deText")))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "depsNamed") (EVar "key")) (EApp (EVar "fst") (EApp (EVar "partitionSaid") (EVar "said"))))) (DoExpr (EMatch (EVar "mine") (arm (PList (PVar "d")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isGoodSource") (EFieldAccess (EVar "d") "dlSource")) (EBinOp "==" (EFieldAccess (EVar "d") "dlPath") (EVar "value"))) (EApp (EVar "not") (EApp (EApp (EVar "refusesAny") (EVar "key")) (EVar "said")))))) (EApp (EVar "Ok") (EVar "edit"))) (arm PWild () (EApp (EVar "Err") (EVar "ReaderFault")))))))
(DTypeSig false "refusesEdit" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyCon "Bool"))))
(DFunDef false "refusesEdit" ((PVar "key") (PVar "d")) (EMatch (EFieldAccess (EVar "d") "dlSource") (arm (PCon "BadSource" (PCon "TableHeader")) () (EVar "True")) (arm (PCon "BadSource" (PCon "OtherSpelling")) () (EVar "True")) (arm (PCon "BadSource" (PCon "QuotedHeader")) () (EVar "True")) (arm (PCon "BadSource" (PCon "QuotedName" PWild)) () (EVar "True")) (arm (PCon "BadSource" (PCon "NoEquals")) () (EVar "True")) (arm (PCon "BadSource" (PCon "NotAString" (PCon "Some" PWild))) () (EVar "True")) (arm (PCon "BadSource" PWild) () (EBinOp "/=" (EFieldAccess (EVar "d") "dlName") (EVar "key"))) (arm PWild () (EVar "False"))))
(DTypeSig false "writtenOver" (TyFun (TyCon "DepEdit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit")))))
(DFunDef false "writtenOver" ((PVar "edit") (PVar "ls")) (EIf (EBinOp "==" (EFieldAccess (EVar "edit") "deChange") (EVar "Unchanged")) (EApp (EVar "Ok") (EVar "edit")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tailOf") (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "edit") "deLine")) (EVar "ls"))) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Err") (EApp (EApp (EVar "TailAfterValue") (EFieldAccess (EVar "edit") "deLine")) (EVar "t")))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "edit")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lineAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lineAt" ((PVar "n") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit (LString ""))) (clause ((PVar "i") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EVar "l") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "ls"))))
(DTypeSig false "tailOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tailOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "valueParts") (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild PWild (PVar "tail")) () (ELet false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "tail")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")))) (EApp (EVar "Some") (EVar "t")) (EVar "None"))))))))
(DTypeSig false "replaceValue" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyCon "DepEdit")))))))
(DFunDef false "replaceValue" ((PVar "bom") (PVar "text") (PVar "body") (PVar "value") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "isGoodSource") (EFieldAccess (EVar "d") "dlSource")) (EBinOp "==" (EFieldAccess (EVar "d") "dlPath") (EVar "value"))) (ERecordCreate "DepEdit" ((fa "deText" (EVar "text")) (fa "deLine" (EFieldAccess (EVar "d") "dlLine")) (fa "deChange" (EVar "Unchanged")))) (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EVar "bom") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "mapLine") (EFieldAccess (EVar "d") "dlLine")) (EApp (EVar "writeValue") (EVar "value"))) (EApp (EVar "splitNl") (EVar "body")))))) (fa "deLine" (EFieldAccess (EVar "d") "dlLine")) (fa "deChange" (EApp (EVar "Replaced") (EFieldAccess (EVar "d") "dlPath")))))))
(DTypeSig false "isGoodSource" (TyFun (TyCon "DepSource") (TyCon "Bool")))
(DFunDef false "isGoodSource" ((PCon "BadSource" PWild)) (EVar "False"))
(DFunDef false "isGoodSource" (PWild) (EVar "True"))
(DTypeSig false "insertDependency" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepEdit"))))))))
(DFunDef false "insertDependency" ((PVar "bom") (PVar "body") (PVar "read") (PVar "deps") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\"")))) (DoExpr (EMatch (EApp (EVar "lastDepsHeader") (EVar "read")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "insertInSection") (EVar "bom")) (EVar "body")) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "read"))) (EVar "deps")) (EVar "h")) (EVar "line"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "newSection") (EVar "bom")) (EVar "body")) (EVar "line")))))))
(DTypeSig false "insertInSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "DepEdit"))))))))
(DFunDef false "insertInSection" ((PVar "bom") (PVar "body") (PVar "stop") (PVar "deps") (PVar "h") (PVar "line")) (EBlock (DoLet false false (PVar "eol") (EApp (EVar "eolOf") (EVar "body"))) (DoLet false false (PVar "ls") (EApp (EVar "splitNl") (EVar "body"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "lastKeyLine") (EVar "h")) (EVar "stop")) (EVar "deps"))) (DoLet false false (PVar "whole") (EIf (EBinOp "&&" (EBinOp "==" (EVar "after") (EApp (EVar "length") (EVar "ls"))) (EApp (EVar "not") (EApp (EVar "endsNl") (EVar "body")))) (EBinOp "++" (EVar "body") (EVar "eol")) (EVar "body"))) (DoExpr (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EVar "bom") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "insertAt") (EVar "after")) (EBinOp "++" (EVar "line") (EApp (EVar "crOf") (EVar "eol")))) (EApp (EVar "splitNl") (EVar "whole")))))) (fa "deLine" (EBinOp "+" (EVar "after") (ELit (LInt 1)))) (fa "deChange" (EVar "Added")))))))
(DTypeSig false "newSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepEdit")))))
(DFunDef false "newSection" ((PVar "bom") (PVar "body") (PVar "line")) (EBlock (DoLet false false (PVar "eol") (EApp (EVar "eolOf") (EVar "body"))) (DoLet false false (PVar "whole") (EIf (EBinOp "||" (EBinOp "==" (EVar "body") (ELit (LString ""))) (EApp (EVar "endsNl") (EVar "body"))) (EVar "body") (EBinOp "++" (EVar "body") (EVar "eol")))) (DoLet false false (PVar "blank") (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LString "")) (EVar "eol"))) (DoExpr (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "blank"))) (ELit (LString "[dependencies]"))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))) (fa "deLine" (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LInt 2)) (EBinOp "+" (EApp (EVar "length") (EApp (EVar "splitNl") (EVar "whole"))) (ELit (LInt 2))))) (fa "deChange" (EVar "Added")))))))
(DTypeSig false "lastDepsHeader" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "lastDepsHeader" ((PVar "ls")) (EBinOp "|>" (EBinOp "|>" (EVar "ls") (EApp (EVar "flatMap") (EVar "depsHeaderAt"))) (EVar "last")))
(DTypeSig false "depsHeaderAt" (TyFun (TyCon "ManifestLine") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "depsHeaderAt" ((PCon "HeaderLine" (PVar "n") (PVar "section") (PCon "False") PWild)) (EIf (EApp (EVar "isDependenciesSection") (EVar "section")) (EListLit (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "depsHeaderAt" (PWild) (EListLit))
(DTypeSig false "nextHeaderAfter" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "nextHeaderAfter" (PWild (PList)) (EVar "None"))
(DFunDef false "nextHeaderAfter" ((PVar "h") (PCons (PCon "HeaderLine" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (EVar "h")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "rest"))))
(DFunDef false "nextHeaderAfter" ((PVar "h") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "rest")))
(DTypeSig false "lastKeyLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyCon "Int")))))
(DFunDef false "lastKeyLine" ((PVar "h") (PVar "stop") (PVar "deps")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "deps") (EApp (EVar "filter") (EApp (EApp (EVar "inSection") (EVar "h")) (EVar "stop")))) (EApp (EVar "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlLine")))) (EVar "last")) (EApp (EVar "optionOr") (EVar "h"))))
(DTypeSig false "inSection" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "DepLine") (TyCon "Bool")))))
(DFunDef false "inSection" ((PVar "h") (PCon "Some" (PVar "s")) (PVar "d")) (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "d") "dlLine") (EVar "h")) (EBinOp "<" (EFieldAccess (EVar "d") "dlLine") (EVar "s"))))
(DFunDef false "inSection" ((PVar "h") (PCon "None") (PVar "d")) (EBinOp ">" (EFieldAccess (EVar "d") "dlLine") (EVar "h")))
(DTypeSig false "mapLine" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "mapLine" ((PVar "n") (PVar "f") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "l") (PVar "rest"))) (EBinOp "::" (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EApp (EVar "f") (EVar "l")) (EVar "l")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "ls"))))
(DTypeSig false "writeValue" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "writeValue" ((PVar "value") (PVar "line")) (EMatch (EApp (EVar "valueParts") (EVar "line")) (arm (PCon "None") () (EVar "line")) (arm (PCon "Some" (PTuple (PVar "before") PWild (PVar "tail"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\""))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))))))
(DTypeSig false "valueParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "valueParts" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line"))) (ELam ((PVar "i")) (ELet false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")) (ELet false (PVar "lead") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "leadingBlanks") (EVar "rest"))) (EVar "rest")) (ELet false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "rest"))) (EVar "rest")) (ELet false (PVar "token") (EApp (EVar "valueToken") (EVar "after")) (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EVar "token") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "token"))) (EApp (EVar "stringLength") (EVar "after"))) (EVar "after")))))))))))
(DTypeSig false "leadingBlanks" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingBlanks" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "Str.toChars") (EVar "s")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "valueToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueToken" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "s")) (EApp (EVar "quotedToken") (EVar "s")) (EIf (EVar "otherwise") (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "quotedToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedToken" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "j") (ELit (LInt 2)))) (EVar "s"))) (arm (PCon "None") () (EApp (EVar "Str.trimAscii") (EVar "s")))))
(DTypeSig false "eolOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "eolOf" ((PVar "body")) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "\r\n"))) (EVar "body")) (ELit (LString "\r\n")) (ELit (LString "\n"))))
(DTypeSig false "crOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "crOf" ((PVar "eol")) (EIf (EBinOp "==" (EVar "eol") (ELit (LString "\r\n"))) (ELit (LString "\r")) (ELit (LString ""))))
(DTypeSig false "endsNl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsNl" ((PVar "s")) (EApp (EApp (EVar "Str.endsWith") (ELit (LString "\n"))) (EVar "s")))
(DTypeSig false "depsKeyName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "depsKeyName" ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "dependencies"))) (EApp (EVar "squeezed") (EVar "key")))) (ELam ((PVar "rest")) (EMatch (EVar "rest") (arm (PLit (LString "")) () (EApp (EVar "Some") (ELit (LString "dependencies")))) (arm (PVar "dotted") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "."))) (EVar "dotted"))) (ELam ((PVar "name")) (EApp (EVar "Some") (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (ELit (LString "dependencies")) (EVar "name"))))))))))
(DTypeSig false "squeezed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "squeezed" ((PVar "s")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "s") (EVar "Str.toChars")) (EVar "toList")) (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "\""))) (EBinOp "/=" (EVar "c") (ELit (LChar "'")))) (EBinOp "/=" (EVar "c") (ELit (LChar " ")))) (EBinOp "/=" (EVar "c") (ELit (LChar "\t"))))))) (EVar "Str.fromChars")))
(DTypeSig false "isQuoted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQuoted" ((PVar "code")) (EBinOp "||" (EApp (EApp (EVar "Str.contains") (ELit (LString "\""))) (EVar "code")) (EApp (EApp (EVar "Str.contains") (ELit (LString "'"))) (EVar "code"))))
(DTypeSig false "leadingQuote" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "leadingQuote" ((PVar "text")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "Str.trimAscii") (EVar "text")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString "\""))) (EBinOp "==" (EVar "first") (ELit (LString "'")))) (EApp (EVar "Some") (EVar "first")) (EVar "None")))))
(DTypeSig false "refusedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "FormFault"))))))
(DFunDef false "refusedName" ((PVar "text") (PVar "code")) (EMatch (EApp (EVar "lineKey") (EVar "text")) (arm (PCon "Some" (PVar "k")) () (ETuple (EVar "k") (EApp (EApp (EVar "keyFault") (EApp (EVar "leadingQuote") (EVar "text"))) (EVar "k")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "raw") (EApp (EVar "keyBeforeEq") (EVar "code"))) (DoLet false false (PVar "key") (EApp (EVar "bareKey") (EVar "raw"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "keyFault") (EApp (EVar "quoteOf") (EVar "raw"))) (EVar "key"))))))))
(DTypeSig false "refusedFault" (TyFun (TyApp (TyCon "Option") (TyCon "Opener")) (TyFun (TyApp (TyCon "Option") (TyCon "FormFault")) (TyCon "FormFault"))))
(DFunDef false "refusedFault" ((PCon "Some" (PVar "opens")) PWild) (EApp (EVar "NotAString") (EApp (EVar "Some") (EVar "opens"))))
(DFunDef false "refusedFault" ((PCon "None") (PVar "fault")) (EApp (EApp (EVar "optionOr") (EApp (EVar "NotAString") (EVar "None"))) (EVar "fault")))
(DTypeSig false "lineKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lineKeyOf" ((PVar "text") (PVar "code")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "keyBeforeEq") (EVar "code")))) (EApp (EVar "lineKey") (EVar "text"))))
(DTypeSig false "bareKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareKey" ((PVar "k")) (EMatch (EApp (EVar "quoteOf") (EVar "k")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "k")) (ELit (LInt 1)))) (EVar "k"))) (arm (PCon "None") () (EVar "k"))))
(DTypeSig false "quoteOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "quoteOf" ((PVar "k")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "k"))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString "\""))) (EBinOp "==" (EVar "first") (ELit (LString "'"))))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "k")) (EVar "first"))) (EApp (EVar "Some") (EVar "first")) (EVar "None")))))
(DTypeSig false "sourceOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyCon "DepSource")))))
(DFunDef false "sourceOf" ((PVar "quote") (PVar "key") (PVar "value")) (EMatch (ETuple (EVar "value") (EApp (EApp (EVar "keyFault") (EVar "quote")) (EVar "key"))) (arm (PTuple (PCon "TString" (PVar "s")) (PVar "fault")) () (EMatch (ETuple (EApp (EVar "controlIn") (EVar "s")) (EVar "fault") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "git+"))) (EVar "s"))) (arm (PTuple (PCon "Some" (PVar "code")) PWild PWild) () (EApp (EVar "BadSource") (EApp (EVar "ControlChar") (EVar "code")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "f")) PWild) () (EApp (EVar "BadSource") (EVar "f"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EVar "PathSource")) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "rest"))) () (EApp (EVar "gitSourceOf") (EVar "rest"))))) (arm (PTuple PWild (PCon "Some" (PVar "f"))) () (EApp (EVar "BadSource") (EVar "f"))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "BadSource") (EApp (EVar "NotAString") (EVar "None"))))))
(DTypeSig false "keyFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FormFault")))))
(DFunDef false "keyFault" ((PVar "quote") (PVar "key")) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "key")) (EApp (EVar "Some") (EVar "DottedName")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "key"))) (EApp (EVar "Some") (EVar "NotAName")) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EApp (EVar "QuotedName") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "")))))) (EVar "quote")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "key")) (EMatch (EApp (EVar "toList") (EApp (EVar "Str.toChars") (EVar "key"))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "Char.isAlphaAscii") (EVar "first")) (EBinOp "==" (EVar "first") (ELit (LChar "_")))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "Char.isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest"))) (EBinOp "/=" (EVar "key") (ELit (LString "_"))))) (arm (PList) () (EVar "False"))))
(DTypeSig false "gitSourceOf" (TyFun (TyCon "String") (TyCon "DepSource")))
(DFunDef false "gitSourceOf" ((PVar "rest")) (EMatch (EApp (EApp (EVar "Str.lastIndexOf") (ELit (LString "#"))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "gitSourceAt") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "rest"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "rest"))) (EVar "rest")))) (arm (PCon "None") () (EIf (EApp (EVar "allowedTransport") (EVar "rest")) (EApp (EVar "BadSource") (EApp (EVar "NotACommit") (ELit (LString "")))) (EApp (EVar "BadSource") (EApp (EVar "TransportNotAllowed") (EVar "rest")))))))
(DTypeSig false "gitSourceAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepSource"))))
(DFunDef false "gitSourceAt" ((PVar "url") (PVar "commit")) (EIf (EApp (EVar "not") (EApp (EVar "allowedTransport") (EVar "url"))) (EApp (EVar "BadSource") (EApp (EVar "TransportNotAllowed") (EVar "url"))) (EIf (EApp (EVar "not") (EApp (EVar "isCommitId") (EVar "commit"))) (EApp (EVar "BadSource") (EApp (EVar "NotACommit") (EVar "commit"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "GitSource") (EVar "url")) (EVar "commit")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "allowedTransport" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "allowedTransport" ((PVar "url")) (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EApp (EVar "startsWith") (EVar "s")) (EVar "url")))) (EListLit (ELit (LString "https://")) (ELit (LString "ssh://")) (ELit (LString "file://")))))
(DTypeSig true "isCommitId" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCommitId" ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 40))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "isHexDigit") (EVar "c")) (EApp (EVar "not") (EApp (EVar "Char.isUpperAscii") (EVar "c")))))) (EApp (EVar "Str.toChars") (EVar "s")))))
(DTypeSig false "sourceDir" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepSource") (TyCon "String"))))))
(DFunDef false "sourceDir" ((PCon "Some" (PVar "cache")) PWild PWild (PCon "GitSource" (PVar "url") (PVar "commit"))) (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "cache")) (EVar "url")) (EVar "commit")))
(DFunDef false "sourceDir" (PWild (PVar "dir") (PVar "written") PWild) (EApp (EApp (EVar "joinPathL") (EVar "dir")) (EVar "written")))
(DTypeSig true "gitCacheEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "gitCacheEntry" ((PVar "cache") (PVar "url") (PVar "commit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "repoSegment") (EVar "url")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))
(DTypeSig false "repoSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repoSegment" ((PVar "url")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "dropTrailingSlashes") (EVar "url"))) (DoLet false false (PVar "repo") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "/.git"))) (EVar "path")))) (DoLet false false (PVar "last") (EApp (EVar "baseOf") (EApp (EVar "dropTrailingSlashes") (EVar "repo")))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EVar "last")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".git"))) (EVar "last")))) (DoLet false false (PVar "safe") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "name") (EVar "Str.toChars")) (EVar "toList")) (EApp (EVar "map") (EVar "safeChar"))) (EVar "Str.fromChars"))) (DoExpr (EIf (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "."))))) (EApp (EVar "Str.toChars") (EVar "safe"))) (EBinOp "++" (EBinOp "++" (ELit (LString "_")) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString ""))) (EVar "safe")))))
(DTypeSig false "dropTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingSlashes" ((PVar "s")) (EMatch (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "/"))) (EVar "s")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "dropTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "s"))))
(DTypeSig false "safeChar" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "safeChar" ((PVar "c")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "Char.isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EVar "c") (ELit (LChar "_"))))
(DTypeSig true "packageCacheRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "packageCacheRoot" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))) (ELam ((PVar "root")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "root")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/pkg")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/pkg"))))))))
(DTypeSig false "codeOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "codeOf" ((PVar "line")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "line") (EVar "Str.trimAscii")) (EVar "beforeComment")) (EVar "Str.trimAscii")))
(DTypeSig false "beforeComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "beforeComment" ((PVar "t")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "#"))) (EVar "t")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "t"))) (arm (PCon "None") () (EVar "t"))))
(DTypeSig false "depValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "depValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "raw"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "n")) (EVar "raw"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "raw"))) (arm (PCon "None") () (EApp (EVar "unquote") (EVar "raw")))) (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "raw")))))))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EBlock (DoLet false false (PVar "start") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EListLit) (EListLit (EVar "root")))) (DoExpr (EMatch (EBinOp "++" (EVar "start") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "."))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p")))) (arm (PList) () (ELit (LString "."))) (arm (PVar "steps") () (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "steps"))))))))
(DData Public "ShadowOwner" () ((variant "DeclaringPackage" (ConPos)) (variant "RootPackage" (ConPos)) (variant "StdlibPackage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclaringPackage") (PCon "DeclaringPackage")) () (EVar "True")) (arm (PTuple (PCon "RootPackage") (PCon "RootPackage")) () (EVar "True")) (arm (PTuple (PCon "StdlibPackage") (PCon "StdlibPackage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclaringPackage") () (ELit (LString "DeclaringPackage"))) (arm (PCon "RootPackage") () (ELit (LString "RootPackage"))) (arm (PCon "StdlibPackage") () (ELit (LString "StdlibPackage")))))))
(DData Public "ShadowKind" () ((variant "ShadowModule" (ConPos)) (variant "ShadowDirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShadowModule") (PCon "ShadowModule")) () (EVar "True")) (arm (PTuple (PCon "ShadowDirectory") (PCon "ShadowDirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShadowModule") () (ELit (LString "ShadowModule"))) (arm (PCon "ShadowDirectory") () (ELit (LString "ShadowDirectory")))))))
(DData Public "Shadowed" () ((variant "Shadowed" (ConNamed (field "shOwner" (TyCon "ShadowOwner")) (field "shKind" (TyCon "ShadowKind")) (field "shPath" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Shadowed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) (PRec "Shadowed" ((rf "shOwner" (PVar "$der$b0")) (rf "shKind" (PVar "$der$b1")) (rf "shPath" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Shadowed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Shadowed {")) (ELit (LString " shOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", shKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", shPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackageError" () ((variant "TwoRoots" (ConPos (TyCon "DepLine") (TyCon "DepLine"))) (variant "ShadowingName" (ConPos (TyCon "DepLine") (TyCon "Shadowed"))) (variant "MissingDirectory" (ConPos (TyCon "DepLine"))) (variant "NotADirectory" (ConPos (TyCon "DepLine"))) (variant "LinkedEntry" (ConPos (TyCon "DepLine"))) (variant "BadForm" (ConPos (TyCon "DepLine") (TyCon "FormFault"))) (variant "NotFetched" (ConPos (TyCon "DepLine"))) (variant "NoCacheDirectory" (ConPos (TyCon "DepLine"))) (variant "LeavesEntry" (ConPos (TyCon "DepLine") (TyCon "String"))) (variant "UnreadLine" (ConPos (TyCon "Unread"))) (variant "ManifestUnread" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String"))) (variant "KeyNotName" (ConPos (TyCon "DepLine") (TyCon "String"))) (variant "NamesNoPackage" (ConPos (TyCon "DepLine") (TyCon "Unnamed"))) (variant "NamesItself" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "PackageError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwoRoots" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ShadowingName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingDirectory" (PVar "$der$a0")) (PCon "MissingDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotADirectory" (PVar "$der$a0")) (PCon "NotADirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LinkedEntry" (PVar "$der$a0")) (PCon "LinkedEntry" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BadForm" (PVar "$der$a0") (PVar "$der$a1")) (PCon "BadForm" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotFetched" (PVar "$der$a0")) (PCon "NotFetched" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoCacheDirectory" (PVar "$der$a0")) (PCon "NoCacheDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LeavesEntry" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LeavesEntry" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UnreadLine" (PVar "$der$a0")) (PCon "UnreadLine" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ManifestUnread" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ManifestUnread" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "KeyNotName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "KeyNotName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NamesNoPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NamesNoPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NamesItself" (PVar "$der$a0")) (PCon "NamesItself" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwoRoots ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShadowingName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingDirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotADirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotADirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LinkedEntry" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LinkedEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BadForm" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BadForm ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotFetched" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotFetched ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoCacheDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NoCacheDirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LeavesEntry" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LeavesEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UnreadLine" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnreadLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ManifestUnread" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ManifestUnread ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "KeyNotName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyNotName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NamesNoPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NamesNoPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NamesItself" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NamesItself ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "Unnamed" () ((variant "NoManifest" (ConPos)) (variant "NoName" (ConPos)) (variant "TheStdlib" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Unnamed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoManifest") (PCon "NoManifest")) () (EVar "True")) (arm (PTuple (PCon "NoName") (PCon "NoName")) () (EVar "True")) (arm (PTuple (PCon "TheStdlib") (PCon "TheStdlib")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Unnamed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoManifest") () (ELit (LString "NoManifest"))) (arm (PCon "NoName") () (ELit (LString "NoName"))) (arm (PCon "TheStdlib") () (ELit (LString "TheStdlib")))))))
(DTypeSig true "faultSites" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "faultSites" ((PCon "TwoRoots" (PVar "a") (PVar "b"))) (EListLit (EApp (EVar "siteOf") (EVar "a")) (EApp (EVar "siteOf") (EVar "b"))))
(DFunDef false "faultSites" ((PCon "ShadowingName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "MissingDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NotADirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "LinkedEntry" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "BadForm" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NotFetched" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NoCacheDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "LeavesEntry" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "UnreadLine" (PVar "u"))) (EListLit (ETuple (EFieldAccess (EVar "u") "urManifest") (EFieldAccess (EVar "u") "urLine"))))
(DFunDef false "faultSites" ((PCon "ManifestUnread" (PVar "manifest") (PCon "Some" (PVar "n")) PWild)) (EListLit (ETuple (EVar "manifest") (EVar "n"))))
(DFunDef false "faultSites" ((PCon "ManifestUnread" PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "faultSites" ((PCon "KeyNotName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NamesNoPackage" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NamesItself" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DTypeSig true "faultManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "faultManifests" ((PCon "ManifestUnread" (PVar "manifest") PWild PWild)) (EListLit (EVar "manifest")))
(DFunDef false "faultManifests" ((PVar "err")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "faultSites") (EVar "err"))))
(DTypeSig true "rootDependent" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "rootDependent" ((PCon "TwoRoots" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "ShadowingName" PWild (PVar "what"))) (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "DeclaringPackage") () (EVar "False")) (arm (PCon "RootPackage") () (EVar "True")) (arm (PCon "StdlibPackage") () (EVar "True"))))
(DFunDef false "rootDependent" ((PCon "MissingDirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NotADirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "LinkedEntry" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "BadForm" (PVar "l") PWild)) (EApp (EVar "not") (EApp (EVar "guessesName") (EVar "l"))))
(DFunDef false "rootDependent" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NoCacheDirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "LeavesEntry" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "UnreadLine" PWild)) (EVar "False"))
(DFunDef false "rootDependent" ((PCon "ManifestUnread" PWild PWild PWild)) (EVar "False"))
(DFunDef false "rootDependent" ((PCon "KeyNotName" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NamesNoPackage" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NamesItself" PWild)) (EVar "True"))
(DTypeSig false "siteOf" (TyFun (TyCon "DepLine") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "siteOf" ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "l") "dlLine")))
(DData Private "OnDisk" () ((variant "Absent" (ConPos)) (variant "AFile" (ConPos)) (variant "ALink" (ConPos)) (variant "ADirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OnDisk")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Absent") (PCon "Absent")) () (EVar "True")) (arm (PTuple (PCon "AFile") (PCon "AFile")) () (EVar "True")) (arm (PTuple (PCon "ALink") (PCon "ALink")) () (EVar "True")) (arm (PTuple (PCon "ADirectory") (PCon "ADirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OnDisk")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Absent") () (ELit (LString "Absent"))) (arm (PCon "AFile") () (ELit (LString "AFile"))) (arm (PCon "ALink") () (ELit (LString "ALink"))) (arm (PCon "ADirectory") () (ELit (LString "ADirectory")))))))
(DData Private "LineFact" () ((variant "LineFact" (ConNamed (field "lfLine" (TyCon "DepLine")) (field "lfCanon" (TyCon "String")) (field "lfPlaced" (TyCon "Bool")) (field "lfOnDisk" (TyCon "OnDisk")) (field "lfShadows" (TyApp (TyCon "Option") (TyCon "Shadowed")))))) ())
(DImpl true "Eq" ((TyCon "LineFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfPlaced" (PVar "$der$a2")) (rf "lfOnDisk" (PVar "$der$a3")) (rf "lfShadows" (PVar "$der$a4"))) false) (PRec "LineFact" ((rf "lfLine" (PVar "$der$b0")) (rf "lfCanon" (PVar "$der$b1")) (rf "lfPlaced" (PVar "$der$b2")) (rf "lfOnDisk" (PVar "$der$b3")) (rf "lfShadows" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "LineFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfPlaced" (PVar "$der$a2")) (rf "lfOnDisk" (PVar "$der$a3")) (rf "lfShadows" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LineFact {")) (ELit (LString " lfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lfCanon = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lfPlaced = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lfOnDisk = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", lfShadows = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Private "Facts" () ((variant "Facts" (ConNamed (field "fRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "fCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fRootCanon" (TyCon "String")) (field "fCachePkg" (TyApp (TyCon "Option") (TyCon "String"))) (field "fPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))) (field "fUnread" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Unread")))) (field "fKeyFaults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PackageError")))) (field "fDirs" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fHeld" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "fRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "fNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fUnnamed" (TyApp (TyCon "OrdMap") (TyCon "Unnamed")))))) ())
(DTypeSig false "readFacts" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Facts"))))))
(DFunDef false "readFacts" ((PVar "findRoot") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "lastRoot") (EVar "roots"))) (DoLet false false (PVar "entryDir") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOr") (EVar "entryDir")) (EApp (EVar "findRoot") (EVar "entryDir")))) (DoLet false false (PVar "rootCanon") (EApp (EVar "canonicalOrSelf") (EVar "rootDir"))) (DoLet false false (PVar "cachePkg") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "readPackages") (EVar "cachePkg")) (EVar "rootDir")) (EVar "rootCanon")) (EVar "stdlib"))) (DoExpr (ERecordCreate "Facts" ((fa "fRoots" (EVar "roots")) (fa "fStdlib" (EVar "stdlib")) (fa "fCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalOrSelf") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (fa "fRootCanon" (EVar "rootCanon")) (fa "fCachePkg" (EVar "cachePkg")) (fa "fPackages" (EFieldAccess (EVar "read") "rpLines")) (fa "fUnread" (EFieldAccess (EVar "read") "rpUnread")) (fa "fKeyFaults" (EFieldAccess (EVar "read") "rpKeyFaults")) (fa "fDirs" (EFieldAccess (EVar "read") "rpDirs")) (fa "fHeld" (EFieldAccess (EVar "read") "rpHeld")) (fa "fRootOnly" (EFieldAccess (EVar "read") "rpRootOnly")) (fa "fNames" (EFieldAccess (EVar "read") "rpNames")) (fa "fUnnamed" (EFieldAccess (EVar "read") "rpUnnamed")))))))
(DTypeSig false "lastRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastRoot" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EVar "r"))) (arm (PList) () (EVar "None"))))
(DData Private "ReadPackages" () ((variant "ReadPackages" (ConNamed (field "rpLines" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))) (field "rpUnread" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Unread")))) (field "rpKeyFaults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PackageError")))) (field "rpDirs" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rpHeld" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rpRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "rpNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rpUnnamed" (TyApp (TyCon "OrdMap") (TyCon "Unnamed")))))) ())
(DTypeSig false "readPackages" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "ReadPackages")))))))
(DFunDef false "readPackages" ((PVar "cachePkg") (PVar "rootDir") (PVar "rootCanon") (PVar "stdlib")) (ELetGroup ((lgb "noneRead" (clause () (ERecordCreate "ReadPackages" ((fa "rpLines" (EVar "omEmpty")) (fa "rpUnread" (EVar "omEmpty")) (fa "rpKeyFaults" (EVar "omEmpty")) (fa "rpDirs" (EVar "omEmpty")) (fa "rpHeld" (EVar "omEmpty")) (fa "rpRootOnly" (EListLit)) (fa "rpNames" (EVar "omEmpty")) (fa "rpUnnamed" (EVar "omEmpty")))))) (lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PTuple (PVar "c") (PVar "dir")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "acc") "rpLines")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readPackage") (EBinOp "==" (EVar "c") (EVar "rootCanon"))) (EVar "dir"))) (DoLet false false (PTuple (PVar "deps") (PVar "unreads")) (EApp (EVar "partitionSaid") (EFieldAccess (EVar "read") "prSaid"))) (DoLet false false (PVar "roots") (EApp (EVar "canonicalSet") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlRoot"))) (EVar "deps")) (EApp (EVar "toList") (EVar "stdlib"))))) (DoLet false false (PVar "lines") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "lineFact") (EVar "cachePkg")) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "roots"))) (EVar "deps"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "lineTargets") (EVar "lines")) (EVar "rest"))) (ERecordCreate "ReadPackages" ((fa "rpLines" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "lines")) (EFieldAccess (EVar "acc") "rpLines"))) (fa "rpUnread" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "unreads")) (EFieldAccess (EVar "acc") "rpUnread"))) (fa "rpKeyFaults" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EFieldAccess (EVar "read") "prKeyFaults")) (EFieldAccess (EVar "acc") "rpKeyFaults"))) (fa "rpDirs" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "dir")) (EFieldAccess (EVar "acc") "rpDirs"))) (fa "rpHeld" (EIf (EFieldAccess (EVar "read") "prHeld") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EFieldAccess (EVar "acc") "rpHeld")) (EFieldAccess (EVar "acc") "rpHeld"))) (fa "rpRootOnly" (EBinOp "++" (EFieldAccess (EVar "acc") "rpRootOnly") (EFieldAccess (EVar "read") "prRootOnly"))) (fa "rpNames" (EMatch (EFieldAccess (EVar "read") "prName") (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "n")) (EFieldAccess (EVar "acc") "rpNames"))) (arm (PCon "None") () (EFieldAccess (EVar "acc") "rpNames")))) (fa "rpUnnamed" (EMatch (EFieldAccess (EVar "read") "prUnnamed") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "why")) (EFieldAccess (EVar "acc") "rpUnnamed"))) (arm (PCon "None") () (EFieldAccess (EVar "acc") "rpUnnamed"))))))))))))) (EApp (EApp (EVar "go") (EListLit (ETuple (EVar "rootCanon") (EVar "rootDir")))) (EVar "noneRead"))))
(DData Private "PackageRead" () ((variant "PackageRead" (ConNamed (field "prSaid" (TyApp (TyCon "List") (TyCon "Said"))) (field "prKeyFaults" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "prRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "prHeld" (TyCon "Bool")) (field "prName" (TyApp (TyCon "Option") (TyCon "String"))) (field "prUnnamed" (TyApp (TyCon "Option") (TyCon "Unnamed")))))) ())
(DTypeSig false "readPackage" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "PackageRead")))))
(DFunDef false "readPackage" ((PVar "isRoot") (PVar "dir")) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "manifestPath") (EVar "dir"))) (DoLet false false (PVar "faultOfKey") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "manifest")) (EFieldAccess (EVar "f") "kfLine")) (EFieldAccess (EVar "f") "kfReason")))) (DoExpr (EMatch (EApp (EVar "tryReadManifestAt") (EVar "dir")) (arm (PCon "Ok" (PCon "Some" (PVar "ls"))) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "packageKeyFaults") (EVar "ls"))) (DoLet false false (PVar "judged") (EIf (EVar "isRoot") (EApp (EVar "rootKeyFaults") (EVar "ls")) (EVar "shared"))) (DoExpr (ERecordCreate "PackageRead" ((fa "prSaid" (EApp (EApp (EApp (EVar "scanDeps") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (EVar "dir")) (EVar "ls"))) (fa "prKeyFaults" (EApp (EApp (EVar "map") (EVar "faultOfKey")) (EVar "judged"))) (fa "prRootOnly" (EApp (EApp (EVar "map") (EVar "faultOfKey")) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "f")) (EVar "shared"))))) (EVar "judged")))) (fa "prHeld" (EVar "True")) (fa "prName" (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "packageNameOf") (EVar "ls")))) (fa "prUnnamed" (EMatch (EApp (EVar "packageNameOf") (EVar "ls")) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Some") (EVar "NoName"))) (arm PWild () (EVar "None"))))))))) (arm (PCon "Ok" (PCon "None")) () (ERecordCreate "PackageRead" ((fa "prSaid" (EListLit)) (fa "prKeyFaults" (EListLit)) (fa "prRootOnly" (EListLit)) (fa "prHeld" (EVar "False")) (fa "prName" (EVar "None")) (fa "prUnnamed" (EApp (EVar "Some") (EVar "NoManifest")))))) (arm (PCon "Err" (PVar "why")) () (ERecordCreate "PackageRead" ((fa "prSaid" (EListLit)) (fa "prKeyFaults" (EListLit (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "manifest")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "manifest")) (EVar "why")))) (ELit (LString "")))))) (fa "prRootOnly" (EListLit)) (fa "prHeld" (EVar "True")) (fa "prName" (EVar "None")) (fa "prUnnamed" (EVar "None")))))))))
(DTypeSig false "canonicalSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "canonicalSet" ((PVar "dirs")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EVar "dirs"))) (EVar "omEmpty")))
(DTypeSig false "lineFact" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "LineFact")))))))))
(DFunDef false "lineFact" ((PVar "cachePkg") (PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "roots") (PVar "l")) (EBlock (DoLet false false (PVar "shadows") (EIf (EApp (EVar "guessesName") (EVar "l")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EVar "roots")) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EFieldAccess (EVar "l") "dlName")))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EVar "cachePkg")) (arm (PTuple (PCon "BadSource" PWild) PWild) () (EApp (EApp (EVar "unplaced") (EVar "l")) (EVar "shadows"))) (arm (PTuple (PCon "GitSource" PWild PWild) (PCon "None")) () (EApp (EApp (EVar "unplaced") (EVar "l")) (EVar "shadows"))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "pkg")) (EVar "url")) (EVar "commit"))) (DoExpr (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EVar "entry")) (fa "lfPlaced" (EVar "True")) (fa "lfOnDisk" (EMatch (EApp (EVar "entryOnDisk") (EFieldAccess (EVar "l") "dlRoot")) (arm (PCon "ADirectory") ((GBool (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")) (EVar "entry")))) (EVar "ALink")) (arm (PVar "other") () (EVar "other")))) (fa "lfShadows" (EVar "shadows"))))))) (arm (PTuple (PCon "PathSource") PWild) () (EBlock (DoLet false false (PVar "onDisk") (EApp (EVar "onDiskAt") (EFieldAccess (EVar "l") "dlRoot"))) (DoExpr (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfPlaced" (EBinOp "==" (EVar "onDisk") (EVar "ADirectory"))) (fa "lfOnDisk" (EVar "onDisk")) (fa "lfShadows" (EVar "shadows")))))))))))
(DTypeSig false "guessesName" (TyFun (TyCon "DepLine") (TyCon "Bool")))
(DFunDef false "guessesName" ((PVar "l")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "l") "dlName") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "BadSource") (EVar "NoEquals")))))
(DTypeSig false "unplaced" (TyFun (TyCon "DepLine") (TyFun (TyApp (TyCon "Option") (TyCon "Shadowed")) (TyCon "LineFact"))))
(DFunDef false "unplaced" ((PVar "l") (PVar "shadows")) (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EFieldAccess (EVar "l") "dlRoot")) (fa "lfPlaced" (EVar "False")) (fa "lfOnDisk" (EVar "Absent")) (fa "lfShadows" (EVar "shadows")))))
(DTypeSig false "onDiskAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OnDisk"))))
(DFunDef false "onDiskAt" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EVar "ADirectory")) (arm (PCon "Ok" PWild) () (EVar "AFile")) (arm (PCon "Err" PWild) () (EVar "Absent"))))
(DTypeSig false "entryOnDisk" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OnDisk"))))
(DFunDef false "entryOnDisk" ((PVar "path")) (EMatch (EApp (EVar "onDiskAt") (EVar "path")) (arm (PCon "ADirectory") () (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" (PList)) () (EVar "Absent")) (arm PWild () (EVar "ADirectory")))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "entryFetched" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "entryFetched" ((PVar "path")) (EBinOp "==" (EApp (EVar "entryOnDisk") (EVar "path")) (EVar "ADirectory")))
(DTypeSig false "present" (TyFun (TyCon "LineFact") (TyCon "Bool")))
(DFunDef false "present" ((PVar "lf")) (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "ADirectory")))
(DTypeSig false "lineTargets" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lineTargets" ((PVar "lines")) (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EApp (EApp (EVar "filter") (EVar "present")) (EVar "lines"))))
(DTypeSig true "shadowedBy" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))))
(DFunDef false "shadowedBy" ((PVar "roots") (PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "name")) (EApp (EApp (EApp (EVar "firstEntry") (EVar "roots")) (EVar "name")) (EBinOp "++" (EListLit (ETuple (EVar "DeclaringPackage") (EVar "dir")) (ETuple (EVar "RootPackage") (EVar "rootDir"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EVar "StdlibPackage") (EVar "s")))) (EApp (EVar "toList") (EVar "stdlib"))))))
(DTypeSig false "firstEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ShadowOwner") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))
(DFunDef false "firstEntry" ((PVar "roots") (PVar "name") (PVar "owners")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "owner") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "topLevelEntry") (EVar "roots")) (EVar "owner")) (EVar "dir")) (EVar "name")))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "owners"))))
(DTypeSig false "topLevelEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ShadowOwner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))))
(DFunDef false "topLevelEntry" ((PVar "roots") (PVar "owner") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))) (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowModule")) (fa "shPath" (EVar "file"))))) (EMatch (EApp (EVar "listDir") (EVar "sub")) (arm (PCon "Ok" PWild) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "StdlibPackage")) (EApp (EApp (EApp (EVar "packageRootAt") (EVar "roots")) (EVar "sub")) (EApp (EVar "canonicalOrSelf") (EVar "sub")))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowDirectory")) (fa "shPath" (EVar "sub"))))))) (arm (PCon "Err" PWild) () (EVar "None")))))))
(DTypeSig false "packageRootAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "packageRootAt" ((PVar "roots") (PVar "dir") (PVar "c")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "roots")) (EApp (EVar "manifestThere") (EVar "dir"))))
(DData Abstract "PackageGraph" () ((variant "PackageGraph" (ConNamed (field "pgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pgRootCanon" (TyCon "String")) (field "pgStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgStdlibCanon" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgEntryCanon" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgPackageRoots" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgEntryNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "pgCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgRootNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pgOverrides" (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))) (field "pgDirs" (TyApp (TyCon "List") (TyCon "String"))) (field "pgNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgReal" (TyCon "RealPaths"))))) ())
(DTypeSig true "realPathsOf" (TyFun (TyCon "PackageGraph") (TyCon "RealPaths")))
(DFunDef false "realPathsOf" ((PVar "g")) (EFieldAccess (EVar "g") "pgReal"))
(DData Public "GraphReading" () ((variant "GraphReading" (ConNamed (field "grManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "grRootFaults" (TyApp (TyCon "List") (TyCon "PackageError")))))) ())
(DImpl true "Eq" ((TyCon "GraphReading")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "GraphReading" ((rf "grManifests" (PVar "$der$a0")) (rf "grRootFaults" (PVar "$der$a1"))) false) (PRec "GraphReading" ((rf "grManifests" (PVar "$der$b0")) (rf "grRootFaults" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "GraphReading")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "GraphReading" ((rf "grManifests" (PVar "$der$a0")) (rf "grRootFaults" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GraphReading {")) (ELit (LString " grManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grRootFaults = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "packageGraphOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))
(DFunDef false "packageGraphOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "snd") (EApp (EApp (EVar "judgePackageGraph") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "judgePackageGraph" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph")))))))
(DFunDef false "judgePackageGraph" ((PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findManifestDir")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "judgePackageGraphBy" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))))
(DFunDef false "judgePackageGraphBy" ((PVar "findRoot") (PVar "entry") (PVar "roots")) (EApp (EVar "decide") (EApp (EApp (EApp (EVar "readFacts") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))))
(DTypeSig false "decide" (TyFun (TyCon "Facts") (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph")))))
(DFunDef false "decide" ((PVar "facts")) (EBlock (DoLet false false (PVar "choice") (EApp (EVar "rootChoice") (EVar "facts"))) (DoLet false false (PVar "order") (EApp (EApp (EVar "reachOrder") (EVar "facts")) (EVar "choice"))) (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "requirements") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoLet false false (PVar "lineErrs") (EApp (EApp (EApp (EApp (EVar "lineErrors") (EVar "facts")) (EVar "choice")) (EVar "order")) (EApp (EVar "conflicted") (EVar "byName")))) (DoLet false false (PVar "twoRoots") (EApp (EVar "twoRootErrors") (EVar "byName"))) (DoLet false false (PVar "verdict") (EMatch (EBinOp "++" (EVar "lineErrs") (EVar "twoRoots")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "graphOf") (EVar "facts")) (EVar "choice")) (EVar "order")))) (arm (PVar "errs") () (EApp (EVar "Err") (EVar "errs"))))) (DoExpr (ETuple (EApp (EApp (EVar "readingOf") (EVar "facts")) (EVar "order")) (EVar "verdict")))))
(DTypeSig false "readingOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "GraphReading"))))
(DFunDef false "readingOf" ((PVar "facts") (PVar "order")) (ERecordCreate "GraphReading" ((fa "grManifests" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "facts") "fHeld")) (EApp (EApp (EVar "map") (EVar "manifestPath")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fDirs"))) (EVar "None")))) (EVar "order"))) (fa "grRootFaults" (EFieldAccess (EVar "facts") "fRootOnly")))))
(DTypeSig false "rootChoice" (TyFun (TyCon "Facts") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))
(DFunDef false "rootChoice" ((PVar "facts")) (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EVar "lf")))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))))
(DTypeSig false "omFromFirst" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "omFromFirst" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "linesOf" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact")))))
(DFunDef false "linesOf" ((PVar "facts") (PVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fPackages"))))
(DTypeSig false "effectiveLine" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "LineFact"))))))
(DFunDef false "effectiveLine" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EIf (EBinOp "==" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EVar "lf") (EApp (EApp (EVar "optionOr") (EVar "lf")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")))))
(DTypeSig false "reachOrder" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachOrder" ((PVar "facts") (PVar "choice")) (ELetGroup ((lgb "root" (clause () (EFieldAccess (EVar "facts") "fRootCanon"))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "frontier")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "newTargets") (EVar "seen")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "childrenOf") (EVar "facts")) (EVar "choice"))) (EVar "frontier"))))) (DoExpr (EBinOp "++" (EVar "frontier") (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EVar "next")) (EVar "seen"))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "root"))) (EVar "omEmpty"))) (EListLit (EVar "root")))))
(DTypeSig false "childrenOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "childrenOf" ((PVar "facts") (PVar "choice") (PVar "c")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")) (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c")))) (EApp (EVar "filter") (EVar "present"))) (EApp (EVar "map") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfCanon")))))
(DTypeSig false "newTargets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newTargets" ((PVar "seen") (PVar "cs")) (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen"))))) (EVar "cs")))
(DTypeSig false "replaced" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "Bool"))))))
(DFunDef false "replaced" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EApp (EVar "not") (EApp (EVar "guessesName") (EFieldAccess (EVar "lf") "lfLine")))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice"))))
(DTypeSig false "lineErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "lineErrors" ((PVar "facts") (PVar "choice") (PVar "order") (PVar "clashing")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "inLineOrder") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ETuple (EFieldAccess (EVar "u") "urLine") (EListLit (EApp (EVar "UnreadLine") (EVar "u")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fUnread")))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "faultLine") (EVar "e"))) (EListLit (EVar "e"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fKeyFaults"))))))) (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlLine") (EApp (EApp (EApp (EApp (EApp (EVar "lineFaults") (EVar "facts")) (EVar "choice")) (EVar "clashing")) (EVar "c")) (EVar "lf"))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")))))) (EVar "order")))
(DTypeSig false "faultLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "faultLine" ((PVar "err")) (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PCons (PTuple PWild (PVar "n")) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "inLineOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "PackageError")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "PackageError")))) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "inLineOrder" ((PList) (PVar "ys")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "ys")))
(DFunDef false "inLineOrder" ((PVar "xs") (PList)) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "xs")))
(DFunDef false "inLineOrder" ((PCons (PTuple (PVar "n") (PVar "x")) (PVar "xs")) (PCons (PTuple (PVar "m") (PVar "y")) (PVar "ys"))) (EIf (EBinOp "<=" (EVar "n") (EVar "m")) (EBinOp "++" (EVar "x") (EApp (EApp (EVar "inLineOrder") (EVar "xs")) (EBinOp "::" (ETuple (EVar "m") (EVar "y")) (EVar "ys")))) (EBinOp "++" (EVar "y") (EApp (EApp (EVar "inLineOrder") (EBinOp "::" (ETuple (EVar "n") (EVar "x")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "lineFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError"))))))))
(DFunDef false "lineFaults" ((PVar "facts") (PVar "choice") (PVar "clashing") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "shadow") (EMatch (EFieldAccess (EVar "lf") "lfShadows") (arm (PCon "Some" (PVar "what")) () (EListLit (EApp (EApp (EVar "ShadowingName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "what")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")) (EVar "shadow") (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "sourceFaults") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "isNamingFault")) (EVar "own")) (EVar "own") (EBinOp "++" (EVar "shadow") (EVar "own")))))))))
(DTypeSig false "isNamingFault" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNamingFault" ((PCon "KeyNotName" PWild PWild)) (EVar "True"))
(DFunDef false "isNamingFault" ((PCon "NamesNoPackage" PWild PWild)) (EVar "True"))
(DFunDef false "isNamingFault" ((PCon "NamesItself" PWild)) (EVar "True"))
(DFunDef false "isNamingFault" (PWild) (EVar "False"))
(DTypeSig false "sourceFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "sourceFaults" ((PVar "facts") (PVar "clashing") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "l") (EFieldAccess (EVar "lf") "lfLine")) (DoExpr (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "BadSource" (PVar "why")) () (EListLit (EApp (EApp (EVar "BadForm") (EVar "l")) (EVar "why")))) (arm (PCon "GitSource" PWild PWild) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "lf") "lfPlaced")) (EListLit (EApp (EVar "NoCacheDirectory") (EVar "l"))) (EIf (EApp (EVar "present") (EVar "lf")) (EApp (EApp (EApp (EApp (EVar "namingFault") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "l") "dlName")) (EVar "clashing")) (EListLit) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "AFile")) (EListLit (EApp (EVar "NotADirectory") (EVar "l"))) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "ALink")) (EListLit (EApp (EVar "LinkedEntry") (EVar "l"))) (EListLit (EApp (EVar "NotFetched") (EVar "l"))))))))) (arm (PCon "PathSource") () (EMatch (EApp (EApp (EApp (EVar "entryLeft") (EVar "facts")) (EVar "c")) (EVar "lf")) (arm (PCon "Some" (PVar "entry")) () (EListLit (EApp (EApp (EVar "LeavesEntry") (EVar "l")) (EVar "entry")))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "lf") "lfOnDisk") (arm (PCon "ADirectory") () (EApp (EApp (EApp (EApp (EVar "namingFault") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf"))) (arm (PCon "AFile") () (EListLit (EApp (EVar "NotADirectory") (EVar "l")))) (arm (PCon "ALink") () (EListLit (EApp (EVar "LinkedEntry") (EVar "l")))) (arm (PCon "Absent") () (EListLit (EApp (EVar "MissingDirectory") (EVar "l"))))))))))))
(DTypeSig false "namingFault" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "namingFault" ((PVar "facts") (PVar "clashing") (PVar "c") (PVar "lf")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "clashing")) (EListLit) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfCanon") (EVar "c")) (EListLit (EApp (EVar "NamesItself") (EFieldAccess (EVar "lf") "lfLine"))) (EIf (EApp (EApp (EVar "isStdlibDir") (EVar "facts")) (EFieldAccess (EVar "lf") "lfCanon")) (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "TheStdlib"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "lf") "lfCanon")) (EFieldAccess (EVar "facts") "fNames")) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp "/=" (EVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EListLit (EApp (EApp (EVar "KeyNotName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "name"))) (EListLit))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "lf") "lfCanon")) (EFieldAccess (EVar "facts") "fUnnamed")) (arm (PCon "Some" (PCon "NoName")) () (EIf (EApp (EApp (EVar "hasUnread") (EVar "facts")) (EFieldAccess (EVar "lf") "lfCanon")) (EListLit) (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "NoName"))))) (arm (PCon "Some" (PVar "why")) () (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "why")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isStdlibDir" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isStdlibDir" ((PVar "facts") (PVar "c")) (EMatch (EFieldAccess (EVar "facts") "fStdlib") (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "c") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "c")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hasUnread" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasUnread" ((PVar "facts") (PVar "c")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fUnread"))))))
(DTypeSig false "entryLeft" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryLeft" ((PVar "facts") (PVar "c") (PVar "lf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "entryHolding") (EFieldAccess (EVar "facts") "fCachePkg")) (EVar "c"))) (ELam ((PVar "entry")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "lf") "lfCanon") (EVar "entry")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/")))) (EFieldAccess (EVar "lf") "lfCanon"))) (EVar "None") (EApp (EVar "Some") (EVar "entry"))))))
(DTypeSig false "entryHolding" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "entryHolding" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "entryHolding" ((PCon "Some" (PVar "pkg")) (PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/")))) (EVar "c"))) (ELam ((PVar "rest")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "rest")) (arm (PCons (PVar "repo") (PCons (PVar "commit") PWild)) () (EIf (EBinOp "||" (EBinOp "==" (EVar "repo") (ELit (LString ""))) (EBinOp "==" (EVar "commit") (ELit (LString "")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "conflicted" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "conflicted" ((PVar "byName")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp ">" (EApp (EVar "length") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (ELit (LInt 1))))) (EApp (EVar "omKeys") (EVar "byName")))) (EVar "omEmpty")))
(DTypeSig false "twoRootErrors" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "twoRootErrors" ((PVar "byName")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EVar "namedTwoRoots") (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (EApp (EVar "omKeys") (EVar "byName"))))
(DTypeSig false "namedTwoRoots" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "namedTwoRoots" ((PCon "None")) (EListLit))
(DFunDef false "namedTwoRoots" ((PCon "Some" (PVar "byRoot"))) (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EVar "byRoot")))) (EApp (EVar "omKeys") (EVar "byRoot"))) (arm (PCons (PCon "Some" (PVar "first")) (PVar "rest")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "twoRootsWith") (EVar "first"))) (EVar "rest"))) (arm PWild () (EListLit))))
(DTypeSig false "twoRootsWith" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "Option") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "twoRootsWith" ((PVar "first") (PCon "Some" (PVar "other"))) (EListLit (EApp (EApp (EVar "TwoRoots") (EFieldAccess (EVar "first") "lfLine")) (EFieldAccess (EVar "other") "lfLine"))))
(DFunDef false "twoRootsWith" (PWild (PCon "None")) (EListLit))
(DTypeSig false "requirements" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact")))))))
(DFunDef false "requirements" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "lf")) (EApp (EApp (EVar "addRequirement") (EVar "lf")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "standing") (EVar "facts")) (EVar "choice"))) (EVar "order"))))
(DTypeSig false "standing" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact"))))))
(DFunDef false "standing" ((PVar "facts") (PVar "choice") (PVar "c")) (EApp (EApp (EVar "filter") (ELam ((PVar "lf")) (EBinOp "&&" (EFieldAccess (EVar "lf") "lfPlaced") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))
(DTypeSig false "addRequirement" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))))
(DFunDef false "addRequirement" ((PVar "lf") (PVar "acc")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (DoLet false false (PVar "byRoot") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "byRoot")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "lf")) (EVar "byRoot"))) (EVar "acc"))))))
(DTypeSig false "graphOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageGraph")))))
(DFunDef false "graphOf" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "facts") "fRootCanon")))) (EVar "order"))) (DoLet false false (PVar "effective") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order"))) (DoLet false false (PVar "stdlibCanon") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon"))))) (EFieldAccess (EVar "facts") "fStdlib"))) (DoExpr (ERecordCreate "PackageGraph" ((fa "pgRoots" (EFieldAccess (EVar "facts") "fRoots")) (fa "pgRootCanon" (EFieldAccess (EVar "facts") "fRootCanon")) (fa "pgStdlib" (EFieldAccess (EVar "facts") "fStdlib")) (fa "pgStdlibCanon" (EVar "stdlibCanon")) (fa "pgPackageRoots" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "others") (EApp (EVar "toList") (EVar "stdlibCanon")))) (EVar "omEmpty"))) (fa "pgEntryCanon" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EFieldAccess (EVar "facts") "fCanon"))))) (EApp (EVar "entryRoots") (EFieldAccess (EVar "facts") "fRoots")))) (EVar "omEmpty"))) (fa "pgEntryNames" (EApp (EVar "namesOf") (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))) (fa "pgPackages" (EApp (EApp (EApp (EVar "packageNames") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot") (EFieldAccess (EVar "lf") "lfCanon")))) (EVar "effective"))) (EFieldAccess (EVar "facts") "fCanon"))) (fa "pgRootNames" (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")))) (EVar "effective")))) (fa "pgDeclarers" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "flatMap") (EApp (EVar "linesOf") (EVar "facts"))) (EVar "order")) (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EVar "lf") "lfLine"))))) (EVar "omFromFirst"))) (fa "pgOverrides" (EApp (EApp (EApp (EVar "overrides") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgDirs" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fDirs"))))) (EVar "order"))) (fa "pgNames" (EFieldAccess (EVar "facts") "fNames")) (fa "pgReal" (EApp (EVar "newRealPaths") (ELit LUnit))))))))
(DTypeSig false "entryRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRoots" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons PWild (PAs "rest" (PCons PWild PWild))) () (EApp (EVar "reverseL") (EVar "rest"))) (arm PWild () (EVar "roots"))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "lines")) (EApp (EVar "omFromFirst") (EApp (EApp (EVar "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EVar "lines"))))
(DTypeSig false "packageNames" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "packageNames" ((PVar "facts") (PVar "choice") (PVar "cs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EVar "namesOf") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "cs")))
(DTypeSig false "overrides" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))))
(DFunDef false "overrides" ((PVar "facts") (PVar "choice") (PVar "others")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "overrideOf") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "others")))
(DTypeSig false "overrideOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))))
(DFunDef false "overrideOf" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")) (arm (PCon "Some" (PVar "chosen")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "chosen") "lfCanon") (EFieldAccess (EVar "lf") "lfCanon")) (EApp (EVar "not") (EApp (EVar "present") (EVar "lf"))))) (EListLit (ETuple (EFieldAccess (EVar "lf") "lfLine") (EFieldAccess (EVar "chosen") "lfLine"))) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "rootName" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rootName" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (EFieldAccess (EVar "g") "pgRootNames")))
(DTypeSig true "rootPackageDir" (TyFun (TyCon "PackageGraph") (TyCon "String")))
(DFunDef false "rootPackageDir" ((PVar "g")) (EFieldAccess (EVar "g") "pgRootCanon"))
(DTypeSig true "graphPackages" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "graphPackages" ((PVar "g")) (EFieldAccess (EVar "g") "pgDirs"))
(DTypeSig true "rootOverrides" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))
(DFunDef false "rootOverrides" ((PVar "g")) (EFieldAccess (EVar "g") "pgOverrides"))
(DTypeSig true "inDependency" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inDependency" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon"))) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages"))))))
(DTypeSig false "canonOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonOf" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "g") "pgCanon"))))
(DData Abstract "PackageCtx" () ((variant "PackageCtx" (ConNamed (field "pcRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pcNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pcEntry" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pcBounds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pcCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcOwn" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "pcReal" (TyCon "RealPaths"))))) ())
(DTypeSig true "contextOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "PackageCtx"))))
(DFunDef false "contextOf" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoLet false false (PVar "entryCtx") (ERecordCreate "PackageCtx" ((fa "pcRoots" (EFieldAccess (EVar "g") "pgRoots")) (fa "pcNames" (EFieldAccess (EVar "g") "pgEntryNames")) (fa "pcDeclarers" (EFieldAccess (EVar "g") "pgDeclarers")) (fa "pcEntry" (EFieldAccess (EVar "g") "pgEntryCanon")) (fa "pcBounds" (EFieldAccess (EVar "g") "pgPackageRoots")) (fa "pcCanon" (EFieldAccess (EVar "g") "pgCanon")) (fa "pcOwn" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "rootPackageSpelled") (EVar "g"))))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "g") "pgRootCanon")) (EFieldAccess (EVar "g") "pgNames")))) (fa "pcReal" (EFieldAccess (EVar "g") "pgReal"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EFieldAccess (EVar "g") "pgRoots"))))) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "c")) (EFieldAccess (EVar "g") "pgStdlibCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EVar "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "omEmpty")) (fa "pcOwn" (EVar "None")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages")) (arm (PCon "Some" (PVar "names")) () (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EVar "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "names")) (fa "pcOwn" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "root")))) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgNames"))))))) (arm (PCon "None") () (EVar "entryCtx"))))))))
(DTypeSig false "rootPackageSpelled" (TyFun (TyCon "PackageGraph") (TyCon "String")))
(DFunDef false "rootPackageSpelled" ((PVar "g")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "g") "pgRootCanon")) (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "r")) (EFieldAccess (EVar "g") "pgRootCanon")))) (EFieldAccess (EVar "g") "pgRoots"))))
(DTypeSig true "declaredNamesOf" (TyFun (TyCon "PackageCtx") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declaredNamesOf" ((PVar "ctx")) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "ctx") "pcNames")))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "ctx") "pcNames"))))
(DTypeSig false "ownRootFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownRootFirst" ((PVar "root") (PList)) (EListLit (EVar "root")))
(DFunDef false "ownRootFirst" ((PVar "root") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "root")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "root") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig true "declaredContext" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "PackageCtx")))))
(DFunDef false "declaredContext" ((PVar "deps") (PVar "roots")) (ERecordCreate "PackageCtx" ((fa "pcRoots" (EVar "roots")) (fa "pcNames" (EApp (EVar "omFromFirst") (EVar "deps"))) (fa "pcDeclarers" (EVar "omEmpty")) (fa "pcEntry" (EApp (EVar "canonicalSet") (EApp (EVar "entryRoots") (EVar "roots")))) (fa "pcBounds" (EApp (EVar "canonicalSet") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "deps")) (EApp (EVar "toList") (EApp (EVar "lastRoot") (EVar "roots")))))) (fa "pcCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalOrSelf") (EVar "r"))))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "deps")) (EVar "roots")))) (EVar "omEmpty"))) (fa "pcOwn" (EVar "None")) (fa "pcReal" (EApp (EVar "newRealPaths") (ELit LUnit))))))
(DData Public "ImportTarget" () ((variant "Found" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotInPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "Undeclared" (ConPos (TyCon "DepLine"))) (variant "OtherPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "OwnName" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotFound" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportTarget")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Found" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotInPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Undeclared" (PVar "$der$a0")) (PCon "Undeclared" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OtherPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OtherPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImportTarget")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Found ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotInPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Undeclared" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Undeclared ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OtherPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OtherPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotFound") () (ELit (LString "NotFound")))))))
(DTypeSig true "resolveImport" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))
(DFunDef false "resolveImport" ((PVar "ctx") (PVar "modId")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "NotFound")) (arm (PAs "segs" (PCons (PVar "seg0") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcNames")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EApp (EVar "inPackage") (EVar "ctx")) (EVar "seg0")) (EVar "root")) (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "firstUnder") (EVar "ctx")) (EFieldAccess (EVar "ctx") "pcRoots")) (EVar "segs")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "ctx") "pcOwn") (arm (PCon "Some" (PTuple (PVar "name") (PVar "dir"))) ((GBool (EBinOp "==" (EVar "name") (EVar "seg0")))) (EApp (EApp (EVar "OwnName") (EVar "name")) (EVar "dir"))) (arm PWild () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcDeclarers")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Undeclared") (EVar "l"))) (arm (PCon "None") () (EVar "NotFound"))))))))))))
(DTypeSig false "inPackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "inPackage" (PWild (PVar "name") (PVar "root") (PList)) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root")))
(DFunDef false "inPackage" ((PVar "ctx") (PVar "name") (PVar "root") (PVar "segs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "root")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EApp (EApp (EApp (EVar "reachedUnder") (EVar "ctx")) (EVar "root")) (EVar "segs")) (EVar "path")) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root"))))))
(DTypeSig false "firstUnder" (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ImportTarget")))))))
(DFunDef false "firstUnder" ((PVar "ctx") (PVar "roots") (PVar "segs")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "r") (PVar "rs"))) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "r")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "reachedUnder") (EVar "ctx")) (EVar "r")) (EVar "segs")) (EVar "path"))) (EApp (EVar "go") (EVar "rs")))))))) (EApp (EVar "go") (EVar "roots"))))
(DTypeSig false "reachedUnder" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "reachedUnder" ((PVar "ctx") (PVar "root") (PVar "segs") (PVar "path")) (EMatch (EApp (EApp (EApp (EVar "boundaryBelow") (EVar "ctx")) (EVar "root")) (EVar "segs")) (arm (PCon "Some" (PVar "boundary")) () (EApp (EApp (EVar "OtherPackage") (EVar "path")) (EVar "boundary"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "linkedPackage") (EVar "ctx")) (EVar "root")) (EVar "segs")) (EVar "path")) (arm (PCon "Some" (PTuple (PVar "file") (PVar "boundary"))) () (EApp (EApp (EVar "OtherPackage") (EVar "file")) (EVar "boundary"))) (arm (PCon "None") () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root")))))))
(DTypeSig false "linkedPackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "linkedPackage" ((PVar "ctx") (PVar "root") (PVar "segs") (PVar "path")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EApp (EVar "canonicalRoot") (EVar "ctx")) (EVar "root"))) (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "cPath") (EApp (EApp (EVar "modulePath") (EVar "cRoot")) (EVar "segs"))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EApp (EVar "dirOf") (EVar "cPath")))) (ELam ((PVar "pkg")) (EIf (EApp (EApp (EApp (EVar "samePackage") (EVar "ctx")) (EVar "pkg")) (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EVar "cRoot"))) (EVar "None") (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "spelledFrom") (EVar "ctx")) (EVar "root")) (EVar "cRoot")) (EVar "pkg"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "cPath")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/")))) (EVar "cPath")))) (DoExpr (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ""))) (EVar "written"))))))))))))
(DTypeSig false "packageAbove" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "packageAbove" ((PVar "ctx") (PVar "dir")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString "/")))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "None") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EApp (EVar "packageRootAt") (EFieldAccess (EVar "ctx") "pcBounds")) (EVar "dir")) (EVar "dir"))) (EApp (EVar "Some") (EVar "dir")) (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EApp (EVar "dirOf") (EVar "dir"))))))
(DTypeSig false "samePackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "samePackage" (PWild PWild (PCon "None")) (EVar "False"))
(DFunDef false "samePackage" ((PVar "ctx") (PVar "pkg") (PCon "Some" (PVar "own"))) (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "own")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "pkg")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EVar "omHasKey") (EVar "own")) (EFieldAccess (EVar "ctx") "pcEntry")))))
(DTypeSig false "spelledFrom" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "spelledFrom" ((PVar "ctx") (PVar "root") (PVar "cRoot") (PVar "c")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "r")) (EVar "c")))) (EFieldAccess (EVar "ctx") "pcRoots")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "way") (EApp (EApp (EVar "relativeBetween") (EVar "cRoot")) (EVar "c"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "way")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "./"))) (EVar "way"))))) (ELit (LString ""))))))))
(DTypeSig false "boundaryBelow" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "boundaryBelow" ((PVar "ctx") (PVar "root") (PVar "segs")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "innermost")) (EVar "innermost")) (clause ((PVar "dir") (PCons (PVar "seg") (PVar "rest")) (PVar "innermost")) (EBlock (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (DoLet false false (PVar "c") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "sub"))) (DoLet false false (PVar "bounds") (EBinOp "&&" (EApp (EApp (EApp (EVar "packageRootAt") (EFieldAccess (EVar "ctx") "pcBounds")) (EVar "sub")) (EVar "c")) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "canonicalRoot") (EVar "ctx")) (EVar "root"))) (EFieldAccess (EVar "ctx") "pcEntry")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "sub")) (EVar "rest")) (EIf (EVar "bounds") (EApp (EVar "Some") (EVar "sub")) (EVar "innermost")))))))) (EApp (EApp (EApp (EVar "go") (EVar "root")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "segs")) (ELit (LInt 1)))) (EVar "segs"))) (EVar "None"))))
(DTypeSig false "canonicalRoot" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "canonicalRoot" ((PVar "ctx") (PVar "root")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "ctx") "pcCanon")) (arm (PCon "Some" (PVar "c")) () (EVar "c")) (arm (PCon "None") () (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "root")))))
(DTypeSig false "modulePath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "modulePath" ((PVar "root") (PVar "segs")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "segs")) (ELit (LString ".mdk")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "insertAt" false) (mem "last" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "char") ((mem "isControlChar" false) (mem "isHexDigit" false) (mem "isSpace" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "cacheRootOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false) (mem "relativeBetween" false) (mem "RealPaths" false) (mem "newRealPaths" false) (mem "realPathIn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "Opener" false) (mem "controlIn" false) (mem "isDependenciesSection" false) (mem "lineKey" false) (mem "manifestThere" false) (mem "readManifestAt" false) (mem "readManifestText" false) (mem "tryReadManifestAt" false) (mem "withoutBom" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "reverseL" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("toml") ((mem "TomlValue" true))))
(DUse false (UseGroup ("driver" "manifest_keys") ((mem "KeyFault" true) (mem "packageKeyFaults" false) (mem "packageNameOf" false) (mem "rootKeyFaults" false))))
(DData Public "DepLine" () ((variant "DepLine" (ConNamed (field "dlManifest" (TyCon "String")) (field "dlLine" (TyCon "Int")) (field "dlName" (TyCon "String")) (field "dlPath" (TyCon "String")) (field "dlSource" (TyCon "DepSource")) (field "dlRoot" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "DepLine")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlSource" (PVar "$der$a4")) (rf "dlRoot" (PVar "$der$a5"))) false) (PRec "DepLine" ((rf "dlManifest" (PVar "$der$b0")) (rf "dlLine" (PVar "$der$b1")) (rf "dlName" (PVar "$der$b2")) (rf "dlPath" (PVar "$der$b3")) (rf "dlSource" (PVar "$der$b4")) (rf "dlRoot" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "DepLine")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepLine" ((rf "dlManifest" (PVar "$der$a0")) (rf "dlLine" (PVar "$der$a1")) (rf "dlName" (PVar "$der$a2")) (rf "dlPath" (PVar "$der$a3")) (rf "dlSource" (PVar "$der$a4")) (rf "dlRoot" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepLine {")) (ELit (LString " dlManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dlLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", dlName = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", dlPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", dlSource = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", dlRoot = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "DepSource" () ((variant "PathSource" (ConPos)) (variant "GitSource" (ConPos (TyCon "String") (TyCon "String"))) (variant "BadSource" (ConPos (TyCon "FormFault")))) ())
(DImpl true "Eq" ((TyCon "DepSource")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "PathSource") (PCon "PathSource")) () (EVar "True")) (arm (PTuple (PCon "GitSource" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GitSource" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BadSource" (PVar "$der$a0")) (PCon "BadSource" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepSource")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "PathSource") () (ELit (LString "PathSource"))) (arm (PCon "GitSource" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GitSource ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "BadSource" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "BadSource ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "FormFault" () ((variant "NotAString" (ConPos (TyApp (TyCon "Option") (TyCon "Opener")))) (variant "ControlChar" (ConPos (TyCon "Int"))) (variant "DottedName" (ConPos)) (variant "NotAName" (ConPos)) (variant "QuotedName" (ConPos (TyCon "String"))) (variant "TableHeader" (ConPos)) (variant "NoEquals" (ConPos)) (variant "OtherSpelling" (ConPos)) (variant "QuotedHeader" (ConPos)) (variant "TransportNotAllowed" (ConPos (TyCon "String"))) (variant "NotACommit" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "FormFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NotAString" (PVar "$der$a0")) (PCon "NotAString" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ControlChar" (PVar "$der$a0")) (PCon "ControlChar" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "DottedName") (PCon "DottedName")) () (EVar "True")) (arm (PTuple (PCon "NotAName") (PCon "NotAName")) () (EVar "True")) (arm (PTuple (PCon "QuotedName" (PVar "$der$a0")) (PCon "QuotedName" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "TableHeader") (PCon "TableHeader")) () (EVar "True")) (arm (PTuple (PCon "NoEquals") (PCon "NoEquals")) () (EVar "True")) (arm (PTuple (PCon "OtherSpelling") (PCon "OtherSpelling")) () (EVar "True")) (arm (PTuple (PCon "QuotedHeader") (PCon "QuotedHeader")) () (EVar "True")) (arm (PTuple (PCon "TransportNotAllowed" (PVar "$der$a0")) (PCon "TransportNotAllowed" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotACommit" (PVar "$der$a0")) (PCon "NotACommit" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "FormFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NotAString" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotAString ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ControlChar" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ControlChar ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "DottedName") () (ELit (LString "DottedName"))) (arm (PCon "NotAName") () (ELit (LString "NotAName"))) (arm (PCon "QuotedName" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "QuotedName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "TableHeader") () (ELit (LString "TableHeader"))) (arm (PCon "NoEquals") () (ELit (LString "NoEquals"))) (arm (PCon "OtherSpelling") () (ELit (LString "OtherSpelling"))) (arm (PCon "QuotedHeader") () (ELit (LString "QuotedHeader"))) (arm (PCon "TransportNotAllowed" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "TransportNotAllowed ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotACommit" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotACommit ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "findManifestDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findManifestDir" ((PVar "cur")) (EApp (EApp (EVar "nearestAbove") (EVar "manifestThere")) (EVar "cur")))
(DTypeSig true "nearestAbove" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nearestAbove" ((PVar "isRoot") (PVar "cur")) (EIf (EApp (EVar "isRoot") (EVar "cur")) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "parentSpelling") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "baseOf") (EVar "p")) (ELit (LString ".."))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "p")) (EApp (EVar "canonicalOrSelf") (EVar "cur")))) (EVar "None") (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "p"))))))))
(DTypeSig true "entryDirOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryDirOf" ((PVar "stdlibDir") (PVar "entry")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "dirOf") (EVar "entry"))) (DoExpr (EMatch (EApp (EVar "canonicalizePath") (EVar "entry")) (arm (PCon "Err" PWild) () (EVar "dir")) (arm (PCon "Ok" (PVar "real")) () (EBlock (DoLet false false (PVar "cStdlib") (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir"))) (DoLet false false (PVar "isRoot") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "manifestThere") (EVar "d")) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "d")) (EVar "cStdlib"))))) (DoLet false false (PVar "realDir") (EApp (EVar "dirOf") (EVar "real"))) (DoExpr (EMatch (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "realDir")) (arm (PCon "None") () (EVar "dir")) (arm (PCon "Some" (PVar "realRoot")) () (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EApp (EVar "nearestAbove") (EVar "isRoot")) (EVar "dir"))) (EApp (EVar "Some") (EVar "realRoot"))) (EVar "dir") (EApp (EApp (EVar "spelledAs") (EVar "entry")) (EVar "realDir"))))))))))))
(DTypeSig true "entryDirOfRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryDirOfRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "last") (EVar "roots")) (arm (PCon "Some" (PVar "stdlibDir")) () (EApp (EApp (EVar "entryDirOf") (EVar "stdlibDir")) (EVar "entry"))) (arm (PCon "None") () (EApp (EVar "dirOf") (EVar "entry")))))
(DTypeSig false "spelledAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "spelledAs" ((PVar "entry") (PVar "dir")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry")) (EVar "dir") (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relativeBetween") (EApp (EVar "canonicalOrSelf") (ELit (LString ".")))) (EVar "dir"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "./"))) (EVar "rel")))))))
(DTypeSig false "parentSpelling" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentSpelling" ((PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (ELit (LString "")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (ELit (LString "..")) (EIf (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString ".."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.."))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString "/"))) (EBinOp "||" (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString ""))) (EBinOp "==" (EApp (EVar "baseOf") (EVar "dir")) (ELit (LString "."))))) (EApp (EVar "parentSpelling") (EApp (EVar "dirOf") (EVar "dir"))) (EApp (EVar "dirOf") (EVar "dir")))))))
(DTypeSig true "manifestPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "manifestPath" ((PVar "dir")) (EApp (EVar "stringConcat") (EListLit (EVar "dir") (ELit (LString "/medaka.toml")))))
(DData Public "Unread" () ((variant "Unread" (ConNamed (field "urManifest" (TyCon "String")) (field "urLine" (TyCon "Int")) (field "urText" (TyCon "String")) (field "urReason" (TyCon "String")) (field "urOpens" (TyApp (TyCon "Option") (TyCon "Opener")))))) ())
(DImpl true "Eq" ((TyCon "Unread")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Unread" ((rf "urManifest" (PVar "$der$a0")) (rf "urLine" (PVar "$der$a1")) (rf "urText" (PVar "$der$a2")) (rf "urReason" (PVar "$der$a3")) (rf "urOpens" (PVar "$der$a4"))) false) (PRec "Unread" ((rf "urManifest" (PVar "$der$b0")) (rf "urLine" (PVar "$der$b1")) (rf "urText" (PVar "$der$b2")) (rf "urReason" (PVar "$der$b3")) (rf "urOpens" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Unread")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Unread" ((rf "urManifest" (PVar "$der$a0")) (rf "urLine" (PVar "$der$a1")) (rf "urText" (PVar "$der$a2")) (rf "urReason" (PVar "$der$a3")) (rf "urOpens" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Unread {")) (ELit (LString " urManifest = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", urLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", urText = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", urReason = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", urOpens = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Private "Said" () ((variant "SaysDep" (ConPos (TyCon "DepLine"))) (variant "SaysUnread" (ConPos (TyCon "Unread")))) ())
(DTypeSig false "partitionSaid" (TyFun (TyApp (TyCon "List") (TyCon "Said")) (TyTuple (TyApp (TyCon "List") (TyCon "DepLine")) (TyApp (TyCon "List") (TyCon "Unread")))))
(DFunDef false "partitionSaid" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "partitionSaid" ((PCons (PCon "SaysDep" (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "d") (EVar "deps")) (EVar "unread")))))
(DFunDef false "partitionSaid" ((PCons (PCon "SaysUnread" (PVar "u")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "rest"))) (DoExpr (ETuple (EVar "deps") (EBinOp "::" (EVar "u") (EVar "unread"))))))
(DTypeSig false "depsNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "depsNamed" ((PVar "key")) (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "==" (EFieldAccess (EVar "d") "dlName") (EVar "key")))))
(DTypeSig false "readSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Said")))))
(DFunDef false "readSaid" ((PVar "dir")) (EMatch (EApp (EVar "readManifestAt") (EVar "dir")) (arm (PCon "Some" (PVar "ls")) () (EApp (EApp (EApp (EVar "scanDeps") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (EVar "dir")) (EVar "ls"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "readDepLines" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "DepLine")))))
(DFunDef false "readDepLines" ((PVar "dir")) (EApp (EVar "fst") (EApp (EVar "partitionSaid") (EApp (EVar "readSaid") (EVar "dir")))))
(DTypeSig true "readPackageName" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "readPackageName" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readManifestAt") (EVar "dir"))) (ELam ((PVar "ls")) (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "packageNameOf") (EVar "ls"))))))
(DTypeSig false "scanDeps" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "List") (TyCon "Said"))))))
(DFunDef false "scanDeps" ((PVar "cache") (PVar "dir") (PVar "ls")) (ELetGroup ((lgb "depLine" (clause ((PVar "n") (PVar "name") (PVar "written") (PVar "source")) (EApp (EVar "SaysDep") (ERecordCreate "DepLine" ((fa "dlManifest" (EApp (EVar "manifestPath") (EVar "dir"))) (fa "dlLine" (EVar "n")) (fa "dlName" (EVar "name")) (fa "dlPath" (EVar "written")) (fa "dlSource" (EVar "source")) (fa "dlRoot" (EApp (EApp (EApp (EApp (EVar "sourceDir") (EVar "cache")) (EVar "dir")) (EVar "written")) (EVar "source")))))))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "section") (PCons (PVar "l") (PVar "rest"))) (EMatch (EVar "l") (arm (PCon "HeaderLine" (PVar "n") (PVar "opened") (PVar "isArray") (PVar "text")) () (EBlock (DoLet false false (PVar "headerFault") (EApp (EApp (EVar "depsHeaderFault") (ERecordCreate "HeaderWriting" ((fa "hwArray" (EVar "isArray")) (fa "hwQuoted" (EApp (EVar "isQuoted") (EApp (EVar "codeOf") (EVar "text"))))))) (EApp (EApp (EVar "headerName") (EVar "isArray")) (EVar "opened")))) (DoLet false false (PVar "said") (EMatch (EVar "headerFault") (arm (PCon "Some" (PTuple (PVar "name") (PVar "fault"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "codeOf") (EVar "text"))) (EApp (EVar "BadSource") (EVar "fault"))))) (arm (PCon "None") () (EListLit)))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "opened")) (EVar "rest")))))) (arm (PCon "KeyLine" (PVar "n") (PVar "s") (PVar "key") (PVar "value") (PVar "text")) () (EBlock (DoLet false false (PVar "said") (EIf (EApp (EVar "isDependenciesSection") (EVar "s")) (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "key")) (EApp (EApp (EVar "writtenOf") (EVar "value")) (EVar "text"))) (EApp (EApp (EApp (EVar "sourceOf") (EApp (EVar "leadingQuote") (EVar "text"))) (EVar "key")) (EVar "value")))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EApp (EVar "topLevel") (EVar "n")) (EVar "key")) (EVar "text")) (EListLit)))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest")))))) (arm (PCon "RefusedLine" (PVar "n") (PVar "text") (PVar "why") (PVar "opens")) () (EBlock (DoLet false false (PVar "code") (EApp (EVar "codeOf") (EVar "text"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "lineKeyOf") (EVar "text")) (EVar "code"))) (DoLet false false (PVar "said") (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDependenciesSection") (EVar "section")) (EApp (EVar "not") (EApp (EApp (EVar "Str.contains") (ELit (LString "="))) (EVar "code")))) (EApp (EVar "isNone") (EApp (EVar "lineKey") (EVar "text")))) (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "code")) (EVar "code")) (EApp (EVar "BadSource") (EVar "NoEquals")))) (EIf (EApp (EVar "isDependenciesSection") (EVar "section")) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "fault")) (EApp (EApp (EVar "refusedName") (EVar "text")) (EVar "code"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "refusedValue") (EApp (EVar "Str.trimAscii") (EVar "text")))) (EApp (EVar "BadSource") (EApp (EApp (EVar "refusedFault") (EVar "opens")) (EVar "fault"))))))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "section") (ELit (LString ""))) (EApp (EVar "isSome") (EApp (EVar "depsKeyName") (EVar "key")))) (EApp (EApp (EApp (EVar "topLevel") (EVar "n")) (EVar "key")) (EVar "text")) (EListLit (EApp (EVar "SaysUnread") (ERecordCreate "Unread" ((fa "urManifest" (EApp (EVar "manifestPath") (EVar "dir"))) (fa "urLine" (EVar "n")) (fa "urText" (EVar "text")) (fa "urReason" (EVar "why")) (fa "urOpens" (EVar "opens")))))))))) (DoExpr (EBinOp "++" (EVar "said") (EApp (EApp (EVar "go") (EVar "section")) (EVar "rest"))))))))) (lgb "topLevel" (clause ((PVar "n") (PVar "key") (PVar "text")) (EMatch (EApp (EVar "depsKeyName") (EVar "key")) (arm (PCon "Some" (PVar "name")) () (EListLit (EApp (EApp (EApp (EApp (EVar "depLine") (EVar "n")) (EVar "name")) (EApp (EVar "Str.trimAscii") (EVar "text"))) (EApp (EVar "BadSource") (EVar "OtherSpelling"))))) (arm (PCon "None") () (EListLit)))))) (EApp (EApp (EVar "go") (ELit (LString ""))) (EVar "ls"))))
(DTypeSig false "headerName" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "headerName" ((PCon "False") (PVar "opened")) (EVar "opened"))
(DFunDef false "headerName" ((PCon "True") (PVar "opened")) (EMatch (EApp (EApp (EVar "Str.lastIndexOf") (ELit (LString "."))) (EVar "opened")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "opened"))) (arm (PCon "None") () (EVar "opened"))))
(DData Private "HeaderWriting" () ((variant "HeaderWriting" (ConNamed (field "hwArray" (TyCon "Bool")) (field "hwQuoted" (TyCon "Bool"))))) ())
(DTypeSig false "depsHeaderFault" (TyFun (TyCon "HeaderWriting") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "FormFault"))))))
(DFunDef false "depsHeaderFault" ((PVar "writing") (PVar "name")) (EIf (EFieldAccess (EVar "writing") "hwArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "OtherSpelling")))) (EApp (EVar "depsKeyName") (EVar "name"))) (EIf (EApp (EVar "isDependenciesSection") (EVar "name")) (EIf (EFieldAccess (EVar "writing") "hwQuoted") (EApp (EVar "Some") (ETuple (ELit (LString "dependencies")) (EVar "QuotedHeader"))) (EVar "None")) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "dependencies"))) (EApp (EVar "squeezed") (EVar "name")))) (ELam ((PVar "rest")) (EIf (EBinOp "==" (EVar "rest") (ELit (LString ""))) (EApp (EVar "Some") (ETuple (ELit (LString "dependencies")) (EVar "OtherSpelling"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EVar "TableHeader")))) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "."))) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writtenOf" (TyFun (TyCon "TomlValue") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "writtenOf" ((PCon "TString" (PVar "s")) PWild) (EVar "s"))
(DFunDef false "writtenOf" (PWild (PVar "text")) (EApp (EVar "depValue") (EApp (EVar "Str.trimAscii") (EVar "text"))))
(DTypeSig false "refusedValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refusedValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EVar "raw") (EApp (EVar "depValue") (EVar "t"))))))
(DData Public "DepEdit" () ((variant "DepEdit" (ConNamed (field "deText" (TyCon "String")) (field "deLine" (TyCon "Int")) (field "deChange" (TyCon "DepChange"))))) ())
(DImpl true "Eq" ((TyCon "DepEdit")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DepEdit" ((rf "deText" (PVar "$der$a0")) (rf "deLine" (PVar "$der$a1")) (rf "deChange" (PVar "$der$a2"))) false) (PRec "DepEdit" ((rf "deText" (PVar "$der$b0")) (rf "deLine" (PVar "$der$b1")) (rf "deChange" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "DepEdit")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DepEdit" ((rf "deText" (PVar "$der$a0")) (rf "deLine" (PVar "$der$a1")) (rf "deChange" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DepEdit {")) (ELit (LString " deText = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", deLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", deChange = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "DepChange" () ((variant "Added" (ConPos)) (variant "Replaced" (ConPos (TyCon "String"))) (variant "Unchanged" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DepChange")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Added") (PCon "Added")) () (EVar "True")) (arm (PTuple (PCon "Replaced" (PVar "$der$a0")) (PCon "Replaced" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unchanged") (PCon "Unchanged")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepChange")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Added") () (ELit (LString "Added"))) (arm (PCon "Replaced" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Replaced ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Unchanged") () (ELit (LString "Unchanged")))))))
(DData Public "DepEditFault" () ((variant "DuplicateKey" (ConPos (TyApp (TyCon "List") (TyCon "Int")))) (variant "BadValue" (ConPos)) (variant "BadKey" (ConPos)) (variant "ReaderFault" (ConPos)) (variant "TailAfterValue" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "DepEditFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DuplicateKey" (PVar "$der$a0")) (PCon "DuplicateKey" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BadValue") (PCon "BadValue")) () (EVar "True")) (arm (PTuple (PCon "BadKey") (PCon "BadKey")) () (EVar "True")) (arm (PTuple (PCon "ReaderFault") (PCon "ReaderFault")) () (EVar "True")) (arm (PTuple (PCon "TailAfterValue" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TailAfterValue" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DepEditFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DuplicateKey" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "DuplicateKey ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BadValue") () (ELit (LString "BadValue"))) (arm (PCon "BadKey") () (ELit (LString "BadKey"))) (arm (PCon "ReaderFault") () (ELit (LString "ReaderFault"))) (arm (PCon "TailAfterValue" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TailAfterValue ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "NewDep" () ((variant "NewDep" (ConNamed (field "ndName" (TyCon "String")) (field "ndValue" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "NewDep")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NewDep" ((rf "ndName" (PVar "$der$a0")) (rf "ndValue" (PVar "$der$a1"))) false) (PRec "NewDep" ((rf "ndName" (PVar "$der$b0")) (rf "ndValue" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "NewDep")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NewDep" ((rf "ndName" (PVar "$der$a0")) (rf "ndValue" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NewDep {")) (ELit (LString " ndName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", ndValue = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "setDependencyLine" (TyFun (TyCon "String") (TyFun (TyCon "NewDep") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit")))))
(DFunDef false "setDependencyLine" ((PVar "text") (PVar "dep")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EFieldAccess (EVar "dep") "ndName"))) (EApp (EVar "Err") (EVar "BadKey")) (EIf (EApp (EVar "badValue") (EFieldAccess (EVar "dep") "ndValue")) (EApp (EVar "Err") (EVar "BadValue")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "editDependency") (EVar "text")) (EFieldAccess (EVar "dep") "ndName")) (EFieldAccess (EVar "dep") "ndValue")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "badValue" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "badValue" ((PVar "value")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "Str.contains") (ELit (LString "\""))) (EVar "value")) (EApp (EApp (EVar "Str.contains") (ELit (LString "\\"))) (EVar "value"))) (EApp (EApp (EDictApp "any") (EVar "isControlChar")) (EApp (EVar "Str.toChars") (EVar "value")))))
(DTypeSig false "editDependency" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit"))))))
(DFunDef false "editDependency" ((PVar "text") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "body") (EApp (EVar "withoutBom") (EVar "text"))) (DoLet false false (PVar "bom") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "Str.stripSuffix") (EVar "body")) (EVar "text")))) (DoLet false false (PVar "read") (EApp (EVar "readManifestText") (EVar "body"))) (DoLet false false (PVar "said") (EApp (EApp (EApp (EVar "scanDeps") (EVar "None")) (ELit (LString "."))) (EVar "read"))) (DoLet false false (PTuple (PVar "deps") PWild) (EApp (EVar "partitionSaid") (EVar "said"))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "depsNamed") (EVar "key")) (EVar "deps"))) (DoExpr (EIf (EApp (EApp (EVar "refusesAny") (EVar "key")) (EVar "said")) (EApp (EVar "Err") (EVar "ReaderFault")) (EMatch (EVar "mine") (arm (PList) () (EApp (EApp (EApp (EVar "readBack") (EVar "key")) (EVar "value")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "insertDependency") (EVar "bom")) (EVar "body")) (EVar "read")) (EVar "deps")) (EVar "key")) (EVar "value")))) (arm (PList (PVar "d")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "writtenOver") (EApp (EApp (EApp (EApp (EApp (EVar "replaceValue") (EVar "bom")) (EVar "text")) (EVar "body")) (EVar "value")) (EVar "d"))) (EApp (EVar "splitNl") (EVar "body")))) (ELam ((PVar "edit")) (EApp (EApp (EApp (EVar "readBack") (EVar "key")) (EVar "value")) (EVar "edit"))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "DuplicateKey") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlLine"))) (EVar "mine"))))))))))
(DTypeSig false "refusesAny" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Said")) (TyCon "Bool"))))
(DFunDef false "refusesAny" ((PVar "key") (PVar "said")) (EBlock (DoLet false false (PTuple (PVar "deps") (PVar "unread")) (EApp (EVar "partitionSaid") (EVar "said"))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "unread"))) (EApp (EApp (EDictApp "any") (EApp (EVar "refusesEdit") (EVar "key"))) (EVar "deps"))))))
(DTypeSig false "readBack" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit"))))))
(DFunDef false "readBack" ((PVar "key") (PVar "value") (PVar "edit")) (EBlock (DoLet false false (PVar "said") (EApp (EApp (EApp (EVar "scanDeps") (EVar "None")) (ELit (LString "."))) (EApp (EVar "readManifestText") (EFieldAccess (EVar "edit") "deText")))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "depsNamed") (EVar "key")) (EApp (EVar "fst") (EApp (EVar "partitionSaid") (EVar "said"))))) (DoExpr (EMatch (EVar "mine") (arm (PList (PVar "d")) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isGoodSource") (EFieldAccess (EVar "d") "dlSource")) (EBinOp "==" (EFieldAccess (EVar "d") "dlPath") (EVar "value"))) (EApp (EVar "not") (EApp (EApp (EVar "refusesAny") (EVar "key")) (EVar "said")))))) (EApp (EVar "Ok") (EVar "edit"))) (arm PWild () (EApp (EVar "Err") (EVar "ReaderFault")))))))
(DTypeSig false "refusesEdit" (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyCon "Bool"))))
(DFunDef false "refusesEdit" ((PVar "key") (PVar "d")) (EMatch (EFieldAccess (EVar "d") "dlSource") (arm (PCon "BadSource" (PCon "TableHeader")) () (EVar "True")) (arm (PCon "BadSource" (PCon "OtherSpelling")) () (EVar "True")) (arm (PCon "BadSource" (PCon "QuotedHeader")) () (EVar "True")) (arm (PCon "BadSource" (PCon "QuotedName" PWild)) () (EVar "True")) (arm (PCon "BadSource" (PCon "NoEquals")) () (EVar "True")) (arm (PCon "BadSource" (PCon "NotAString" (PCon "Some" PWild))) () (EVar "True")) (arm (PCon "BadSource" PWild) () (EBinOp "/=" (EFieldAccess (EVar "d") "dlName") (EVar "key"))) (arm PWild () (EVar "False"))))
(DTypeSig false "writtenOver" (TyFun (TyCon "DepEdit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "DepEditFault")) (TyCon "DepEdit")))))
(DFunDef false "writtenOver" ((PVar "edit") (PVar "ls")) (EIf (EBinOp "==" (EFieldAccess (EVar "edit") "deChange") (EVar "Unchanged")) (EApp (EVar "Ok") (EVar "edit")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tailOf") (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "edit") "deLine")) (EVar "ls"))) (arm (PCon "Some" (PVar "t")) () (EApp (EVar "Err") (EApp (EApp (EVar "TailAfterValue") (EFieldAccess (EVar "edit") "deLine")) (EVar "t")))) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "edit")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "lineAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lineAt" ((PVar "n") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (ELit (LString ""))) (clause ((PVar "i") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EVar "l") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "ls"))))
(DTypeSig false "tailOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tailOf" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "valueParts") (EVar "line"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild PWild (PVar "tail")) () (ELet false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "tail")) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "t") (ELit (LString ""))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t")))) (EApp (EVar "Some") (EVar "t")) (EVar "None"))))))))
(DTypeSig false "replaceValue" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepLine") (TyCon "DepEdit")))))))
(DFunDef false "replaceValue" ((PVar "bom") (PVar "text") (PVar "body") (PVar "value") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "isGoodSource") (EFieldAccess (EVar "d") "dlSource")) (EBinOp "==" (EFieldAccess (EVar "d") "dlPath") (EVar "value"))) (ERecordCreate "DepEdit" ((fa "deText" (EVar "text")) (fa "deLine" (EFieldAccess (EVar "d") "dlLine")) (fa "deChange" (EVar "Unchanged")))) (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EVar "bom") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "mapLine") (EFieldAccess (EVar "d") "dlLine")) (EApp (EVar "writeValue") (EVar "value"))) (EApp (EVar "splitNl") (EVar "body")))))) (fa "deLine" (EFieldAccess (EVar "d") "dlLine")) (fa "deChange" (EApp (EVar "Replaced") (EFieldAccess (EVar "d") "dlPath")))))))
(DTypeSig false "isGoodSource" (TyFun (TyCon "DepSource") (TyCon "Bool")))
(DFunDef false "isGoodSource" ((PCon "BadSource" PWild)) (EVar "False"))
(DFunDef false "isGoodSource" (PWild) (EVar "True"))
(DTypeSig false "insertDependency" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepEdit"))))))))
(DFunDef false "insertDependency" ((PVar "bom") (PVar "body") (PVar "read") (PVar "deps") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\"")))) (DoExpr (EMatch (EApp (EVar "lastDepsHeader") (EVar "read")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "insertInSection") (EVar "bom")) (EVar "body")) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "read"))) (EVar "deps")) (EVar "h")) (EVar "line"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "newSection") (EVar "bom")) (EVar "body")) (EVar "line")))))))
(DTypeSig false "insertInSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "DepEdit"))))))))
(DFunDef false "insertInSection" ((PVar "bom") (PVar "body") (PVar "stop") (PVar "deps") (PVar "h") (PVar "line")) (EBlock (DoLet false false (PVar "eol") (EApp (EVar "eolOf") (EVar "body"))) (DoLet false false (PVar "ls") (EApp (EVar "splitNl") (EVar "body"))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "lastKeyLine") (EVar "h")) (EVar "stop")) (EVar "deps"))) (DoLet false false (PVar "whole") (EIf (EBinOp "&&" (EBinOp "==" (EVar "after") (EApp (EMethodRef "length") (EVar "ls"))) (EApp (EVar "not") (EApp (EVar "endsNl") (EVar "body")))) (EBinOp "++" (EVar "body") (EVar "eol")) (EVar "body"))) (DoExpr (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EVar "bom") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "insertAt") (EVar "after")) (EBinOp "++" (EVar "line") (EApp (EVar "crOf") (EVar "eol")))) (EApp (EVar "splitNl") (EVar "whole")))))) (fa "deLine" (EBinOp "+" (EVar "after") (ELit (LInt 1)))) (fa "deChange" (EVar "Added")))))))
(DTypeSig false "newSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepEdit")))))
(DFunDef false "newSection" ((PVar "bom") (PVar "body") (PVar "line")) (EBlock (DoLet false false (PVar "eol") (EApp (EVar "eolOf") (EVar "body"))) (DoLet false false (PVar "whole") (EIf (EBinOp "||" (EBinOp "==" (EVar "body") (ELit (LString ""))) (EApp (EVar "endsNl") (EVar "body"))) (EVar "body") (EBinOp "++" (EVar "body") (EVar "eol")))) (DoLet false false (PVar "blank") (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LString "")) (EVar "eol"))) (DoExpr (ERecordCreate "DepEdit" ((fa "deText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "bom"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "blank"))) (ELit (LString "[dependencies]"))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString "")))) (fa "deLine" (EIf (EBinOp "==" (EVar "body") (ELit (LString ""))) (ELit (LInt 2)) (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "splitNl") (EVar "whole"))) (ELit (LInt 2))))) (fa "deChange" (EVar "Added")))))))
(DTypeSig false "lastDepsHeader" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "lastDepsHeader" ((PVar "ls")) (EBinOp "|>" (EBinOp "|>" (EVar "ls") (EApp (EDictApp "flatMap") (EVar "depsHeaderAt"))) (EVar "last")))
(DTypeSig false "depsHeaderAt" (TyFun (TyCon "ManifestLine") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "depsHeaderAt" ((PCon "HeaderLine" (PVar "n") (PVar "section") (PCon "False") PWild)) (EIf (EApp (EVar "isDependenciesSection") (EVar "section")) (EListLit (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "depsHeaderAt" (PWild) (EListLit))
(DTypeSig false "nextHeaderAfter" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "nextHeaderAfter" (PWild (PList)) (EVar "None"))
(DFunDef false "nextHeaderAfter" ((PVar "h") (PCons (PCon "HeaderLine" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (EVar "h")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "rest"))))
(DFunDef false "nextHeaderAfter" ((PVar "h") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "nextHeaderAfter") (EVar "h")) (EVar "rest")))
(DTypeSig false "lastKeyLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DepLine")) (TyCon "Int")))))
(DFunDef false "lastKeyLine" ((PVar "h") (PVar "stop") (PVar "deps")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "deps") (EApp (EMethodRef "filter") (EApp (EApp (EVar "inSection") (EVar "h")) (EVar "stop")))) (EApp (EMethodRef "map") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlLine")))) (EVar "last")) (EApp (EVar "optionOr") (EVar "h"))))
(DTypeSig false "inSection" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "DepLine") (TyCon "Bool")))))
(DFunDef false "inSection" ((PVar "h") (PCon "Some" (PVar "s")) (PVar "d")) (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "d") "dlLine") (EVar "h")) (EBinOp "<" (EFieldAccess (EVar "d") "dlLine") (EVar "s"))))
(DFunDef false "inSection" ((PVar "h") (PCon "None") (PVar "d")) (EBinOp ">" (EFieldAccess (EVar "d") "dlLine") (EVar "h")))
(DTypeSig false "mapLine" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "mapLine" ((PVar "n") (PVar "f") (PVar "ls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "l") (PVar "rest"))) (EBinOp "::" (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EApp (EVar "f") (EVar "l")) (EVar "l")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "ls"))))
(DTypeSig false "writeValue" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "writeValue" ((PVar "value") (PVar "line")) (EMatch (EApp (EVar "valueParts") (EVar "line")) (arm (PCon "None") () (EVar "line")) (arm (PCon "Some" (PTuple (PVar "before") PWild (PVar "tail"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString "\""))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "\""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString ""))))))
(DTypeSig false "valueParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))
(DFunDef false "valueParts" ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line"))) (ELam ((PVar "i")) (ELet false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")) (ELet false (PVar "lead") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "leadingBlanks") (EVar "rest"))) (EVar "rest")) (ELet false (PVar "after") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "lead"))) (EApp (EVar "stringLength") (EVar "rest"))) (EVar "rest")) (ELet false (PVar "token") (EApp (EVar "valueToken") (EVar "after")) (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "lead"))) (ELit (LString ""))) (EVar "token") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "token"))) (EApp (EVar "stringLength") (EVar "after"))) (EVar "after")))))))))))
(DTypeSig false "leadingBlanks" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "leadingBlanks" ((PVar "s")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "Str.toChars") (EVar "s")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i"))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "valueToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valueToken" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "s")) (EApp (EVar "quotedToken") (EVar "s")) (EIf (EVar "otherwise") (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "s"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "quotedToken" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedToken" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EVar "j") (ELit (LInt 2)))) (EVar "s"))) (arm (PCon "None") () (EApp (EVar "Str.trimAscii") (EVar "s")))))
(DTypeSig false "eolOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "eolOf" ((PVar "body")) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "\r\n"))) (EVar "body")) (ELit (LString "\r\n")) (ELit (LString "\n"))))
(DTypeSig false "crOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "crOf" ((PVar "eol")) (EIf (EBinOp "==" (EVar "eol") (ELit (LString "\r\n"))) (ELit (LString "\r")) (ELit (LString ""))))
(DTypeSig false "endsNl" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsNl" ((PVar "s")) (EApp (EApp (EVar "Str.endsWith") (ELit (LString "\n"))) (EVar "s")))
(DTypeSig false "depsKeyName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "depsKeyName" ((PVar "key")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "dependencies"))) (EApp (EVar "squeezed") (EVar "key")))) (ELam ((PVar "rest")) (EMatch (EVar "rest") (arm (PLit (LString "")) () (EApp (EVar "Some") (ELit (LString "dependencies")))) (arm (PVar "dotted") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "."))) (EVar "dotted"))) (ELam ((PVar "name")) (EApp (EVar "Some") (EIf (EBinOp "==" (EVar "name") (ELit (LString ""))) (ELit (LString "dependencies")) (EVar "name"))))))))))
(DTypeSig false "squeezed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "squeezed" ((PVar "s")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "s") (EVar "Str.toChars")) (EMethodRef "toList")) (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "\""))) (EBinOp "/=" (EVar "c") (ELit (LChar "'")))) (EBinOp "/=" (EVar "c") (ELit (LChar " ")))) (EBinOp "/=" (EVar "c") (ELit (LChar "\t"))))))) (EVar "Str.fromChars")))
(DTypeSig false "isQuoted" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQuoted" ((PVar "code")) (EBinOp "||" (EApp (EApp (EVar "Str.contains") (ELit (LString "\""))) (EVar "code")) (EApp (EApp (EVar "Str.contains") (ELit (LString "'"))) (EVar "code"))))
(DTypeSig false "leadingQuote" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "leadingQuote" ((PVar "text")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "Str.trimAscii") (EVar "text")))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString "\""))) (EBinOp "==" (EVar "first") (ELit (LString "'")))) (EApp (EVar "Some") (EVar "first")) (EVar "None")))))
(DTypeSig false "refusedName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "FormFault"))))))
(DFunDef false "refusedName" ((PVar "text") (PVar "code")) (EMatch (EApp (EVar "lineKey") (EVar "text")) (arm (PCon "Some" (PVar "k")) () (ETuple (EVar "k") (EApp (EApp (EVar "keyFault") (EApp (EVar "leadingQuote") (EVar "text"))) (EVar "k")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "raw") (EApp (EVar "keyBeforeEq") (EVar "code"))) (DoLet false false (PVar "key") (EApp (EVar "bareKey") (EVar "raw"))) (DoExpr (ETuple (EVar "key") (EApp (EApp (EVar "keyFault") (EApp (EVar "quoteOf") (EVar "raw"))) (EVar "key"))))))))
(DTypeSig false "refusedFault" (TyFun (TyApp (TyCon "Option") (TyCon "Opener")) (TyFun (TyApp (TyCon "Option") (TyCon "FormFault")) (TyCon "FormFault"))))
(DFunDef false "refusedFault" ((PCon "Some" (PVar "opens")) PWild) (EApp (EVar "NotAString") (EApp (EVar "Some") (EVar "opens"))))
(DFunDef false "refusedFault" ((PCon "None") (PVar "fault")) (EApp (EApp (EVar "optionOr") (EApp (EVar "NotAString") (EVar "None"))) (EVar "fault")))
(DTypeSig false "lineKeyOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lineKeyOf" ((PVar "text") (PVar "code")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "keyBeforeEq") (EVar "code")))) (EApp (EVar "lineKey") (EVar "text"))))
(DTypeSig false "bareKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareKey" ((PVar "k")) (EMatch (EApp (EVar "quoteOf") (EVar "k")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "k")) (ELit (LInt 1)))) (EVar "k"))) (arm (PCon "None") () (EVar "k"))))
(DTypeSig false "quoteOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "quoteOf" ((PVar "k")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "k"))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LString "\""))) (EBinOp "==" (EVar "first") (ELit (LString "'"))))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "k")) (EVar "first"))) (EApp (EVar "Some") (EVar "first")) (EVar "None")))))
(DTypeSig false "sourceOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "TomlValue") (TyCon "DepSource")))))
(DFunDef false "sourceOf" ((PVar "quote") (PVar "key") (PVar "value")) (EMatch (ETuple (EVar "value") (EApp (EApp (EVar "keyFault") (EVar "quote")) (EVar "key"))) (arm (PTuple (PCon "TString" (PVar "s")) (PVar "fault")) () (EMatch (ETuple (EApp (EVar "controlIn") (EVar "s")) (EVar "fault") (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "git+"))) (EVar "s"))) (arm (PTuple (PCon "Some" (PVar "code")) PWild PWild) () (EApp (EVar "BadSource") (EApp (EVar "ControlChar") (EVar "code")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "f")) PWild) () (EApp (EVar "BadSource") (EVar "f"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EVar "PathSource")) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "rest"))) () (EApp (EVar "gitSourceOf") (EVar "rest"))))) (arm (PTuple PWild (PCon "Some" (PVar "f"))) () (EApp (EVar "BadSource") (EVar "f"))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "BadSource") (EApp (EVar "NotAString") (EVar "None"))))))
(DTypeSig false "keyFault" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FormFault")))))
(DFunDef false "keyFault" ((PVar "quote") (PVar "key")) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "key")) (EApp (EVar "Some") (EVar "DottedName")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "key"))) (EApp (EVar "Some") (EVar "NotAName")) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EApp (EVar "QuotedName") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "")))))) (EVar "quote")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "key")) (EMatch (EApp (EMethodRef "toList") (EApp (EVar "Str.toChars") (EVar "key"))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "Char.isAlphaAscii") (EVar "first")) (EBinOp "==" (EVar "first") (ELit (LChar "_")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "Char.isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EVar "rest"))) (EBinOp "/=" (EVar "key") (ELit (LString "_"))))) (arm (PList) () (EVar "False"))))
(DTypeSig false "gitSourceOf" (TyFun (TyCon "String") (TyCon "DepSource")))
(DFunDef false "gitSourceOf" ((PVar "rest")) (EMatch (EApp (EApp (EVar "Str.lastIndexOf") (ELit (LString "#"))) (EVar "rest")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "gitSourceAt") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "rest"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "rest"))) (EVar "rest")))) (arm (PCon "None") () (EIf (EApp (EVar "allowedTransport") (EVar "rest")) (EApp (EVar "BadSource") (EApp (EVar "NotACommit") (ELit (LString "")))) (EApp (EVar "BadSource") (EApp (EVar "TransportNotAllowed") (EVar "rest")))))))
(DTypeSig false "gitSourceAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DepSource"))))
(DFunDef false "gitSourceAt" ((PVar "url") (PVar "commit")) (EIf (EApp (EVar "not") (EApp (EVar "allowedTransport") (EVar "url"))) (EApp (EVar "BadSource") (EApp (EVar "TransportNotAllowed") (EVar "url"))) (EIf (EApp (EVar "not") (EApp (EVar "isCommitId") (EVar "commit"))) (EApp (EVar "BadSource") (EApp (EVar "NotACommit") (EVar "commit"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "GitSource") (EVar "url")) (EVar "commit")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "allowedTransport" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "allowedTransport" ((PVar "url")) (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EApp (EVar "startsWith") (EVar "s")) (EVar "url")))) (EListLit (ELit (LString "https://")) (ELit (LString "ssh://")) (ELit (LString "file://")))))
(DTypeSig true "isCommitId" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isCommitId" ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 40))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EVar "isHexDigit") (EVar "c")) (EApp (EVar "not") (EApp (EVar "Char.isUpperAscii") (EVar "c")))))) (EApp (EVar "Str.toChars") (EVar "s")))))
(DTypeSig false "sourceDir" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepSource") (TyCon "String"))))))
(DFunDef false "sourceDir" ((PCon "Some" (PVar "cache")) PWild PWild (PCon "GitSource" (PVar "url") (PVar "commit"))) (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "cache")) (EVar "url")) (EVar "commit")))
(DFunDef false "sourceDir" (PWild (PVar "dir") (PVar "written") PWild) (EApp (EApp (EVar "joinPathL") (EVar "dir")) (EVar "written")))
(DTypeSig true "gitCacheEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "gitCacheEntry" ((PVar "cache") (PVar "url") (PVar "commit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "repoSegment") (EVar "url")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))
(DTypeSig false "repoSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "repoSegment" ((PVar "url")) (EBlock (DoLet false false (PVar "path") (EApp (EVar "dropTrailingSlashes") (EVar "url"))) (DoLet false false (PVar "repo") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "/.git"))) (EVar "path")))) (DoLet false false (PVar "last") (EApp (EVar "baseOf") (EApp (EVar "dropTrailingSlashes") (EVar "repo")))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EVar "last")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".git"))) (EVar "last")))) (DoLet false false (PVar "safe") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "name") (EVar "Str.toChars")) (EMethodRef "toList")) (EApp (EMethodRef "map") (EVar "safeChar"))) (EVar "Str.fromChars"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "."))))) (EApp (EVar "Str.toChars") (EVar "safe"))) (EBinOp "++" (EBinOp "++" (ELit (LString "_")) (EApp (EVar "$core.display") (EVar "safe"))) (ELit (LString ""))) (EVar "safe")))))
(DTypeSig false "dropTrailingSlashes" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingSlashes" ((PVar "s")) (EMatch (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "/"))) (EVar "s")) (arm (PCon "Some" (PVar "shorter")) () (EApp (EVar "dropTrailingSlashes") (EVar "shorter"))) (arm (PCon "None") () (EVar "s"))))
(DTypeSig false "safeChar" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "safeChar" ((PVar "c")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "Char.isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EVar "c") (ELit (LChar "_"))))
(DTypeSig true "packageCacheRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "packageCacheRoot" (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "cacheRootOf") (EApp (EVar "getEnv") (ELit (LString "MEDAKA_CACHE_DIR")))) (EApp (EVar "getEnv") (ELit (LString "XDG_CACHE_HOME")))) (EApp (EVar "getEnv") (ELit (LString "HOME"))))) (ELam ((PVar "root")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "root")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/pkg")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/pkg"))))))))
(DTypeSig false "codeOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "codeOf" ((PVar "line")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "line") (EVar "Str.trimAscii")) (EVar "beforeComment")) (EVar "Str.trimAscii")))
(DTypeSig false "beforeComment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "beforeComment" ((PVar "t")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "#"))) (EVar "t")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "t"))) (arm (PCon "None") () (EVar "t"))))
(DTypeSig false "depValue" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "depValue" ((PVar "t")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawValAfterEq") (EVar "t"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "raw"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\""))) (EVar "raw")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EVar "n")) (EVar "raw"))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "raw"))) (arm (PCon "None") () (EApp (EVar "unquote") (EVar "raw")))) (EApp (EVar "Str.trimAscii") (EApp (EVar "beforeComment") (EVar "raw")))))))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EBlock (DoLet false false (PVar "start") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EListLit) (EListLit (EVar "root")))) (DoExpr (EMatch (EBinOp "++" (EVar "start") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "."))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p")))) (arm (PList) () (ELit (LString "."))) (arm (PVar "steps") () (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "steps"))))))))
(DData Public "ShadowOwner" () ((variant "DeclaringPackage" (ConPos)) (variant "RootPackage" (ConPos)) (variant "StdlibPackage" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowOwner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclaringPackage") (PCon "DeclaringPackage")) () (EVar "True")) (arm (PTuple (PCon "RootPackage") (PCon "RootPackage")) () (EVar "True")) (arm (PTuple (PCon "StdlibPackage") (PCon "StdlibPackage")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowOwner")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclaringPackage") () (ELit (LString "DeclaringPackage"))) (arm (PCon "RootPackage") () (ELit (LString "RootPackage"))) (arm (PCon "StdlibPackage") () (ELit (LString "StdlibPackage")))))))
(DData Public "ShadowKind" () ((variant "ShadowModule" (ConPos)) (variant "ShadowDirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ShadowKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ShadowModule") (PCon "ShadowModule")) () (EVar "True")) (arm (PTuple (PCon "ShadowDirectory") (PCon "ShadowDirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ShadowKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ShadowModule") () (ELit (LString "ShadowModule"))) (arm (PCon "ShadowDirectory") () (ELit (LString "ShadowDirectory")))))))
(DData Public "Shadowed" () ((variant "Shadowed" (ConNamed (field "shOwner" (TyCon "ShadowOwner")) (field "shKind" (TyCon "ShadowKind")) (field "shPath" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "Shadowed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) (PRec "Shadowed" ((rf "shOwner" (PVar "$der$b0")) (rf "shKind" (PVar "$der$b1")) (rf "shPath" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Shadowed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Shadowed" ((rf "shOwner" (PVar "$der$a0")) (rf "shKind" (PVar "$der$a1")) (rf "shPath" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Shadowed {")) (ELit (LString " shOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", shKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", shPath = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "PackageError" () ((variant "TwoRoots" (ConPos (TyCon "DepLine") (TyCon "DepLine"))) (variant "ShadowingName" (ConPos (TyCon "DepLine") (TyCon "Shadowed"))) (variant "MissingDirectory" (ConPos (TyCon "DepLine"))) (variant "NotADirectory" (ConPos (TyCon "DepLine"))) (variant "LinkedEntry" (ConPos (TyCon "DepLine"))) (variant "BadForm" (ConPos (TyCon "DepLine") (TyCon "FormFault"))) (variant "NotFetched" (ConPos (TyCon "DepLine"))) (variant "NoCacheDirectory" (ConPos (TyCon "DepLine"))) (variant "LeavesEntry" (ConPos (TyCon "DepLine") (TyCon "String"))) (variant "UnreadLine" (ConPos (TyCon "Unread"))) (variant "ManifestUnread" (ConPos (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String"))) (variant "KeyNotName" (ConPos (TyCon "DepLine") (TyCon "String"))) (variant "NamesNoPackage" (ConPos (TyCon "DepLine") (TyCon "Unnamed"))) (variant "NamesItself" (ConPos (TyCon "DepLine")))) ())
(DImpl true "Eq" ((TyCon "PackageError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) (PCon "TwoRoots" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "ShadowingName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingDirectory" (PVar "$der$a0")) (PCon "MissingDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NotADirectory" (PVar "$der$a0")) (PCon "NotADirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LinkedEntry" (PVar "$der$a0")) (PCon "LinkedEntry" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "BadForm" (PVar "$der$a0") (PVar "$der$a1")) (PCon "BadForm" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotFetched" (PVar "$der$a0")) (PCon "NotFetched" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoCacheDirectory" (PVar "$der$a0")) (PCon "NoCacheDirectory" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "LeavesEntry" (PVar "$der$a0") (PVar "$der$a1")) (PCon "LeavesEntry" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "UnreadLine" (PVar "$der$a0")) (PCon "UnreadLine" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ManifestUnread" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "ManifestUnread" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple (PCon "KeyNotName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "KeyNotName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NamesNoPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NamesNoPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NamesItself" (PVar "$der$a0")) (PCon "NamesItself" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PackageError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "TwoRoots" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TwoRoots ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "ShadowingName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ShadowingName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingDirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NotADirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotADirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LinkedEntry" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "LinkedEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "BadForm" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "BadForm ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotFetched" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NotFetched ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoCacheDirectory" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NoCacheDirectory ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "LeavesEntry" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LeavesEntry ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "UnreadLine" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "UnreadLine ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ManifestUnread" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ManifestUnread ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2"))))) (arm (PCon "KeyNotName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "KeyNotName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NamesNoPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NamesNoPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NamesItself" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "NamesItself ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "Unnamed" () ((variant "NoManifest" (ConPos)) (variant "NoName" (ConPos)) (variant "TheStdlib" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Unnamed")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoManifest") (PCon "NoManifest")) () (EVar "True")) (arm (PTuple (PCon "NoName") (PCon "NoName")) () (EVar "True")) (arm (PTuple (PCon "TheStdlib") (PCon "TheStdlib")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Unnamed")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NoManifest") () (ELit (LString "NoManifest"))) (arm (PCon "NoName") () (ELit (LString "NoName"))) (arm (PCon "TheStdlib") () (ELit (LString "TheStdlib")))))))
(DTypeSig true "faultSites" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "faultSites" ((PCon "TwoRoots" (PVar "a") (PVar "b"))) (EListLit (EApp (EVar "siteOf") (EVar "a")) (EApp (EVar "siteOf") (EVar "b"))))
(DFunDef false "faultSites" ((PCon "ShadowingName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "MissingDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NotADirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "LinkedEntry" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "BadForm" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NotFetched" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NoCacheDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "LeavesEntry" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "UnreadLine" (PVar "u"))) (EListLit (ETuple (EFieldAccess (EVar "u") "urManifest") (EFieldAccess (EVar "u") "urLine"))))
(DFunDef false "faultSites" ((PCon "ManifestUnread" (PVar "manifest") (PCon "Some" (PVar "n")) PWild)) (EListLit (ETuple (EVar "manifest") (EVar "n"))))
(DFunDef false "faultSites" ((PCon "ManifestUnread" PWild (PCon "None") PWild)) (EListLit))
(DFunDef false "faultSites" ((PCon "KeyNotName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NamesNoPackage" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "faultSites" ((PCon "NamesItself" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DTypeSig true "faultManifests" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "faultManifests" ((PCon "ManifestUnread" (PVar "manifest") PWild PWild)) (EListLit (EVar "manifest")))
(DFunDef false "faultManifests" ((PVar "err")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "faultSites") (EVar "err"))))
(DTypeSig true "rootDependent" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "rootDependent" ((PCon "TwoRoots" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "ShadowingName" PWild (PVar "what"))) (EMatch (EFieldAccess (EVar "what") "shOwner") (arm (PCon "DeclaringPackage") () (EVar "False")) (arm (PCon "RootPackage") () (EVar "True")) (arm (PCon "StdlibPackage") () (EVar "True"))))
(DFunDef false "rootDependent" ((PCon "MissingDirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NotADirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "LinkedEntry" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "BadForm" (PVar "l") PWild)) (EApp (EVar "not") (EApp (EVar "guessesName") (EVar "l"))))
(DFunDef false "rootDependent" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NoCacheDirectory" PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "LeavesEntry" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "UnreadLine" PWild)) (EVar "False"))
(DFunDef false "rootDependent" ((PCon "ManifestUnread" PWild PWild PWild)) (EVar "False"))
(DFunDef false "rootDependent" ((PCon "KeyNotName" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NamesNoPackage" PWild PWild)) (EVar "True"))
(DFunDef false "rootDependent" ((PCon "NamesItself" PWild)) (EVar "True"))
(DTypeSig false "siteOf" (TyFun (TyCon "DepLine") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "siteOf" ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "l") "dlLine")))
(DData Private "OnDisk" () ((variant "Absent" (ConPos)) (variant "AFile" (ConPos)) (variant "ALink" (ConPos)) (variant "ADirectory" (ConPos))) ())
(DImpl true "Eq" ((TyCon "OnDisk")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Absent") (PCon "Absent")) () (EVar "True")) (arm (PTuple (PCon "AFile") (PCon "AFile")) () (EVar "True")) (arm (PTuple (PCon "ALink") (PCon "ALink")) () (EVar "True")) (arm (PTuple (PCon "ADirectory") (PCon "ADirectory")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "OnDisk")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Absent") () (ELit (LString "Absent"))) (arm (PCon "AFile") () (ELit (LString "AFile"))) (arm (PCon "ALink") () (ELit (LString "ALink"))) (arm (PCon "ADirectory") () (ELit (LString "ADirectory")))))))
(DData Private "LineFact" () ((variant "LineFact" (ConNamed (field "lfLine" (TyCon "DepLine")) (field "lfCanon" (TyCon "String")) (field "lfPlaced" (TyCon "Bool")) (field "lfOnDisk" (TyCon "OnDisk")) (field "lfShadows" (TyApp (TyCon "Option") (TyCon "Shadowed")))))) ())
(DImpl true "Eq" ((TyCon "LineFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfPlaced" (PVar "$der$a2")) (rf "lfOnDisk" (PVar "$der$a3")) (rf "lfShadows" (PVar "$der$a4"))) false) (PRec "LineFact" ((rf "lfLine" (PVar "$der$b0")) (rf "lfCanon" (PVar "$der$b1")) (rf "lfPlaced" (PVar "$der$b2")) (rf "lfOnDisk" (PVar "$der$b3")) (rf "lfShadows" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "LineFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LineFact" ((rf "lfLine" (PVar "$der$a0")) (rf "lfCanon" (PVar "$der$a1")) (rf "lfPlaced" (PVar "$der$a2")) (rf "lfOnDisk" (PVar "$der$a3")) (rf "lfShadows" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LineFact {")) (ELit (LString " lfLine = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lfCanon = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lfPlaced = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lfOnDisk = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", lfShadows = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Private "Facts" () ((variant "Facts" (ConNamed (field "fRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "fStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "fCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fRootCanon" (TyCon "String")) (field "fCachePkg" (TyApp (TyCon "Option") (TyCon "String"))) (field "fPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))) (field "fUnread" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Unread")))) (field "fKeyFaults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PackageError")))) (field "fDirs" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fHeld" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "fRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "fNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "fUnnamed" (TyApp (TyCon "OrdMap") (TyCon "Unnamed")))))) ())
(DTypeSig false "readFacts" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Facts"))))))
(DFunDef false "readFacts" ((PVar "findRoot") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "stdlib") (EApp (EVar "lastRoot") (EVar "roots"))) (DoLet false false (PVar "entryDir") (EApp (EVar "dirOf") (EVar "entry"))) (DoLet false false (PVar "rootDir") (EApp (EApp (EVar "optionOr") (EVar "entryDir")) (EApp (EVar "findRoot") (EVar "entryDir")))) (DoLet false false (PVar "rootCanon") (EApp (EVar "canonicalOrSelf") (EVar "rootDir"))) (DoLet false false (PVar "cachePkg") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "readPackages") (EVar "cachePkg")) (EVar "rootDir")) (EVar "rootCanon")) (EVar "stdlib"))) (DoExpr (ERecordCreate "Facts" ((fa "fRoots" (EVar "roots")) (fa "fStdlib" (EVar "stdlib")) (fa "fCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalOrSelf") (EVar "r"))))) (EVar "roots"))) (EVar "omEmpty"))) (fa "fRootCanon" (EVar "rootCanon")) (fa "fCachePkg" (EVar "cachePkg")) (fa "fPackages" (EFieldAccess (EVar "read") "rpLines")) (fa "fUnread" (EFieldAccess (EVar "read") "rpUnread")) (fa "fKeyFaults" (EFieldAccess (EVar "read") "rpKeyFaults")) (fa "fDirs" (EFieldAccess (EVar "read") "rpDirs")) (fa "fHeld" (EFieldAccess (EVar "read") "rpHeld")) (fa "fRootOnly" (EFieldAccess (EVar "read") "rpRootOnly")) (fa "fNames" (EFieldAccess (EVar "read") "rpNames")) (fa "fUnnamed" (EFieldAccess (EVar "read") "rpUnnamed")))))))
(DTypeSig false "lastRoot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lastRoot" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EVar "r"))) (arm (PList) () (EVar "None"))))
(DData Private "ReadPackages" () ((variant "ReadPackages" (ConNamed (field "rpLines" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "LineFact")))) (field "rpUnread" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Unread")))) (field "rpKeyFaults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "PackageError")))) (field "rpDirs" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rpHeld" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rpRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "rpNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rpUnnamed" (TyApp (TyCon "OrdMap") (TyCon "Unnamed")))))) ())
(DTypeSig false "readPackages" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyCon "ReadPackages")))))))
(DFunDef false "readPackages" ((PVar "cachePkg") (PVar "rootDir") (PVar "rootCanon") (PVar "stdlib")) (ELetGroup ((lgb "noneRead" (clause () (ERecordCreate "ReadPackages" ((fa "rpLines" (EVar "omEmpty")) (fa "rpUnread" (EVar "omEmpty")) (fa "rpKeyFaults" (EVar "omEmpty")) (fa "rpDirs" (EVar "omEmpty")) (fa "rpHeld" (EVar "omEmpty")) (fa "rpRootOnly" (EListLit)) (fa "rpNames" (EVar "omEmpty")) (fa "rpUnnamed" (EVar "omEmpty")))))) (lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PTuple (PVar "c") (PVar "dir")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "acc") "rpLines")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "read") (EApp (EApp (EVar "readPackage") (EBinOp "==" (EVar "c") (EVar "rootCanon"))) (EVar "dir"))) (DoLet false false (PTuple (PVar "deps") (PVar "unreads")) (EApp (EVar "partitionSaid") (EFieldAccess (EVar "read") "prSaid"))) (DoLet false false (PVar "roots") (EApp (EVar "canonicalSet") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "dlRoot"))) (EVar "deps")) (EApp (EMethodRef "toList") (EVar "stdlib"))))) (DoLet false false (PVar "lines") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "lineFact") (EVar "cachePkg")) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EVar "roots"))) (EVar "deps"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "lineTargets") (EVar "lines")) (EVar "rest"))) (ERecordCreate "ReadPackages" ((fa "rpLines" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "lines")) (EFieldAccess (EVar "acc") "rpLines"))) (fa "rpUnread" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "unreads")) (EFieldAccess (EVar "acc") "rpUnread"))) (fa "rpKeyFaults" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EFieldAccess (EVar "read") "prKeyFaults")) (EFieldAccess (EVar "acc") "rpKeyFaults"))) (fa "rpDirs" (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "dir")) (EFieldAccess (EVar "acc") "rpDirs"))) (fa "rpHeld" (EIf (EFieldAccess (EVar "read") "prHeld") (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ELit LUnit)) (EFieldAccess (EVar "acc") "rpHeld")) (EFieldAccess (EVar "acc") "rpHeld"))) (fa "rpRootOnly" (EBinOp "++" (EFieldAccess (EVar "acc") "rpRootOnly") (EFieldAccess (EVar "read") "prRootOnly"))) (fa "rpNames" (EMatch (EFieldAccess (EVar "read") "prName") (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "n")) (EFieldAccess (EVar "acc") "rpNames"))) (arm (PCon "None") () (EFieldAccess (EVar "acc") "rpNames")))) (fa "rpUnnamed" (EMatch (EFieldAccess (EVar "read") "prUnnamed") (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EVar "why")) (EFieldAccess (EVar "acc") "rpUnnamed"))) (arm (PCon "None") () (EFieldAccess (EVar "acc") "rpUnnamed"))))))))))))) (EApp (EApp (EVar "go") (EListLit (ETuple (EVar "rootCanon") (EVar "rootDir")))) (EVar "noneRead"))))
(DData Private "PackageRead" () ((variant "PackageRead" (ConNamed (field "prSaid" (TyApp (TyCon "List") (TyCon "Said"))) (field "prKeyFaults" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "prRootOnly" (TyApp (TyCon "List") (TyCon "PackageError"))) (field "prHeld" (TyCon "Bool")) (field "prName" (TyApp (TyCon "Option") (TyCon "String"))) (field "prUnnamed" (TyApp (TyCon "Option") (TyCon "Unnamed")))))) ())
(DTypeSig false "readPackage" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "PackageRead")))))
(DFunDef false "readPackage" ((PVar "isRoot") (PVar "dir")) (EBlock (DoLet false false (PVar "manifest") (EApp (EVar "manifestPath") (EVar "dir"))) (DoLet false false (PVar "faultOfKey") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "manifest")) (EFieldAccess (EVar "f") "kfLine")) (EFieldAccess (EVar "f") "kfReason")))) (DoExpr (EMatch (EApp (EVar "tryReadManifestAt") (EVar "dir")) (arm (PCon "Ok" (PCon "Some" (PVar "ls"))) () (EBlock (DoLet false false (PVar "shared") (EApp (EVar "packageKeyFaults") (EVar "ls"))) (DoLet false false (PVar "judged") (EIf (EVar "isRoot") (EApp (EVar "rootKeyFaults") (EVar "ls")) (EVar "shared"))) (DoExpr (ERecordCreate "PackageRead" ((fa "prSaid" (EApp (EApp (EApp (EVar "scanDeps") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (EVar "dir")) (EVar "ls"))) (fa "prKeyFaults" (EApp (EApp (EMethodRef "map") (EVar "faultOfKey")) (EVar "judged"))) (fa "prRootOnly" (EApp (EApp (EMethodRef "map") (EVar "faultOfKey")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "f")) (EVar "shared"))))) (EVar "judged")))) (fa "prHeld" (EVar "True")) (fa "prName" (EApp (EApp (EVar "resultOr") (EVar "None")) (EApp (EVar "packageNameOf") (EVar "ls")))) (fa "prUnnamed" (EMatch (EApp (EVar "packageNameOf") (EVar "ls")) (arm (PCon "Ok" (PCon "None")) () (EApp (EVar "Some") (EVar "NoName"))) (arm PWild () (EVar "None"))))))))) (arm (PCon "Ok" (PCon "None")) () (ERecordCreate "PackageRead" ((fa "prSaid" (EListLit)) (fa "prKeyFaults" (EListLit)) (fa "prRootOnly" (EListLit)) (fa "prHeld" (EVar "False")) (fa "prName" (EVar "None")) (fa "prUnnamed" (EApp (EVar "Some") (EVar "NoManifest")))))) (arm (PCon "Err" (PVar "why")) () (ERecordCreate "PackageRead" ((fa "prSaid" (EListLit)) (fa "prKeyFaults" (EListLit (EApp (EApp (EApp (EVar "ManifestUnread") (EVar "manifest")) (EVar "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read the manifest: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "manifest")) (EVar "why")))) (ELit (LString "")))))) (fa "prRootOnly" (EListLit)) (fa "prHeld" (EVar "True")) (fa "prName" (EVar "None")) (fa "prUnnamed" (EVar "None")))))))))
(DTypeSig false "canonicalSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "canonicalSet" ((PVar "dirs")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EVar "dirs"))) (EVar "omEmpty")))
(DTypeSig false "lineFact" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyCon "LineFact")))))))))
(DFunDef false "lineFact" ((PVar "cachePkg") (PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "roots") (PVar "l")) (EBlock (DoLet false false (PVar "shadows") (EIf (EApp (EVar "guessesName") (EVar "l")) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "shadowedBy") (EVar "roots")) (EVar "dir")) (EVar "rootDir")) (EVar "stdlib")) (EFieldAccess (EVar "l") "dlName")))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EVar "cachePkg")) (arm (PTuple (PCon "BadSource" PWild) PWild) () (EApp (EApp (EVar "unplaced") (EVar "l")) (EVar "shadows"))) (arm (PTuple (PCon "GitSource" PWild PWild) (PCon "None")) () (EApp (EApp (EVar "unplaced") (EVar "l")) (EVar "shadows"))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "pkg")) (EVar "url")) (EVar "commit"))) (DoExpr (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EVar "entry")) (fa "lfPlaced" (EVar "True")) (fa "lfOnDisk" (EMatch (EApp (EVar "entryOnDisk") (EFieldAccess (EVar "l") "dlRoot")) (arm (PCon "ADirectory") ((GBool (EBinOp "/=" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot")) (EVar "entry")))) (EVar "ALink")) (arm (PVar "other") () (EVar "other")))) (fa "lfShadows" (EVar "shadows"))))))) (arm (PTuple (PCon "PathSource") PWild) () (EBlock (DoLet false false (PVar "onDisk") (EApp (EVar "onDiskAt") (EFieldAccess (EVar "l") "dlRoot"))) (DoExpr (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "l") "dlRoot"))) (fa "lfPlaced" (EBinOp "==" (EVar "onDisk") (EVar "ADirectory"))) (fa "lfOnDisk" (EVar "onDisk")) (fa "lfShadows" (EVar "shadows")))))))))))
(DTypeSig false "guessesName" (TyFun (TyCon "DepLine") (TyCon "Bool")))
(DFunDef false "guessesName" ((PVar "l")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "l") "dlName") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "BadSource") (EVar "NoEquals")))))
(DTypeSig false "unplaced" (TyFun (TyCon "DepLine") (TyFun (TyApp (TyCon "Option") (TyCon "Shadowed")) (TyCon "LineFact"))))
(DFunDef false "unplaced" ((PVar "l") (PVar "shadows")) (ERecordCreate "LineFact" ((fa "lfLine" (EVar "l")) (fa "lfCanon" (EFieldAccess (EVar "l") "dlRoot")) (fa "lfPlaced" (EVar "False")) (fa "lfOnDisk" (EVar "Absent")) (fa "lfShadows" (EVar "shadows")))))
(DTypeSig false "onDiskAt" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OnDisk"))))
(DFunDef false "onDiskAt" ((PVar "path")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild (PCon "True") PWild PWild)) () (EVar "ADirectory")) (arm (PCon "Ok" PWild) () (EVar "AFile")) (arm (PCon "Err" PWild) () (EVar "Absent"))))
(DTypeSig false "entryOnDisk" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "OnDisk"))))
(DFunDef false "entryOnDisk" ((PVar "path")) (EMatch (EApp (EVar "onDiskAt") (EVar "path")) (arm (PCon "ADirectory") () (EMatch (EApp (EVar "listDir") (EVar "path")) (arm (PCon "Ok" (PList)) () (EVar "Absent")) (arm PWild () (EVar "ADirectory")))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig true "entryFetched" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "entryFetched" ((PVar "path")) (EBinOp "==" (EApp (EVar "entryOnDisk") (EVar "path")) (EVar "ADirectory")))
(DTypeSig false "present" (TyFun (TyCon "LineFact") (TyCon "Bool")))
(DFunDef false "present" ((PVar "lf")) (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "ADirectory")))
(DTypeSig false "lineTargets" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "lineTargets" ((PVar "lines")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EApp (EApp (EMethodRef "filter") (EVar "present")) (EVar "lines"))))
(DTypeSig true "shadowedBy" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))))
(DFunDef false "shadowedBy" ((PVar "roots") (PVar "dir") (PVar "rootDir") (PVar "stdlib") (PVar "name")) (EApp (EApp (EApp (EVar "firstEntry") (EVar "roots")) (EVar "name")) (EBinOp "++" (EListLit (ETuple (EVar "DeclaringPackage") (EVar "dir")) (ETuple (EVar "RootPackage") (EVar "rootDir"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EVar "StdlibPackage") (EVar "s")))) (EApp (EMethodRef "toList") (EVar "stdlib"))))))
(DTypeSig false "firstEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "ShadowOwner") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed")))))))
(DFunDef false "firstEntry" ((PVar "roots") (PVar "name") (PVar "owners")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "owner") (PVar "dir")) (PVar "rest"))) (EBlock (DoLet false false (PVar "found") (EIf (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EVar "None") (EApp (EApp (EApp (EApp (EVar "topLevelEntry") (EVar "roots")) (EVar "owner")) (EVar "dir")) (EVar "name")))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EVar "p"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "owners"))))
(DTypeSig false "topLevelEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ShadowOwner") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Shadowed"))))))))
(DFunDef false "topLevelEntry" ((PVar "roots") (PVar "owner") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".mdk")))) (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "file")) (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowModule")) (fa "shPath" (EVar "file"))))) (EMatch (EApp (EVar "listDir") (EMethodRef "sub")) (arm (PCon "Ok" PWild) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "owner") (EVar "StdlibPackage")) (EApp (EApp (EApp (EVar "packageRootAt") (EVar "roots")) (EMethodRef "sub")) (EApp (EVar "canonicalOrSelf") (EMethodRef "sub")))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Shadowed" ((fa "shOwner" (EVar "owner")) (fa "shKind" (EVar "ShadowDirectory")) (fa "shPath" (EMethodRef "sub"))))))) (arm (PCon "Err" PWild) () (EVar "None")))))))
(DTypeSig false "packageRootAt" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "packageRootAt" ((PVar "roots") (PVar "dir") (PVar "c")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "roots")) (EApp (EVar "manifestThere") (EVar "dir"))))
(DData Abstract "PackageGraph" () ((variant "PackageGraph" (ConNamed (field "pgRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pgRootCanon" (TyCon "String")) (field "pgStdlib" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgStdlibCanon" (TyApp (TyCon "Option") (TyCon "String"))) (field "pgEntryCanon" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgPackageRoots" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pgEntryNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgPackages" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "pgCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgRootNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pgOverrides" (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))) (field "pgDirs" (TyApp (TyCon "List") (TyCon "String"))) (field "pgNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pgReal" (TyCon "RealPaths"))))) ())
(DTypeSig true "realPathsOf" (TyFun (TyCon "PackageGraph") (TyCon "RealPaths")))
(DFunDef false "realPathsOf" ((PVar "g")) (EFieldAccess (EVar "g") "pgReal"))
(DData Public "GraphReading" () ((variant "GraphReading" (ConNamed (field "grManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "grRootFaults" (TyApp (TyCon "List") (TyCon "PackageError")))))) ())
(DImpl true "Eq" ((TyCon "GraphReading")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "GraphReading" ((rf "grManifests" (PVar "$der$a0")) (rf "grRootFaults" (PVar "$der$a1"))) false) (PRec "GraphReading" ((rf "grManifests" (PVar "$der$b0")) (rf "grRootFaults" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "GraphReading")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "GraphReading" ((rf "grManifests" (PVar "$der$a0")) (rf "grRootFaults" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GraphReading {")) (ELit (LString " grManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", grRootFaults = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "packageGraphOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))
(DFunDef false "packageGraphOf" ((PVar "entry") (PVar "roots")) (EApp (EVar "snd") (EApp (EApp (EVar "judgePackageGraph") (EVar "entry")) (EVar "roots"))))
(DTypeSig false "judgePackageGraph" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph")))))))
(DFunDef false "judgePackageGraph" ((PVar "entry") (PVar "roots")) (EApp (EApp (EApp (EVar "judgePackageGraphBy") (EVar "findManifestDir")) (EVar "entry")) (EVar "roots")))
(DTypeSig true "judgePackageGraphBy" (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph"))))))))
(DFunDef false "judgePackageGraphBy" ((PVar "findRoot") (PVar "entry") (PVar "roots")) (EApp (EVar "decide") (EApp (EApp (EApp (EVar "readFacts") (EVar "findRoot")) (EVar "entry")) (EVar "roots"))))
(DTypeSig false "decide" (TyFun (TyCon "Facts") (TyTuple (TyCon "GraphReading") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "PackageError"))) (TyCon "PackageGraph")))))
(DFunDef false "decide" ((PVar "facts")) (EBlock (DoLet false false (PVar "choice") (EApp (EVar "rootChoice") (EVar "facts"))) (DoLet false false (PVar "order") (EApp (EApp (EVar "reachOrder") (EVar "facts")) (EVar "choice"))) (DoLet false false (PVar "byName") (EApp (EApp (EApp (EVar "requirements") (EVar "facts")) (EVar "choice")) (EVar "order"))) (DoLet false false (PVar "lineErrs") (EApp (EApp (EApp (EApp (EVar "lineErrors") (EVar "facts")) (EVar "choice")) (EVar "order")) (EApp (EVar "conflicted") (EVar "byName")))) (DoLet false false (PVar "twoRoots") (EApp (EVar "twoRootErrors") (EVar "byName"))) (DoLet false false (PVar "verdict") (EMatch (EBinOp "++" (EVar "lineErrs") (EVar "twoRoots")) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "graphOf") (EVar "facts")) (EVar "choice")) (EVar "order")))) (arm (PVar "errs") () (EApp (EVar "Err") (EVar "errs"))))) (DoExpr (ETuple (EApp (EApp (EVar "readingOf") (EVar "facts")) (EVar "order")) (EVar "verdict")))))
(DTypeSig false "readingOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "GraphReading"))))
(DFunDef false "readingOf" ((PVar "facts") (PVar "order")) (ERecordCreate "GraphReading" ((fa "grManifests" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "facts") "fHeld")) (EApp (EApp (EMethodRef "map") (EVar "manifestPath")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fDirs"))) (EVar "None")))) (EVar "order"))) (fa "grRootFaults" (EFieldAccess (EVar "facts") "fRootOnly")))))
(DTypeSig false "rootChoice" (TyFun (TyCon "Facts") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))
(DFunDef false "rootChoice" ((PVar "facts")) (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EVar "lf")))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))))
(DTypeSig false "omFromFirst" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyVar "a"))))
(DFunDef false "omFromFirst" ((PVar "pairs")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "pairs"))) (EVar "omEmpty")))
(DTypeSig false "linesOf" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact")))))
(DFunDef false "linesOf" ((PVar "facts") (PVar "c")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fPackages"))))
(DTypeSig false "effectiveLine" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "LineFact"))))))
(DFunDef false "effectiveLine" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EIf (EBinOp "==" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EVar "lf") (EApp (EApp (EVar "optionOr") (EVar "lf")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")))))
(DTypeSig false "reachOrder" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reachOrder" ((PVar "facts") (PVar "choice")) (ELetGroup ((lgb "root" (clause () (EFieldAccess (EVar "facts") "fRootCanon"))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PVar "frontier")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "newTargets") (EVar "seen")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "childrenOf") (EVar "facts")) (EVar "choice"))) (EVar "frontier"))))) (DoExpr (EBinOp "++" (EVar "frontier") (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EVar "next")) (EVar "seen"))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "omFromNames") (EListLit (EVar "root"))) (EVar "omEmpty"))) (EListLit (EVar "root")))))
(DTypeSig false "childrenOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "childrenOf" ((PVar "facts") (PVar "choice") (PVar "c")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")) (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c")))) (EApp (EMethodRef "filter") (EVar "present"))) (EApp (EMethodRef "map") (ELam ((PVar "lf")) (EFieldAccess (EVar "lf") "lfCanon")))))
(DTypeSig false "newTargets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newTargets" ((PVar "seen") (PVar "cs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "seen"))))) (EVar "cs")))
(DTypeSig false "replaced" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyCon "Bool"))))))
(DFunDef false "replaced" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EApp (EVar "not") (EApp (EVar "guessesName") (EFieldAccess (EVar "lf") "lfLine")))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice"))))
(DTypeSig false "lineErrors" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "lineErrors" ((PVar "facts") (PVar "choice") (PVar "order") (PVar "clashing")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "inLineOrder") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ETuple (EFieldAccess (EVar "u") "urLine") (EListLit (EApp (EVar "UnreadLine") (EVar "u")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fUnread")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "faultLine") (EVar "e"))) (EListLit (EVar "e"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fKeyFaults"))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlLine") (EApp (EApp (EApp (EApp (EApp (EVar "lineFaults") (EVar "facts")) (EVar "choice")) (EVar "clashing")) (EVar "c")) (EVar "lf"))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c")))))) (EVar "order")))
(DTypeSig false "faultLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "faultLine" ((PVar "err")) (EMatch (EApp (EVar "faultSites") (EVar "err")) (arm (PCons (PTuple PWild (PVar "n")) PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))
(DTypeSig false "inLineOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "PackageError")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "PackageError")))) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "inLineOrder" ((PList) (PVar "ys")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "ys")))
(DFunDef false "inLineOrder" ((PVar "xs") (PList)) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "xs")))
(DFunDef false "inLineOrder" ((PCons (PTuple (PVar "n") (PVar "x")) (PVar "xs")) (PCons (PTuple (PVar "m") (PVar "y")) (PVar "ys"))) (EIf (EBinOp "<=" (EVar "n") (EVar "m")) (EBinOp "++" (EVar "x") (EApp (EApp (EVar "inLineOrder") (EVar "xs")) (EBinOp "::" (ETuple (EVar "m") (EVar "y")) (EVar "ys")))) (EBinOp "++" (EVar "y") (EApp (EApp (EVar "inLineOrder") (EBinOp "::" (ETuple (EVar "n") (EVar "x")) (EVar "xs"))) (EVar "ys")))))
(DTypeSig false "lineFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError"))))))))
(DFunDef false "lineFaults" ((PVar "facts") (PVar "choice") (PVar "clashing") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "shadow") (EMatch (EFieldAccess (EVar "lf") "lfShadows") (arm (PCon "Some" (PVar "what")) () (EListLit (EApp (EApp (EVar "ShadowingName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "what")))) (arm (PCon "None") () (EListLit)))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")) (EVar "shadow") (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EApp (EVar "sourceFaults") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "isNamingFault")) (EVar "own")) (EVar "own") (EBinOp "++" (EVar "shadow") (EVar "own")))))))))
(DTypeSig false "isNamingFault" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNamingFault" ((PCon "KeyNotName" PWild PWild)) (EVar "True"))
(DFunDef false "isNamingFault" ((PCon "NamesNoPackage" PWild PWild)) (EVar "True"))
(DFunDef false "isNamingFault" ((PCon "NamesItself" PWild)) (EVar "True"))
(DFunDef false "isNamingFault" (PWild) (EVar "False"))
(DTypeSig false "sourceFaults" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "sourceFaults" ((PVar "facts") (PVar "clashing") (PVar "c") (PVar "lf")) (EBlock (DoLet false false (PVar "l") (EFieldAccess (EVar "lf") "lfLine")) (DoExpr (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "BadSource" (PVar "why")) () (EListLit (EApp (EApp (EVar "BadForm") (EVar "l")) (EVar "why")))) (arm (PCon "GitSource" PWild PWild) () (EIf (EApp (EVar "not") (EFieldAccess (EVar "lf") "lfPlaced")) (EListLit (EApp (EVar "NoCacheDirectory") (EVar "l"))) (EIf (EApp (EVar "present") (EVar "lf")) (EApp (EApp (EApp (EApp (EVar "namingFault") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "l") "dlName")) (EVar "clashing")) (EListLit) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "AFile")) (EListLit (EApp (EVar "NotADirectory") (EVar "l"))) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfOnDisk") (EVar "ALink")) (EListLit (EApp (EVar "LinkedEntry") (EVar "l"))) (EListLit (EApp (EVar "NotFetched") (EVar "l"))))))))) (arm (PCon "PathSource") () (EMatch (EApp (EApp (EApp (EVar "entryLeft") (EVar "facts")) (EVar "c")) (EVar "lf")) (arm (PCon "Some" (PVar "entry")) () (EListLit (EApp (EApp (EVar "LeavesEntry") (EVar "l")) (EVar "entry")))) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "lf") "lfOnDisk") (arm (PCon "ADirectory") () (EApp (EApp (EApp (EApp (EVar "namingFault") (EVar "facts")) (EVar "clashing")) (EVar "c")) (EVar "lf"))) (arm (PCon "AFile") () (EListLit (EApp (EVar "NotADirectory") (EVar "l")))) (arm (PCon "ALink") () (EListLit (EApp (EVar "LinkedEntry") (EVar "l")))) (arm (PCon "Absent") () (EListLit (EApp (EVar "MissingDirectory") (EVar "l"))))))))))))
(DTypeSig false "namingFault" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyCon "PackageError")))))))
(DFunDef false "namingFault" ((PVar "facts") (PVar "clashing") (PVar "c") (PVar "lf")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "clashing")) (EListLit) (EIf (EBinOp "==" (EFieldAccess (EVar "lf") "lfCanon") (EVar "c")) (EListLit (EApp (EVar "NamesItself") (EFieldAccess (EVar "lf") "lfLine"))) (EIf (EApp (EApp (EVar "isStdlibDir") (EVar "facts")) (EFieldAccess (EVar "lf") "lfCanon")) (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "TheStdlib"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "lf") "lfCanon")) (EFieldAccess (EVar "facts") "fNames")) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp "/=" (EVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EListLit (EApp (EApp (EVar "KeyNotName") (EFieldAccess (EVar "lf") "lfLine")) (EVar "name"))) (EListLit))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "lf") "lfCanon")) (EFieldAccess (EVar "facts") "fUnnamed")) (arm (PCon "Some" (PCon "NoName")) () (EIf (EApp (EApp (EVar "hasUnread") (EVar "facts")) (EFieldAccess (EVar "lf") "lfCanon")) (EListLit) (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "NoName"))))) (arm (PCon "Some" (PVar "why")) () (EListLit (EApp (EApp (EVar "NamesNoPackage") (EFieldAccess (EVar "lf") "lfLine")) (EVar "why")))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isStdlibDir" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isStdlibDir" ((PVar "facts") (PVar "c")) (EMatch (EFieldAccess (EVar "facts") "fStdlib") (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon")))) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "c") (EVar "root")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))) (EVar "c")))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "hasUnread" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasUnread" ((PVar "facts") (PVar "c")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fUnread"))))))
(DTypeSig false "entryLeft" (TyFun (TyCon "Facts") (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "entryLeft" ((PVar "facts") (PVar "c") (PVar "lf")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "entryHolding") (EFieldAccess (EVar "facts") "fCachePkg")) (EVar "c"))) (ELam ((PVar "entry")) (EIf (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "lf") "lfCanon") (EVar "entry")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/")))) (EFieldAccess (EVar "lf") "lfCanon"))) (EVar "None") (EApp (EVar "Some") (EVar "entry"))))))
(DTypeSig false "entryHolding" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "entryHolding" ((PCon "None") PWild) (EVar "None"))
(DFunDef false "entryHolding" ((PCon "Some" (PVar "pkg")) (PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/")))) (EVar "c"))) (ELam ((PVar "rest")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "/"))) (EVar "rest")) (arm (PCons (PVar "repo") (PCons (PVar "commit") PWild)) () (EIf (EBinOp "||" (EBinOp "==" (EVar "repo") (ELit (LString ""))) (EBinOp "==" (EVar "commit") (ELit (LString "")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "")))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "conflicted" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "conflicted" ((PVar "byName")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp ">" (EApp (EMethodRef "length") (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (ELit (LInt 1))))) (EApp (EVar "omKeys") (EVar "byName")))) (EVar "omEmpty")))
(DTypeSig false "twoRootErrors" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "twoRootErrors" ((PVar "byName")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EVar "namedTwoRoots") (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "byName"))))) (EApp (EVar "omKeys") (EVar "byName"))))
(DTypeSig false "namedTwoRoots" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "List") (TyCon "PackageError"))))
(DFunDef false "namedTwoRoots" ((PCon "None")) (EListLit))
(DFunDef false "namedTwoRoots" ((PCon "Some" (PVar "byRoot"))) (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EVar "byRoot")))) (EApp (EVar "omKeys") (EVar "byRoot"))) (arm (PCons (PCon "Some" (PVar "first")) (PVar "rest")) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "twoRootsWith") (EVar "first"))) (EVar "rest"))) (arm PWild () (EListLit))))
(DTypeSig false "twoRootsWith" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "Option") (TyCon "LineFact")) (TyApp (TyCon "List") (TyCon "PackageError")))))
(DFunDef false "twoRootsWith" ((PVar "first") (PCon "Some" (PVar "other"))) (EListLit (EApp (EApp (EVar "TwoRoots") (EFieldAccess (EVar "first") "lfLine")) (EFieldAccess (EVar "other") "lfLine"))))
(DFunDef false "twoRootsWith" (PWild (PCon "None")) (EListLit))
(DTypeSig false "requirements" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact")))))))
(DFunDef false "requirements" ((PVar "facts") (PVar "choice") (PVar "order")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "lf")) (EApp (EApp (EVar "addRequirement") (EVar "lf")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "standing") (EVar "facts")) (EVar "choice"))) (EVar "order"))))
(DTypeSig false "standing" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "LineFact"))))))
(DFunDef false "standing" ((PVar "facts") (PVar "choice") (PVar "c")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "lf")) (EBinOp "&&" (EFieldAccess (EVar "lf") "lfPlaced") (EApp (EVar "not") (EApp (EApp (EApp (EApp (EVar "replaced") (EVar "facts")) (EVar "choice")) (EVar "c")) (EVar "lf")))))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))
(DTypeSig false "addRequirement" (TyFun (TyCon "LineFact") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "LineFact"))))))
(DFunDef false "addRequirement" ((PVar "lf") (PVar "acc")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (DoLet false false (PVar "byRoot") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "byRoot")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "lf") "lfCanon")) (EVar "lf")) (EVar "byRoot"))) (EVar "acc"))))))
(DTypeSig false "graphOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "PackageGraph")))))
(DFunDef false "graphOf" ((PVar "facts") (PVar "choice") (PVar "order")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EFieldAccess (EVar "facts") "fRootCanon")))) (EVar "order"))) (DoLet false false (PVar "effective") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "order"))) (DoLet false false (PVar "stdlibCanon") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "omLookup") (EVar "s")) (EFieldAccess (EVar "facts") "fCanon"))))) (EFieldAccess (EVar "facts") "fStdlib"))) (DoExpr (ERecordCreate "PackageGraph" ((fa "pgRoots" (EFieldAccess (EVar "facts") "fRoots")) (fa "pgRootCanon" (EFieldAccess (EVar "facts") "fRootCanon")) (fa "pgStdlib" (EFieldAccess (EVar "facts") "fStdlib")) (fa "pgStdlibCanon" (EVar "stdlibCanon")) (fa "pgPackageRoots" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EVar "others") (EApp (EMethodRef "toList") (EVar "stdlibCanon")))) (EVar "omEmpty"))) (fa "pgEntryCanon" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EVar "omLookup") (EVar "r")) (EFieldAccess (EVar "facts") "fCanon"))))) (EApp (EVar "entryRoots") (EFieldAccess (EVar "facts") "fRoots")))) (EVar "omEmpty"))) (fa "pgEntryNames" (EApp (EVar "namesOf") (EApp (EApp (EVar "linesOf") (EVar "facts")) (EFieldAccess (EVar "facts") "fRootCanon")))) (fa "pgPackages" (EApp (EApp (EApp (EVar "packageNames") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot") (EFieldAccess (EVar "lf") "lfCanon")))) (EVar "effective"))) (EFieldAccess (EVar "facts") "fCanon"))) (fa "pgRootNames" (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EVar "lf") "lfCanon") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")))) (EVar "effective")))) (fa "pgDeclarers" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "linesOf") (EVar "facts"))) (EVar "order")) (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EVar "lf") "lfLine"))))) (EVar "omFromFirst"))) (fa "pgOverrides" (EApp (EApp (EApp (EVar "overrides") (EVar "facts")) (EVar "choice")) (EVar "others"))) (fa "pgDirs" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "optionOr") (EVar "c")) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "facts") "fDirs"))))) (EVar "order"))) (fa "pgNames" (EFieldAccess (EVar "facts") "fNames")) (fa "pgReal" (EApp (EVar "newRealPaths") (ELit LUnit))))))))
(DTypeSig false "entryRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "entryRoots" ((PVar "roots")) (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PCons PWild (PAs "rest" (PCons PWild PWild))) () (EApp (EVar "reverseL") (EVar "rest"))) (arm PWild () (EVar "roots"))))
(DTypeSig false "namesOf" (TyFun (TyApp (TyCon "List") (TyCon "LineFact")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "namesOf" ((PVar "lines")) (EApp (EVar "omFromFirst") (EApp (EApp (EMethodRef "map") (ELam ((PVar "lf")) (ETuple (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlRoot")))) (EVar "lines"))))
(DTypeSig false "packageNames" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "packageNames" ((PVar "facts") (PVar "choice") (PVar "cs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (EApp (EVar "namesOf") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "effectiveLine") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "acc")))) (EVar "omEmpty")) (EVar "cs")))
(DTypeSig false "overrides" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))))
(DFunDef false "overrides" ((PVar "facts") (PVar "choice") (PVar "others")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "overrideOf") (EVar "facts")) (EVar "choice")) (EVar "c"))) (EApp (EApp (EVar "linesOf") (EVar "facts")) (EVar "c"))))) (EVar "others")))
(DTypeSig false "overrideOf" (TyFun (TyCon "Facts") (TyFun (TyApp (TyCon "OrdMap") (TyCon "LineFact")) (TyFun (TyCon "String") (TyFun (TyCon "LineFact") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine"))))))))
(DFunDef false "overrideOf" ((PVar "facts") (PVar "choice") (PVar "c") (PVar "lf")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "lf") "lfLine") "dlName")) (EVar "choice")) (arm (PCon "Some" (PVar "chosen")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "c") (EFieldAccess (EVar "facts") "fRootCanon")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "chosen") "lfCanon") (EFieldAccess (EVar "lf") "lfCanon")) (EApp (EVar "not") (EApp (EVar "present") (EVar "lf"))))) (EListLit (ETuple (EFieldAccess (EVar "lf") "lfLine") (EFieldAccess (EVar "chosen") "lfLine"))) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "rootName" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "rootName" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (EFieldAccess (EVar "g") "pgRootNames")))
(DTypeSig true "rootPackageDir" (TyFun (TyCon "PackageGraph") (TyCon "String")))
(DFunDef false "rootPackageDir" ((PVar "g")) (EFieldAccess (EVar "g") "pgRootCanon"))
(DTypeSig true "graphPackages" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "graphPackages" ((PVar "g")) (EFieldAccess (EVar "g") "pgDirs"))
(DTypeSig true "rootOverrides" (TyFun (TyCon "PackageGraph") (TyApp (TyCon "List") (TyTuple (TyCon "DepLine") (TyCon "DepLine")))))
(DFunDef false "rootOverrides" ((PVar "g")) (EFieldAccess (EVar "g") "pgOverrides"))
(DTypeSig true "inDependency" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "inDependency" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon"))) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages"))))))
(DTypeSig false "canonOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonOf" ((PVar "g") (PVar "root")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "g") "pgCanon"))))
(DData Abstract "PackageCtx" () ((variant "PackageCtx" (ConNamed (field "pcRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "pcNames" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcDeclarers" (TyApp (TyCon "OrdMap") (TyCon "DepLine"))) (field "pcEntry" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pcBounds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "pcCanon" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "pcOwn" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))) (field "pcReal" (TyCon "RealPaths"))))) ())
(DTypeSig true "contextOf" (TyFun (TyCon "PackageGraph") (TyFun (TyCon "String") (TyCon "PackageCtx"))))
(DFunDef false "contextOf" ((PVar "g") (PVar "root")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "root"))) (DoLet false false (PVar "entryCtx") (ERecordCreate "PackageCtx" ((fa "pcRoots" (EFieldAccess (EVar "g") "pgRoots")) (fa "pcNames" (EFieldAccess (EVar "g") "pgEntryNames")) (fa "pcDeclarers" (EFieldAccess (EVar "g") "pgDeclarers")) (fa "pcEntry" (EFieldAccess (EVar "g") "pgEntryCanon")) (fa "pcBounds" (EFieldAccess (EVar "g") "pgPackageRoots")) (fa "pcCanon" (EFieldAccess (EVar "g") "pgCanon")) (fa "pcOwn" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "rootPackageSpelled") (EVar "g"))))) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "g") "pgRootCanon")) (EFieldAccess (EVar "g") "pgNames")))) (fa "pcReal" (EFieldAccess (EVar "g") "pgReal"))))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "g") "pgEntryCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EFieldAccess (EVar "g") "pgRoots"))))) (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "c")) (EFieldAccess (EVar "g") "pgStdlibCanon")) (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "omEmpty")) (fa "pcOwn" (EVar "None")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgPackages")) (arm (PCon "Some" (PVar "names")) () (ERecordUpdate (EVar "entryCtx") ((fa "pcRoots" (EApp (EApp (EVar "ownRootFirst") (EVar "root")) (EApp (EMethodRef "toList") (EFieldAccess (EVar "g") "pgStdlib")))) (fa "pcNames" (EVar "names")) (fa "pcOwn" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "root")))) (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "g") "pgNames"))))))) (arm (PCon "None") () (EVar "entryCtx"))))))))
(DTypeSig false "rootPackageSpelled" (TyFun (TyCon "PackageGraph") (TyCon "String")))
(DFunDef false "rootPackageSpelled" ((PVar "g")) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "g") "pgRootCanon")) (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "canonOf") (EVar "g")) (EVar "r")) (EFieldAccess (EVar "g") "pgRootCanon")))) (EFieldAccess (EVar "g") "pgRoots"))))
(DTypeSig true "declaredNamesOf" (TyFun (TyCon "PackageCtx") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declaredNamesOf" ((PVar "ctx")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "ctx") "pcNames")))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "ctx") "pcNames"))))
(DTypeSig false "ownRootFirst" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownRootFirst" ((PVar "root") (PList)) (EListLit (EVar "root")))
(DFunDef false "ownRootFirst" ((PVar "root") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "root")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "root") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig true "declaredContext" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "PackageCtx")))))
(DFunDef false "declaredContext" ((PVar "deps") (PVar "roots")) (ERecordCreate "PackageCtx" ((fa "pcRoots" (EVar "roots")) (fa "pcNames" (EApp (EVar "omFromFirst") (EVar "deps"))) (fa "pcDeclarers" (EVar "omEmpty")) (fa "pcEntry" (EApp (EVar "canonicalSet") (EApp (EVar "entryRoots") (EVar "roots")))) (fa "pcBounds" (EApp (EVar "canonicalSet") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "deps")) (EApp (EMethodRef "toList") (EApp (EVar "lastRoot") (EVar "roots")))))) (fa "pcCanon" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "r") (EApp (EVar "canonicalOrSelf") (EVar "r"))))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "deps")) (EVar "roots")))) (EVar "omEmpty"))) (fa "pcOwn" (EVar "None")) (fa "pcReal" (EApp (EVar "newRealPaths") (ELit LUnit))))))
(DData Public "ImportTarget" () ((variant "Found" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotInPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "Undeclared" (ConPos (TyCon "DepLine"))) (variant "OtherPackage" (ConPos (TyCon "String") (TyCon "String"))) (variant "OwnName" (ConPos (TyCon "String") (TyCon "String"))) (variant "NotFound" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportTarget")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Found" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "NotInPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Undeclared" (PVar "$der$a0")) (PCon "Undeclared" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OtherPackage" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OtherPackage" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) (PCon "OwnName" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "NotFound") (PCon "NotFound")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ImportTarget")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Found" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Found ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotInPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NotInPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Undeclared" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Undeclared ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OtherPackage" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OtherPackage ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "OwnName" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "OwnName ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "NotFound") () (ELit (LString "NotFound")))))))
(DTypeSig true "resolveImport" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))
(DFunDef false "resolveImport" ((PVar "ctx") (PVar "modId")) (EMatch (EApp (EApp (EVar "Str.split") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "NotFound")) (arm (PAs "segs" (PCons (PVar "seg0") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcNames")) (arm (PCon "Some" (PVar "root")) () (EApp (EApp (EApp (EApp (EVar "inPackage") (EVar "ctx")) (EVar "seg0")) (EVar "root")) (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "firstUnder") (EVar "ctx")) (EFieldAccess (EVar "ctx") "pcRoots")) (EVar "segs")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EMatch (EFieldAccess (EVar "ctx") "pcOwn") (arm (PCon "Some" (PTuple (PVar "name") (PVar "dir"))) ((GBool (EBinOp "==" (EVar "name") (EVar "seg0")))) (EApp (EApp (EVar "OwnName") (EVar "name")) (EVar "dir"))) (arm PWild () (EMatch (EApp (EApp (EVar "omLookup") (EVar "seg0")) (EFieldAccess (EVar "ctx") "pcDeclarers")) (arm (PCon "Some" (PVar "l")) () (EApp (EVar "Undeclared") (EVar "l"))) (arm (PCon "None") () (EVar "NotFound"))))))))))))
(DTypeSig false "inPackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "inPackage" (PWild (PVar "name") (PVar "root") (PList)) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root")))
(DFunDef false "inPackage" ((PVar "ctx") (PVar "name") (PVar "root") (PVar "segs")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "root")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EApp (EApp (EApp (EVar "reachedUnder") (EVar "ctx")) (EVar "root")) (EVar "segs")) (EVar "path")) (EApp (EApp (EVar "NotInPackage") (EVar "name")) (EVar "root"))))))
(DTypeSig false "firstUnder" (TyFun (TyCon "PackageCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ImportTarget")))))))
(DFunDef false "firstUnder" ((PVar "ctx") (PVar "roots") (PVar "segs")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "r") (PVar "rs"))) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "modulePath") (EVar "r")) (EVar "segs"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "reachedUnder") (EVar "ctx")) (EVar "r")) (EVar "segs")) (EVar "path"))) (EApp (EVar "go") (EVar "rs")))))))) (EApp (EVar "go") (EVar "roots"))))
(DTypeSig false "reachedUnder" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ImportTarget")))))))
(DFunDef false "reachedUnder" ((PVar "ctx") (PVar "root") (PVar "segs") (PVar "path")) (EMatch (EApp (EApp (EApp (EVar "boundaryBelow") (EVar "ctx")) (EVar "root")) (EVar "segs")) (arm (PCon "Some" (PVar "boundary")) () (EApp (EApp (EVar "OtherPackage") (EVar "path")) (EVar "boundary"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "linkedPackage") (EVar "ctx")) (EVar "root")) (EVar "segs")) (EVar "path")) (arm (PCon "Some" (PTuple (PVar "file") (PVar "boundary"))) () (EApp (EApp (EVar "OtherPackage") (EVar "file")) (EVar "boundary"))) (arm (PCon "None") () (EApp (EApp (EVar "Found") (EVar "path")) (EVar "root")))))))
(DTypeSig false "linkedPackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "linkedPackage" ((PVar "ctx") (PVar "root") (PVar "segs") (PVar "path")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EApp (EVar "canonicalRoot") (EVar "ctx")) (EVar "root"))) (DoLet false false (PVar "cPath") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "cPath") (EApp (EApp (EVar "modulePath") (EVar "cRoot")) (EVar "segs"))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EApp (EVar "dirOf") (EVar "cPath")))) (ELam ((PVar "pkg")) (EIf (EApp (EApp (EApp (EVar "samePackage") (EVar "ctx")) (EVar "pkg")) (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EVar "cRoot"))) (EVar "None") (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "spelledFrom") (EVar "ctx")) (EVar "root")) (EVar "cRoot")) (EVar "pkg"))) (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "cPath")) (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/")))) (EVar "cPath")))) (DoExpr (EApp (EVar "Some") (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ""))) (EVar "written"))))))))))))
(DTypeSig false "packageAbove" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "packageAbove" ((PVar "ctx") (PVar "dir")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "dir") (ELit (LString ""))) (EBinOp "==" (EVar "dir") (ELit (LString "/")))) (EBinOp "==" (EVar "dir") (ELit (LString ".")))) (EVar "None") (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "dir")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EApp (EVar "packageRootAt") (EFieldAccess (EVar "ctx") "pcBounds")) (EVar "dir")) (EVar "dir"))) (EApp (EVar "Some") (EVar "dir")) (EApp (EApp (EVar "packageAbove") (EVar "ctx")) (EApp (EVar "dirOf") (EVar "dir"))))))
(DTypeSig false "samePackage" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "samePackage" (PWild PWild (PCon "None")) (EVar "False"))
(DFunDef false "samePackage" ((PVar "ctx") (PVar "pkg") (PCon "Some" (PVar "own"))) (EBinOp "||" (EBinOp "==" (EVar "pkg") (EVar "own")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "pkg")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EVar "omHasKey") (EVar "own")) (EFieldAccess (EVar "ctx") "pcEntry")))))
(DTypeSig false "spelledFrom" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))))
(DFunDef false "spelledFrom" ((PVar "ctx") (PVar "root") (PVar "cRoot") (PVar "c")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "r")) (EVar "c")))) (EFieldAccess (EVar "ctx") "pcRoots")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "way") (EApp (EApp (EVar "relativeBetween") (EVar "cRoot")) (EVar "c"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "way")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "./"))) (EVar "way"))))) (ELit (LString ""))))))))
(DTypeSig false "boundaryBelow" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "boundaryBelow" ((PVar "ctx") (PVar "root") (PVar "segs")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "innermost")) (EVar "innermost")) (clause ((PVar "dir") (PCons (PVar "seg") (PVar "rest")) (PVar "innermost")) (EBlock (DoLet false false (PVar "sub") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (DoLet false false (PVar "c") (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EMethodRef "sub"))) (DoLet false false (PVar "bounds") (EBinOp "&&" (EApp (EApp (EApp (EVar "packageRootAt") (EFieldAccess (EVar "ctx") "pcBounds")) (EMethodRef "sub")) (EVar "c")) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EFieldAccess (EVar "ctx") "pcEntry")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "canonicalRoot") (EVar "ctx")) (EVar "root"))) (EFieldAccess (EVar "ctx") "pcEntry")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EMethodRef "sub")) (EVar "rest")) (EIf (EVar "bounds") (EApp (EVar "Some") (EMethodRef "sub")) (EVar "innermost")))))))) (EApp (EApp (EApp (EVar "go") (EVar "root")) (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segs")) (ELit (LInt 1)))) (EVar "segs"))) (EVar "None"))))
(DTypeSig false "canonicalRoot" (TyFun (TyCon "PackageCtx") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "canonicalRoot" ((PVar "ctx") (PVar "root")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "root")) (EFieldAccess (EVar "ctx") "pcCanon")) (arm (PCon "Some" (PVar "c")) () (EVar "c")) (arm (PCon "None") () (EApp (EApp (EVar "realPathIn") (EFieldAccess (EVar "ctx") "pcReal")) (EVar "root")))))
(DTypeSig false "modulePath" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "modulePath" ((PVar "root") (PVar "segs")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "segs")) (ELit (LString ".mdk")))))
