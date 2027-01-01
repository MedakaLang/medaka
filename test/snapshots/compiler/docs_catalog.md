# META
source_lines=794
stages=DESUGAR,MARK
# SOURCE
{- | The documentation of one Medaka toolchain, as entries to search and cite.

   The entries come from files the toolchain keeps already: the library
   inventory and pages that `medaka doc` generates, the syntax reference, the
   guides, and the registry of diagnostic codes. Each entry says which line of
   which file it is on. -}

import crypto.sha256_fast as Sha256
import bytes.{encodeUtf8}
import char as Char
import fs.{isFile, listDir, readFile, stat}
import hex as Hex
import json.{Json, asArray, asString, get, parse}
import list.{drop, dropWhile, head, indexed, lookup, sort, span, takeWhile}
import map.{Map}
import map as M
import path.{join, stem}
import regex.{Regex, compileOrPanic}
import regex as Regex
import set as S
import string as Str

{- | What an entry documents. -}
public export data DocKind =
  | StdlibValue
  | StdlibMethod
  | StdlibType
  | StdlibInterface
  | StdlibInstance
  | StdlibModule
  | SyntaxSection
  | RemovedSyntax
  | DiagnosticCode
  | Idiom
  | GuideSection
  deriving (Eq, Ord, Debug)

{- | The word a client reads for a kind. -}
export
kindLabel : DocKind -> String
kindLabel StdlibValue = "value"
kindLabel StdlibMethod = "method"
kindLabel StdlibType = "type"
kindLabel StdlibInterface = "interface"
kindLabel StdlibInstance = "instance"
kindLabel StdlibModule = "module"
kindLabel SyntaxSection = "syntax"
kindLabel RemovedSyntax = "removed-syntax"
kindLabel DiagnosticCode = "diagnostic-code"
kindLabel Idiom = "idiom"
kindLabel GuideSection = "guide"

{- | One documented thing.

   `id` is unique in a catalog. `parent` is a method's interface or a section's
   document. `aliases` are what other languages call it. `file` is relative to
   the catalog's `root`, and `line` counts from 1. -}
public export data DocEntry = DocEntry {
  id : String,
  kind : DocKind,
  name : String,
  module_ : Option String,
  parent : Option String,
  signature : Option String,
  summary : String,
  body : String,
  aliases : List String,
  file : String,
  anchor : String,
  line : Int,
} deriving (Eq, Debug)

{- | Whose documents a catalog holds: those generated with a release, or those
   committed in a checkout of the compiler. -}
public export data Edition = Release | Checkout deriving (Eq, Debug)

{- | A toolchain's documentation. `version` is the release it documents, `build`
   the compiler that generated it when that was recorded, and `digest` tells one
   content from another. -}
public export data Catalog = Catalog {
  edition : Edition,
  root : String,
  version : String,
  build : Option String,
  digest : String,
  entries : List DocEntry,
}

-- # Where the files are

-- [docs] is the documents' directory and [codes] the file holding the registry
-- of diagnostic codes, both relative to [root].
data Layout = Layout {
  edition : Edition,
  root : String,
  docs : String,
  codes : String,
  release : String,
}

-- A documents directory made for an installation has only what is searched.
installedLayout : String -> Layout
installedLayout root = Layout {
  edition = Release,
  root = root,
  docs = "",
  codes = "diagnostic-codes.md",
  release = "release.json",
}

checkoutLayout : String -> Layout
checkoutLayout root = Layout {
  edition = Checkout,
  root = root,
  docs = "docs/",
  codes = "compiler/DIAGNOSTIC-CODES-DESIGN.md",
  release = "compiler/driver/version.mdk",
}

{- | The catalog of the documents directory of an installation, or why there is
   none. -}
export
loadInstalled : String -> <FileRead> Result String Catalog
loadInstalled root = load (installedLayout root)

{- | The catalog of the documents committed in a compiler checkout, or why there
   is none. -}
export
loadCheckout : String -> <FileRead> Result String Catalog
loadCheckout root = load (checkoutLayout root)

{- | What the files of a catalog look like on disk. Two equal stamps mean the
   documents have not been written to between them. -}
public export data Stamp =
  Stamp (List (String, Option (Int, Float)))
  deriving (Eq, Debug)

{- | The stamp of the documents `loadInstalled` or `loadCheckout` would read. -}
export
stampOf : Edition -> String -> <FileRead> Stamp
stampOf edition root =
  let at = match edition
    Release => installedLayout root
    Checkout => checkoutLayout root
  Stamp
    (map
      (file => (file, fileStamp (join root file)))
      ([at.codes, at.release, syntaxFile at, inventoryFile at, errorsFile at]
        ++ flatMap (resultOr [] << markdownIn at) [
          "stdlib", "guide", "advanced"
        ]))

fileStamp : String -> <FileRead> Option (Int, Float)
fileStamp path = map (s => (s.size, s.mtime)) (toOption (stat path))

syntaxFile : Layout -> String
syntaxFile at = "\{at.docs}spec/SYNTAX.md"

inventoryFile : Layout -> String
inventoryFile at = "\{at.docs}stdlib/inventory.json"

-- What each diagnostic code means at length. Not every set of documents has it.
errorsFile : Layout -> String
errorsFile at = "\{at.docs}reference/errors.md"

-- The documents of one directory, in name order. `OUTLINE.md` is a plan of the
-- guide, not a chapter of it.
markdownIn : Layout -> String -> <FileRead> Result String (List String)
markdownIn at dir = match listDir (join at.root "\{at.docs}\{dir}")
  Err why => Err (display why)
  Ok names =>
    names
      |> filter (n => Str.endsWith ".md" n && n /= "OUTLINE.md")
      |> sort
      |> map (n => "\{at.docs}\{dir}/\{n}")
      |> Ok

-- # Loading

load : Layout -> <FileRead> Result String Catalog
load at = do
  release <- text at at.release
  (version, build) <- releaseOf at release
  inventory <- text at (inventoryFile at)
  rows <- mapErr (inFile at (inventoryFile at)) (readInventory inventory)
  pages <- texts at (map (m => "\{at.docs}stdlib/\{m}.md") (modulesOf rows))
  syntax <- text at (syntaxFile at)
  codes <- text at at.codes
  explanations <- textIfThere at (errorsFile at)
  guides <- markdownIn at "guide"
  advanced <- markdownIn at "advanced"
  chapters <- texts at (guides ++ advanced)
  forEach (headed at) ((syntaxFile at, syntax) :: pages ++ chapters)
  library <- stdlibEntries at rows pages
  reference <- mapErr
    (inFile at (syntaxFile at))
    (syntaxEntries (syntaxFile at) syntax)
  registry <- mapErr (inFile at at.codes) (codeEntries at.codes codes)
  Ok Catalog {
    edition = at.edition,
    root = at.root,
    version = version,
    build = build,
    digest =
      digestOf
        ([release, inventory, syntax, codes, explanations]
          ++ map snd (pages ++ chapters)),
    entries =
      library
          ++ reference
          ++ explained (errorsFile at) explanations registry
          ++ flatMap ((file, chapter) => guideEntries file chapter) chapters
        |> uniqueIds
        |> map withNewcomersWords,
  }

-- What people call a thing that Medaka does another way, by the entries that
-- say how. The library's functions have theirs in `inventory.json`.
newcomersWords : List (String, List String)
newcomersWords = [
  ("core.each", loops),
  ("P-FOR-WHILE", loops),
  ("guide/03-functions#defining-a-function", "recursion" :: loops),
  (
    "guide/02-expressions#everything-is-an-expression",
    ["if", "else", "if else", "if statement", "conditional", "ternary"],
  ),
  (
    "guide/02-expressions#mutable-state-goes-in-a-ref",
    ["mutable", "mutable variable", "variable", "var"],
  ),
]

loops : List String
loops = ["loop", "for", "for loop", "foreach", "while", "while loop"]

withNewcomersWords : DocEntry -> DocEntry
withNewcomersWords e = match lookup e.id newcomersWords
  None => e
  Some words => { e | aliases = e.aliases ++ words }

text : Layout -> String -> <FileRead> Result String String
text at file =
  mapErr
    (why => inFile at file "it cannot be read (\{display why})")
    (readFile (join at.root file))

-- The text of a document that may be absent, and then is empty.
textIfThere : Layout -> String -> <FileRead> Result String String
textIfThere at file =
  if isFile (join at.root file) == Ok True then text at file else Ok ""

texts : Layout ->
  List String ->
  <FileRead> Result String (List (String, String))
texts at files = traverse (file => map (t => (file, t)) (text at file)) files

-- Refuses a document that has been emptied: nothing in it could be cited.
headed : Layout -> (String, String) -> Result String Unit
headed at (file, content) =
  if isEmpty (sectionsOf content) then
    Err (inFile at file "it has no headings")
  else
    Ok ()

inFile : Layout -> String -> String -> String
inFile at file why = "\{join at.root file}: \{why}"

digestOf : List String -> String
digestOf parts =
  Str.take 16 (Hex.encode (Sha256.digest (encodeUtf8 (Str.join "\n" parts))))

-- A checkout states its version in the compiler's source, and an installation
-- in the file written when it was assembled.
releaseOf : Layout -> String -> Result String (String, Option String)
releaseOf at content = match at.edition
  Checkout => match map (m => m.groups) (Regex.find versionRe content)
    Some [Some version] => Ok (version.text, None)
    _ => unversioned
  Release => match parse content
    Err why => Err (inFile at at.release why)
    Ok release => match andThen (get "version" release) asString
      Some version => Ok (version, andThen (get "build" release) asString)
      None => unversioned
  where
    unversioned = Err (inFile at at.release "it states no version")

versionRe : Regex
versionRe = compileOrPanic "medakaVersion = \"([^\"]+)\""

-- Two headings, or two rows of a table, can be spelled alike. The later one's
-- id is numbered, as its anchor would be.
uniqueIds : List DocEntry -> List DocEntry
uniqueIds entries = go M.empty entries
  where
    go _ [] = []
    go seen (e :: rest) =
      let n = M.getOr 0 e.id seen
      let named = if n == 0 then e else { e | id = "\{e.id}~\{intToString n}" }
      named :: go (M.insert e.id (n + 1) seen) rest

-- # The standard library

-- One row of `inventory.json`.
data Row = Row {
  name : String,
  kind : DocKind,
  module_ : String,
  parent : Option String,
  signature : String,
  call : Option String,
  summary : String,
  doc : String,
  aliases : List String,
  anchor : String,
}

readInventory : String -> Result String (List Row)
readInventory content = do
  value <- parse content
  rows <- okOr "it is not an array" (asArray value)
  if isEmpty rows then
    Err "it lists nothing"
  else
    traverse readRow (toList rows)

readRow : Json -> Result String Row
readRow j =
  let field key = andThen (get key j) asString
  let need key =
    okOr
      "an entry has no `\{key}`: it was generated by an older `medaka doc`; run `medaka doc --out docs/stdlib stdlib/*.mdk stdlib/*/*.mdk` with this checkout's compiler"
      (field key)
  do
    kind <- need "kind"
    entryKind <- stdlibKind kind
    name <- need "name"
    moduleName <- need "module"
    signature <- need "signature"
    anchor <- need "anchor"
    Ok Row {
      name = name,
      kind = entryKind,
      module_ = moduleName,
      parent = field "parent",
      signature = signature,
      call = field "call",
      summary = optionOr "" (field "summary"),
      doc = optionOr "" (field "doc"),
      aliases = match andThen (get "aliases" j) asArray
        Some names => filterMap asString (toList names)
        None => [],
      anchor = anchor,
    }

stdlibKind : String -> Result String DocKind
stdlibKind word =
  let kinds = [
    StdlibValue,
    StdlibMethod,
    StdlibType,
    StdlibInterface,
    StdlibInstance,
  ]
  okOr
    "`\{word}` is not a kind of library entry"
    (find (k => kindLabel k == word) kinds)

modulesOf : List Row -> List String
modulesOf rows = toList (S.fromList (map (r => r.module_) rows))

-- An entry for each row, and one for each module, whose text is the
-- introduction of its page. A row whose heading its page does not have is an
-- error: the page and the inventory are not of one version, or one is damaged.
stdlibEntries : Layout ->
  List Row ->
  List (String, String) ->
  Result String (List DocEntry)
stdlibEntries at rows pages =
  let sections =
    map ((file, page) => (stem file, (file, sectionsOf page))) pages
  let places =
    M.fromList (map ((m, (file, s)) => (m, (file, linesOf s))) sections)
  let docs = M.fromList (map (r => ((r.module_, r.name), r.doc)) rows)
  let modules = flatMap ((name, (file, s)) => moduleEntry name file s) sections
  -- An instance with nothing said of it is listed with its type.
  let shown = filter (r => r.kind /= StdlibInstance || r.doc /= "") rows
  map (modules ++ _) (traverse (stdlibEntry at places docs) shown)

moduleEntry : String -> String -> List Section -> List DocEntry
moduleEntry _ _ [] = []
moduleEntry name file (intro :: _) = [
  DocEntry {
    id = "module/\{name}",
    kind = StdlibModule,
    name = name,
    module_ = Some name,
    parent = None,
    signature = None,
    summary = firstSentence (textOf intro.lines),
    body = textOf intro.lines,
    aliases = [],
    file = file,
    anchor = intro.anchor,
    line = intro.line,
  },
]

stdlibEntry : Layout ->
  Map String (String, Map String Int) ->
  Map (String, String) String ->
  Row ->
  Result String DocEntry
stdlibEntry at places docs row = do
  (file, lines) <- okOr
    (inFile at (inventoryFile at) "its module `\{row.module_}` has no page")
    (M.get row.module_ places)
  line <- okOr
    (inFile
      at
      file
      "it has no heading `#\{row.anchor}`, where the inventory puts `\{row.module_}.\{row.name}`")
    (M.get row.anchor lines)
  Ok
    DocEntry {
      id = "\{row.module_}.\{row.name}",
      kind = row.kind,
      name = row.name,
      module_ = Some row.module_,
      parent = row.parent,
      signature = Some row.signature,
      summary =
        if isWholeCode row.summary then row.summary else firstSentence row.doc,
      body =
        Str.join
          "\n\n"
          (filter
            (/= "")
            [
              optionOr "" (map (call => "Called as `\{call}`.") row.call),
              row.doc,
              -- What there is to read about a method is its interface's text.
              match row.parent
                Some interface_ => M.getOr "" (row.module_, interface_) docs
                None => "",
            ]),
      aliases = row.aliases,
      file = file,
      anchor = row.anchor,
      line = line,
    }

linesOf : List Section -> Map String Int
linesOf sections = M.fromList (map (s => (s.anchor, s.line)) sections)

-- # Markdown

{- | A heading of a document with the lines under it, up to the next heading of
   any level. `line` is the heading's, and `lines` are numbered as in the
   file. -}
public export data Section = Section {
  title : String,
  level : Int,
  anchor : String,
  line : Int,
  lines : List (Int, String),
} deriving (Eq, Debug)

{- | The sections of a document. A `#` inside a fenced block is no heading. -}
sectionsOf : String -> List Section
sectionsOf content =
  let numbered = map ((i, line) => (i + 1, line)) (indexed (Str.lines content))
  anchored (splitSections (outsideFences numbered))

-- A line, its number, and whether it is outside every fenced block.
data Line = Line { number : Int, text : String, outside : Bool }

outsideFences : List (Int, String) -> List Line
outsideFences numbered = go None numbered
  where
    go _ [] = []
    go fence ((n, line) :: rest) = match (fence, fenceOf line)
      (None, Some mark) => fenced n line :: go (Some mark) rest
      (Some opening, Some mark) if mark == opening =>
        fenced n line :: go None rest
      (Some _, _) => fenced n line :: go fence rest
      (None, None) =>
        Line { number = n, text = line, outside = True } :: go None rest

fenced : Int -> String -> Line
fenced n line = Line { number = n, text = line, outside = False }

-- The marker a line opens or closes a fenced block with.
fenceOf : String -> Option String
fenceOf line =
  let start = Str.trimLeft line
  find (mark => Str.startsWith mark start) ["```", "~~~"]

-- The headings with the lines under them. What comes before the first heading
-- belongs to none.
splitSections : List Line -> List (Int, String, List Line)
splitSections lines =
  let under = span (l => isNone (headingOf l))
  match snd (under lines)
    [] => []
    heading :: rest =>
      let (own, others) = under rest
      match headingOf heading
        Some (level, title) =>
          (level, title, Line { heading | text = title } :: own)
            :: splitSections others
        None => []

headingOf : Line -> Option (Int, String)
headingOf l =
  let marks = Str.length (Str.takeWhile (== '#') l.text)
  if l.outside
    && marks >= 1
    && marks <= 6
    && Str.startsWith " " (Str.drop marks l.text) then
    Some (marks, Str.trim (Str.drop marks l.text))
  else
    None

-- Gives each heading its anchor: the later of two spelled alike is numbered.
anchored : List (Int, String, List Line) -> List Section
anchored headings = go M.empty headings
  where
    go _ [] = []
    go seen ((level, title, lines) :: rest) =
      let slug = slugOf title
      let n = M.getOr 0 slug seen
      let line = option 0 (l => l.number) (head lines)
      Section {
          title = Str.replaceAll "`" "" title,
          level = level,
          anchor = if n == 0 then slug else "\{slug}-\{intToString n}",
          line = line,
          lines = map (l => (l.number, l.text)) (drop 1 lines),
        }
        :: go (M.insert slug (n + 1) seen) rest

-- The anchor GitHub gives a heading: its letters, digits, `-` and `_` in lower
-- case, with a `-` for each space.
slugOf : String -> String
slugOf title =
  Str.toLower title
    |> Str.chars
    |> filter (c =>
      c == ' ' || c == '-' || c == '_' || charIsAlpha c || Char.isDigit c)
    |> map (c => if c == ' ' then '-' else c)
    |> Str.fromChars

textOf : List (Int, String) -> String
textOf lines = Str.trim (Str.join "\n" (map snd lines))

isTableLine : (Int, String) -> Bool
isTableLine (_, line) = Str.startsWith "|" line

-- The cells of each row of a section's tables, the rows of dashes left out.
tableRows : List (Int, String) -> List (Int, List String)
tableRows lines =
  lines
    |> filter isTableLine
    |> map ((n, line) => (n, cellsOf line))
    |> filter ((_, cells) =>
      not (all (Str.all (c => c == '-' || c == ':')) cells))

-- A `|` inside a cell is written `\|`.
cellsOf : String -> List String
cellsOf line =
  let inner = Str.replaceAll "\\|" "\0" (Str.trim line)
  Str.split "|" (cutEnds inner)
    |> map (cell => Str.trim (Str.replaceAll "\0" "|" cell))

cutEnds : String -> String
cutEnds row =
  let opened = optionOr row (Str.stripPrefix "|" row)
  optionOr opened (Str.stripSuffix "|" opened)

{- | The first sentence of the prose of a Markdown text, its examples and
   tables passed over. -}
firstSentence : String -> String
firstSentence body =
  let prose =
    Str.lines body
      |> map (line => (0, line))
      |> outsideFences
      |> map (l =>
        if l.outside && not (isTableLine (0, l.text)) then l.text else "")
      |> dropWhile (line => Str.trim line == "")
      |> takeWhile (line => Str.trim line /= "")
      |> Str.join " "
  let isEnd end = isWholeCode (Str.take end.start prose)
  match find isEnd (Regex.findAll sentenceEnd prose)
    Some end => Str.take (end.start + 1) prose
    None => prose

-- Whether [text] stops outside a piece of code. A full stop inside one ends no
-- sentence, though the summaries in `inventory.json` are cut at it.
isWholeCode : String -> Bool
isWholeCode text = isEven (Str.countOccurrences "`" text)

sentenceEnd : Regex
sentenceEnd = compileOrPanic "\\.(\\s|$)"

-- # The syntax reference and the guides

sectionEntry : DocKind ->
  String ->
  String ->
  String ->
  Section ->
  String ->
  DocEntry
sectionEntry kind id file parent s body = DocEntry {
  id = id,
  kind = kind,
  name = s.title,
  module_ = None,
  parent = Some parent,
  signature = None,
  summary = firstSentence body,
  body = body,
  aliases = [],
  file = file,
  anchor = s.anchor,
  line = s.line,
}

-- An entry that is a row of a table in [s].
rowEntry : DocKind ->
  String ->
  String ->
  Section ->
  Int ->
  String ->
  String ->
  DocEntry
rowEntry kind id file s line name body = DocEntry {
  id = id,
  kind = kind,
  name = name,
  module_ = None,
  parent = Some s.title,
  signature = None,
  summary = body,
  body = body,
  aliases = [],
  file = file,
  anchor = s.anchor,
  line = line,
}

{- | The entries of the syntax reference: one for each section, and one for each
   row of the table of removed forms, which it has to have. -}
syntaxEntries : String -> String -> Result String (List DocEntry)
syntaxEntries file content =
  let entries = flatMap syntaxSection (drop 1 (sectionsOf content))
  if any (e => e.kind == RemovedSyntax) entries then
    Ok entries
  else
    Err "it has no table of removed forms"
  where
    syntaxSection s
      | Str.startsWith "Removed" s.title =
        entryFor s (filter (not << isTableLine) s.lines)
          :: filterMap (removedForm s) (drop 1 (tableRows s.lines))
      | otherwise = [entryFor s s.lines]
    entryFor s lines =
      sectionEntry
        SyntaxSection
        "syntax/\{s.anchor}"
        file
        "Syntax"
        s
        (textOf lines)
    removedForm s (n, cells) = match cells
      [form, instead] =>
        let name = Str.replaceAll "`" "" form
        Some
          (rowEntry
            RemovedSyntax
            "removed/\{slugOf name}"
            file
            s
            n
            name
            "Removed from the language. Write instead: \{instead}")
      _ => None

{- | The entries of a guide chapter: one for each section, and one for each row
   of its table of idioms. -}
guideEntries : String -> String -> List DocEntry
guideEntries file content =
  let sections = sectionsOf content
  let chapter = option (stem file) (s => s.title) (head sections)
  flatMap (guideSection file chapter) sections

guideSection : String -> String -> Section -> List DocEntry
guideSection file chapter s =
  let entryFor lines =
    sectionEntry
      GuideSection
      "guide/\{stem file}#\{s.anchor}"
      file
      chapter
      s
      (textOf lines)
  let idiom (n, cells) = match cells
    [foreign, _, medaka] =>
      let name = Str.replaceAll "`" "" foreign
      Some
        (rowEntry
          Idiom
          "idiom/\{slugOf name}"
          file
          s
          n
          name
          "In Medaka: \{medaka}")
    _ => None
  match tableRows s.lines
    (_, "Python or shell" :: _) :: rows =>
      entryFor (filter (not << isTableLine) s.lines) :: filterMap idiom rows
    _ => [entryFor s.lines]

-- # Diagnostic codes

{- | The entries of the registry of diagnostic codes in `content`, or what is
   wrong with it. A code that is no longer reported says so in its summary. -}
codeEntries : String -> String -> Result String (List DocEntry)
codeEntries file content = do
  s <- okOr
    "it has no registry of diagnostic codes"
    (find (s => any (isMark "begin") s.lines) (sectionsOf content))
  let marked =
    s.lines
      |> dropWhile (not << isMark "begin")
      |> takeWhile (not << isMark "end")
  match drop 1 (tableRows marked)
    _ if not (any (isMark "end") s.lines) =>
      Err "its registry of diagnostic codes is cut off"
    [] => Err "its registry of diagnostic codes is empty"
    rows => traverse ((n, cells) => codeEntry file s n cells) rows

{- | The entries of diagnostic codes with what `content`, a document that has a
   third-level heading for each code, says of them. A code it does not have
   keeps what the registry says. -}
explained : String -> String -> List DocEntry -> List DocEntry
explained file content entries =
  let places = M.fromList (codeSections (sectionsOf content))
  let explain e = match M.get e.name places
    None => e
    Some (anchor, line, body) =>
      { e | body = body, file = file, anchor = anchor, line = line }
  map explain entries

-- Each third-level section by its title, with the text down to the next one or to
-- the next group: the sections under it keep their headings.
codeSections : List Section -> List (String, (String, Int, String))
codeSections sections = match dropWhile (s => s.level /= 3) sections
  [] => []
  s :: rest =>
    let (under, others) = span (t => t.level > 3) rest
    let parts = textOf s.lines :: map sectionText under
    (
        s.title,
        (s.anchor, s.line, Str.join "\n\n" (filter (/= "") parts)),
      )
      :: codeSections others

sectionText : Section -> String
sectionText s =
  Str.trim "\{Str.repeat s.level "#"} \{s.title}\n\n\{textOf s.lines}"

isMark : String -> (Int, String) -> Bool
isMark word (_, line) = Str.trim line == "<!-- registry:\{word} -->"

codeEntry : String -> Section -> Int -> List String -> Result String DocEntry
codeEntry file s n [cell, status, meaning] =
  let code = Str.replaceAll "`" "" cell
  let entry note =
    rowEntry DiagnosticCode code file s n code "\{note}\{meaning}"
  match status
    "live" => Ok (entry "")
    "runtime" => Ok (entry "Reported by a running program: ")
    "host" => Ok (entry "Reported by the playground: ")
    "retired" => Ok (entry "Retired, so this release never reports it: ")
    "reserved" => Ok (entry "Reserved, so this release never reports it: ")
    _ =>
      Err "line \{intToString n} gives `\{code}` the unknown status `\{status}`"
codeEntry _ _ n _ =
  Err "line \{intToString n} is not a code, its status and its meaning"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("fs") ((mem "isFile" false) (mem "listDir" false) (mem "readFile" false) (mem "stat" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "indexed" false) (mem "lookup" false) (mem "sort" false) (mem "span" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("path") ((mem "join" false) (mem "stem" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false))))
(DUse false (UseAlias ("regex") "Regex"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "DocKind" () ((variant "StdlibValue" (ConPos)) (variant "StdlibMethod" (ConPos)) (variant "StdlibType" (ConPos)) (variant "StdlibInterface" (ConPos)) (variant "StdlibInstance" (ConPos)) (variant "StdlibModule" (ConPos)) (variant "SyntaxSection" (ConPos)) (variant "RemovedSyntax" (ConPos)) (variant "DiagnosticCode" (ConPos)) (variant "Idiom" (ConPos)) (variant "GuideSection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DocKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibValue")) () (EVar "True")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibMethod")) () (EVar "True")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibType")) () (EVar "True")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInterface")) () (EVar "True")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInstance")) () (EVar "True")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibModule")) () (EVar "True")) (arm (PTuple (PCon "SyntaxSection") (PCon "SyntaxSection")) () (EVar "True")) (arm (PTuple (PCon "RemovedSyntax") (PCon "RemovedSyntax")) () (EVar "True")) (arm (PTuple (PCon "DiagnosticCode") (PCon "DiagnosticCode")) () (EVar "True")) (arm (PTuple (PCon "Idiom") (PCon "Idiom")) () (EVar "True")) (arm (PTuple (PCon "GuideSection") (PCon "GuideSection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "DocKind")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibValue")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibMethod")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibType")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibMethod")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibType")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibType")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInterface")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInstance")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibModule")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibModule") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "SyntaxSection")) () (EVar "Eq")) (arm (PTuple (PCon "SyntaxSection") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "RemovedSyntax")) () (EVar "Eq")) (arm (PTuple (PCon "RemovedSyntax") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "DiagnosticCode")) () (EVar "Eq")) (arm (PTuple (PCon "DiagnosticCode") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "DiagnosticCode")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "Idiom")) () (EVar "Eq")) (arm (PTuple (PCon "Idiom") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "DiagnosticCode")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "Idiom")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "GuideSection")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "DocKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "StdlibValue") () (ELit (LString "StdlibValue"))) (arm (PCon "StdlibMethod") () (ELit (LString "StdlibMethod"))) (arm (PCon "StdlibType") () (ELit (LString "StdlibType"))) (arm (PCon "StdlibInterface") () (ELit (LString "StdlibInterface"))) (arm (PCon "StdlibInstance") () (ELit (LString "StdlibInstance"))) (arm (PCon "StdlibModule") () (ELit (LString "StdlibModule"))) (arm (PCon "SyntaxSection") () (ELit (LString "SyntaxSection"))) (arm (PCon "RemovedSyntax") () (ELit (LString "RemovedSyntax"))) (arm (PCon "DiagnosticCode") () (ELit (LString "DiagnosticCode"))) (arm (PCon "Idiom") () (ELit (LString "Idiom"))) (arm (PCon "GuideSection") () (ELit (LString "GuideSection")))))))
(DTypeSig true "kindLabel" (TyFun (TyCon "DocKind") (TyCon "String")))
(DFunDef false "kindLabel" ((PCon "StdlibValue")) (ELit (LString "value")))
(DFunDef false "kindLabel" ((PCon "StdlibMethod")) (ELit (LString "method")))
(DFunDef false "kindLabel" ((PCon "StdlibType")) (ELit (LString "type")))
(DFunDef false "kindLabel" ((PCon "StdlibInterface")) (ELit (LString "interface")))
(DFunDef false "kindLabel" ((PCon "StdlibInstance")) (ELit (LString "instance")))
(DFunDef false "kindLabel" ((PCon "StdlibModule")) (ELit (LString "module")))
(DFunDef false "kindLabel" ((PCon "SyntaxSection")) (ELit (LString "syntax")))
(DFunDef false "kindLabel" ((PCon "RemovedSyntax")) (ELit (LString "removed-syntax")))
(DFunDef false "kindLabel" ((PCon "DiagnosticCode")) (ELit (LString "diagnostic-code")))
(DFunDef false "kindLabel" ((PCon "Idiom")) (ELit (LString "idiom")))
(DFunDef false "kindLabel" ((PCon "GuideSection")) (ELit (LString "guide")))
(DData Public "DocEntry" () ((variant "DocEntry" (ConNamed (field "id" (TyCon "String")) (field "kind" (TyCon "DocKind")) (field "name" (TyCon "String")) (field "module_" (TyApp (TyCon "Option") (TyCon "String"))) (field "parent" (TyApp (TyCon "Option") (TyCon "String"))) (field "signature" (TyApp (TyCon "Option") (TyCon "String"))) (field "summary" (TyCon "String")) (field "body" (TyCon "String")) (field "aliases" (TyApp (TyCon "List") (TyCon "String"))) (field "file" (TyCon "String")) (field "anchor" (TyCon "String")) (field "line" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "DocEntry")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DocEntry" ((rf "id" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "name" (PVar "$der$a2")) (rf "module_" (PVar "$der$a3")) (rf "parent" (PVar "$der$a4")) (rf "signature" (PVar "$der$a5")) (rf "summary" (PVar "$der$a6")) (rf "body" (PVar "$der$a7")) (rf "aliases" (PVar "$der$a8")) (rf "file" (PVar "$der$a9")) (rf "anchor" (PVar "$der$a10")) (rf "line" (PVar "$der$a11"))) false) (PRec "DocEntry" ((rf "id" (PVar "$der$b0")) (rf "kind" (PVar "$der$b1")) (rf "name" (PVar "$der$b2")) (rf "module_" (PVar "$der$b3")) (rf "parent" (PVar "$der$b4")) (rf "signature" (PVar "$der$b5")) (rf "summary" (PVar "$der$b6")) (rf "body" (PVar "$der$b7")) (rf "aliases" (PVar "$der$b8")) (rf "file" (PVar "$der$b9")) (rf "anchor" (PVar "$der$b10")) (rf "line" (PVar "$der$b11"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))))))))
(DImpl true "Debug" ((TyCon "DocEntry")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DocEntry" ((rf "id" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "name" (PVar "$der$a2")) (rf "module_" (PVar "$der$a3")) (rf "parent" (PVar "$der$a4")) (rf "signature" (PVar "$der$a5")) (rf "summary" (PVar "$der$a6")) (rf "body" (PVar "$der$a7")) (rf "aliases" (PVar "$der$a8")) (rf "file" (PVar "$der$a9")) (rf "anchor" (PVar "$der$a10")) (rf "line" (PVar "$der$a11"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DocEntry {")) (ELit (LString " id = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", module_ = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parent = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", summary = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", body = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", aliases = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", file = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", anchor = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString " }"))))))))
(DData Public "Edition" () ((variant "Release" (ConPos)) (variant "Checkout" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Edition")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Release") (PCon "Release")) () (EVar "True")) (arm (PTuple (PCon "Checkout") (PCon "Checkout")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Edition")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Release") () (ELit (LString "Release"))) (arm (PCon "Checkout") () (ELit (LString "Checkout")))))))
(DData Public "Catalog" () ((variant "Catalog" (ConNamed (field "edition" (TyCon "Edition")) (field "root" (TyCon "String")) (field "version" (TyCon "String")) (field "build" (TyApp (TyCon "Option") (TyCon "String"))) (field "digest" (TyCon "String")) (field "entries" (TyApp (TyCon "List") (TyCon "DocEntry")))))) ())
(DData Private "Layout" () ((variant "Layout" (ConNamed (field "edition" (TyCon "Edition")) (field "root" (TyCon "String")) (field "docs" (TyCon "String")) (field "codes" (TyCon "String")) (field "release" (TyCon "String"))))) ())
(DTypeSig false "installedLayout" (TyFun (TyCon "String") (TyCon "Layout")))
(DFunDef false "installedLayout" ((PVar "root")) (ERecordCreate "Layout" ((fa "edition" (EVar "Release")) (fa "root" (EVar "root")) (fa "docs" (ELit (LString ""))) (fa "codes" (ELit (LString "diagnostic-codes.md"))) (fa "release" (ELit (LString "release.json"))))))
(DTypeSig false "checkoutLayout" (TyFun (TyCon "String") (TyCon "Layout")))
(DFunDef false "checkoutLayout" ((PVar "root")) (ERecordCreate "Layout" ((fa "edition" (EVar "Checkout")) (fa "root" (EVar "root")) (fa "docs" (ELit (LString "docs/"))) (fa "codes" (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (fa "release" (ELit (LString "compiler/driver/version.mdk"))))))
(DTypeSig true "loadInstalled" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "loadInstalled" ((PVar "root")) (EApp (EVar "load") (EApp (EVar "installedLayout") (EVar "root"))))
(DTypeSig true "loadCheckout" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "loadCheckout" ((PVar "root")) (EApp (EVar "load") (EApp (EVar "checkoutLayout") (EVar "root"))))
(DData Public "Stamp" () ((variant "Stamp" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Float")))))))) ())
(DImpl true "Eq" ((TyCon "Stamp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stamp" (PVar "$der$a0")) (PCon "Stamp" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Stamp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stamp" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Stamp ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "stampOf" (TyFun (TyCon "Edition") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Stamp")))))
(DFunDef false "stampOf" ((PVar "edition") (PVar "root")) (EBlock (DoLet false false (PVar "at") (EMatch (EVar "edition") (arm (PCon "Release") () (EApp (EVar "installedLayout") (EVar "root"))) (arm (PCon "Checkout") () (EApp (EVar "checkoutLayout") (EVar "root"))))) (DoExpr (EApp (EVar "Stamp") (EApp (EApp (EVar "map") (ELam ((PVar "file")) (ETuple (EVar "file") (EApp (EVar "fileStamp") (EApp (EApp (EVar "join") (EVar "root")) (EVar "file")))))) (EBinOp "++" (EListLit (EFieldAccess (EVar "at") "codes") (EFieldAccess (EVar "at") "release") (EApp (EVar "syntaxFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")) (EApp (EVar "errorsFile") (EVar "at"))) (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "markdownIn") (EVar "at")))) (EListLit (ELit (LString "stdlib")) (ELit (LString "guide")) (ELit (LString "advanced"))))))))))
(DTypeSig false "fileStamp" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Float"))))))
(DFunDef false "fileStamp" ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "size") (EFieldAccess (EVar "s") "mtime")))) (EApp (EVar "toOption") (EApp (EVar "stat") (EVar "path")))))
(DTypeSig false "syntaxFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "syntaxFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "spec/SYNTAX.md"))))
(DTypeSig false "inventoryFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "inventoryFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "stdlib/inventory.json"))))
(DTypeSig false "errorsFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "errorsFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "reference/errors.md"))))
(DTypeSig false "markdownIn" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "markdownIn" ((PVar "at") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "display") (EVar "why")))) (arm (PCon "Ok" (PVar "names")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EVar "filter") (ELam ((PVar "n")) (EBinOp "&&" (EApp (EApp (EVar "Str.endsWith") (ELit (LString ".md"))) (EVar "n")) (EBinOp "/=" (EVar "n") (ELit (LString "OUTLINE.md"))))))) (EVar "sort")) (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))) (EVar "Ok")))))
(DTypeSig false "load" (TyFun (TyCon "Layout") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "load" ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EFieldAccess (EVar "at") "release"))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "releaseOf") (EVar "at")) (EVar "release"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "version") (PVar "build")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")))) (ELam ((PVar "inventory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")))) (EApp (EVar "readInventory") (EVar "inventory")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "texts") (EVar "at")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "stdlib/"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".md"))))) (EApp (EVar "modulesOf") (EVar "rows"))))) (ELam ((PVar "pages")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EApp (EVar "syntaxFile") (EVar "at")))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EFieldAccess (EVar "at") "codes"))) (ELam ((PVar "codes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "textIfThere") (EVar "at")) (EApp (EVar "errorsFile") (EVar "at")))) (ELam ((PVar "explanations")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markdownIn") (EVar "at")) (ELit (LString "guide")))) (ELam ((PVar "guides")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markdownIn") (EVar "at")) (ELit (LString "advanced")))) (ELam ((PVar "advanced")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "texts") (EVar "at")) (EBinOp "++" (EVar "guides") (EVar "advanced")))) (ELam ((PVar "chapters")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "forEach") (EApp (EVar "headed") (EVar "at"))) (EBinOp "::" (ETuple (EApp (EVar "syntaxFile") (EVar "at")) (EVar "syntax")) (EBinOp "++" (EVar "pages") (EVar "chapters"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "stdlibEntries") (EVar "at")) (EVar "rows")) (EVar "pages"))) (ELam ((PVar "library")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "syntaxFile") (EVar "at")))) (EApp (EApp (EVar "syntaxEntries") (EApp (EVar "syntaxFile") (EVar "at"))) (EVar "syntax")))) (ELam ((PVar "reference")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "codes"))) (EApp (EApp (EVar "codeEntries") (EFieldAccess (EVar "at") "codes")) (EVar "codes")))) (ELam ((PVar "registry")) (EApp (EVar "Ok") (ERecordCreate "Catalog" ((fa "edition" (EFieldAccess (EVar "at") "edition")) (fa "root" (EFieldAccess (EVar "at") "root")) (fa "version" (EVar "version")) (fa "build" (EVar "build")) (fa "digest" (EApp (EVar "digestOf") (EBinOp "++" (EListLit (EVar "release") (EVar "inventory") (EVar "syntax") (EVar "codes") (EVar "explanations")) (EApp (EApp (EVar "map") (EVar "snd")) (EBinOp "++" (EVar "pages") (EVar "chapters")))))) (fa "entries" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "library") (EVar "reference")) (EApp (EApp (EApp (EVar "explained") (EApp (EVar "errorsFile") (EVar "at"))) (EVar "explanations")) (EVar "registry"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "file") (PVar "chapter"))) (EApp (EApp (EVar "guideEntries") (EVar "file")) (EVar "chapter")))) (EVar "chapters"))) (EVar "uniqueIds")) (EApp (EVar "map") (EVar "withNewcomersWords"))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "newcomersWords" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newcomersWords" () (EListLit (ETuple (ELit (LString "core.each")) (EVar "loops")) (ETuple (ELit (LString "P-FOR-WHILE")) (EVar "loops")) (ETuple (ELit (LString "guide/03-functions#defining-a-function")) (EBinOp "::" (ELit (LString "recursion")) (EVar "loops"))) (ETuple (ELit (LString "guide/02-expressions#everything-is-an-expression")) (EListLit (ELit (LString "if")) (ELit (LString "else")) (ELit (LString "if else")) (ELit (LString "if statement")) (ELit (LString "conditional")) (ELit (LString "ternary")))) (ETuple (ELit (LString "guide/02-expressions#mutable-state-goes-in-a-ref")) (EListLit (ELit (LString "mutable")) (ELit (LString "mutable variable")) (ELit (LString "variable")) (ELit (LString "var"))))))
(DTypeSig false "loops" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loops" () (EListLit (ELit (LString "loop")) (ELit (LString "for")) (ELit (LString "for loop")) (ELit (LString "foreach")) (ELit (LString "while")) (ELit (LString "while loop"))))
(DTypeSig false "withNewcomersWords" (TyFun (TyCon "DocEntry") (TyCon "DocEntry")))
(DFunDef false "withNewcomersWords" ((PVar "e")) (EMatch (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "e") "id")) (EVar "newcomersWords")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "words")) () (ERecordUpdate (EVar "e") ((fa "aliases" (EBinOp "++" (EFieldAccess (EVar "e") "aliases") (EVar "words"))))))))
(DTypeSig false "text" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "text" ((PVar "at") (PVar "file")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "it cannot be read (")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "why")))) (ELit (LString ")")))))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file")))))
(DTypeSig false "textIfThere" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "textIfThere" ((PVar "at") (PVar "file")) (EIf (EBinOp "==" (EApp (EVar "isFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "text") (EVar "at")) (EVar "file")) (EApp (EVar "Ok") (ELit (LString "")))))
(DTypeSig false "texts" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "texts" ((PVar "at") (PVar "files")) (EApp (EApp (EVar "traverse") (ELam ((PVar "file")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EVar "file") (EVar "t")))) (EApp (EApp (EVar "text") (EVar "at")) (EVar "file"))))) (EVar "files")))
(DTypeSig false "headed" (TyFun (TyCon "Layout") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "headed" ((PVar "at") (PTuple (PVar "file") (PVar "content"))) (EIf (EApp (EVar "isEmpty") (EApp (EVar "sectionsOf") (EVar "content"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (ELit (LString "it has no headings")))) (EApp (EVar "Ok") (ELit LUnit))))
(DTypeSig false "inFile" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "inFile" ((PVar "at") (PVar "file") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig false "digestOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "digestOf" ((PVar "parts")) (EApp (EApp (EVar "Str.take") (ELit (LInt 16))) (EApp (EVar "Hex.encode") (EApp (EVar "Sha256.digest") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EVar "parts")))))))
(DTypeSig false "releaseOf" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "releaseOf" ((PVar "at") (PVar "content")) (ELetGroup ((lgb "unversioned" (clause () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "release")) (ELit (LString "it states no version"))))))) (EMatch (EFieldAccess (EVar "at") "edition") (arm (PCon "Checkout") () (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "groups"))) (EApp (EApp (EVar "Regex.find") (EVar "versionRe")) (EVar "content"))) (arm (PCon "Some" (PList (PCon "Some" (PVar "version")))) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "version") "text") (EVar "None")))) (arm PWild () (EVar "unversioned")))) (arm (PCon "Release") () (EMatch (EApp (EVar "parse") (EVar "content")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "release")) (EVar "why")))) (arm (PCon "Ok" (PVar "release")) () (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "version"))) (EVar "release"))) (EVar "asString")) (arm (PCon "Some" (PVar "version")) () (EApp (EVar "Ok") (ETuple (EVar "version") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "build"))) (EVar "release"))) (EVar "asString"))))) (arm (PCon "None") () (EVar "unversioned")))))))))
(DTypeSig false "versionRe" (TyCon "Regex"))
(DFunDef false "versionRe" () (EApp (EVar "compileOrPanic") (ELit (LString "medakaVersion = \"([^\"]+)\""))))
(DTypeSig false "uniqueIds" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "uniqueIds" ((PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "M.getOr") (ELit (LInt 0))) (EFieldAccess (EVar "e") "id")) (EVar "seen"))) (DoLet false false (PVar "named") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "e") (ERecordUpdate (EVar "e") ((fa "id" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "id"))) (ELit (LString "~"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))))) (DoExpr (EBinOp "::" (EVar "named") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "e") "id")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "M.empty")) (EVar "entries"))))
(DData Private "Row" () ((variant "Row" (ConNamed (field "name" (TyCon "String")) (field "kind" (TyCon "DocKind")) (field "module_" (TyCon "String")) (field "parent" (TyApp (TyCon "Option") (TyCon "String"))) (field "signature" (TyCon "String")) (field "call" (TyApp (TyCon "Option") (TyCon "String"))) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "aliases" (TyApp (TyCon "List") (TyCon "String"))) (field "anchor" (TyCon "String"))))) ())
(DTypeSig false "readInventory" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Row")))))
(DFunDef false "readInventory" ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "content"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "it is not an array"))) (EApp (EVar "asArray") (EVar "value")))) (ELam ((PVar "rows")) (EIf (EApp (EVar "isEmpty") (EVar "rows")) (EApp (EVar "Err") (ELit (LString "it lists nothing"))) (EApp (EApp (EVar "traverse") (EVar "readRow")) (EApp (EVar "toList") (EVar "rows")))))))))
(DTypeSig false "readRow" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Row"))))
(DFunDef false "readRow" ((PVar "j")) (EBlock (DoLet false true (PVar "field") (ELam ((PVar "key")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))) (DoLet false true (PVar "need") (ELam ((PVar "key")) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (ELit (LString "an entry has no `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`: it was generated by an older `medaka doc`; run `medaka doc --out docs/stdlib stdlib/*.mdk stdlib/*/*.mdk` with this checkout's compiler")))) (EApp (EVar "field") (EVar "key"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "kind")))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stdlibKind") (EVar "kind"))) (ELam ((PVar "entryKind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "name")))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "module")))) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "signature")))) (ELam ((PVar "signature")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "anchor")))) (ELam ((PVar "anchor")) (EApp (EVar "Ok") (ERecordCreate "Row" ((fa "name" (EVar "name")) (fa "kind" (EVar "entryKind")) (fa "module_" (EVar "moduleName")) (fa "parent" (EApp (EVar "field") (ELit (LString "parent")))) (fa "signature" (EVar "signature")) (fa "call" (EApp (EVar "field") (ELit (LString "call")))) (fa "summary" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "field") (ELit (LString "summary"))))) (fa "doc" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "field") (ELit (LString "doc"))))) (fa "aliases" (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "aliases"))) (EVar "j"))) (EVar "asArray")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "filterMap") (EVar "asString")) (EApp (EVar "toList") (EVar "names")))) (arm (PCon "None") () (EListLit)))) (fa "anchor" (EVar "anchor"))))))))))))))))))))
(DTypeSig false "stdlibKind" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocKind"))))
(DFunDef false "stdlibKind" ((PVar "word")) (EBlock (DoLet false false (PVar "kinds") (EListLit (EVar "StdlibValue") (EVar "StdlibMethod") (EVar "StdlibType") (EVar "StdlibInterface") (EVar "StdlibInstance"))) (DoExpr (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` is not a kind of library entry")))) (EApp (EApp (EVar "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindLabel") (EVar "k")) (EVar "word")))) (EVar "kinds"))))))
(DTypeSig false "modulesOf" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "modulesOf" ((PVar "rows")) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "module_"))) (EVar "rows")))))
(DTypeSig false "stdlibEntries" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry")))))))
(DFunDef false "stdlibEntries" ((PVar "at") (PVar "rows") (PVar "pages")) (EBlock (DoLet false false (PVar "sections") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "page"))) (ETuple (EApp (EVar "stem") (EVar "file")) (ETuple (EVar "file") (EApp (EVar "sectionsOf") (EVar "page")))))) (EVar "pages"))) (DoLet false false (PVar "places") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PTuple (PVar "file") (PVar "s")))) (ETuple (EVar "m") (ETuple (EVar "file") (EApp (EVar "linesOf") (EVar "s")))))) (EVar "sections")))) (DoLet false false (PVar "docs") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (ETuple (EFieldAccess (EVar "r") "module_") (EFieldAccess (EVar "r") "name")) (EFieldAccess (EVar "r") "doc")))) (EVar "rows")))) (DoLet false false (PVar "modules") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "name") (PTuple (PVar "file") (PVar "s")))) (EApp (EApp (EApp (EVar "moduleEntry") (EVar "name")) (EVar "file")) (EVar "s")))) (EVar "sections"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "r") "kind") (EVar "StdlibInstance")) (EBinOp "/=" (EFieldAccess (EVar "r") "doc") (ELit (LString "")))))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "modules") (EVar "$sec$s")))) (EApp (EApp (EVar "traverse") (EApp (EApp (EApp (EVar "stdlibEntry") (EVar "at")) (EVar "places")) (EVar "docs"))) (EVar "shown"))))))
(DTypeSig false "moduleEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "moduleEntry" (PWild PWild (PList)) (EListLit))
(DFunDef false "moduleEntry" ((PVar "name") (PVar "file") (PCons (PVar "intro") PWild)) (EListLit (ERecordCreate "DocEntry" ((fa "id" (EBinOp "++" (EBinOp "++" (ELit (LString "module/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "kind" (EVar "StdlibModule")) (fa "name" (EVar "name")) (fa "module_" (EApp (EVar "Some") (EVar "name"))) (fa "parent" (EVar "None")) (fa "signature" (EVar "None")) (fa "summary" (EApp (EVar "firstSentence") (EApp (EVar "textOf") (EFieldAccess (EVar "intro") "lines")))) (fa "body" (EApp (EVar "textOf") (EFieldAccess (EVar "intro") "lines"))) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "intro") "anchor")) (fa "line" (EFieldAccess (EVar "intro") "line"))))))
(DTypeSig false "stdlibEntry" (TyFun (TyCon "Layout") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")) (TyFun (TyCon "Row") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocEntry")))))))
(DFunDef false "stdlibEntry" ((PVar "at") (PVar "places") (PVar "docs") (PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at"))) (EBinOp "++" (EBinOp "++" (ELit (LString "its module `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "` has no page"))))) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "module_")) (EVar "places")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "file") (PVar "lines")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it has no heading `#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "anchor"))) (ELit (LString "`, where the inventory puts `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "name"))) (ELit (LString "`"))))) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "anchor")) (EVar "lines")))) (ELam ((PVar "line")) (EApp (EVar "Ok") (ERecordCreate "DocEntry" ((fa "id" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "name"))) (ELit (LString "")))) (fa "kind" (EFieldAccess (EVar "row") "kind")) (fa "name" (EFieldAccess (EVar "row") "name")) (fa "module_" (EApp (EVar "Some") (EFieldAccess (EVar "row") "module_"))) (fa "parent" (EFieldAccess (EVar "row") "parent")) (fa "signature" (EApp (EVar "Some") (EFieldAccess (EVar "row") "signature"))) (fa "summary" (EIf (EApp (EVar "isWholeCode") (EFieldAccess (EVar "row") "summary")) (EFieldAccess (EVar "row") "summary") (EApp (EVar "firstSentence") (EFieldAccess (EVar "row") "doc")))) (fa "body" (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EListLit (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "call")) (EBinOp "++" (EBinOp "++" (ELit (LString "Called as `")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString "`."))))) (EFieldAccess (EVar "row") "call"))) (EFieldAccess (EVar "row") "doc") (EMatch (EFieldAccess (EVar "row") "parent") (arm (PCon "Some" (PVar "interface_")) () (EApp (EApp (EApp (EVar "M.getOr") (ELit (LString ""))) (ETuple (EFieldAccess (EVar "row") "module_") (EVar "interface_"))) (EVar "docs"))) (arm (PCon "None") () (ELit (LString "")))))))) (fa "aliases" (EFieldAccess (EVar "row") "aliases")) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "row") "anchor")) (fa "line" (EVar "line"))))))))))))
(DTypeSig false "linesOf" (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "linesOf" ((PVar "sections")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "anchor") (EFieldAccess (EVar "s") "line")))) (EVar "sections"))))
(DData Public "Section" () ((variant "Section" (ConNamed (field "title" (TyCon "String")) (field "level" (TyCon "Int")) (field "anchor" (TyCon "String")) (field "line" (TyCon "Int")) (field "lines" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))) ())
(DImpl true "Eq" ((TyCon "Section")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Section" ((rf "title" (PVar "$der$a0")) (rf "level" (PVar "$der$a1")) (rf "anchor" (PVar "$der$a2")) (rf "line" (PVar "$der$a3")) (rf "lines" (PVar "$der$a4"))) false) (PRec "Section" ((rf "title" (PVar "$der$b0")) (rf "level" (PVar "$der$b1")) (rf "anchor" (PVar "$der$b2")) (rf "line" (PVar "$der$b3")) (rf "lines" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Section")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Section" ((rf "title" (PVar "$der$a0")) (rf "level" (PVar "$der$a1")) (rf "anchor" (PVar "$der$a2")) (rf "line" (PVar "$der$a3")) (rf "lines" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Section {")) (ELit (LString " title = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", level = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", anchor = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", lines = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig false "sectionsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Section"))))
(DFunDef false "sectionsOf" ((PVar "content")) (EBlock (DoLet false false (PVar "numbered") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "line"))) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "line")))) (EApp (EVar "indexed") (EApp (EVar "Str.lines") (EVar "content"))))) (DoExpr (EApp (EVar "anchored") (EApp (EVar "splitSections") (EApp (EVar "outsideFences") (EVar "numbered")))))))
(DData Private "Line" () ((variant "Line" (ConNamed (field "number" (TyCon "Int")) (field "text" (TyCon "String")) (field "outside" (TyCon "Bool"))))) ())
(DTypeSig false "outsideFences" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Line"))))
(DFunDef false "outsideFences" ((PVar "numbered")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "fence") (PCons (PTuple (PVar "n") (PVar "line")) (PVar "rest"))) (EMatch (ETuple (EVar "fence") (EApp (EVar "fenceOf") (EVar "line"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "mark"))) () (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "mark"))) (EVar "rest")))) (arm (PTuple (PCon "Some" (PVar "opening")) (PCon "Some" (PVar "mark"))) ((GBool (EBinOp "==" (EVar "mark") (EVar "opening")))) (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rest")))) (arm (PTuple (PCon "Some" PWild) PWild) () (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EVar "fence")) (EVar "rest")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBinOp "::" (ERecordCreate "Line" ((fa "number" (EVar "n")) (fa "text" (EVar "line")) (fa "outside" (EVar "True")))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "numbered"))))
(DTypeSig false "fenced" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Line"))))
(DFunDef false "fenced" ((PVar "n") (PVar "line")) (ERecordCreate "Line" ((fa "number" (EVar "n")) (fa "text" (EVar "line")) (fa "outside" (EVar "False")))))
(DTypeSig false "fenceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fenceOf" ((PVar "line")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "Str.trimLeft") (EVar "line"))) (DoExpr (EApp (EApp (EVar "find") (ELam ((PVar "mark")) (EApp (EApp (EVar "Str.startsWith") (EVar "mark")) (EVar "start")))) (EListLit (ELit (LString "```")) (ELit (LString "~~~")))))))
(DTypeSig false "splitSections" (TyFun (TyApp (TyCon "List") (TyCon "Line")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Line"))))))
(DFunDef false "splitSections" ((PVar "lines")) (EBlock (DoLet false false (PVar "under") (EApp (EVar "span") (ELam ((PVar "l")) (EApp (EVar "isNone") (EApp (EVar "headingOf") (EVar "l")))))) (DoExpr (EMatch (EApp (EVar "snd") (EApp (EVar "under") (EVar "lines"))) (arm (PList) () (EListLit)) (arm (PCons (PVar "heading") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "own") (PVar "others")) (EApp (EVar "under") (EVar "rest"))) (DoExpr (EMatch (EApp (EVar "headingOf") (EVar "heading")) (arm (PCon "Some" (PTuple (PVar "level") (PVar "title"))) () (EBinOp "::" (ETuple (EVar "level") (EVar "title") (EBinOp "::" (EVariantUpdate "Line" (EVar "heading") ((fa "text" (EVar "title")))) (EVar "own"))) (EApp (EVar "splitSections") (EVar "others")))) (arm (PCon "None") () (EListLit))))))))))
(DTypeSig false "headingOf" (TyFun (TyCon "Line") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "headingOf" ((PVar "l")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "Str.length") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "#"))))) (EFieldAccess (EVar "l") "text")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "l") "outside") (EBinOp ">=" (EVar "marks") (ELit (LInt 1)))) (EBinOp "<=" (EVar "marks") (ELit (LInt 6)))) (EApp (EApp (EVar "Str.startsWith") (ELit (LString " "))) (EApp (EApp (EVar "Str.drop") (EVar "marks")) (EFieldAccess (EVar "l") "text")))) (EApp (EVar "Some") (ETuple (EVar "marks") (EApp (EVar "Str.trim") (EApp (EApp (EVar "Str.drop") (EVar "marks")) (EFieldAccess (EVar "l") "text"))))) (EVar "None")))))
(DTypeSig false "anchored" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Line")))) (TyApp (TyCon "List") (TyCon "Section"))))
(DFunDef false "anchored" ((PVar "headings")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "level") (PVar "title") (PVar "lines")) (PVar "rest"))) (EBlock (DoLet false false (PVar "slug") (EApp (EVar "slugOf") (EVar "title"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "M.getOr") (ELit (LInt 0))) (EVar "slug")) (EVar "seen"))) (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (ELam ((PVar "l")) (EFieldAccess (EVar "l") "number"))) (EApp (EVar "head") (EVar "lines")))) (DoExpr (EBinOp "::" (ERecordCreate "Section" ((fa "title" (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "title"))) (fa "level" (EVar "level")) (fa "anchor" (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "slug") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "slug"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (fa "line" (EVar "line")) (fa "lines" (EApp (EApp (EVar "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "number") (EFieldAccess (EVar "l") "text")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "lines")))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "slug")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "M.empty")) (EVar "headings"))))
(DTypeSig false "slugOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slugOf" ((PVar "title")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "Str.toLower") (EVar "title")) (EVar "Str.chars")) (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "charIsAlpha") (EVar "c"))) (EApp (EVar "Char.isDigit") (EVar "c")))))) (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar " "))) (ELit (LChar "-")) (EVar "c"))))) (EVar "Str.fromChars")))
(DTypeSig false "textOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String")))
(DFunDef false "textOf" ((PVar "lines")) (EApp (EVar "Str.trim") (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "lines")))))
(DTypeSig false "isTableLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isTableLine" ((PTuple PWild (PVar "line"))) (EApp (EApp (EVar "Str.startsWith") (ELit (LString "|"))) (EVar "line")))
(DTypeSig false "tableRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tableRows" ((PVar "lines")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "lines") (EApp (EVar "filter") (EVar "isTableLine"))) (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "line"))) (ETuple (EVar "n") (EApp (EVar "cellsOf") (EVar "line")))))) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "cells"))) (EApp (EVar "not") (EApp (EApp (EVar "all") (EApp (EVar "Str.all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "c") (ELit (LChar ":"))))))) (EVar "cells")))))))
(DTypeSig false "cellsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cellsOf" ((PVar "line")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\\|"))) (ELit (LString "\0"))) (EApp (EVar "Str.trim") (EVar "line")))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "Str.split") (ELit (LString "|"))) (EApp (EVar "cutEnds") (EVar "inner"))) (EApp (EVar "map") (ELam ((PVar "cell")) (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\0"))) (ELit (LString "|"))) (EVar "cell")))))))))
(DTypeSig false "cutEnds" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cutEnds" ((PVar "row")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "optionOr") (EVar "row")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "|"))) (EVar "row")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "opened")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "|"))) (EVar "opened"))))))
(DTypeSig false "firstSentence" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSentence" ((PVar "body")) (EBlock (DoLet false false (PVar "prose") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "Str.lines") (EVar "body")) (EApp (EVar "map") (ELam ((PVar "line")) (ETuple (ELit (LInt 0)) (EVar "line"))))) (EVar "outsideFences")) (EApp (EVar "map") (ELam ((PVar "l")) (EIf (EBinOp "&&" (EFieldAccess (EVar "l") "outside") (EApp (EVar "not") (EApp (EVar "isTableLine") (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "l") "text"))))) (EFieldAccess (EVar "l") "text") (ELit (LString "")))))) (EApp (EVar "dropWhile") (ELam ((PVar "line")) (EBinOp "==" (EApp (EVar "Str.trim") (EVar "line")) (ELit (LString "")))))) (EApp (EVar "takeWhile") (ELam ((PVar "line")) (EBinOp "/=" (EApp (EVar "Str.trim") (EVar "line")) (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString " "))))) (DoLet false true (PVar "isEnd") (ELam ((PVar "end")) (EApp (EVar "isWholeCode") (EApp (EApp (EVar "Str.take") (EFieldAccess (EVar "end") "start")) (EVar "prose"))))) (DoExpr (EMatch (EApp (EApp (EVar "find") (EVar "isEnd")) (EApp (EApp (EVar "Regex.findAll") (EVar "sentenceEnd")) (EVar "prose"))) (arm (PCon "Some" (PVar "end")) () (EApp (EApp (EVar "Str.take") (EBinOp "+" (EFieldAccess (EVar "end") "start") (ELit (LInt 1)))) (EVar "prose"))) (arm (PCon "None") () (EVar "prose"))))))
(DTypeSig false "isWholeCode" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWholeCode" ((PVar "text")) (EApp (EVar "isEven") (EApp (EApp (EVar "Str.countOccurrences") (ELit (LString "`"))) (EVar "text"))))
(DTypeSig false "sentenceEnd" (TyCon "Regex"))
(DFunDef false "sentenceEnd" () (EApp (EVar "compileOrPanic") (ELit (LString "\\.(\\s|$)"))))
(DTypeSig false "sectionEntry" (TyFun (TyCon "DocKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "sectionEntry" ((PVar "kind") (PVar "id") (PVar "file") (PVar "parent") (PVar "s") (PVar "body")) (ERecordCreate "DocEntry" ((fa "id" (EVar "id")) (fa "kind" (EVar "kind")) (fa "name" (EFieldAccess (EVar "s") "title")) (fa "module_" (EVar "None")) (fa "parent" (EApp (EVar "Some") (EVar "parent"))) (fa "signature" (EVar "None")) (fa "summary" (EApp (EVar "firstSentence") (EVar "body"))) (fa "body" (EVar "body")) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "s") "anchor")) (fa "line" (EFieldAccess (EVar "s") "line")))))
(DTypeSig false "rowEntry" (TyFun (TyCon "DocKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DocEntry")))))))))
(DFunDef false "rowEntry" ((PVar "kind") (PVar "id") (PVar "file") (PVar "s") (PVar "line") (PVar "name") (PVar "body")) (ERecordCreate "DocEntry" ((fa "id" (EVar "id")) (fa "kind" (EVar "kind")) (fa "name" (EVar "name")) (fa "module_" (EVar "None")) (fa "parent" (EApp (EVar "Some") (EFieldAccess (EVar "s") "title"))) (fa "signature" (EVar "None")) (fa "summary" (EVar "body")) (fa "body" (EVar "body")) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "s") "anchor")) (fa "line" (EVar "line")))))
(DTypeSig false "syntaxEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "syntaxEntries" ((PVar "file") (PVar "content")) (ELetGroup ((lgb "syntaxSection" (clause ((PVar "s")) (EIf (EApp (EApp (EVar "Str.startsWith") (ELit (LString "Removed"))) (EFieldAccess (EVar "s") "title")) (EBinOp "::" (EApp (EApp (EVar "entryFor") (EVar "s")) (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isTableLine"))) (EFieldAccess (EVar "s") "lines"))) (EApp (EApp (EVar "filterMap") (EApp (EVar "removedForm") (EVar "s"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "tableRows") (EFieldAccess (EVar "s") "lines"))))) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EVar "entryFor") (EVar "s")) (EFieldAccess (EVar "s") "lines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "entryFor" (clause ((PVar "s") (PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sectionEntry") (EVar "SyntaxSection")) (EBinOp "++" (EBinOp "++" (ELit (LString "syntax/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "anchor"))) (ELit (LString "")))) (EVar "file")) (ELit (LString "Syntax"))) (EVar "s")) (EApp (EVar "textOf") (EVar "lines"))))) (lgb "removedForm" (clause ((PVar "s") (PTuple (PVar "n") (PVar "cells"))) (EMatch (EVar "cells") (arm (PList (PVar "form") (PVar "instead")) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "form"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "RemovedSyntax")) (EBinOp "++" (EBinOp "++" (ELit (LString "removed/")) (EApp (EVar "$core.display") (EApp (EVar "slugOf") (EVar "name")))) (ELit (LString "")))) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "Removed from the language. Write instead: ")) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString "")))))))) (arm PWild () (EVar "None")))))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "flatMap") (EVar "syntaxSection")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "sectionsOf") (EVar "content"))))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "RemovedSyntax")))) (EVar "entries")) (EApp (EVar "Ok") (EVar "entries")) (EApp (EVar "Err") (ELit (LString "it has no table of removed forms"))))))))
(DTypeSig false "guideEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "guideEntries" ((PVar "file") (PVar "content")) (EBlock (DoLet false false (PVar "sections") (EApp (EVar "sectionsOf") (EVar "content"))) (DoLet false false (PVar "chapter") (EApp (EApp (EApp (EVar "option") (EApp (EVar "stem") (EVar "file"))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "title"))) (EApp (EVar "head") (EVar "sections")))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "guideSection") (EVar "file")) (EVar "chapter"))) (EVar "sections")))))
(DTypeSig false "guideSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "guideSection" ((PVar "file") (PVar "chapter") (PVar "s")) (EBlock (DoLet false true (PVar "entryFor") (ELam ((PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sectionEntry") (EVar "GuideSection")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "guide/")) (EApp (EVar "$core.display") (EApp (EVar "stem") (EVar "file")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "anchor"))) (ELit (LString "")))) (EVar "file")) (EVar "chapter")) (EVar "s")) (EApp (EVar "textOf") (EVar "lines"))))) (DoLet false true (PVar "idiom") (ELam ((PTuple (PVar "n") (PVar "cells"))) (EMatch (EVar "cells") (arm (PList (PVar "foreign") PWild (PVar "medaka")) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "foreign"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "Idiom")) (EBinOp "++" (EBinOp "++" (ELit (LString "idiom/")) (EApp (EVar "$core.display") (EApp (EVar "slugOf") (EVar "name")))) (ELit (LString "")))) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "In Medaka: ")) (EApp (EVar "$core.display") (EVar "medaka"))) (ELit (LString "")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EMatch (EApp (EVar "tableRows") (EFieldAccess (EVar "s") "lines")) (arm (PCons (PTuple PWild (PCons (PLit (LString "Python or shell")) PWild)) (PVar "rows")) () (EBinOp "::" (EApp (EVar "entryFor") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isTableLine"))) (EFieldAccess (EVar "s") "lines"))) (EApp (EApp (EVar "filterMap") (EVar "idiom")) (EVar "rows")))) (arm PWild () (EListLit (EApp (EVar "entryFor") (EFieldAccess (EVar "s") "lines"))))))))
(DTypeSig false "codeEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "codeEntries" ((PVar "file") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "it has no registry of diagnostic codes"))) (EApp (EApp (EVar "find") (ELam ((PVar "s")) (EApp (EApp (EVar "any") (EApp (EVar "isMark") (ELit (LString "begin")))) (EFieldAccess (EVar "s") "lines")))) (EApp (EVar "sectionsOf") (EVar "content"))))) (ELam ((PVar "s")) (ELet false (PVar "marked") (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "s") "lines") (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "not") (EApp (EVar "isMark") (ELit (LString "begin")))))) (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EApp (EVar "isMark") (ELit (LString "end")))))) (EMatch (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "tableRows") (EVar "marked"))) (arm PWild ((GBool (EApp (EVar "not") (EApp (EApp (EVar "any") (EApp (EVar "isMark") (ELit (LString "end")))) (EFieldAccess (EVar "s") "lines"))))) (EApp (EVar "Err") (ELit (LString "its registry of diagnostic codes is cut off")))) (arm (PList) () (EApp (EVar "Err") (ELit (LString "its registry of diagnostic codes is empty")))) (arm (PVar "rows") () (EApp (EApp (EVar "traverse") (ELam ((PTuple (PVar "n") (PVar "cells"))) (EApp (EApp (EApp (EApp (EVar "codeEntry") (EVar "file")) (EVar "s")) (EVar "n")) (EVar "cells")))) (EVar "rows"))))))))
(DTypeSig false "explained" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "explained" ((PVar "file") (PVar "content") (PVar "entries")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "M.fromList") (EApp (EVar "codeSections") (EApp (EVar "sectionsOf") (EVar "content"))))) (DoLet false true (PVar "explain") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "e") "name")) (EVar "places")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PTuple (PVar "anchor") (PVar "line") (PVar "body"))) () (ERecordUpdate (EVar "e") ((fa "body" (EVar "body")) (fa "file" (EVar "file")) (fa "anchor" (EVar "anchor")) (fa "line" (EVar "line")))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "explain")) (EVar "entries")))))
(DTypeSig false "codeSections" (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "codeSections" ((PVar "sections")) (EMatch (EApp (EApp (EVar "dropWhile") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "level") (ELit (LInt 3))))) (EVar "sections")) (arm (PList) () (EListLit)) (arm (PCons (PVar "s") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "under") (PVar "others")) (EApp (EApp (EVar "span") (ELam ((PVar "t")) (EBinOp ">" (EFieldAccess (EVar "t") "level") (ELit (LInt 3))))) (EVar "rest"))) (DoLet false false (PVar "parts") (EBinOp "::" (EApp (EVar "textOf") (EFieldAccess (EVar "s") "lines")) (EApp (EApp (EVar "map") (EVar "sectionText")) (EVar "under")))) (DoExpr (EBinOp "::" (ETuple (EFieldAccess (EVar "s") "title") (ETuple (EFieldAccess (EVar "s") "anchor") (EFieldAccess (EVar "s") "line") (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "parts"))))) (EApp (EVar "codeSections") (EVar "others"))))))))
(DTypeSig false "sectionText" (TyFun (TyCon "Section") (TyCon "String")))
(DFunDef false "sectionText" ((PVar "s")) (EApp (EVar "Str.trim") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.repeat") (EFieldAccess (EVar "s") "level")) (ELit (LString "#"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "title"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EApp (EVar "textOf") (EFieldAccess (EVar "s") "lines")))) (ELit (LString "")))))
(DTypeSig false "isMark" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isMark" ((PVar "word") (PTuple PWild (PVar "line"))) (EBinOp "==" (EApp (EVar "Str.trim") (EVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "<!-- registry:")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " -->")))))
(DTypeSig false "codeEntry" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocEntry")))))))
(DFunDef false "codeEntry" ((PVar "file") (PVar "s") (PVar "n") (PList (PVar "cell") (PVar "status") (PVar "meaning"))) (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "cell"))) (DoLet false true (PVar "entry") (ELam ((PVar "note")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "DiagnosticCode")) (EVar "code")) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "meaning"))) (ELit (LString "")))))) (DoExpr (EMatch (EVar "status") (arm (PLit (LString "live")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString ""))))) (arm (PLit (LString "runtime")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reported by a running program: "))))) (arm (PLit (LString "host")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reported by the playground: "))))) (arm (PLit (LString "retired")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Retired, so this release never reports it: "))))) (arm (PLit (LString "reserved")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reserved, so this release never reports it: "))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " gives `"))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "` the unknown status `"))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString "`")))))))))
(DFunDef false "codeEntry" (PWild PWild (PVar "n") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " is not a code, its status and its meaning")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("crypto" "sha256_fast") "Sha256"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("fs") ((mem "isFile" false) (mem "listDir" false) (mem "readFile" false) (mem "stat" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("json") ((mem "Json" false) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "dropWhile" false) (mem "head" false) (mem "indexed" false) (mem "lookup" false) (mem "sort" false) (mem "span" false) (mem "takeWhile" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("path") ((mem "join" false) (mem "stem" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false))))
(DUse false (UseAlias ("regex") "Regex"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "DocKind" () ((variant "StdlibValue" (ConPos)) (variant "StdlibMethod" (ConPos)) (variant "StdlibType" (ConPos)) (variant "StdlibInterface" (ConPos)) (variant "StdlibInstance" (ConPos)) (variant "StdlibModule" (ConPos)) (variant "SyntaxSection" (ConPos)) (variant "RemovedSyntax" (ConPos)) (variant "DiagnosticCode" (ConPos)) (variant "Idiom" (ConPos)) (variant "GuideSection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DocKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibValue")) () (EVar "True")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibMethod")) () (EVar "True")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibType")) () (EVar "True")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInterface")) () (EVar "True")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInstance")) () (EVar "True")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibModule")) () (EVar "True")) (arm (PTuple (PCon "SyntaxSection") (PCon "SyntaxSection")) () (EVar "True")) (arm (PTuple (PCon "RemovedSyntax") (PCon "RemovedSyntax")) () (EVar "True")) (arm (PTuple (PCon "DiagnosticCode") (PCon "DiagnosticCode")) () (EVar "True")) (arm (PTuple (PCon "Idiom") (PCon "Idiom")) () (EVar "True")) (arm (PTuple (PCon "GuideSection") (PCon "GuideSection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "DocKind")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibValue")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibMethod")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibType")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibValue") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibMethod")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibType")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibMethod") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibType")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibInterface")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibType") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInterface")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibInstance")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInterface") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibInstance")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibInstance") (PCon "StdlibModule")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibInstance") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "StdlibModule") (PCon "StdlibModule")) () (EVar "Eq")) (arm (PTuple (PCon "StdlibModule") (PCon "SyntaxSection")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "StdlibModule") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "SyntaxSection") (PCon "SyntaxSection")) () (EVar "Eq")) (arm (PTuple (PCon "SyntaxSection") (PCon "RemovedSyntax")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "SyntaxSection") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "RemovedSyntax")) () (EVar "Eq")) (arm (PTuple (PCon "RemovedSyntax") (PCon "DiagnosticCode")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "RemovedSyntax") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "DiagnosticCode")) () (EVar "Eq")) (arm (PTuple (PCon "DiagnosticCode") (PCon "Idiom")) () (EVar "Lt")) (arm (PTuple (PCon "DiagnosticCode") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "DiagnosticCode")) () (EVar "Gt")) (arm (PTuple (PCon "Idiom") (PCon "Idiom")) () (EVar "Eq")) (arm (PTuple (PCon "Idiom") (PCon "GuideSection")) () (EVar "Lt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibValue")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibMethod")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibType")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibInterface")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibInstance")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "StdlibModule")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "SyntaxSection")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "RemovedSyntax")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "DiagnosticCode")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "Idiom")) () (EVar "Gt")) (arm (PTuple (PCon "GuideSection") (PCon "GuideSection")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "DocKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "StdlibValue") () (ELit (LString "StdlibValue"))) (arm (PCon "StdlibMethod") () (ELit (LString "StdlibMethod"))) (arm (PCon "StdlibType") () (ELit (LString "StdlibType"))) (arm (PCon "StdlibInterface") () (ELit (LString "StdlibInterface"))) (arm (PCon "StdlibInstance") () (ELit (LString "StdlibInstance"))) (arm (PCon "StdlibModule") () (ELit (LString "StdlibModule"))) (arm (PCon "SyntaxSection") () (ELit (LString "SyntaxSection"))) (arm (PCon "RemovedSyntax") () (ELit (LString "RemovedSyntax"))) (arm (PCon "DiagnosticCode") () (ELit (LString "DiagnosticCode"))) (arm (PCon "Idiom") () (ELit (LString "Idiom"))) (arm (PCon "GuideSection") () (ELit (LString "GuideSection")))))))
(DTypeSig true "kindLabel" (TyFun (TyCon "DocKind") (TyCon "String")))
(DFunDef false "kindLabel" ((PCon "StdlibValue")) (ELit (LString "value")))
(DFunDef false "kindLabel" ((PCon "StdlibMethod")) (ELit (LString "method")))
(DFunDef false "kindLabel" ((PCon "StdlibType")) (ELit (LString "type")))
(DFunDef false "kindLabel" ((PCon "StdlibInterface")) (ELit (LString "interface")))
(DFunDef false "kindLabel" ((PCon "StdlibInstance")) (ELit (LString "instance")))
(DFunDef false "kindLabel" ((PCon "StdlibModule")) (ELit (LString "module")))
(DFunDef false "kindLabel" ((PCon "SyntaxSection")) (ELit (LString "syntax")))
(DFunDef false "kindLabel" ((PCon "RemovedSyntax")) (ELit (LString "removed-syntax")))
(DFunDef false "kindLabel" ((PCon "DiagnosticCode")) (ELit (LString "diagnostic-code")))
(DFunDef false "kindLabel" ((PCon "Idiom")) (ELit (LString "idiom")))
(DFunDef false "kindLabel" ((PCon "GuideSection")) (ELit (LString "guide")))
(DData Public "DocEntry" () ((variant "DocEntry" (ConNamed (field "id" (TyCon "String")) (field "kind" (TyCon "DocKind")) (field "name" (TyCon "String")) (field "module_" (TyApp (TyCon "Option") (TyCon "String"))) (field "parent" (TyApp (TyCon "Option") (TyCon "String"))) (field "signature" (TyApp (TyCon "Option") (TyCon "String"))) (field "summary" (TyCon "String")) (field "body" (TyCon "String")) (field "aliases" (TyApp (TyCon "List") (TyCon "String"))) (field "file" (TyCon "String")) (field "anchor" (TyCon "String")) (field "line" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "DocEntry")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DocEntry" ((rf "id" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "name" (PVar "$der$a2")) (rf "module_" (PVar "$der$a3")) (rf "parent" (PVar "$der$a4")) (rf "signature" (PVar "$der$a5")) (rf "summary" (PVar "$der$a6")) (rf "body" (PVar "$der$a7")) (rf "aliases" (PVar "$der$a8")) (rf "file" (PVar "$der$a9")) (rf "anchor" (PVar "$der$a10")) (rf "line" (PVar "$der$a11"))) false) (PRec "DocEntry" ((rf "id" (PVar "$der$b0")) (rf "kind" (PVar "$der$b1")) (rf "name" (PVar "$der$b2")) (rf "module_" (PVar "$der$b3")) (rf "parent" (PVar "$der$b4")) (rf "signature" (PVar "$der$b5")) (rf "summary" (PVar "$der$b6")) (rf "body" (PVar "$der$b7")) (rf "aliases" (PVar "$der$b8")) (rf "file" (PVar "$der$b9")) (rf "anchor" (PVar "$der$b10")) (rf "line" (PVar "$der$b11"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a9")) (EVar "$der$b9"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a10")) (EVar "$der$b10"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a11")) (EVar "$der$b11"))))))))
(DImpl true "Debug" ((TyCon "DocEntry")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DocEntry" ((rf "id" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "name" (PVar "$der$a2")) (rf "module_" (PVar "$der$a3")) (rf "parent" (PVar "$der$a4")) (rf "signature" (PVar "$der$a5")) (rf "summary" (PVar "$der$a6")) (rf "body" (PVar "$der$a7")) (rf "aliases" (PVar "$der$a8")) (rf "file" (PVar "$der$a9")) (rf "anchor" (PVar "$der$a10")) (rf "line" (PVar "$der$a11"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DocEntry {")) (ELit (LString " id = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", name = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", module_ = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", parent = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", signature = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", summary = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", body = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", aliases = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString ", file = "))) (EApp (EVar "$core.debug") (EVar "$der$a9"))) (ELit (LString ", anchor = "))) (EApp (EVar "$core.debug") (EVar "$der$a10"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a11"))) (ELit (LString " }"))))))))
(DData Public "Edition" () ((variant "Release" (ConPos)) (variant "Checkout" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Edition")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Release") (PCon "Release")) () (EVar "True")) (arm (PTuple (PCon "Checkout") (PCon "Checkout")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Edition")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Release") () (ELit (LString "Release"))) (arm (PCon "Checkout") () (ELit (LString "Checkout")))))))
(DData Public "Catalog" () ((variant "Catalog" (ConNamed (field "edition" (TyCon "Edition")) (field "root" (TyCon "String")) (field "version" (TyCon "String")) (field "build" (TyApp (TyCon "Option") (TyCon "String"))) (field "digest" (TyCon "String")) (field "entries" (TyApp (TyCon "List") (TyCon "DocEntry")))))) ())
(DData Private "Layout" () ((variant "Layout" (ConNamed (field "edition" (TyCon "Edition")) (field "root" (TyCon "String")) (field "docs" (TyCon "String")) (field "codes" (TyCon "String")) (field "release" (TyCon "String"))))) ())
(DTypeSig false "installedLayout" (TyFun (TyCon "String") (TyCon "Layout")))
(DFunDef false "installedLayout" ((PVar "root")) (ERecordCreate "Layout" ((fa "edition" (EVar "Release")) (fa "root" (EVar "root")) (fa "docs" (ELit (LString ""))) (fa "codes" (ELit (LString "diagnostic-codes.md"))) (fa "release" (ELit (LString "release.json"))))))
(DTypeSig false "checkoutLayout" (TyFun (TyCon "String") (TyCon "Layout")))
(DFunDef false "checkoutLayout" ((PVar "root")) (ERecordCreate "Layout" ((fa "edition" (EVar "Checkout")) (fa "root" (EVar "root")) (fa "docs" (ELit (LString "docs/"))) (fa "codes" (ELit (LString "compiler/DIAGNOSTIC-CODES-DESIGN.md"))) (fa "release" (ELit (LString "compiler/driver/version.mdk"))))))
(DTypeSig true "loadInstalled" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "loadInstalled" ((PVar "root")) (EApp (EVar "load") (EApp (EVar "installedLayout") (EVar "root"))))
(DTypeSig true "loadCheckout" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "loadCheckout" ((PVar "root")) (EApp (EVar "load") (EApp (EVar "checkoutLayout") (EVar "root"))))
(DData Public "Stamp" () ((variant "Stamp" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Float")))))))) ())
(DImpl true "Eq" ((TyCon "Stamp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Stamp" (PVar "$der$a0")) (PCon "Stamp" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Stamp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Stamp" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Stamp ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "stampOf" (TyFun (TyCon "Edition") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "Stamp")))))
(DFunDef false "stampOf" ((PVar "edition") (PVar "root")) (EBlock (DoLet false false (PVar "at") (EMatch (EVar "edition") (arm (PCon "Release") () (EApp (EVar "installedLayout") (EVar "root"))) (arm (PCon "Checkout") () (EApp (EVar "checkoutLayout") (EVar "root"))))) (DoExpr (EApp (EVar "Stamp") (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (ETuple (EVar "file") (EApp (EVar "fileStamp") (EApp (EApp (EVar "join") (EVar "root")) (EVar "file")))))) (EBinOp "++" (EListLit (EFieldAccess (EVar "at") "codes") (EFieldAccess (EVar "at") "release") (EApp (EVar "syntaxFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")) (EApp (EVar "errorsFile") (EVar "at"))) (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "markdownIn") (EVar "at")))) (EListLit (ELit (LString "stdlib")) (ELit (LString "guide")) (ELit (LString "advanced"))))))))))
(DTypeSig false "fileStamp" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Float"))))))
(DFunDef false "fileStamp" ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "size") (EFieldAccess (EVar "s") "mtime")))) (EApp (EVar "toOption") (EApp (EVar "stat") (EVar "path")))))
(DTypeSig false "syntaxFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "syntaxFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "spec/SYNTAX.md"))))
(DTypeSig false "inventoryFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "inventoryFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "stdlib/inventory.json"))))
(DTypeSig false "errorsFile" (TyFun (TyCon "Layout") (TyCon "String")))
(DFunDef false "errorsFile" ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "reference/errors.md"))))
(DTypeSig false "markdownIn" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "markdownIn" ((PVar "at") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EMethodRef "display") (EVar "why")))) (arm (PCon "Ok" (PVar "names")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "names") (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EBinOp "&&" (EApp (EApp (EVar "Str.endsWith") (ELit (LString ".md"))) (EVar "n")) (EBinOp "/=" (EVar "n") (ELit (LString "OUTLINE.md"))))))) (EVar "sort")) (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))) (EVar "Ok")))))
(DTypeSig false "load" (TyFun (TyCon "Layout") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Catalog")))))
(DFunDef false "load" ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EFieldAccess (EVar "at") "release"))) (ELam ((PVar "release")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "releaseOf") (EVar "at")) (EVar "release"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "version") (PVar "build")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")))) (ELam ((PVar "inventory")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at")))) (EApp (EVar "readInventory") (EVar "inventory")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "texts") (EVar "at")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "at") "docs"))) (ELit (LString "stdlib/"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ".md"))))) (EApp (EVar "modulesOf") (EVar "rows"))))) (ELam ((PVar "pages")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EApp (EVar "syntaxFile") (EVar "at")))) (ELam ((PVar "syntax")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "text") (EVar "at")) (EFieldAccess (EVar "at") "codes"))) (ELam ((PVar "codes")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "textIfThere") (EVar "at")) (EApp (EVar "errorsFile") (EVar "at")))) (ELam ((PVar "explanations")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markdownIn") (EVar "at")) (ELit (LString "guide")))) (ELam ((PVar "guides")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "markdownIn") (EVar "at")) (ELit (LString "advanced")))) (ELam ((PVar "advanced")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "texts") (EVar "at")) (EBinOp "++" (EVar "guides") (EVar "advanced")))) (ELam ((PVar "chapters")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "forEach") (EApp (EVar "headed") (EVar "at"))) (EBinOp "::" (ETuple (EApp (EVar "syntaxFile") (EVar "at")) (EVar "syntax")) (EBinOp "++" (EVar "pages") (EVar "chapters"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "stdlibEntries") (EVar "at")) (EVar "rows")) (EVar "pages"))) (ELam ((PVar "library")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "syntaxFile") (EVar "at")))) (EApp (EApp (EVar "syntaxEntries") (EApp (EVar "syntaxFile") (EVar "at"))) (EVar "syntax")))) (ELam ((PVar "reference")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "codes"))) (EApp (EApp (EVar "codeEntries") (EFieldAccess (EVar "at") "codes")) (EVar "codes")))) (ELam ((PVar "registry")) (EApp (EVar "Ok") (ERecordCreate "Catalog" ((fa "edition" (EFieldAccess (EVar "at") "edition")) (fa "root" (EFieldAccess (EVar "at") "root")) (fa "version" (EVar "version")) (fa "build" (EVar "build")) (fa "digest" (EApp (EVar "digestOf") (EBinOp "++" (EListLit (EVar "release") (EVar "inventory") (EVar "syntax") (EVar "codes") (EVar "explanations")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EBinOp "++" (EVar "pages") (EVar "chapters")))))) (fa "entries" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "library") (EVar "reference")) (EApp (EApp (EApp (EVar "explained") (EApp (EVar "errorsFile") (EVar "at"))) (EVar "explanations")) (EVar "registry"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "file") (PVar "chapter"))) (EApp (EApp (EVar "guideEntries") (EVar "file")) (EVar "chapter")))) (EVar "chapters"))) (EVar "uniqueIds")) (EApp (EMethodRef "map") (EVar "withNewcomersWords"))))))))))))))))))))))))))))))))))))))))
(DTypeSig false "newcomersWords" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "newcomersWords" () (EListLit (ETuple (ELit (LString "core.each")) (EVar "loops")) (ETuple (ELit (LString "P-FOR-WHILE")) (EVar "loops")) (ETuple (ELit (LString "guide/03-functions#defining-a-function")) (EBinOp "::" (ELit (LString "recursion")) (EVar "loops"))) (ETuple (ELit (LString "guide/02-expressions#everything-is-an-expression")) (EListLit (ELit (LString "if")) (ELit (LString "else")) (ELit (LString "if else")) (ELit (LString "if statement")) (ELit (LString "conditional")) (ELit (LString "ternary")))) (ETuple (ELit (LString "guide/02-expressions#mutable-state-goes-in-a-ref")) (EListLit (ELit (LString "mutable")) (ELit (LString "mutable variable")) (ELit (LString "variable")) (ELit (LString "var"))))))
(DTypeSig false "loops" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loops" () (EListLit (ELit (LString "loop")) (ELit (LString "for")) (ELit (LString "for loop")) (ELit (LString "foreach")) (ELit (LString "while")) (ELit (LString "while loop"))))
(DTypeSig false "withNewcomersWords" (TyFun (TyCon "DocEntry") (TyCon "DocEntry")))
(DFunDef false "withNewcomersWords" ((PVar "e")) (EMatch (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "e") "id")) (EVar "newcomersWords")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "words")) () (ERecordUpdate (EVar "e") ((fa "aliases" (EBinOp "++" (EFieldAccess (EVar "e") "aliases") (EVar "words"))))))))
(DTypeSig false "text" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "text" ((PVar "at") (PVar "file")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "it cannot be read (")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "why")))) (ELit (LString ")")))))) (EApp (EVar "readFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file")))))
(DTypeSig false "textIfThere" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "textIfThere" ((PVar "at") (PVar "file")) (EIf (EBinOp "==" (EApp (EVar "isFile") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file"))) (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "text") (EVar "at")) (EVar "file")) (EApp (EVar "Ok") (ELit (LString "")))))
(DTypeSig false "texts" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "texts" ((PVar "at") (PVar "files")) (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "file")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EVar "file") (EVar "t")))) (EApp (EApp (EVar "text") (EVar "at")) (EVar "file"))))) (EVar "files")))
(DTypeSig false "headed" (TyFun (TyCon "Layout") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "headed" ((PVar "at") (PTuple (PVar "file") (PVar "content"))) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "sectionsOf") (EVar "content"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (ELit (LString "it has no headings")))) (EApp (EVar "Ok") (ELit LUnit))))
(DTypeSig false "inFile" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "inFile" ((PVar "at") (PVar "file") (PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (EFieldAccess (EVar "at") "root")) (EVar "file")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))
(DTypeSig false "digestOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "digestOf" ((PVar "parts")) (EApp (EApp (EVar "Str.take") (ELit (LInt 16))) (EApp (EVar "Hex.encode") (EApp (EVar "Sha256.digest") (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EVar "parts")))))))
(DTypeSig false "releaseOf" (TyFun (TyCon "Layout") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "releaseOf" ((PVar "at") (PVar "content")) (ELetGroup ((lgb "unversioned" (clause () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "release")) (ELit (LString "it states no version"))))))) (EMatch (EFieldAccess (EVar "at") "edition") (arm (PCon "Checkout") () (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "groups"))) (EApp (EApp (EVar "Regex.find") (EVar "versionRe")) (EVar "content"))) (arm (PCon "Some" (PList (PCon "Some" (PVar "version")))) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "version") "text") (EVar "None")))) (arm PWild () (EVar "unversioned")))) (arm (PCon "Release") () (EMatch (EApp (EVar "parse") (EVar "content")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EFieldAccess (EVar "at") "release")) (EVar "why")))) (arm (PCon "Ok" (PVar "release")) () (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "version"))) (EVar "release"))) (EVar "asString")) (arm (PCon "Some" (PVar "version")) () (EApp (EVar "Ok") (ETuple (EVar "version") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "build"))) (EVar "release"))) (EVar "asString"))))) (arm (PCon "None") () (EVar "unversioned")))))))))
(DTypeSig false "versionRe" (TyCon "Regex"))
(DFunDef false "versionRe" () (EApp (EVar "compileOrPanic") (ELit (LString "medakaVersion = \"([^\"]+)\""))))
(DTypeSig false "uniqueIds" (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))
(DFunDef false "uniqueIds" ((PVar "entries")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "e") (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "M.getOr") (ELit (LInt 0))) (EFieldAccess (EVar "e") "id")) (EVar "seen"))) (DoLet false false (PVar "named") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "e") (ERecordUpdate (EVar "e") ((fa "id" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "id"))) (ELit (LString "~"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))))) (DoExpr (EBinOp "::" (EVar "named") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "e") "id")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "M.empty")) (EVar "entries"))))
(DData Private "Row" () ((variant "Row" (ConNamed (field "name" (TyCon "String")) (field "kind" (TyCon "DocKind")) (field "module_" (TyCon "String")) (field "parent" (TyApp (TyCon "Option") (TyCon "String"))) (field "signature" (TyCon "String")) (field "call" (TyApp (TyCon "Option") (TyCon "String"))) (field "summary" (TyCon "String")) (field "doc" (TyCon "String")) (field "aliases" (TyApp (TyCon "List") (TyCon "String"))) (field "anchor" (TyCon "String"))))) ())
(DTypeSig false "readInventory" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Row")))))
(DFunDef false "readInventory" ((PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parse") (EVar "content"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "it is not an array"))) (EApp (EVar "asArray") (EVar "value")))) (ELam ((PVar "rows")) (EIf (EApp (EMethodRef "isEmpty") (EVar "rows")) (EApp (EVar "Err") (ELit (LString "it lists nothing"))) (EApp (EApp (EMethodRef "traverse") (EVar "readRow")) (EApp (EMethodRef "toList") (EVar "rows")))))))))
(DTypeSig false "readRow" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Row"))))
(DFunDef false "readRow" ((PVar "j")) (EBlock (DoLet false true (PVar "field") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))) (DoLet false true (PVar "need") (ELam ((PVar "key")) (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (ELit (LString "an entry has no `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "`: it was generated by an older `medaka doc`; run `medaka doc --out docs/stdlib stdlib/*.mdk stdlib/*/*.mdk` with this checkout's compiler")))) (EApp (EVar "field") (EVar "key"))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "kind")))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stdlibKind") (EVar "kind"))) (ELam ((PVar "entryKind")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "name")))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "module")))) (ELam ((PVar "moduleName")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "signature")))) (ELam ((PVar "signature")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "need") (ELit (LString "anchor")))) (ELam ((PVar "anchor")) (EApp (EVar "Ok") (ERecordCreate "Row" ((fa "name" (EVar "name")) (fa "kind" (EVar "entryKind")) (fa "module_" (EVar "moduleName")) (fa "parent" (EApp (EVar "field") (ELit (LString "parent")))) (fa "signature" (EVar "signature")) (fa "call" (EApp (EVar "field") (ELit (LString "call")))) (fa "summary" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "field") (ELit (LString "summary"))))) (fa "doc" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "field") (ELit (LString "doc"))))) (fa "aliases" (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "aliases"))) (EVar "j"))) (EVar "asArray")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EApp (EMethodRef "toList") (EVar "names")))) (arm (PCon "None") () (EListLit)))) (fa "anchor" (EVar "anchor"))))))))))))))))))))
(DTypeSig false "stdlibKind" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocKind"))))
(DFunDef false "stdlibKind" ((PVar "word")) (EBlock (DoLet false false (PVar "kinds") (EListLit (EVar "StdlibValue") (EVar "StdlibMethod") (EVar "StdlibType") (EVar "StdlibInterface") (EVar "StdlibInstance"))) (DoExpr (EApp (EApp (EVar "okOr") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` is not a kind of library entry")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindLabel") (EVar "k")) (EVar "word")))) (EVar "kinds"))))))
(DTypeSig false "modulesOf" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "modulesOf" ((PVar "rows")) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "module_"))) (EVar "rows")))))
(DTypeSig false "stdlibEntries" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry")))))))
(DFunDef false "stdlibEntries" ((PVar "at") (PVar "rows") (PVar "pages")) (EBlock (DoLet false false (PVar "sections") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "page"))) (ETuple (EApp (EVar "stem") (EVar "file")) (ETuple (EVar "file") (EApp (EVar "sectionsOf") (EVar "page")))))) (EVar "pages"))) (DoLet false false (PVar "places") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PTuple (PVar "file") (PVar "s")))) (ETuple (EVar "m") (ETuple (EVar "file") (EApp (EVar "linesOf") (EVar "s")))))) (EVar "sections")))) (DoLet false false (PVar "docs") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (ETuple (EFieldAccess (EVar "r") "module_") (EFieldAccess (EVar "r") "name")) (EFieldAccess (EVar "r") "doc")))) (EVar "rows")))) (DoLet false false (PVar "modules") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "name") (PTuple (PVar "file") (PVar "s")))) (EApp (EApp (EApp (EVar "moduleEntry") (EVar "name")) (EVar "file")) (EVar "s")))) (EVar "sections"))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "r") "kind") (EVar "StdlibInstance")) (EBinOp "/=" (EFieldAccess (EVar "r") "doc") (ELit (LString "")))))) (EVar "rows"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "modules") (EVar "$sec$s")))) (EApp (EApp (EMethodRef "traverse") (EApp (EApp (EApp (EVar "stdlibEntry") (EVar "at")) (EVar "places")) (EVar "docs"))) (EVar "shown"))))))
(DTypeSig false "moduleEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "moduleEntry" (PWild PWild (PList)) (EListLit))
(DFunDef false "moduleEntry" ((PVar "name") (PVar "file") (PCons (PVar "intro") PWild)) (EListLit (ERecordCreate "DocEntry" ((fa "id" (EBinOp "++" (EBinOp "++" (ELit (LString "module/")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (fa "kind" (EVar "StdlibModule")) (fa "name" (EVar "name")) (fa "module_" (EApp (EVar "Some") (EVar "name"))) (fa "parent" (EVar "None")) (fa "signature" (EVar "None")) (fa "summary" (EApp (EVar "firstSentence") (EApp (EVar "textOf") (EFieldAccess (EVar "intro") "lines")))) (fa "body" (EApp (EVar "textOf") (EFieldAccess (EVar "intro") "lines"))) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "intro") "anchor")) (fa "line" (EFieldAccess (EVar "intro") "line"))))))
(DTypeSig false "stdlibEntry" (TyFun (TyCon "Layout") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")) (TyFun (TyCon "Row") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocEntry")))))))
(DFunDef false "stdlibEntry" ((PVar "at") (PVar "places") (PVar "docs") (PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EApp (EVar "inventoryFile") (EVar "at"))) (EBinOp "++" (EBinOp "++" (ELit (LString "its module `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "` has no page"))))) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "module_")) (EVar "places")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "file") (PVar "lines")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (EApp (EApp (EApp (EVar "inFile") (EVar "at")) (EVar "file")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it has no heading `#")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "anchor"))) (ELit (LString "`, where the inventory puts `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "name"))) (ELit (LString "`"))))) (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "row") "anchor")) (EVar "lines")))) (ELam ((PVar "line")) (EApp (EVar "Ok") (ERecordCreate "DocEntry" ((fa "id" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "module_"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "name"))) (ELit (LString "")))) (fa "kind" (EFieldAccess (EVar "row") "kind")) (fa "name" (EFieldAccess (EVar "row") "name")) (fa "module_" (EApp (EVar "Some") (EFieldAccess (EVar "row") "module_"))) (fa "parent" (EFieldAccess (EVar "row") "parent")) (fa "signature" (EApp (EVar "Some") (EFieldAccess (EVar "row") "signature"))) (fa "summary" (EIf (EApp (EVar "isWholeCode") (EFieldAccess (EVar "row") "summary")) (EFieldAccess (EVar "row") "summary") (EApp (EVar "firstSentence") (EFieldAccess (EVar "row") "doc")))) (fa "body" (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EListLit (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "call")) (EBinOp "++" (EBinOp "++" (ELit (LString "Called as `")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString "`."))))) (EFieldAccess (EVar "row") "call"))) (EFieldAccess (EVar "row") "doc") (EMatch (EFieldAccess (EVar "row") "parent") (arm (PCon "Some" (PVar "interface_")) () (EApp (EApp (EApp (EVar "M.getOr") (ELit (LString ""))) (ETuple (EFieldAccess (EVar "row") "module_") (EVar "interface_"))) (EVar "docs"))) (arm (PCon "None") () (ELit (LString "")))))))) (fa "aliases" (EFieldAccess (EVar "row") "aliases")) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "row") "anchor")) (fa "line" (EVar "line"))))))))))))
(DTypeSig false "linesOf" (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "linesOf" ((PVar "sections")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "anchor") (EFieldAccess (EVar "s") "line")))) (EVar "sections"))))
(DData Public "Section" () ((variant "Section" (ConNamed (field "title" (TyCon "String")) (field "level" (TyCon "Int")) (field "anchor" (TyCon "String")) (field "line" (TyCon "Int")) (field "lines" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))))) ())
(DImpl true "Eq" ((TyCon "Section")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Section" ((rf "title" (PVar "$der$a0")) (rf "level" (PVar "$der$a1")) (rf "anchor" (PVar "$der$a2")) (rf "line" (PVar "$der$a3")) (rf "lines" (PVar "$der$a4"))) false) (PRec "Section" ((rf "title" (PVar "$der$b0")) (rf "level" (PVar "$der$b1")) (rf "anchor" (PVar "$der$b2")) (rf "line" (PVar "$der$b3")) (rf "lines" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Section")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Section" ((rf "title" (PVar "$der$a0")) (rf "level" (PVar "$der$a1")) (rf "anchor" (PVar "$der$a2")) (rf "line" (PVar "$der$a3")) (rf "lines" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Section {")) (ELit (LString " title = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", level = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", anchor = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", line = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", lines = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig false "sectionsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Section"))))
(DFunDef false "sectionsOf" ((PVar "content")) (EBlock (DoLet false false (PVar "numbered") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "line"))) (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "line")))) (EApp (EVar "indexed") (EApp (EVar "Str.lines") (EVar "content"))))) (DoExpr (EApp (EVar "anchored") (EApp (EVar "splitSections") (EApp (EVar "outsideFences") (EVar "numbered")))))))
(DData Private "Line" () ((variant "Line" (ConNamed (field "number" (TyCon "Int")) (field "text" (TyCon "String")) (field "outside" (TyCon "Bool"))))) ())
(DTypeSig false "outsideFences" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "Line"))))
(DFunDef false "outsideFences" ((PVar "numbered")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "fence") (PCons (PTuple (PVar "n") (PVar "line")) (PVar "rest"))) (EMatch (ETuple (EVar "fence") (EApp (EVar "fenceOf") (EVar "line"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "mark"))) () (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "mark"))) (EVar "rest")))) (arm (PTuple (PCon "Some" (PVar "opening")) (PCon "Some" (PVar "mark"))) ((GBool (EBinOp "==" (EVar "mark") (EVar "opening")))) (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rest")))) (arm (PTuple (PCon "Some" PWild) PWild) () (EBinOp "::" (EApp (EApp (EVar "fenced") (EVar "n")) (EVar "line")) (EApp (EApp (EVar "go") (EVar "fence")) (EVar "rest")))) (arm (PTuple (PCon "None") (PCon "None")) () (EBinOp "::" (ERecordCreate "Line" ((fa "number" (EVar "n")) (fa "text" (EVar "line")) (fa "outside" (EVar "True")))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "numbered"))))
(DTypeSig false "fenced" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Line"))))
(DFunDef false "fenced" ((PVar "n") (PVar "line")) (ERecordCreate "Line" ((fa "number" (EVar "n")) (fa "text" (EVar "line")) (fa "outside" (EVar "False")))))
(DTypeSig false "fenceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fenceOf" ((PVar "line")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "Str.trimLeft") (EVar "line"))) (DoExpr (EApp (EApp (EDictApp "find") (ELam ((PVar "mark")) (EApp (EApp (EVar "Str.startsWith") (EVar "mark")) (EVar "start")))) (EListLit (ELit (LString "```")) (ELit (LString "~~~")))))))
(DTypeSig false "splitSections" (TyFun (TyApp (TyCon "List") (TyCon "Line")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Line"))))))
(DFunDef false "splitSections" ((PVar "lines")) (EBlock (DoLet false false (PVar "under") (EApp (EVar "span") (ELam ((PVar "l")) (EApp (EVar "isNone") (EApp (EVar "headingOf") (EVar "l")))))) (DoExpr (EMatch (EApp (EVar "snd") (EApp (EVar "under") (EVar "lines"))) (arm (PList) () (EListLit)) (arm (PCons (PVar "heading") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "own") (PVar "others")) (EApp (EVar "under") (EVar "rest"))) (DoExpr (EMatch (EApp (EVar "headingOf") (EVar "heading")) (arm (PCon "Some" (PTuple (PVar "level") (PVar "title"))) () (EBinOp "::" (ETuple (EVar "level") (EVar "title") (EBinOp "::" (EVariantUpdate "Line" (EVar "heading") ((fa "text" (EVar "title")))) (EVar "own"))) (EApp (EVar "splitSections") (EVar "others")))) (arm (PCon "None") () (EListLit))))))))))
(DTypeSig false "headingOf" (TyFun (TyCon "Line") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "headingOf" ((PVar "l")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "Str.length") (EApp (EApp (EVar "Str.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "#"))))) (EFieldAccess (EVar "l") "text")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "l") "outside") (EBinOp ">=" (EVar "marks") (ELit (LInt 1)))) (EBinOp "<=" (EVar "marks") (ELit (LInt 6)))) (EApp (EApp (EVar "Str.startsWith") (ELit (LString " "))) (EApp (EApp (EVar "Str.drop") (EVar "marks")) (EFieldAccess (EVar "l") "text")))) (EApp (EVar "Some") (ETuple (EVar "marks") (EApp (EVar "Str.trim") (EApp (EApp (EVar "Str.drop") (EVar "marks")) (EFieldAccess (EVar "l") "text"))))) (EVar "None")))))
(DTypeSig false "anchored" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String") (TyApp (TyCon "List") (TyCon "Line")))) (TyApp (TyCon "List") (TyCon "Section"))))
(DFunDef false "anchored" ((PVar "headings")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "level") (PVar "title") (PVar "lines")) (PVar "rest"))) (EBlock (DoLet false false (PVar "slug") (EApp (EVar "slugOf") (EVar "title"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "M.getOr") (ELit (LInt 0))) (EVar "slug")) (EVar "seen"))) (DoLet false false (PVar "line") (EApp (EApp (EApp (EVar "option") (ELit (LInt 0))) (ELam ((PVar "l")) (EFieldAccess (EVar "l") "number"))) (EApp (EVar "head") (EVar "lines")))) (DoExpr (EBinOp "::" (ERecordCreate "Section" ((fa "title" (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "title"))) (fa "level" (EVar "level")) (fa "anchor" (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "slug") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "slug"))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (fa "line" (EVar "line")) (fa "lines" (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "number") (EFieldAccess (EVar "l") "text")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "lines")))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "slug")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "M.empty")) (EVar "headings"))))
(DTypeSig false "slugOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slugOf" ((PVar "title")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "Str.toLower") (EVar "title")) (EVar "Str.chars")) (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "charIsAlpha") (EVar "c"))) (EApp (EVar "Char.isDigit") (EVar "c")))))) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar " "))) (ELit (LChar "-")) (EVar "c"))))) (EVar "Str.fromChars")))
(DTypeSig false "textOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "String")))
(DFunDef false "textOf" ((PVar "lines")) (EApp (EVar "Str.trim") (EApp (EApp (EVar "Str.join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "lines")))))
(DTypeSig false "isTableLine" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "isTableLine" ((PTuple PWild (PVar "line"))) (EApp (EApp (EVar "Str.startsWith") (ELit (LString "|"))) (EVar "line")))
(DTypeSig false "tableRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tableRows" ((PVar "lines")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "lines") (EApp (EMethodRef "filter") (EVar "isTableLine"))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "line"))) (ETuple (EVar "n") (EApp (EVar "cellsOf") (EVar "line")))))) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "cells"))) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EApp (EVar "Str.all") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EBinOp "==" (EVar "c") (ELit (LChar ":"))))))) (EVar "cells")))))))
(DTypeSig false "cellsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "cellsOf" ((PVar "line")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\\|"))) (ELit (LString "\0"))) (EApp (EVar "Str.trim") (EVar "line")))) (DoExpr (EBinOp "|>" (EApp (EApp (EVar "Str.split") (ELit (LString "|"))) (EApp (EVar "cutEnds") (EVar "inner"))) (EApp (EMethodRef "map") (ELam ((PVar "cell")) (EApp (EVar "Str.trim") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "\0"))) (ELit (LString "|"))) (EVar "cell")))))))))
(DTypeSig false "cutEnds" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cutEnds" ((PVar "row")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "optionOr") (EVar "row")) (EApp (EApp (EVar "Str.stripPrefix") (ELit (LString "|"))) (EVar "row")))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "opened")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString "|"))) (EVar "opened"))))))
(DTypeSig false "firstSentence" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstSentence" ((PVar "body")) (EBlock (DoLet false false (PVar "prose") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "Str.lines") (EVar "body")) (EApp (EMethodRef "map") (ELam ((PVar "line")) (ETuple (ELit (LInt 0)) (EVar "line"))))) (EVar "outsideFences")) (EApp (EMethodRef "map") (ELam ((PVar "l")) (EIf (EBinOp "&&" (EFieldAccess (EVar "l") "outside") (EApp (EVar "not") (EApp (EVar "isTableLine") (ETuple (ELit (LInt 0)) (EFieldAccess (EVar "l") "text"))))) (EFieldAccess (EVar "l") "text") (ELit (LString "")))))) (EApp (EVar "dropWhile") (ELam ((PVar "line")) (EBinOp "==" (EApp (EVar "Str.trim") (EVar "line")) (ELit (LString "")))))) (EApp (EVar "takeWhile") (ELam ((PVar "line")) (EBinOp "/=" (EApp (EVar "Str.trim") (EVar "line")) (ELit (LString "")))))) (EApp (EVar "Str.join") (ELit (LString " "))))) (DoLet false true (PVar "isEnd") (ELam ((PVar "end")) (EApp (EVar "isWholeCode") (EApp (EApp (EVar "Str.take") (EFieldAccess (EVar "end") "start")) (EVar "prose"))))) (DoExpr (EMatch (EApp (EApp (EDictApp "find") (EVar "isEnd")) (EApp (EApp (EVar "Regex.findAll") (EVar "sentenceEnd")) (EVar "prose"))) (arm (PCon "Some" (PVar "end")) () (EApp (EApp (EVar "Str.take") (EBinOp "+" (EFieldAccess (EVar "end") "start") (ELit (LInt 1)))) (EVar "prose"))) (arm (PCon "None") () (EVar "prose"))))))
(DTypeSig false "isWholeCode" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWholeCode" ((PVar "text")) (EApp (EVar "isEven") (EApp (EApp (EVar "Str.countOccurrences") (ELit (LString "`"))) (EVar "text"))))
(DTypeSig false "sentenceEnd" (TyCon "Regex"))
(DFunDef false "sentenceEnd" () (EApp (EVar "compileOrPanic") (ELit (LString "\\.(\\s|$)"))))
(DTypeSig false "sectionEntry" (TyFun (TyCon "DocKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "String") (TyCon "DocEntry"))))))))
(DFunDef false "sectionEntry" ((PVar "kind") (PVar "id") (PVar "file") (PVar "parent") (PVar "s") (PVar "body")) (ERecordCreate "DocEntry" ((fa "id" (EVar "id")) (fa "kind" (EVar "kind")) (fa "name" (EFieldAccess (EVar "s") "title")) (fa "module_" (EVar "None")) (fa "parent" (EApp (EVar "Some") (EVar "parent"))) (fa "signature" (EVar "None")) (fa "summary" (EApp (EVar "firstSentence") (EVar "body"))) (fa "body" (EVar "body")) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "s") "anchor")) (fa "line" (EFieldAccess (EVar "s") "line")))))
(DTypeSig false "rowEntry" (TyFun (TyCon "DocKind") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "DocEntry")))))))))
(DFunDef false "rowEntry" ((PVar "kind") (PVar "id") (PVar "file") (PVar "s") (PVar "line") (PVar "name") (PVar "body")) (ERecordCreate "DocEntry" ((fa "id" (EVar "id")) (fa "kind" (EVar "kind")) (fa "name" (EVar "name")) (fa "module_" (EVar "None")) (fa "parent" (EApp (EVar "Some") (EFieldAccess (EVar "s") "title"))) (fa "signature" (EVar "None")) (fa "summary" (EVar "body")) (fa "body" (EVar "body")) (fa "aliases" (EListLit)) (fa "file" (EVar "file")) (fa "anchor" (EFieldAccess (EVar "s") "anchor")) (fa "line" (EVar "line")))))
(DTypeSig false "syntaxEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "syntaxEntries" ((PVar "file") (PVar "content")) (ELetGroup ((lgb "syntaxSection" (clause ((PVar "s")) (EIf (EApp (EApp (EVar "Str.startsWith") (ELit (LString "Removed"))) (EFieldAccess (EVar "s") "title")) (EBinOp "::" (EApp (EApp (EVar "entryFor") (EVar "s")) (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isTableLine"))) (EFieldAccess (EVar "s") "lines"))) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "removedForm") (EVar "s"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "tableRows") (EFieldAccess (EVar "s") "lines"))))) (EIf (EVar "otherwise") (EListLit (EApp (EApp (EVar "entryFor") (EVar "s")) (EFieldAccess (EVar "s") "lines"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "entryFor" (clause ((PVar "s") (PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sectionEntry") (EVar "SyntaxSection")) (EBinOp "++" (EBinOp "++" (ELit (LString "syntax/")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "anchor"))) (ELit (LString "")))) (EVar "file")) (ELit (LString "Syntax"))) (EVar "s")) (EApp (EVar "textOf") (EVar "lines"))))) (lgb "removedForm" (clause ((PVar "s") (PTuple (PVar "n") (PVar "cells"))) (EMatch (EVar "cells") (arm (PList (PVar "form") (PVar "instead")) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "form"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "RemovedSyntax")) (EBinOp "++" (EBinOp "++" (ELit (LString "removed/")) (EApp (EVar "$core.display") (EApp (EVar "slugOf") (EVar "name")))) (ELit (LString "")))) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "Removed from the language. Write instead: ")) (EApp (EVar "$core.display") (EVar "instead"))) (ELit (LString "")))))))) (arm PWild () (EVar "None")))))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (EVar "syntaxSection")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "sectionsOf") (EVar "content"))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "kind") (EVar "RemovedSyntax")))) (EVar "entries")) (EApp (EVar "Ok") (EVar "entries")) (EApp (EVar "Err") (ELit (LString "it has no table of removed forms"))))))))
(DTypeSig false "guideEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "DocEntry")))))
(DFunDef false "guideEntries" ((PVar "file") (PVar "content")) (EBlock (DoLet false false (PVar "sections") (EApp (EVar "sectionsOf") (EVar "content"))) (DoLet false false (PVar "chapter") (EApp (EApp (EApp (EVar "option") (EApp (EVar "stem") (EVar "file"))) (ELam ((PVar "s")) (EFieldAccess (EVar "s") "title"))) (EApp (EVar "head") (EVar "sections")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "guideSection") (EVar "file")) (EVar "chapter"))) (EVar "sections")))))
(DTypeSig false "guideSection" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "guideSection" ((PVar "file") (PVar "chapter") (PVar "s")) (EBlock (DoLet false true (PVar "entryFor") (ELam ((PVar "lines")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sectionEntry") (EVar "GuideSection")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "guide/")) (EApp (EVar "$core.display") (EApp (EVar "stem") (EVar "file")))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "anchor"))) (ELit (LString "")))) (EVar "file")) (EVar "chapter")) (EVar "s")) (EApp (EVar "textOf") (EVar "lines"))))) (DoLet false true (PVar "idiom") (ELam ((PTuple (PVar "n") (PVar "cells"))) (EMatch (EVar "cells") (arm (PList (PVar "foreign") PWild (PVar "medaka")) () (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "foreign"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "Idiom")) (EBinOp "++" (EBinOp "++" (ELit (LString "idiom/")) (EApp (EVar "$core.display") (EApp (EVar "slugOf") (EVar "name")))) (ELit (LString "")))) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "In Medaka: ")) (EApp (EVar "$core.display") (EVar "medaka"))) (ELit (LString "")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EMatch (EApp (EVar "tableRows") (EFieldAccess (EVar "s") "lines")) (arm (PCons (PTuple PWild (PCons (PLit (LString "Python or shell")) PWild)) (PVar "rows")) () (EBinOp "::" (EApp (EVar "entryFor") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isTableLine"))) (EFieldAccess (EVar "s") "lines"))) (EApp (EApp (EMethodRef "filterMap") (EVar "idiom")) (EVar "rows")))) (arm PWild () (EListLit (EApp (EVar "entryFor") (EFieldAccess (EVar "s") "lines"))))))))
(DTypeSig false "codeEntries" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "codeEntries" ((PVar "file") (PVar "content")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "okOr") (ELit (LString "it has no registry of diagnostic codes"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "s")) (EApp (EApp (EDictApp "any") (EApp (EVar "isMark") (ELit (LString "begin")))) (EFieldAccess (EVar "s") "lines")))) (EApp (EVar "sectionsOf") (EVar "content"))))) (ELam ((PVar "s")) (ELet false (PVar "marked") (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "s") "lines") (EApp (EVar "dropWhile") (EBinOp "<<" (EVar "not") (EApp (EVar "isMark") (ELit (LString "begin")))))) (EApp (EVar "takeWhile") (EBinOp "<<" (EVar "not") (EApp (EVar "isMark") (ELit (LString "end")))))) (EMatch (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "tableRows") (EVar "marked"))) (arm PWild ((GBool (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EApp (EVar "isMark") (ELit (LString "end")))) (EFieldAccess (EVar "s") "lines"))))) (EApp (EVar "Err") (ELit (LString "its registry of diagnostic codes is cut off")))) (arm (PList) () (EApp (EVar "Err") (ELit (LString "its registry of diagnostic codes is empty")))) (arm (PVar "rows") () (EApp (EApp (EMethodRef "traverse") (ELam ((PTuple (PVar "n") (PVar "cells"))) (EApp (EApp (EApp (EApp (EVar "codeEntry") (EVar "file")) (EVar "s")) (EVar "n")) (EVar "cells")))) (EVar "rows"))))))))
(DTypeSig false "explained" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "DocEntry")) (TyApp (TyCon "List") (TyCon "DocEntry"))))))
(DFunDef false "explained" ((PVar "file") (PVar "content") (PVar "entries")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "M.fromList") (EApp (EVar "codeSections") (EApp (EVar "sectionsOf") (EVar "content"))))) (DoLet false true (PVar "explain") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EVar "e") "name")) (EVar "places")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PTuple (PVar "anchor") (PVar "line") (PVar "body"))) () (ERecordUpdate (EVar "e") ((fa "body" (EVar "body")) (fa "file" (EVar "file")) (fa "anchor" (EVar "anchor")) (fa "line" (EVar "line")))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "explain")) (EVar "entries")))))
(DTypeSig false "codeSections" (TyFun (TyApp (TyCon "List") (TyCon "Section")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "String"))))))
(DFunDef false "codeSections" ((PVar "sections")) (EMatch (EApp (EApp (EVar "dropWhile") (ELam ((PVar "s")) (EBinOp "/=" (EFieldAccess (EVar "s") "level") (ELit (LInt 3))))) (EVar "sections")) (arm (PList) () (EListLit)) (arm (PCons (PVar "s") (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "under") (PVar "others")) (EApp (EApp (EVar "span") (ELam ((PVar "t")) (EBinOp ">" (EFieldAccess (EVar "t") "level") (ELit (LInt 3))))) (EVar "rest"))) (DoLet false false (PVar "parts") (EBinOp "::" (EApp (EVar "textOf") (EFieldAccess (EVar "s") "lines")) (EApp (EApp (EMethodRef "map") (EVar "sectionText")) (EVar "under")))) (DoExpr (EBinOp "::" (ETuple (EFieldAccess (EVar "s") "title") (ETuple (EFieldAccess (EVar "s") "anchor") (EFieldAccess (EVar "s") "line") (EApp (EApp (EVar "Str.join") (ELit (LString "\n\n"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "parts"))))) (EApp (EVar "codeSections") (EVar "others"))))))))
(DTypeSig false "sectionText" (TyFun (TyCon "Section") (TyCon "String")))
(DFunDef false "sectionText" ((PVar "s")) (EApp (EVar "Str.trim") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.repeat") (EFieldAccess (EVar "s") "level")) (ELit (LString "#"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "title"))) (ELit (LString "\n\n"))) (EApp (EVar "$core.display") (EApp (EVar "textOf") (EFieldAccess (EVar "s") "lines")))) (ELit (LString "")))))
(DTypeSig false "isMark" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isMark" ((PVar "word") (PTuple PWild (PVar "line"))) (EBinOp "==" (EApp (EVar "Str.trim") (EVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "<!-- registry:")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " -->")))))
(DTypeSig false "codeEntry" (TyFun (TyCon "String") (TyFun (TyCon "Section") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "DocEntry")))))))
(DFunDef false "codeEntry" ((PVar "file") (PVar "s") (PVar "n") (PList (PVar "cell") (PVar "status") (PVar "meaning"))) (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EVar "Str.replaceAll") (ELit (LString "`"))) (ELit (LString ""))) (EVar "cell"))) (DoLet false true (PVar "entry") (ELam ((PVar "note")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rowEntry") (EVar "DiagnosticCode")) (EVar "code")) (EVar "file")) (EVar "s")) (EVar "n")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "meaning"))) (ELit (LString "")))))) (DoExpr (EMatch (EVar "status") (arm (PLit (LString "live")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString ""))))) (arm (PLit (LString "runtime")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reported by a running program: "))))) (arm (PLit (LString "host")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reported by the playground: "))))) (arm (PLit (LString "retired")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Retired, so this release never reports it: "))))) (arm (PLit (LString "reserved")) () (EApp (EVar "Ok") (EApp (EVar "entry") (ELit (LString "Reserved, so this release never reports it: "))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " gives `"))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "` the unknown status `"))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString "`")))))))))
(DFunDef false "codeEntry" (PWild PWild (PVar "n") PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " is not a code, its status and its meaning")))))
