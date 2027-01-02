# META
source_lines=1248
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_navigation.mdk — the MCP server's navigation tools: their input
-- schemas, the decoding of their arguments, and the JSON of their answers.  What a
-- name means is `tools/agent_symbols.mdk`'s.
--
-- Each `*Reply` answers `Ok` with the result's JSON, or `Err` with a message about the
-- call itself (a missing argument, an unreadable file, a handle of other sources).
--
-- An answer that covers everything it was asked about is a bare array where the tool
-- always gave one.  An answer that may lack something is an object that says what
-- (`incomplete`), so an array is never a partial result.

import frontend.ast.{Loc(..)}
import json.{Json(..), get, jArray, jObject}
import list.{drop, last, lookup, sortOn, span, take, unique}
import char.{toUpperAscii}
import string.{
  capitalize, chars, contains, fromChars, join, lines, split, stripSuffix,
  toLower, trim
}
import support.path.{hostTextAt}
import support.source_index.{
  SourceIndex, indexSource, offsetToUtf16Position, sourcePositionToOffset
}
import tools.mcp_summary.{incompleteLines, intField}
import tools.agent_symbols.{
  Answer(..), Coverage(..), Detail(..), Filter(..), HandleError(..),
  Implementation(..), References(..), Scope(..), Session, Site(..), Snapshot,
  Symbol(..), SymbolKind(..), Target(..), Tok(..), coverageOf, declarationText,
  codeTokens, definitionSite, detailsOf, handleOf, implementations,
  implSubjects, isUnaccounted, manifests, kindName, lineAt, named, openSnapshot,
  pathInSnapshot, references, resolveHandle, search, siteOrder, snapshotId,
  snapshotRoot, sourceText, symbolKinds, targetAt, tokenAt, tokensOnLine,
  unaccounted, allSymbols, hasIdentifier, othersWith
}
import tools.doc.{docsAbove}
import tools.lsp_message.{fieldStr}
import tools.lsp_placement.{mcpDocumentKey, uriOfPath}
import tools.lsp_positions.{jRangeOfLoc}
import tools.mcp_schema.{objectSchema, property}
import tools.word_search.{WordMatch(..), isTypeQuery, queryTerms, searchWords}

-- ── schemas ──────────────────────────────────────────────────────────────────

export
placeProperties : List (String, Json)
placeProperties = [
  property
    "name"
    "string"
    "A declared name. To narrow it, write its module, its owner or a kind before it: `map.get`, `Map.get`, `Gate.name`, `field Gate.name`.",
  property
    "file"
    "string"
    "Alone: the file to outline. With `line`: the file. With `name` or `query`: a place in the project to look in (default: the server's project).",
  property
    "line"
    "integer"
    "With `file`, for a local or instead of `name`: the line, from 1.",
  property "col" "integer" "The column on `line`, from 0, in UTF-16 units.",
  property "symbol" "string" "The name on `line`, instead of `col`.",
  property
    "handle"
    "string"
    "Instead of a name or a place: the `handle` a `query` answer gave.",
]

limitProperty : String -> (String, Json)
limitProperty fallback =
  property "limit" "integer" "Most rows to return (default \{fallback})."

export
findSchema : Json
findSchema =
  objectSchema
    (placeProperties
      ++ [
        property
          "what"
          "string"
          "With a name or a place: \"uses\" (default, the declaration among them), \"definition\" or \"impls\". With a `file` alone, \"uses\": how much other files use each of its exports.",
        property
          "query"
          "string"
          "Instead of `name`: part of a name, in any case, to list declarations; `module.name` narrows to a module; empty lists all. Several words, or a type, find the declarations whose name, signature or doc comment holds each word: `join strings separator`, `List a -> Int -> Option a`.",
        property
          "kind"
          "string"
          "With `query`: value, type, interface, constructor, field, method or effect.",
        property
          "scope"
          "string"
          "With `query`: \"project\" (default for a part of a name), \"library\" or \"all\" (default for several words).",
        property "exported" "boolean" "With `query`: exported names only.",
        property "body" "boolean" "With `query`: include the source text.",
        limitProperty "1000 uses, 50 declarations",
        property
          "cursor"
          "string"
          "With `query`: the `nextCursor` of the page before.",
      ])
    []

-- ── arguments ────────────────────────────────────────────────────────────────

export
boolField : String -> Bool -> Json -> Bool
boolField key fallback args = match get key args
  Some (JBool b) => b
  _ => fallback

-- An empty string reads as an argument not given.
export
textField : String -> Json -> Option String
textField key args = match fieldStr key args
  Some "" => None
  other => other

limitOf : Int -> Int -> Json -> Int
limitOf fallback most args =
  max 1 (min most (optionOr fallback (intField "limit" args)))

-- What a call is about: a declared symbol, the identifiers a line and column or a
-- name pick out of a file, or a name that several declarations have.
data Subject =
  | BySymbol Snapshot Symbol
  | ByPlace Place
  | Undecided Snapshot String (List Symbol)

data Place = Place {
  plSnap : Snapshot,
  -- the file as the caller and as the snapshot spell it
  plFile : String,
  plPath : String,
  plText : String,
  plTokens : List Tok,
  plLine : Int,
  plAt : At,
}

-- Two ways to say where on a line, neither a failure of the other.
-- lint-disable-next-line rule-clone-type
data At = AtColumn Int | AtName String

subjectOf : String -> Session -> String -> Json -> <IO> Result String Subject
subjectOf tool session stdlibDir args = match textField "handle" args
  Some handle => match resolveHandle session stdlibDir handle
    Ok (snap, symbol) => Ok (BySymbol snap symbol)
    Err e => Err "\{tool}: \{handleRefusal handle e}"
  None => match (textField "name" args, intField "line" args)
    (Some written, None) =>
      let snap =
        openSnapshot session stdlibDir (optionOr "." (textField "file" args))
      let name = match (named snap written, textField "file" args)
        ([], Some file) => unqualified snap file written
        _ => written
      match declaredIn snap (textField "file" args) (named snap name)
        [] => match textField "file" args
          None => below tool session stdlibDir snap name
          Some _ => Err (missed tool snap name (nearNames snap name))
        [symbol] => Ok (BySymbol snap symbol)
        several => Ok (Undecided snap (trim name) several)
    _ => map ByPlace (placeOf tool session stdlibDir args)

missed : String -> Snapshot -> String -> String -> String
missed tool snap name more =
  "\{tool}: nothing is declared with the name `\{trim name}` in the project at \{snapshotRoot snap} or in the library. \{more}"

-- What [name] is when [snap], the project of a call that named no file, does not
-- declare it: the declaration in the one project below it with the name in a file.
-- With several such projects the caller is told which, and none is opened.
below : String ->
  Session ->
  String ->
  Snapshot ->
  String ->
  <IO> Result String Subject
below tool session stdlibDir snap name =
  -- `value lib.greet` is the kind, the module and the word a file holds.
  let written = trim name
  let segment = optionOr written (last (split "." written))
  let word = optionOr segment (last (split " " segment))
  match othersWith snap (hasIdentifier word)
    [] => Err (missed tool snap name (nearNames snap name))
    [dir] =>
      let inner = openSnapshot session stdlibDir dir
      match named inner name
        [] =>
          Err
            (missed
              tool
              snap
              name
              "Nor in the project at \{dir}, the one project below it with `\{word}` in a file. \{nearNames inner name}")
        [symbol] => Ok (BySymbol inner symbol)
        several => Ok (Undecided inner (trim name) several)
    dirs =>
      let more =
        if length dirs > mostOthers then
          ", and \{intToString (length dirs - mostOthers)} more"
        else
          ""
      Err
        (missed
          tool
          snap
          name
          "`\{word}` is in files of \{intToString (length dirs)} projects below it, which were not searched: \{join ", " (take mostOthers dirs)}\{more}. Pass one as `file`")

-- How many projects a miss names.
mostOthers : Int
mostOthers = 6

-- What to say beside a name that nothing declares: the declared names that hold it, as
-- a search by part finds them, each written as the `name` that means it.
nearNames : Snapshot -> String -> String
nearNames snap name =
  let part = optionOr name (last (split "." (trim name)))
  let found = search snap Filter {
    fiText = part,
    fiKind = None,
    fiScope = Everywhere,
    fiExported = False,
  }
  match take nearMost found
    [] =>
      "medaka_find {\"query\": ...} finds names by a part; a local is addressed by `file`, `line` and `symbol`"
    near =>
      let more =
        if length found > nearMost then
          ", and \{intToString (length found - nearMost)} more (medaka_find {\"query\": \"\{part}\"} lists them)"
        else
          ""
      "Declared names that hold `\{part}`: \{join ", " (map (addressOf found) near)}\{more}. Call again with one of them; a local is addressed by `file`, `line` and `symbol`"

-- How many near names a miss lists.
nearMost : Int
nearMost = 8

-- Of several declarations of one name, those that [file] declares, when it declares
-- any: the file a caller names beside a name says which of them is meant.
declaredIn : Snapshot -> Option String -> List Symbol -> <FileRead> List Symbol
declaredIn snap file symbols = match andThen file (pathInSnapshot snap)
  None => symbols
  Some path => match filter (s => pathOfSite s.sySite == path) symbols
    [] => symbols
    here => here

-- [name] with the qualifier that an import of [file] binds written as the module it
-- stands for: under `import map as M`, `M.get` is `map.get`, and under any import of
-- `hash_map`, so is `HashMap.get`.  A kind word before the name stays.
unqualified : Snapshot -> String -> String -> <FileRead> String
unqualified snap file name =
  let (kind, dotted) = match split " " (trim name)
    [word, rest] => ("\{word} ", rest)
    _ => ("", trim name)
  let text = optionOr "" (andThen (pathInSnapshot snap file) (sourceText snap))
  match split "." dotted
    qualifier :: rest@(_ :: _) =>
      match filterMap (importedAs qualifier) (lines text)
        m :: _ => "\{kind}\{m}.\{join "." rest}"
        [] => name
    _ => name

-- The module an `import` line binds [qualifier] to, if it binds it: by `as`, or else
-- by the module's last segment in camel case.
importedAs : String -> String -> Option String
importedAs qualifier line = match filter (/= "") (split " " (trim line))
  ["import", path, "as", alias] =>
    if alias == qualifier then Some path else None
  "import" :: path :: _ =>
    let m = match split ".{" path
      before :: _ :: _ => before
      _ => optionOr path (stripSuffix ".*" path)
    let derived =
      join "" (map capitalized (split "_" (optionOr m (last (split "." m)))))
    if derived == qualifier then Some m else None
  _ => None

capitalized : String -> String
capitalized word = match chars word
  c :: rest => fromChars (toUpperAscii c :: rest)
  [] => ""

-- The answer that a name stands for several declarations: each with its place, and
-- the `name` that means it alone.
undecided : Snapshot -> String -> List Symbol -> Json
undecided snap name symbols = jObject [
  ("ambiguous", JBool True),
  (
    "note",
    JString
      "\{intToString (length symbols)} declarations are named `\{name}`; call again with the `name` of one",
  ),
  (
    "matches",
    jArray
      (map
        (s =>
          jObject
            (("address", JString (addressOf symbols s))
              :: symbolFields
                snap
                identity
                s
                (definitionSite snap (OfSymbol s))))
        symbols),
  ),
]

-- The shortest `name` that means [s] alone among [rivals]: by its module, then its
-- owner too, then its kind too.
addressOf : List Symbol -> Symbol -> String
addressOf rivals s =
  let others = filter (r => r.syOrdinal /= s.syOrdinal) rivals
  let isAlone spell = not (any (r => spell r == spell s) others)
  if isAlone byModule then
    byModule s
  else if isAlone byOwner then
    byOwner s
  else
    "\{kindName s.syKind} \{byOwner s}"

byModule : Symbol -> String
byModule s = "\{s.syModule}.\{s.syName}"

byOwner : Symbol -> String
byOwner s = match s.syOwner
  Some owner => "\{s.syModule}.\{owner}.\{s.syName}"
  None => byModule s

handleRefusal : String -> HandleError -> String
handleRefusal handle MalformedHandle =
  "'\{handle}' is not a symbol handle; medaka_find {\"query\": \"<name>\"} gives handles"
handleRefusal _ (StaleHandle name) =
  "the handle for '\{name}' belongs to other sources: a file changed since, or another server gave it. Search again with medaka_find {\"query\": \"\{name}\"}"

placeOf : String -> Session -> String -> Json -> <IO> Result String Place
placeOf tool session stdlibDir args = match (
  fieldStr "file" args,
  intField "line" args,
)
  (Some file, Some line) => do
    at <- atOf tool args
    _ <- mapErr
      (e => "\{tool}: cannot read file '\{file}': \{hostTextAt file e}")
      (readFile file)
    let snap = openSnapshot session stdlibDir file
    match pathInSnapshot snap file
      None =>
        Err "\{tool}: '\{file}' is not a .mdk file of the project it is in"
      Some path =>
        let text = optionOr "" (sourceText snap path)
        let tokens = codeTokens text
        Ok Place {
          plSnap = snap,
          plFile = file,
          plPath = path,
          plText = text,
          plTokens = tokens,
          plLine = line,
          plAt = settled text (tokensOnLine tokens line) at,
        }
  _ =>
    Err
      "\{tool}: missing or invalid argument — give a 'name' (string); or 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string); or a 'handle' (string)"

-- Where on a line a call says.  With both a name and a column the name decides and
-- the column chooses among its places on the line, so a column counted from 1 or in
-- other units still finds the name.
atOf : String -> Json -> Result String (At, Option Int)
atOf tool args = match (intField "col" args, nameOnLine args)
  (Some col, Some name) => Ok (AtName name, Some col)
  (None, None) =>
    Err
      "\{tool}: missing argument — provide 'col' (integer) or 'symbol' (string)"
  (Some col, None) => Ok (AtColumn col, None)
  (None, Some name) => Ok (AtName name, None)

-- The name a call with a `line` looks for on it: its `symbol`, or else the last part
-- of its `name`, so that a `name` given with a `line` is found there.
nameOnLine : Json -> Option String
nameOnLine args = match textField "symbol" args
  Some symbol => Some symbol
  None => andThen
    (textField "name" args)
    (written =>
      andThen (last (split " " (trim written))) (w => last (split "." w)))

-- The place among [tokens], those of the line, that a name with a column means: the
-- name's nearest to the column.  A name the line does not have stays a name, for the
-- answer that says what the line has.
settled : String -> List Tok -> (At, Option Int) -> At
settled text tokens (AtName name, Some col) =
  let columns = map snd (columnsOf text (filter (t => t.tkText == name) tokens))
  match sortOn (c => abs (c - col)) columns
    nearest :: _ => AtColumn nearest
    [] => AtName name
settled _ _ (at, _) = at

-- The one binder a call is about, or a sentence saying why there is not one.
export
targetOfCall : String ->
  Session ->
  String ->
  Json ->
  <IO> Result String (Snapshot, Target)
targetOfCall tool session stdlibDir args = do
  subject <- subjectOf tool session stdlibDir args
  match subject
    BySymbol snap symbol => Ok (snap, OfSymbol symbol)
    Undecided _ name symbols =>
      Err
        "\{tool}: \{intToString (length symbols)} declarations are named `\{name}`; give `name` as one of \{join ", " (map (addressOf symbols) symbols)}"
    ByPlace place =>
      let answers = map (answerAt place) (columnsAsked place)
      let line = "line \{intToString place.plLine} of '\{place.plFile}'"
      match uniqueAnswers answers
        [Names target] => Ok (place.plSnap, target)
        [OneOf why _] => Err "\{tool}: \{why}"
        [Unbound name] =>
          Err
            "\{tool}: `\{name}` has no declaration in the project, its dependencies or the standard library"
        _ :: _ :: _ =>
          Err
            "\{tool}: that name stands for more than one thing on \{line}; give `col`"
        _ =>
          let names =
            map
              fst
              (columnsOf
                place.plText
                (tokensOnLine place.plTokens place.plLine))
          Err
            "\{tool}: no symbol there on \{line}: a type variable, an axis, a module's name or a keyword is none, and cannot be renamed; the names on it are \{join ", " names}"

columnsAsked : Place -> List Int
columnsAsked place = match place.plAt
  AtColumn col => [col]
  AtName name =>
    tokensOnLine place.plTokens place.plLine
      |> filter (t => t.tkText == name)
      |> columnsOf place.plText
      |> map snd

-- Answers naming one binder are one answer.
uniqueAnswers : List Answer -> List Answer
uniqueAnswers [] = []
uniqueAnswers (a :: rest) =
  let same b = match (a, b)
    (Names x, Names y) => targetKey x == targetKey y
    (Unbound x, Unbound y) => x == y
    (NoName, NoName) => True
    _ => False
  a :: uniqueAnswers (filter (b => not (same b)) rest)

targetKey : Target -> String
targetKey (OfSymbol s) = intToString s.syOrdinal
targetKey (OfLocal key _) = key

-- ── places in JSON ───────────────────────────────────────────────────────────

rangeOf : Snapshot -> Site -> Json
rangeOf snap (Site path loc) =
  jRangeOfLoc (indexSource (textRead snap path)) loc

-- The text of a source or a manifest as the snapshot read it.
textRead : Snapshot -> String -> String
textRead snap path = match sourceText snap path
  Some text => text
  None => optionOr "" (lookup path (manifests snap))

export
location : Snapshot -> (String -> String) -> Site -> Json
location snap uri (site@(Site path _)) =
  jObject
    ([("uri", JString (uri path)), ("range", rangeOf snap site)]
      ++ lineField snap site)

-- The line a site is on, so that a reader of the answer need not open the file.
lineField : Snapshot -> Site -> List (String, Json)
lineField snap site = match lineAt snap site
  Some row => [("text", JString (shown (trim row)))]
  None => []

mostShown : Int
mostShown = 200

shown : String -> String
shown row =
  if stringLength row > mostShown then
    "\{stringSlice 0 mostShown row}…"
  else
    row

export
documentUri : String -> String
documentUri path = uriOfPath (mcpDocumentKey path)

-- The sites of one file share an index of its text.
locations : Snapshot -> List Site -> List Json
locations _ [] = []
locations snap ((Site path loc) :: rest) =
  let index = indexSource (optionOr "" (sourceText snap path))
  let (here, later) = span ((Site p _) => p == path) rest
  map
      ((site@(Site _ l)) =>
        jObject
          ([
              ("uri", JString (documentUri path)),
              ("range", jRangeOfLoc index l),
            ]
            ++ lineField snap site))
      (Site path loc :: here)
    ++ locations snap later

columnOf : SourceIndex -> Tok -> Int
columnOf index tok =
  let (Loc _ line col _ _) = tok.tkLoc
  optionOr 0 (do
    offset <- sourcePositionToOffset index line col
    (_, unit) <- offsetToUtf16Position index offset
    Some unit)

-- The identifiers of a zero-based line of [text] with their UTF-16 columns.
export
identifiersOnLine : String -> Int -> List (String, Int)
identifiersOnLine text line =
  columnsOf text (tokensOnLine (codeTokens text) line)

columnsOf : String -> List Tok -> List (String, Int)
columnsOf text tokens =
  let index = indexSource text
  map (t => (t.tkText, columnOf index t)) tokens

lineExists : String -> Int -> Bool
lineExists text line =
  isSome (sourcePositionToOffset (indexSource text) (line + 1) 0)

-- The fields of an answer that found nothing, naming what is on the line instead.
missFields : Place -> String -> List (String, Json)
missFields place note =
  let base = [("matches", jArray []), ("note", JString note)]
  if lineExists place.plText place.plLine then
    base
      ++ [
        (
          "identifiersOnLine",
          jArray
            (map
              ((name, col) =>
                jObject [("name", JString name), ("col", JInt col)])
              (columnsOf
                place.plText
                (tokensOnLine place.plTokens place.plLine))),
        ),
      ]
  else
    base

incompleteFields : List (String, Json) -> List (String, Json)
incompleteFields [] = []
incompleteFields fields = [("incomplete", jObject fields)]

-- What the snapshot of the project does not hold.
unparsedFields : Snapshot -> List (String, Json)
unparsedFields snap =
  let coverage = coverageOf snap
  let files = coverage.cvUnparsed
  (if isEmpty files then
      []
    else
      [
        ("unparsedFiles", jArray (map JString (take mostUnread files))),
        ("unparsedCount", JInt (length files)),
      ])
    ++ (if coverage.cvWhole then [] else [("fileLimitReached", JBool True)])

-- The files and projects not read that an answer names. Any past these are counted:
-- a checkout can hold hundreds, and they are not what was asked.
mostUnread : Int
mostUnread = 5

-- The projects [dirs], those nearest the top first.
otherProjectsOf : Int -> List String -> List (String, Json)
otherProjectsOf _ [] = []
otherProjectsOf most dirs =
  let nearest = sortOn (dir => (length (split "/" dir), dir)) dirs
  [
    ("otherProjects", jArray (map JString (take most nearest))),
    ("otherProjectsCount", JInt (length dirs)),
  ]

-- What a search of the project did not enter.
otherProjectFields : Snapshot -> Scope -> List (String, Json)
otherProjectFields snap scope = match (coverageOf snap).cvOthers
  _ if scope == InLibrary => []
  dirs => otherProjectsOf mostUnread dirs

-- What an answer about the uses or impls of [target] may lack: files that do not
-- parse, projects that read this one, and identifiers spelled as it that the index
-- does not account for ([unknown]).
coverageFields : Snapshot -> Target -> List Site -> List (String, Json)
coverageFields snap target unknown =
  (match target
      OfSymbol s => unparsedFields snap ++ dependentFields snap s
      -- a local is used in its own declaration only
      OfLocal _ _ => [])
    ++ (if isEmpty unknown then
      []
    else
      [
        ("unresolvedNames", jArray (locations snap (take 100 unknown))),
        ("unresolvedCount", JInt (length unknown)),
      ])

-- A name its module does not export, or the library's, is not read from here.
dependentFields : Snapshot -> Symbol -> List (String, Json)
dependentFields snap s = match (coverageOf snap).cvDependents
  -- each may hold a use, and is a call to make
  dirs if s.syPublic && not s.syLibrary => otherProjectsOf 20 dirs
  _ => []

-- ── medaka_find ────────────────────────────────────────────────────────

export
definitionReply : Session -> String -> Json -> <IO> Result String Json
definitionReply session stdlibDir args = do
  subject <- subjectOf "medaka_find" session stdlibDir args
  Ok (match subject
    BySymbol snap symbol => definitionOf snap identity (OfSymbol symbol)
    Undecided snap name symbols => undecided snap name symbols
    ByPlace place => match place.plAt
      AtColumn col => definitionAt place col
      AtName name => overColumns place name (definitionAt place))

-- One answer per identifier of the name [name] on the line.
overColumns : Place -> String -> (Int -> <e> Json) -> <e> Json
overColumns place name answer =
  let line = place.plLine
  let columns =
    columnsOf
      place.plText
      (filter (t => t.tkText == name) (tokensOnLine place.plTokens line))
  match columns
    [] =>
      if lineExists place.plText line then
        jObject
          (missFields
            place
            "no identifier named '\{name}' on line \{intToString line} of '\{place.plFile}'")
      else
        jObject
          (missFields
            place
            "line \{intToString line} does not exist in '\{place.plFile}'")
    [(_, col)] => answer col
    many => jObject [
      ("ambiguous", JBool True),
      ("symbol", JString name),
      (
        "matches",
        jArray
          (map
            ((_, col) => jObject [("col", JInt col), ("result", answer col)])
            many),
      ),
    ]

answerAt : Place -> Int -> Answer
answerAt place col = match tokenAt place.plText place.plTokens place.plLine col
  None => NoName
  Some tok => targetAt place.plSnap place.plPath place.plTokens tok

-- The file the caller asked about keeps the spelling the caller gave it.
asAsked : Place -> String -> String
asAsked place path = if path == place.plPath then place.plFile else path

definitionAt : Place -> Int -> Json
definitionAt place col = match answerAt place col
  Names target => definitionOf place.plSnap (asAsked place) target
  other => missOrMany place col other

definitionOf : Snapshot -> (String -> String) -> Target -> Json
definitionOf snap uri target = match definitionSite snap target
  Some site => jArray [location snap uri site]
  None => jObject [
    ("matches", jArray []),
    (
      "note",
      JString
        "a local binding of its own declaration, whose place this index does not have",
    ),
  ]

missOrMany : Place -> Int -> Answer -> Json
missOrMany place col answer =
  let at = "line \{intToString (place.plLine + 1)} col \{intToString col}"
  match answer
    OneOf why targets =>
      let snap = place.plSnap
      jObject
        ([
            ("ambiguous", JBool True),
            ("note", JString why),
            ("matches", jArray (map (targetRow snap (asAsked place)) targets)),
          ]
          ++ incompleteFields (unparsedFields snap))
    Unbound name =>
      jObject
        (missFields
            place
            "`\{name}` at \{at} has no declaration in the project, its dependencies or the standard library"
          ++ incompleteFields (unparsedFields place.plSnap))
    _ =>
      let unknown = match tokenAt place.plText place.plTokens place.plLine col
        Some tok if isUnaccounted place.plSnap place.plPath tok =>
          Some tok.tkText
        _ => None
      let note = match unknown
        _ if any (== place.plPath) (coverageOf place.plSnap).cvUnparsed =>
          "'\{place.plFile}' does not parse, so what its names mean is not known; medaka_check says why"
        Some name =>
          "what `\{name}` at \{at} names is not known to this index; medaka_explain gives its type"
        None => "no symbol at \{at}"
      jObject (missFields place note)

targetRow : Snapshot -> (String -> String) -> Target -> Json
targetRow snap uri (OfSymbol s) =
  jObject (symbolFields snap uri s (definitionSite snap (OfSymbol s)))
targetRow _ _ (OfLocal _ name) =
  jObject [("name", JString name), ("kind", JString "local")]

-- ── medaka_find ────────────────────────────────────────────────────────

{- | How much the project's other files use what [file] exports, as a text and the
   document it says: an agent asks this before it removes an `export`, or to see what
   of a module is dead.  An import of a name counts as a use of it.

   A name is said to be used nowhere only where the index accounts for every place
   spelled like it; otherwise it is listed apart, with the number of places in doubt. -}
export
fileUsesReply : Session -> String -> Json -> <IO> Result String (String, Json)
fileUsesReply session stdlibDir args = match textField "file" args
  None => Err "medaka_find: the uses of a file's exports need the `file`"
  Some file =>
    let snap = openSnapshot session stdlibDir file
    match pathInSnapshot snap file
      None =>
        Err "medaka_find: '\{file}' is not a .mdk file of the project it is in"
      Some path =>
        let declared =
          filter (s => pathOfSite s.sySite == path) (allSymbols snap)
        let rows =
          map (usedElsewhere snap path) (filter (s => s.syPublic) declared)
        let unused = filter (r => r.euUses == 0 && r.euDoubtful == 0) rows
        let doubtful = filter (r => r.euUses == 0 && r.euDoubtful > 0) rows
        let used = filter (r => r.euUses > 0) rows
        let named r =
          let owned =
            option
              r.euSymbol.syName
              (owner => "\{owner}.\{r.euSymbol.syName}")
              r.euSymbol.syOwner
          match r.euSymbol.syKind
            KindValue => owned
            kind => "\{owned} (\{kindName kind})"
        let section title found render = match found
          [] => []
          _ => "\{title} (\{intToString (length found)}):" :: render found
        -- A file that does not parse may hold the one use of a name.
        let missing = incompleteFields (unparsedFields snap)
        let headline =
          "\{file} exports \{intToString (length rows)} names. Their uses in the other files of the project at \{snapshotRoot snap}, an import of a name counted as a use:"
        let text =
          join
            "\n"
            (incompleteLines (jObject missing)
              ++ [headline]
              ++ section "Used by no other file" unused (found => [
                "  \{join ", " (map named found)}",
              ])
              ++ section
                "Not decided"
                doubtful
                (map (r =>
                  "  \{named r}: \{intToString r.euDoubtful} places elsewhere are spelled like it and the index does not say what they mean"))
              ++ section
                "Used by other files"
                used
                (map (r =>
                  "  \{named r}: \{intToString r.euUses} in \{counted r.euFiles "file" "files"}")))
        let row r = jObject [
          ("name", JString r.euSymbol.syName),
          ("kind", JString (kindName r.euSymbol.syKind)),
          ("uses", JInt r.euUses),
          ("files", JInt r.euFiles),
          ("doubtful", JInt r.euDoubtful),
        ]
        Ok (
          text,
          jObject
            ([
                ("file", JString file),
                ("exports", jArray (map row rows)),
                ("private", JInt (length declared - length rows)),
              ]
              ++ missing),
        )

-- What the other files of a project make of one export of a file.
data ExportUse = ExportUse {
  euSymbol : Symbol,
  euUses : Int,
  euFiles : Int,
  -- places elsewhere spelled like it that the index does not account for
  euDoubtful : Int,
}

usedElsewhere : Snapshot -> String -> Symbol -> ExportUse
usedElsewhere snap path s =
  let found = references snap False (OfSymbol s)
  let elsewhere = filter (site => pathOfSite site /= path)
  let sites =
    elsewhere
      (mergeSites (mergeSites found.rfSites found.rfOperators) found.rfImports)
  ExportUse {
    euSymbol = s,
    euUses = length sites,
    euFiles = length (unique (map pathOfSite sites)),
    euDoubtful =
      length (elsewhere found.rfPossible)
        + length (elsewhere found.rfUnaccounted)
        + length (elsewhere (map fst found.rfUnplaced)),
  }

pathOfSite : Site -> String
pathOfSite (Site path _) = path

counted : Int -> String -> String -> String
counted 1 one _ = "1 \{one}"
counted n _ many = "\{intToString n} \{many}"

-- [readers] decides the uses of a field's name that the index cannot: `None` where it
-- decides nothing.  [mentions] gives the places where a comment or a string holds a
-- name: those that write it as a name, how many more have the word, and the number of
-- files with its text when they were too many to read for it.
export
referencesReply : (Snapshot -> Target -> <IO> Option (List Site)) ->
  (Snapshot -> String -> (List Site, Int, Int)) ->
  Session ->
  String ->
  Json ->
  <IO> Result String Json
referencesReply readers mentions session stdlibDir args = do
  subject <- subjectOf "medaka_find" session stdlibDir args
  let answer snap target =
    let found =
      references snap (boolField "includeDeclaration" True args) target
    let (decided, elsewhere) = match found.rfPossible
      [] => (found, 0)
      possible => match readers snap target
        Some read => (
          { found |
            rfSites = mergeSites found.rfSites (sortOn siteOrder read),
            rfPossible = [],
          },
          length possible - length read,
        )
        None => (found, 0)
    -- A local is named in its own declaration, which the answer has whole.
    let mentioned = match target
      OfSymbol s => mentions snap s.syName
      OfLocal _ _ => ([], 0, 0)
    referencesOf
      snap
      (limitOf 1000 100000 args)
      target
      decided
      elsewhere
      mentioned
  Ok (match subject
    BySymbol snap symbol => answer snap (OfSymbol symbol)
    Undecided snap name symbols => undecided snap name symbols
    ByPlace place =>
      let at col = match answerAt place col
        Names target => answer place.plSnap target
        other => missOrMany place col other
      match place.plAt
        AtColumn col => at col
        AtName name => overColumns place name at)

-- [elsewhere] counts the places with a field of the name that a check found to be
-- another record's.  [named] are the places where a comment or a string writes the
-- name, and [worded] counts the other places of comments and strings with the word;
-- [unread] files have its text and were not read for it.
referencesOf : Snapshot ->
  Int ->
  Target ->
  References ->
  Int ->
  (List Site, Int, Int) ->
  Json
referencesOf snap limit target found elsewhere (named, worded, unread) =
  let sites =
    mergeSites (mergeSites found.rfSites found.rfOperators) found.rfImports
  let total = length sites
  let rows = jArray (locations snap (take limit sites))
  let missing =
    (if total > limit then
        [("limitReached", JInt limit), ("total", JInt total)]
      else
        [])
      ++ (if isEmpty found.rfUnplaced then
        []
      else
        [
          (
            "unplacedUses",
            jArray (map unplacedRow (take limit found.rfUnplaced)),
          ),
        ])
      ++ (if isEmpty found.rfPossible then
        []
      else
        [
          ("possibleFieldUses", JInt (length found.rfPossible)),
          (
            "possibleUses",
            jArray (locations snap (take limit found.rfPossible)),
          ),
          (
            "note",
            JString
              "possibleFieldUses counts accesses to a field of this name that may be another record's, or the read of a `Ref`; the type before the `.` decides. A check of the project tells them apart when the project has no errors of its own",
          ),
        ])
      ++ (if isEmpty found.rfSpellings then
        []
      else
        [("usesWithoutName", jArray (map JString found.rfSpellings))])
      ++ coverageFields snap target found.rfUnaccounted
  let decided = match elsewhere
    0 => []
    n => [("otherRecordsUses", JInt n)]
  -- Said only of a search that left nothing undecided.  The library's own files are
  -- not listed, so a name of it may have no place here.
  let unused = match (total, target)
    (0, OfSymbol s) if isEmpty missing => [
      (
        "unused",
        JString
          "the \{kindName s.syKind} `\{s.syName}` of \{if s.syLibrary then "the library's " else ""}`\{s.syModule}`",
      ),
    ]
    _ => []
  -- The library's own files are not listed, so the answer says where the name is.
  let declared = match target
    OfSymbol s if s.syLibrary =>
      [("libraryDeclaration", location snap documentUri s.sySite)]
    _ => []
  let mentioned =
    if unread > 0 then
      [("mentions", jObject [("unreadFiles", JInt unread)])]
    else if isEmpty named && worded == 0 then
      []
    else
      [
        (
          "mentions",
          jObject [
            ("named", jArray (locations snap (take mostMentions named))),
            ("namedCount", JInt (length named)),
            ("others", JInt worded),
          ],
        ),
      ]
  if isEmpty missing
    && isEmpty decided
    && isEmpty unused
    && isEmpty declared
    && isEmpty mentioned then
    rows
  else
    jObject
      ([("locations", rows)]
        ++ declared
        ++ unused
        ++ decided
        ++ mentioned
        ++ (if isEmpty missing then [] else [("incomplete", jObject missing)]))

-- The places of comments and strings one answer lists.
mostMentions : Int
mostMentions = 40

-- A use the index knows of but cannot point at, by the lines of its declaration.
unplacedRow : (Site, Int) -> Json
unplacedRow (Site path (Loc _ first _ last _), count) = jObject [
  ("uri", JString (documentUri path)),
  ("firstLine", JInt (first - 1)),
  ("lastLine", JInt (last - 1)),
  ("count", JInt count),
]

mergeSites : List Site -> List Site -> List Site
mergeSites [] ys = ys
mergeSites xs [] = xs
mergeSites (x :: xs) (y :: ys) =
  if siteOrder x <= siteOrder y then
    x :: mergeSites xs (y :: ys)
  else
    y :: mergeSites (x :: xs) ys

-- ── medaka_find ───────────────────────────────────────────────────

export
implementationsReply : Session -> String -> Json -> <IO> Result String Json
implementationsReply session stdlibDir args = do
  subject <- subjectOf "medaka_find" session stdlibDir args
  let limit = limitOf 200 100000 args
  Ok (match subject
    BySymbol snap symbol => implementationsOf snap limit symbol
    Undecided snap name symbols => undecided snap name symbols
    ByPlace place =>
      let at col = match answerAt place col
        Names (OfSymbol s) => implementationsOf place.plSnap limit s
        Names (OfLocal _ name) =>
          jObject (missFields place "`\{name}` is a local binding")
        other => missOrMany place col other
      match place.plAt
        AtColumn col => at col
        AtName name => overColumns place name at)

implementationsOf : Snapshot -> Int -> Symbol -> Json
implementationsOf snap limit symbol = match implementations snap symbol
  None => jObject [
    ("implementations", jArray []),
    (
      "note",
      JString
        "`\{symbol.syName}` is a \{kindName symbol.syKind}; an interface, one of its methods, or a type has implementations",
    ),
  ]
  Some rows =>
    let missing =
      (if length rows > limit then [("limitReached", JInt limit)] else [])
        ++ coverageFields snap (OfSymbol symbol) (unaccountedImpls snap symbol)
    jObject
      ([
          ("name", JString symbol.syName),
          ("kind", JString (kindName symbol.syKind)),
          ("total", JInt (length rows)),
          (
            "implementations",
            jArray
              (map
                (implementationRow snap (symbol.syKind == KindMethod))
                (take limit rows)),
          ),
        ]
        ++ incompleteFields missing)

-- An `impl` of a method is written with its interface's name.
unaccountedImpls : Snapshot -> Symbol -> List Site
unaccountedImpls snap symbol =
  flatMap (s => unaccounted snap (OfSymbol s)) (implSubjects snap symbol)

implementationRow : Snapshot -> Bool -> Implementation -> Json
implementationRow snap ofMethod i =
  let method = match i.imMethod
    Some site => [("method", rangeOf snap site)]
    None => if ofMethod then [("usesDefault", JBool True)] else []
  let (Site path _) = i.imSite
  jObject
    ([
        ("header", JString i.imHeader),
        ("interface", JString i.imInterface),
        ("uri", JString path),
        ("range", rangeOf snap i.imSite),
      ]
      ++ method
      ++ flag "derived" i.imDerived
      ++ flag "library" i.imLibrary)

flag : String -> Bool -> List (String, Json)
flag name on = if on then [(name, JBool True)] else []

-- ── medaka_find, searching ────────────────────────────────────────────────

-- Whether a medaka_find call searches the project; without a query it outlines
-- one file.
export
asksForSearch : Json -> Bool
asksForSearch args = isSome (fieldStr "query" args)

export
searchReply : Session -> String -> Json -> <IO> Result String Json
searchReply session stdlibDir args = do
  let text = optionOr "" (fieldStr "query" args)
  let words = queryTerms text
  let typed = isTypeQuery text
  -- Several words, or a type, describe a declaration; one word is a part of its name.
  let described = (typed || contains " " (trim text)) && not (isEmpty words)
  asked <- scopeOf (fieldStr "scope" args)
  let scope =
    if described && isNone (fieldStr "scope" args) then Everywhere else asked
  kind <- kindOf (textField "kind" args)
  let exportedOnly = boolField "exported" False args
  let wanted = Filter {
    fiText = text,
    fiKind = kind,
    fiScope = scope,
    fiExported = exportedOnly,
  }
  let home =
    openSnapshot session stdlibDir (optionOr "." (textField "file" args))
  -- The projects below that of a call with no file are not searched, and their files
  -- are read for what is asked: a part of a name as written, with a capital, or in
  -- small letters; each word of a description.
  let part = optionOr text (last (split "." (trim text)))
  let spelled body w = contains w body || contains (capitalize w) body
  let holds body =
    if described then
      all (spelled body) words
    else
      spelled body part || contains (toLower part) body
  let below =
    if isSome (textField "file" args) || part == "" || scope == InLibrary then
      []
    else
      othersWith home holds
  -- A part of a name that the call's own project does not hold is answered from the
  -- one project below whose files do.
  let snap = match below
    [dir] if not described && isEmpty (search home wanted) =>
      openSnapshot session stdlibDir dir
    _ => home
  let heldBelow = if snapshotId snap == snapshotId home then below else []
  start <- startOf snap (textField "cursor" args)
  let named = if described then [] else search snap wanted
  -- A word that is part of no name may still be in a signature or a doc comment.
  let byWords =
    described || isEmpty named && not (isEmpty words) && not (contains "." text)
  -- The language is strict: a search by name does not pay for one by words.
  let matched =
    if byWords then
      searchWords snap wanted typed words
    else
      WordMatch { wmSymbols = [], wmHeld = 0 }
  let found = if byWords then matched.wmSymbols else named
  let total = length found
  let inLibrary =
    if described || isSome (fieldStr "scope" args) || isEmpty words then
      0
    else
      length (search snap { wanted | fiScope = InLibrary, fiExported = True })
  let end = start + limitOf 50 500 args
  let page = detailsOf docsAbove snap (take (end - start) (drop start found))
  let withBody = boolField "body" False args
  Ok
    (jObject
      ([
          ("snapshot", JString (snapshotId snap)),
          ("total", JInt total),
          ("symbols", jArray (map (searchRow snap withBody) page)),
        ]
        ++ (if byWords then
          [
            ("matchedWords", jArray (map JString words)),
            ("wordsHeld", JInt matched.wmHeld),
            ("inSignature", JBool typed),
          ]
        else
          [])
        ++ (if end < total then
          [("nextCursor", JString "\{snapshotId snap}:\{intToString end}")]
        else
          [])
        ++ (if isEmpty heldBelow then
          []
        else
          [("heldBelow", jArray (map JString heldBelow))])
        ++ (if inLibrary == 0 then [] else [("heldInLibrary", JInt inLibrary)])
        ++ incompleteFields
          (unparsedFields snap ++ otherProjectFields snap scope)))

scopeOf : Option String -> Result String Scope
scopeOf None = Ok InProject
scopeOf (Some "project") = Ok InProject
scopeOf (Some "library") = Ok InLibrary
scopeOf (Some "all") = Ok Everywhere
scopeOf (Some other) =
  Err
    "medaka_find: 'scope' is \"project\", \"library\" or \"all\", not '\{other}'"

kindOf : Option String -> Result String (Option SymbolKind)
kindOf None = Ok None
kindOf (Some name) = match find (k => kindName k == name) symbolKinds
  Some k => Ok (Some k)
  None =>
    Err
      "medaka_find: 'kind' is one of \{join ", " (map kindName symbolKinds)}, not '\{name}'"

startOf : Snapshot -> Option String -> Result String Int
startOf _ None = Ok 0
startOf snap (Some cursor) = match split ":" cursor
  [id, place] if id == snapshotId snap => match stringToInt place
    Some n if n >= 0 => Ok n
    _ => Err staleCursor
  _ => Err staleCursor

staleCursor : String
staleCursor =
  "medaka_find: this cursor belongs to other sources; repeat the search without 'cursor'"

searchRow : Snapshot -> Bool -> Detail -> Json
searchRow snap withBody d =
  let s = d.dtSymbol
  jObject
    (symbolFields snap identity s (Some d.dtSite)
      ++ [("signature", JString d.dtSignature)]
      ++ (if d.dtDoc == "" then [] else [("doc", JString d.dtDoc)])
      ++ (if withBody then
        [("body", JString (declarationText snap s))]
      else
        []))

symbolFields : Snapshot ->
  (String -> String) ->
  Symbol ->
  Option Site ->
  List (String, Json)
symbolFields snap uri s site =
  let (at@(Site path _)) = optionOr s.sySite site
  [
      ("handle", JString (handleOf snap s)),
      ("name", JString s.syName),
      ("kind", JString (kindName s.syKind)),
      ("module", JString s.syModule),
    ]
    ++ (match s.syOwner
      Some owner => [("owner", JString owner)]
      None => [])
    ++ [
      ("public", JBool s.syPublic),
      ("uri", JString (uri path)),
      ("range", rangeOf snap at),
    ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "lookup" false) (mem "sortOn" false) (mem "span" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("char") ((mem "toUpperAscii" false))))
(DUse false (UseGroup ("string") ((mem "capitalize" false) (mem "chars" false) (mem "contains" false) (mem "fromChars" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "stripSuffix" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToUtf16Position" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "incompleteLines" false) (mem "intField" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Answer" true) (mem "Coverage" true) (mem "Detail" true) (mem "Filter" true) (mem "HandleError" true) (mem "Implementation" true) (mem "References" true) (mem "Scope" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "Tok" true) (mem "coverageOf" false) (mem "declarationText" false) (mem "codeTokens" false) (mem "definitionSite" false) (mem "detailsOf" false) (mem "handleOf" false) (mem "implementations" false) (mem "implSubjects" false) (mem "isUnaccounted" false) (mem "manifests" false) (mem "kindName" false) (mem "lineAt" false) (mem "named" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "references" false) (mem "resolveHandle" false) (mem "search" false) (mem "siteOrder" false) (mem "snapshotId" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "symbolKinds" false) (mem "targetAt" false) (mem "tokenAt" false) (mem "tokensOnLine" false) (mem "unaccounted" false) (mem "allSymbols" false) (mem "hasIdentifier" false) (mem "othersWith" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "word_search") ((mem "WordMatch" true) (mem "isTypeQuery" false) (mem "queryTerms" false) (mem "searchWords" false))))
(DTypeSig true "placeProperties" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "placeProperties" () (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "name"))) (ELit (LString "string"))) (ELit (LString "A declared name. To narrow it, write its module, its owner or a kind before it: `map.get`, `Map.get`, `Gate.name`, `field Gate.name`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "file"))) (ELit (LString "string"))) (ELit (LString "Alone: the file to outline. With `line`: the file. With `name` or `query`: a place in the project to look in (default: the server's project)."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "line"))) (ELit (LString "integer"))) (ELit (LString "With `file`, for a local or instead of `name`: the line, from 1."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "col"))) (ELit (LString "integer"))) (ELit (LString "The column on `line`, from 0, in UTF-16 units."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "symbol"))) (ELit (LString "string"))) (ELit (LString "The name on `line`, instead of `col`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "handle"))) (ELit (LString "string"))) (ELit (LString "Instead of a name or a place: the `handle` a `query` answer gave.")))))
(DTypeSig false "limitProperty" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "limitProperty" ((PVar "fallback")) (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most rows to return (default ")) (EApp (EVar "$core.display") (EVar "fallback"))) (ELit (LString ").")))))
(DTypeSig true "findSchema" (TyCon "Json"))
(DFunDef false "findSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "what"))) (ELit (LString "string"))) (ELit (LString "With a name or a place: \"uses\" (default, the declaration among them), \"definition\" or \"impls\". With a `file` alone, \"uses\": how much other files use each of its exports."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "query"))) (ELit (LString "string"))) (ELit (LString "Instead of `name`: part of a name, in any case, to list declarations; `module.name` narrows to a module; empty lists all. Several words, or a type, find the declarations whose name, signature or doc comment holds each word: `join strings separator`, `List a -> Int -> Option a`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "kind"))) (ELit (LString "string"))) (ELit (LString "With `query`: value, type, interface, constructor, field, method or effect."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "scope"))) (ELit (LString "string"))) (ELit (LString "With `query`: \"project\" (default for a part of a name), \"library\" or \"all\" (default for several words)."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "exported"))) (ELit (LString "boolean"))) (ELit (LString "With `query`: exported names only."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "body"))) (ELit (LString "boolean"))) (ELit (LString "With `query`: include the source text."))) (EApp (EVar "limitProperty") (ELit (LString "1000 uses, 50 declarations"))) (EApp (EApp (EApp (EVar "property") (ELit (LString "cursor"))) (ELit (LString "string"))) (ELit (LString "With `query`: the `nextCursor` of the page before.")))))) (EListLit)))
(DTypeSig true "boolField" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "boolField" ((PVar "key") (PVar "fallback") (PVar "args")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "fallback"))))
(DTypeSig true "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "limitOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "Int")))))
(DFunDef false "limitOf" ((PVar "fallback") (PVar "most") (PVar "args")) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "min") (EVar "most")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args"))))))
(DData Private "Subject" () ((variant "BySymbol" (ConPos (TyCon "Snapshot") (TyCon "Symbol"))) (variant "ByPlace" (ConPos (TyCon "Place"))) (variant "Undecided" (ConPos (TyCon "Snapshot") (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))) ())
(DData Private "Place" () ((variant "Place" (ConNamed (field "plSnap" (TyCon "Snapshot")) (field "plFile" (TyCon "String")) (field "plPath" (TyCon "String")) (field "plText" (TyCon "String")) (field "plTokens" (TyApp (TyCon "List") (TyCon "Tok"))) (field "plLine" (TyCon "Int")) (field "plAt" (TyCon "At"))))) ())
(DData Private "At" () ((variant "AtColumn" (ConPos (TyCon "Int"))) (variant "AtName" (ConPos (TyCon "String")))) ())
(DTypeSig false "subjectOf" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Subject"))))))))
(DFunDef false "subjectOf" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "handle"))) (EVar "args")) (arm (PCon "Some" (PVar "handle")) () (EMatch (EApp (EApp (EApp (EVar "resolveHandle") (EVar "session")) (EVar "stdlibDir")) (EVar "handle")) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "symbol"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "snap")) (EVar "symbol")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "handleRefusal") (EVar "handle")) (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "name"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "written")) (PCon "None")) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))))) (DoLet false false (PVar "name") (EMatch (ETuple (EApp (EApp (EVar "named") (EVar "snap")) (EVar "written")) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (arm (PTuple (PList) (PCon "Some" (PVar "file"))) () (EApp (EApp (EApp (EVar "unqualified") (EVar "snap")) (EVar "file")) (EVar "written"))) (arm PWild () (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "declaredIn") (EVar "snap")) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (EApp (EApp (EVar "named") (EVar "snap")) (EVar "name"))) (arm (PList) () (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "below") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "snap")) (EVar "name"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EApp (EApp (EVar "nearNames") (EVar "snap")) (EVar "name"))))))) (arm (PList (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "snap")) (EVar "symbol")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Undecided") (EVar "snap")) (EApp (EVar "trim") (EVar "name"))) (EVar "several")))))))) (arm PWild () (EApp (EApp (EVar "map") (EVar "ByPlace")) (EApp (EApp (EApp (EApp (EVar "placeOf") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))))))))
(DTypeSig false "missed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "missed" ((PVar "tool") (PVar "snap") (PVar "name") (PVar "more")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": nothing is declared with the name `"))) (EApp (EVar "$core.display") (EApp (EVar "trim") (EVar "name")))) (ELit (LString "` in the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " or in the library. "))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))
(DTypeSig false "below" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Subject")))))))))
(DFunDef false "below" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "trim") (EVar "name"))) (DoLet false false (PVar "segment") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written"))))) (DoLet false false (PVar "word") (EApp (EApp (EVar "optionOr") (EVar "segment")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "segment"))))) (DoExpr (EMatch (EApp (EApp (EVar "othersWith") (EVar "snap")) (EApp (EVar "hasIdentifier") (EVar "word"))) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EApp (EApp (EVar "nearNames") (EVar "snap")) (EVar "name"))))) (arm (PList (PVar "dir")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "named") (EVar "inner")) (EVar "name")) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Nor in the project at ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ", the one project below it with `"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` in a file. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "nearNames") (EVar "inner")) (EVar "name")))) (ELit (LString "")))))) (arm (PList (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "inner")) (EVar "symbol")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Undecided") (EVar "inner")) (EApp (EVar "trim") (EVar "name"))) (EVar "several")))))))) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "dirs")) (EVar "mostOthers")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "dirs")) (EVar "mostOthers"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` is in files of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "dirs"))))) (ELit (LString " projects below it, which were not searched: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostOthers")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Pass one as `file`"))))))))))))
(DTypeSig false "mostOthers" (TyCon "Int"))
(DFunDef false "mostOthers" () (ELit (LInt 6)))
(DTypeSig false "nearNames" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearNames" ((PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "part") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "name")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "search") (EVar "snap")) (ERecordCreate "Filter" ((fa "fiText" (EVar "part")) (fa "fiKind" (EVar "None")) (fa "fiScope" (EVar "Everywhere")) (fa "fiExported" (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EVar "take") (EVar "nearMost")) (EVar "found")) (arm (PList) () (ELit (LString "medaka_find {\"query\": ...} finds names by a part; a local is addressed by `file`, `line` and `symbol`"))) (arm (PVar "near") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "found")) (EVar "nearMost")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "found")) (EVar "nearMost"))))) (ELit (LString " more (medaka_find {\"query\": \""))) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString "\"} lists them)"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared names that hold `")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "addressOf") (EVar "found"))) (EVar "near"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Call again with one of them; a local is addressed by `file`, `line` and `symbol`"))))))))))
(DTypeSig false "nearMost" (TyCon "Int"))
(DFunDef false "nearMost" () (ELit (LInt 8)))
(DTypeSig false "declaredIn" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "declaredIn" ((PVar "snap") (PVar "file") (PVar "symbols")) (EMatch (EApp (EApp (EVar "andThen") (EVar "file")) (EApp (EVar "pathInSnapshot") (EVar "snap"))) (arm (PCon "None") () (EVar "symbols")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "pathOfSite") (EFieldAccess (EVar "s") "sySite")) (EVar "path")))) (EVar "symbols")) (arm (PList) () (EVar "symbols")) (arm (PVar "here") () (EVar "here"))))))
(DTypeSig false "unqualified" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))))
(DFunDef false "unqualified" ((PVar "snap") (PVar "file") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "kind") (PVar "dotted")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "name"))) (arm (PList (PVar "word") (PVar "rest")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " "))) (EVar "rest"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "name")))))) (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file"))) (EApp (EVar "sourceText") (EVar "snap"))))) (DoExpr (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "dotted")) (arm (PCons (PVar "qualifier") (PAs "rest" (PCons PWild PWild))) () (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "importedAs") (EVar "qualifier"))) (EApp (EVar "lines") (EVar "text"))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "rest")))) (ELit (LString "")))) (arm (PList) () (EVar "name")))) (arm PWild () (EVar "name"))))))
(DTypeSig false "importedAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importedAs" ((PVar "qualifier") (PVar "line")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "line")))) (arm (PList (PLit (LString "import")) (PVar "path") (PLit (LString "as")) (PVar "alias")) () (EIf (EBinOp "==" (EVar "alias") (EVar "qualifier")) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (arm (PCons (PLit (LString "import")) (PCons (PVar "path") PWild)) () (EBlock (DoLet false false (PVar "m") (EMatch (EApp (EApp (EVar "split") (ELit (LString ".{"))) (EVar "path")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EVar "before")) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".*"))) (EVar "path")))))) (DoLet false false (PVar "derived") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "capitalized")) (EApp (EApp (EVar "split") (ELit (LString "_"))) (EApp (EApp (EVar "optionOr") (EVar "m")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "m")))))))) (DoExpr (EIf (EBinOp "==" (EVar "derived") (EVar "qualifier")) (EApp (EVar "Some") (EVar "m")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "capitalized" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalized" ((PVar "word")) (EMatch (EApp (EVar "chars") (EVar "word")) (arm (PCons (PVar "c") (PVar "rest")) () (EApp (EVar "fromChars") (EBinOp "::" (EApp (EVar "toUpperAscii") (EVar "c")) (EVar "rest")))) (arm (PList) () (ELit (LString "")))))
(DTypeSig false "undecided" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyCon "Json")))))
(DFunDef false "undecided" ((PVar "snap") (PVar "name") (PVar "symbols")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "symbols"))))) (ELit (LString " declarations are named `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; call again with the `name` of one"))))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "address")) (EApp (EVar "JString") (EApp (EApp (EVar "addressOf") (EVar "symbols")) (EVar "s")))) (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "identity")) (EVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s")))))))) (EVar "symbols")))))))
(DTypeSig false "addressOf" (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "addressOf" ((PVar "rivals") (PVar "s")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "rivals"))) (DoLet false true (PVar "isAlone") (ELam ((PVar "spell")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "spell") (EVar "r")) (EApp (EVar "spell") (EVar "s"))))) (EVar "others"))))) (DoExpr (EIf (EApp (EVar "isAlone") (EVar "byModule")) (EApp (EVar "byModule") (EVar "s")) (EIf (EApp (EVar "isAlone") (EVar "byOwner")) (EApp (EVar "byOwner") (EVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "byOwner") (EVar "s")))) (ELit (LString ""))))))))
(DTypeSig false "byModule" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "byModule" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DTypeSig false "byOwner" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "byOwner" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "byModule") (EVar "s")))))
(DTypeSig false "handleRefusal" (TyFun (TyCon "String") (TyFun (TyCon "HandleError") (TyCon "String"))))
(DFunDef false "handleRefusal" ((PVar "handle") (PCon "MalformedHandle")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "handle"))) (ELit (LString "' is not a symbol handle; medaka_find {\"query\": \"<name>\"} gives handles"))))
(DFunDef false "handleRefusal" (PWild (PCon "StaleHandle" (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the handle for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' belongs to other sources: a file changed since, or another server gave it. Search again with medaka_find {\"query\": \""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\"}"))))
(DTypeSig false "placeOf" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Place"))))))))
(DFunDef false "placeOf" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "file")) (PCon "Some" (PVar "line"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atOf") (EVar "tool")) (EVar "args"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": cannot read file '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam (PWild) (ELet false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file")) (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in"))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "tokens") (EApp (EVar "codeTokens") (EVar "text"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Place" ((fa "plSnap" (EVar "snap")) (fa "plFile" (EVar "file")) (fa "plPath" (EVar "path")) (fa "plText" (EVar "text")) (fa "plTokens" (EVar "tokens")) (fa "plLine" (EVar "line")) (fa "plAt" (EApp (EApp (EApp (EVar "settled") (EVar "text")) (EApp (EApp (EVar "tokensOnLine") (EVar "tokens")) (EVar "line"))) (EVar "at")))))))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": missing or invalid argument — give a 'name' (string); or 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string); or a 'handle' (string)")))))))
(DTypeSig false "atOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "At") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "atOf" ((PVar "tool") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "nameOnLine") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "name"))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtName") (EVar "name")) (EApp (EVar "Some") (EVar "col"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtColumn") (EVar "col")) (EVar "None")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "name"))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtName") (EVar "name")) (EVar "None"))))))
(DTypeSig false "nameOnLine" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameOnLine" ((PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PVar "symbol")) () (EApp (EVar "Some") (EVar "symbol"))) (arm (PCon "None") () (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "textField") (ELit (LString "name"))) (EVar "args"))) (ELam ((PVar "written")) (EApp (EApp (EVar "andThen") (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "written"))))) (ELam ((PVar "w")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "w"))))))))))
(DTypeSig false "settled" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyTuple (TyCon "At") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "At")))))
(DFunDef false "settled" ((PVar "text") (PVar "tokens") (PTuple (PCon "AtName" (PVar "name")) (PCon "Some" (PVar "col")))) (EBlock (DoLet false false (PVar "columns") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "columnsOf") (EVar "text")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")))) (EVar "tokens"))))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EVar "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EVar "columns")) (arm (PCons (PVar "nearest") PWild) () (EApp (EVar "AtColumn") (EVar "nearest"))) (arm (PList) () (EApp (EVar "AtName") (EVar "name")))))))
(DFunDef false "settled" (PWild PWild (PTuple (PVar "at") PWild)) (EVar "at"))
(DTypeSig true "targetOfCall" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Snapshot") (TyCon "Target")))))))))
(DFunDef false "targetOfCall" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EVar "Ok") (ETuple (EVar "snap") (EApp (EVar "OfSymbol") (EVar "symbol"))))) (arm (PCon "Undecided" PWild (PVar "name") (PVar "symbols")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "symbols"))))) (ELit (LString " declarations are named `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; give `name` as one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "addressOf") (EVar "symbols"))) (EVar "symbols"))))) (ELit (LString ""))))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false false (PVar "answers") (EApp (EApp (EVar "map") (EApp (EVar "answerAt") (EVar "place"))) (EApp (EVar "columnsAsked") (EVar "place")))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "place") "plLine")))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'")))) (DoExpr (EMatch (EApp (EVar "uniqueAnswers") (EVar "answers")) (arm (PList (PCon "Names" (PVar "target"))) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "plSnap") (EVar "target")))) (arm (PList (PCon "OneOf" (PVar "why") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PList (PCon "Unbound" (PVar "name"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no declaration in the project, its dependencies or the standard library"))))) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": that name stands for more than one thing on "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "; give `col`"))))) (arm PWild () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": no symbol there on "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": a type variable, an axis, a module's name or a keyword is none, and cannot be renamed; the names on it are "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString "")))))))))))))))
(DTypeSig false "columnsAsked" (TyFun (TyCon "Place") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "columnsAsked" ((PVar "place")) (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EListLit (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name"))))) (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText"))) (EApp (EVar "map") (EVar "snd"))))))
(DTypeSig false "uniqueAnswers" (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "uniqueAnswers" ((PList)) (EListLit))
(DFunDef false "uniqueAnswers" ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false true (PVar "same") (ELam ((PVar "b")) (EMatch (ETuple (EVar "a") (EVar "b")) (arm (PTuple (PCon "Names" (PVar "x")) (PCon "Names" (PVar "y"))) () (EBinOp "==" (EApp (EVar "targetKey") (EVar "x")) (EApp (EVar "targetKey") (EVar "y")))) (arm (PTuple (PCon "Unbound" (PVar "x")) (PCon "Unbound" (PVar "y"))) () (EBinOp "==" (EVar "x") (EVar "y"))) (arm (PTuple (PCon "NoName") (PCon "NoName")) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EBinOp "::" (EVar "a") (EApp (EVar "uniqueAnswers") (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "same") (EVar "b"))))) (EVar "rest")))))))
(DTypeSig false "targetKey" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "targetKey" ((PCon "OfSymbol" (PVar "s"))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))
(DFunDef false "targetKey" ((PCon "OfLocal" (PVar "key") PWild)) (EVar "key"))
(DTypeSig false "rangeOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Json"))))
(DFunDef false "rangeOf" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "jRangeOfLoc") (EApp (EVar "indexSource") (EApp (EApp (EVar "textRead") (EVar "snap")) (EVar "path")))) (EVar "loc")))
(DTypeSig false "textRead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "textRead" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookup") (EVar "path")) (EApp (EVar "manifests") (EVar "snap")))))))
(DTypeSig true "location" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Site") (TyCon "Json")))))
(DFunDef false "location" ((PVar "snap") (PVar "uri") (PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "site")))) (EApp (EApp (EVar "lineField") (EVar "snap")) (EVar "site")))))
(DTypeSig false "lineField" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "lineField" ((PVar "snap") (PVar "site")) (EMatch (EApp (EApp (EVar "lineAt") (EVar "snap")) (EVar "site")) (arm (PCon "Some" (PVar "row")) () (EListLit (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EApp (EVar "shown") (EApp (EVar "trim") (EVar "row"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "mostShown" (TyCon "Int"))
(DFunDef false "mostShown" () (ELit (LInt 200)))
(DTypeSig false "shown" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shown" ((PVar "row")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "row")) (EVar "mostShown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "mostShown")) (EVar "row")))) (ELit (LString "…"))) (EVar "row")))
(DTypeSig true "documentUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "documentUri" ((PVar "path")) (EApp (EVar "uriOfPath") (EApp (EVar "mcpDocumentKey") (EVar "path"))))
(DTypeSig false "locations" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "locations" (PWild (PList)) (EListLit))
(DFunDef false "locations" ((PVar "snap") (PCons (PCon "Site" (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false false (PTuple (PVar "here") (PVar "later")) (EApp (EApp (EVar "span") (ELam ((PCon "Site" (PVar "p") PWild)) (EBinOp "==" (EVar "p") (EVar "path")))) (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PAs "site" (PCon "Site" PWild (PVar "l")))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "documentUri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EVar "index")) (EVar "l")))) (EApp (EApp (EVar "lineField") (EVar "snap")) (EVar "site")))))) (EBinOp "::" (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")) (EVar "here"))) (EApp (EApp (EVar "locations") (EVar "snap")) (EVar "later"))))))
(DTypeSig false "columnOf" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Tok") (TyCon "Int"))))
(DFunDef false "columnOf" ((PVar "index") (PVar "tok")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "tok") "tkLoc")) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "unit")) () (EApp (EVar "Some") (EVar "unit"))))))))))))
(DTypeSig true "identifiersOnLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "identifiersOnLine" ((PVar "text") (PVar "line")) (EApp (EApp (EVar "columnsOf") (EVar "text")) (EApp (EApp (EVar "tokensOnLine") (EApp (EVar "codeTokens") (EVar "text"))) (EVar "line"))))
(DTypeSig false "columnsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "columnsOf" ((PVar "text") (PVar "tokens")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EFieldAccess (EVar "t") "tkText") (EApp (EApp (EVar "columnOf") (EVar "index")) (EVar "t"))))) (EVar "tokens")))))
(DTypeSig false "lineExists" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "lineExists" ((PVar "text") (PVar "line")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "text"))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "missFields" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "missFields" ((PVar "place") (PVar "note")) (EBlock (DoLet false false (PVar "base") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EVar "note"))))) (DoExpr (EIf (EApp (EApp (EVar "lineExists") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plLine")) (EBinOp "++" (EVar "base") (EListLit (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))))) (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")))))))) (EVar "base")))))
(DTypeSig false "incompleteFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "incompleteFields" ((PList)) (EListLit))
(DFunDef false "incompleteFields" ((PVar "fields")) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EVar "fields")))))
(DTypeSig false "unparsedFields" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "unparsedFields" ((PVar "snap")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "files") (EFieldAccess (EVar "coverage") "cvUnparsed")) (DoExpr (EBinOp "++" (EIf (EApp (EVar "isEmpty") (EVar "files")) (EListLit) (EListLit (ETuple (ELit (LString "unparsedFiles")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EApp (EApp (EVar "take") (EVar "mostUnread")) (EVar "files"))))) (ETuple (ELit (LString "unparsedCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "files")))))) (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))))))
(DTypeSig false "mostUnread" (TyCon "Int"))
(DFunDef false "mostUnread" () (ELit (LInt 5)))
(DTypeSig false "otherProjectsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "otherProjectsOf" (PWild (PList)) (EListLit))
(DFunDef false "otherProjectsOf" ((PVar "most") (PVar "dirs")) (EBlock (DoLet false false (PVar "nearest") (EApp (EApp (EVar "sortOn") (ELam ((PVar "dir")) (ETuple (EApp (EVar "length") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "dir"))) (EVar "dir")))) (EVar "dirs"))) (DoExpr (EListLit (ETuple (ELit (LString "otherProjects")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EApp (EApp (EVar "take") (EVar "most")) (EVar "nearest"))))) (ETuple (ELit (LString "otherProjectsCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "dirs"))))))))
(DTypeSig false "otherProjectFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Scope") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "otherProjectFields" ((PVar "snap") (PVar "scope")) (EMatch (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvOthers") (arm PWild ((GBool (EBinOp "==" (EVar "scope") (EVar "InLibrary")))) (EListLit)) (arm (PVar "dirs") () (EApp (EApp (EVar "otherProjectsOf") (EVar "mostUnread")) (EVar "dirs")))))
(DTypeSig false "coverageFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "coverageFields" ((PVar "snap") (PVar "target") (PVar "unknown")) (EBinOp "++" (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EBinOp "++" (EApp (EVar "unparsedFields") (EVar "snap")) (EApp (EApp (EVar "dependentFields") (EVar "snap")) (EVar "s")))) (arm (PCon "OfLocal" PWild PWild) () (EListLit))) (EIf (EApp (EVar "isEmpty") (EVar "unknown")) (EListLit) (EListLit (ETuple (ELit (LString "unresolvedNames")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (ELit (LInt 100))) (EVar "unknown"))))) (ETuple (ELit (LString "unresolvedCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "unknown"))))))))
(DTypeSig false "dependentFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "dependentFields" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvDependents") (arm (PVar "dirs") ((GBool (EBinOp "&&" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EApp (EApp (EVar "otherProjectsOf") (ELit (LInt 20))) (EVar "dirs"))) (arm PWild () (EListLit))))
(DTypeSig true "definitionReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "definitionReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EApp (EVar "definitionOf") (EVar "snap")) (EVar "identity")) (EApp (EVar "OfSymbol") (EVar "symbol")))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EApp (EVar "definitionAt") (EVar "place")) (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EApp (EVar "definitionAt") (EVar "place")))))))))))
(DTypeSig false "overColumns" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Json"))))))
(DFunDef false "overColumns" ((PVar "place") (PVar "name") (PVar "answer")) (EBlock (DoLet false false (PVar "line") (EFieldAccess (EVar "place") "plLine")) (DoLet false false (PVar "columns") (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")))) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EVar "line"))))) (DoExpr (EMatch (EVar "columns") (arm (PList) () (EIf (EApp (EApp (EVar "lineExists") (EFieldAccess (EVar "place") "plText")) (EVar "line")) (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no identifier named '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'"))))) (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " does not exist in '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'"))))))) (arm (PList (PTuple PWild (PVar "col"))) () (EApp (EVar "answer") (EVar "col"))) (arm (PVar "many") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EApp (EVar "answer") (EVar "col"))))))) (EVar "many")))))))))))
(DTypeSig false "answerAt" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyCon "Answer"))))
(DFunDef false "answerAt" ((PVar "place") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EVar "col")) (arm (PCon "None") () (EVar "NoName")) (arm (PCon "Some" (PVar "tok")) () (EApp (EApp (EApp (EApp (EVar "targetAt") (EFieldAccess (EVar "place") "plSnap")) (EFieldAccess (EVar "place") "plPath")) (EFieldAccess (EVar "place") "plTokens")) (EVar "tok")))))
(DTypeSig false "asAsked" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asAsked" ((PVar "place") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "place") "plPath")) (EFieldAccess (EVar "place") "plFile") (EVar "path")))
(DTypeSig false "definitionAt" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "definitionAt" ((PVar "place") (PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PVar "target")) () (EApp (EApp (EApp (EVar "definitionOf") (EFieldAccess (EVar "place") "plSnap")) (EApp (EVar "asAsked") (EVar "place"))) (EVar "target"))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))
(DTypeSig false "definitionOf" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Target") (TyCon "Json")))))
(DFunDef false "definitionOf" ((PVar "snap") (PVar "uri") (PVar "target")) (EMatch (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EVar "target")) (arm (PCon "Some" (PVar "site")) () (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "uri")) (EVar "site"))))) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (ELit (LString "a local binding of its own declaration, whose place this index does not have")))))))))
(DTypeSig false "missOrMany" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyFun (TyCon "Answer") (TyCon "Json")))))
(DFunDef false "missOrMany" ((PVar "place") (PVar "col") (PVar "answer")) (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EFieldAccess (EVar "place") "plLine") (ELit (LInt 1)))))) (ELit (LString " col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "OneOf" (PVar "why") (PVar "targets")) () (EBlock (DoLet false false (PVar "snap") (EFieldAccess (EVar "place") "plSnap")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EVar "why"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "targetRow") (EVar "snap")) (EApp (EVar "asAsked") (EVar "place")))) (EVar "targets"))))) (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EVar "snap")))))))) (arm (PCon "Unbound" (PVar "name")) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " has no declaration in the project, its dependencies or the standard library")))) (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EFieldAccess (EVar "place") "plSnap")))))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EMatch (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EVar "col")) (arm (PCon "Some" (PVar "tok")) ((GBool (EApp (EApp (EApp (EVar "isUnaccounted") (EFieldAccess (EVar "place") "plSnap")) (EFieldAccess (EVar "place") "plPath")) (EVar "tok")))) (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "note") (EMatch (EVar "unknown") (arm PWild ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "place") "plPath")))) (EFieldAccess (EApp (EVar "coverageOf") (EFieldAccess (EVar "place") "plSnap")) "cvUnparsed")))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "' does not parse, so what its names mean is not known; medaka_check says why")))) (arm (PCon "Some" (PVar "name")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " names is not known to this index; medaka_explain gives its type")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "no symbol at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EVar "note"))))))))))
(DTypeSig false "targetRow" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Target") (TyCon "Json")))))
(DFunDef false "targetRow" ((PVar "snap") (PVar "uri") (PCon "OfSymbol" (PVar "s"))) (EApp (EVar "jObject") (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "uri")) (EVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))
(DFunDef false "targetRow" (PWild PWild (PCon "OfLocal" PWild (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "local")))))))
(DTypeSig true "fileUsesReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "fileUsesReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "medaka_find: the uses of a file's exports need the `file`")))) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in"))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "pathOfSite") (EFieldAccess (EVar "s") "sySite")) (EVar "path")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EApp (EApp (EVar "usedElsewhere") (EVar "snap")) (EVar "path"))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "declared")))) (DoLet false false (PVar "unused") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "r") "euDoubtful") (ELit (LInt 0)))))) (EVar "rows"))) (DoLet false false (PVar "doubtful") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "r") "euDoubtful") (ELit (LInt 0)))))) (EVar "rows"))) (DoLet false false (PVar "used") (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp ">" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))))) (EVar "rows"))) (DoLet false true (PVar "named") (ELam ((PVar "r")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "option") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName")) (ELam ((PVar "owner")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName"))) (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syOwner"))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syKind") (arm (PCon "KindValue") () (EVar "owned")) (arm (PVar "kind") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owned"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString ")"))))))))) (DoLet false true (PVar "section") (ELam ((PVar "title")) (ELam ((PVar "found")) (ELam ((PVar "render")) (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "found"))))) (ELit (LString "):"))) (EApp (EVar "render") (EVar "found"))))))))) (DoLet false false (PVar "missing") (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EVar "snap")))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " exports "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "rows"))))) (ELit (LString " names. Their uses in the other files of the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString ", an import of a name counted as a use:")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "incompleteLines") (EApp (EVar "jObject") (EVar "missing"))) (EListLit (EVar "headline"))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Used by no other file"))) (EVar "unused")) (ELam ((PVar "found")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "named")) (EVar "found"))))) (ELit (LString ""))))))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Not decided"))) (EVar "doubtful")) (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "r")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "euDoubtful")))) (ELit (LString " places elsewhere are spelled like it and the index does not say what they mean"))))))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Used by other files"))) (EVar "used")) (EApp (EVar "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "r")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "euUses")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EVar "r") "euFiles")) (ELit (LString "file"))) (ELit (LString "files"))))) (ELit (LString ""))))))))) (DoLet false true (PVar "row") (ELam ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syKind")))) (ETuple (ELit (LString "uses")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euUses"))) (ETuple (ELit (LString "files")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euFiles"))) (ETuple (ELit (LString "doubtful")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euDoubtful"))))))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "text") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "file"))) (ETuple (ELit (LString "exports")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "row")) (EVar "rows")))) (ETuple (ELit (LString "private")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "length") (EVar "declared")) (EApp (EVar "length") (EVar "rows")))))) (EVar "missing"))))))))))))))
(DData Private "ExportUse" () ((variant "ExportUse" (ConNamed (field "euSymbol" (TyCon "Symbol")) (field "euUses" (TyCon "Int")) (field "euFiles" (TyCon "Int")) (field "euDoubtful" (TyCon "Int"))))) ())
(DTypeSig false "usedElsewhere" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Symbol") (TyCon "ExportUse")))))
(DFunDef false "usedElsewhere" ((PVar "snap") (PVar "path") (PVar "s")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EApp (EVar "OfSymbol") (EVar "s")))) (DoLet false false (PVar "elsewhere") (EApp (EVar "filter") (ELam ((PVar "site")) (EBinOp "/=" (EApp (EVar "pathOfSite") (EVar "site")) (EVar "path"))))) (DoLet false false (PVar "sites") (EApp (EVar "elsewhere") (EApp (EApp (EVar "mergeSites") (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EFieldAccess (EVar "found") "rfOperators"))) (EFieldAccess (EVar "found") "rfImports")))) (DoExpr (ERecordCreate "ExportUse" ((fa "euSymbol" (EVar "s")) (fa "euUses" (EApp (EVar "length") (EVar "sites"))) (fa "euFiles" (EApp (EVar "length") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EVar "pathOfSite")) (EVar "sites"))))) (fa "euDoubtful" (EBinOp "+" (EBinOp "+" (EApp (EVar "length") (EApp (EVar "elsewhere") (EFieldAccess (EVar "found") "rfPossible"))) (EApp (EVar "length") (EApp (EVar "elsewhere") (EFieldAccess (EVar "found") "rfUnaccounted")))) (EApp (EVar "length") (EApp (EVar "elsewhere") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "found") "rfUnplaced")))))))))))
(DTypeSig false "pathOfSite" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "pathOfSite" ((PCon "Site" (PVar "path") PWild)) (EVar "path"))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "one") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") PWild (PVar "many")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString ""))))
(DTypeSig true "referencesReply" (TyFun (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site")))))) (TyFun (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")))) (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))))
(DFunDef false "referencesReply" ((PVar "readers") (PVar "mentions") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (ELet false (PVar "answer") (ELam ((PVar "snap")) (ELam ((PVar "target")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "includeDeclaration"))) (EVar "True")) (EVar "args"))) (EVar "target"))) (DoLet false false (PTuple (PVar "decided") (PVar "elsewhere")) (EMatch (EFieldAccess (EVar "found") "rfPossible") (arm (PList) () (ETuple (EVar "found") (ELit (LInt 0)))) (arm (PVar "possible") () (EMatch (EApp (EApp (EVar "readers") (EVar "snap")) (EVar "target")) (arm (PCon "Some" (PVar "read")) () (ETuple (ERecordUpdate (EVar "found") ((fa "rfSites" (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EApp (EApp (EVar "sortOn") (EVar "siteOrder")) (EVar "read")))) (fa "rfPossible" (EListLit)))) (EBinOp "-" (EApp (EVar "length") (EVar "possible")) (EApp (EVar "length") (EVar "read"))))) (arm (PCon "None") () (ETuple (EVar "found") (ELit (LInt 0)))))))) (DoLet false false (PVar "mentioned") (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EApp (EVar "mentions") (EVar "snap")) (EFieldAccess (EVar "s") "syName"))) (arm (PCon "OfLocal" PWild PWild) () (ETuple (EListLit) (ELit (LInt 0)) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesOf") (EVar "snap")) (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 1000))) (ELit (LInt 100000))) (EVar "args"))) (EVar "target")) (EVar "decided")) (EVar "elsewhere")) (EVar "mentioned")))))) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EVar "answer") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "symbol")))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false true (PVar "at") (ELam ((PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PVar "target")) () (EApp (EApp (EVar "answer") (EFieldAccess (EVar "place") "plSnap")) (EVar "target"))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))) (DoExpr (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EVar "at") (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EVar "at")))))))))))))
(DTypeSig false "referencesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Target") (TyFun (TyCon "References") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")) (TyCon "Json"))))))))
(DFunDef false "referencesOf" ((PVar "snap") (PVar "limit") (PVar "target") (PVar "found") (PVar "elsewhere") (PTuple (PVar "named") (PVar "worded") (PVar "unread"))) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "mergeSites") (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EFieldAccess (EVar "found") "rfOperators"))) (EFieldAccess (EVar "found") "rfImports"))) (DoLet false false (PVar "total") (EApp (EVar "length") (EVar "sites"))) (DoLet false false (PVar "rows") (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "limit")) (EVar "sites"))))) (DoLet false false (PVar "missing") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp ">" (EVar "total") (EVar "limit")) (EListLit (ETuple (ELit (LString "limitReached")) (EApp (EVar "JInt") (EVar "limit"))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EVar "total")))) (EListLit)) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "rfUnplaced")) (EListLit) (EListLit (ETuple (ELit (LString "unplacedUses")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "unplacedRow")) (EApp (EApp (EVar "take") (EVar "limit")) (EFieldAccess (EVar "found") "rfUnplaced")))))))) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "rfPossible")) (EListLit) (EListLit (ETuple (ELit (LString "possibleFieldUses")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "found") "rfPossible")))) (ETuple (ELit (LString "possibleUses")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "limit")) (EFieldAccess (EVar "found") "rfPossible"))))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (ELit (LString "possibleFieldUses counts accesses to a field of this name that may be another record's, or the read of a `Ref`; the type before the `.` decides. A check of the project tells them apart when the project has no errors of its own"))))))) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "found") "rfSpellings")) (EListLit) (EListLit (ETuple (ELit (LString "usesWithoutName")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EFieldAccess (EVar "found") "rfSpellings"))))))) (EApp (EApp (EApp (EVar "coverageFields") (EVar "snap")) (EVar "target")) (EFieldAccess (EVar "found") "rfUnaccounted")))) (DoLet false false (PVar "decided") (EMatch (EVar "elsewhere") (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (ELit (LString "otherRecordsUses")) (EApp (EVar "JInt") (EVar "n"))))))) (DoLet false false (PVar "unused") (EMatch (ETuple (EVar "total") (EVar "target")) (arm (PTuple (PLit (LInt 0)) (PCon "OfSymbol" (PVar "s"))) ((GBool (EApp (EVar "isEmpty") (EVar "missing")))) (EListLit (ETuple (ELit (LString "unused")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` of "))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "s") "syLibrary") (ELit (LString "the library's ")) (ELit (LString ""))))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "declared") (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) ((GBool (EFieldAccess (EVar "s") "syLibrary"))) (EListLit (ETuple (ELit (LString "libraryDeclaration")) (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri")) (EFieldAccess (EVar "s") "sySite"))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "mentioned") (EIf (EBinOp ">" (EVar "unread") (ELit (LInt 0))) (EListLit (ETuple (ELit (LString "mentions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "unreadFiles")) (EApp (EVar "JInt") (EVar "unread"))))))) (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "named")) (EBinOp "==" (EVar "worded") (ELit (LInt 0)))) (EListLit) (EListLit (ETuple (ELit (LString "mentions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "named")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "mostMentions")) (EVar "named"))))) (ETuple (ELit (LString "namedCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "named")))) (ETuple (ELit (LString "others")) (EApp (EVar "JInt") (EVar "worded")))))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "missing")) (EApp (EVar "isEmpty") (EVar "decided"))) (EApp (EVar "isEmpty") (EVar "unused"))) (EApp (EVar "isEmpty") (EVar "declared"))) (EApp (EVar "isEmpty") (EVar "mentioned"))) (EVar "rows") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "locations")) (EVar "rows"))) (EVar "declared")) (EVar "unused")) (EVar "decided")) (EVar "mentioned")) (EIf (EApp (EVar "isEmpty") (EVar "missing")) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EVar "missing")))))))))))
(DTypeSig false "mostMentions" (TyCon "Int"))
(DFunDef false "mostMentions" () (ELit (LInt 40)))
(DTypeSig false "unplacedRow" (TyFun (TyTuple (TyCon "Site") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "unplacedRow" ((PTuple (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "first") PWild (PVar "last") PWild)) (PVar "count"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "documentUri") (EVar "path")))) (ETuple (ELit (LString "firstLine")) (EApp (EVar "JInt") (EBinOp "-" (EVar "first") (ELit (LInt 1))))) (ETuple (ELit (LString "lastLine")) (EApp (EVar "JInt") (EBinOp "-" (EVar "last") (ELit (LInt 1))))) (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EVar "count"))))))
(DTypeSig false "mergeSites" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "mergeSites" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeSites" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeSites" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "siteOrder") (EVar "x")) (EApp (EVar "siteOrder") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeSites") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeSites") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig true "implementationsReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "implementationsReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (ELet false (PVar "limit") (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 200))) (ELit (LInt 100000))) (EVar "args")) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EApp (EVar "implementationsOf") (EVar "snap")) (EVar "limit")) (EVar "symbol"))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false true (PVar "at") (ELam ((PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PCon "OfSymbol" (PVar "s"))) () (EApp (EApp (EApp (EVar "implementationsOf") (EFieldAccess (EVar "place") "plSnap")) (EVar "limit")) (EVar "s"))) (arm (PCon "Names" (PCon "OfLocal" PWild (PVar "name"))) () (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a local binding")))))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))) (DoExpr (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EVar "at") (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EVar "at")))))))))))))
(DTypeSig false "implementationsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Json")))))
(DFunDef false "implementationsOf" ((PVar "snap") (PVar "limit") (PVar "symbol")) (EMatch (EApp (EApp (EVar "implementations") (EVar "snap")) (EVar "symbol")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "implementations")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "symbol") "syName"))) (ELit (LString "` is a "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "symbol") "syKind")))) (ELit (LString "; an interface, one of its methods, or a type has implementations")))))))) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "missing") (EBinOp "++" (EIf (EBinOp ">" (EApp (EVar "length") (EVar "rows")) (EVar "limit")) (EListLit (ETuple (ELit (LString "limitReached")) (EApp (EVar "JInt") (EVar "limit")))) (EListLit)) (EApp (EApp (EApp (EVar "coverageFields") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "symbol"))) (EApp (EApp (EVar "unaccountedImpls") (EVar "snap")) (EVar "symbol"))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "symbol") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EVar "symbol") "syKind")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "rows")))) (ETuple (ELit (LString "implementations")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "implementationRow") (EVar "snap")) (EBinOp "==" (EFieldAccess (EVar "symbol") "syKind") (EVar "KindMethod")))) (EApp (EApp (EVar "take") (EVar "limit")) (EVar "rows")))))) (EApp (EVar "incompleteFields") (EVar "missing")))))))))
(DTypeSig false "unaccountedImpls" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "unaccountedImpls" ((PVar "snap") (PVar "symbol")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))) (EApp (EApp (EVar "implSubjects") (EVar "snap")) (EVar "symbol"))))
(DTypeSig false "implementationRow" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Implementation") (TyCon "Json")))))
(DFunDef false "implementationRow" ((PVar "snap") (PVar "ofMethod") (PVar "i")) (EBlock (DoLet false false (PVar "method") (EMatch (EFieldAccess (EVar "i") "imMethod") (arm (PCon "Some" (PVar "site")) () (EListLit (ETuple (ELit (LString "method")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "site"))))) (arm (PCon "None") () (EIf (EVar "ofMethod") (EListLit (ETuple (ELit (LString "usesDefault")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))))) (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "i") "imSite")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "header")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "imHeader"))) (ETuple (ELit (LString "interface")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "imInterface"))) (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EFieldAccess (EVar "i") "imSite")))) (EVar "method")) (EApp (EApp (EVar "flag") (ELit (LString "derived"))) (EFieldAccess (EVar "i") "imDerived"))) (EApp (EApp (EVar "flag") (ELit (LString "library"))) (EFieldAccess (EVar "i") "imLibrary")))))))
(DTypeSig false "flag" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "flag" ((PVar "name") (PVar "on")) (EIf (EVar "on") (EListLit (ETuple (EVar "name") (EApp (EVar "JBool") (EVar "True")))) (EListLit)))
(DTypeSig true "asksForSearch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "asksForSearch" ((PVar "args")) (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "args"))))
(DTypeSig true "searchReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "searchReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (ELet false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "args"))) (ELet false (PVar "words") (EApp (EVar "queryTerms") (EVar "text")) (ELet false (PVar "typed") (EApp (EVar "isTypeQuery") (EVar "text")) (ELet false (PVar "described") (EBinOp "&&" (EBinOp "||" (EVar "typed") (EApp (EApp (EVar "contains") (ELit (LString " "))) (EApp (EVar "trim") (EVar "text")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "words")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scopeOf") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (ELam ((PVar "asked")) (ELet false (PVar "scope") (EIf (EBinOp "&&" (EVar "described") (EApp (EVar "isNone") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (EVar "Everywhere") (EVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EApp (EApp (EVar "textField") (ELit (LString "kind"))) (EVar "args")))) (ELam ((PVar "kind")) (ELet false (PVar "exportedOnly") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "exported"))) (EVar "False")) (EVar "args")) (ELet false (PVar "wanted") (ERecordCreate "Filter" ((fa "fiText" (EVar "text")) (fa "fiKind" (EVar "kind")) (fa "fiScope" (EVar "scope")) (fa "fiExported" (EVar "exportedOnly")))) (ELet false (PVar "home") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")))) (ELet false (PVar "part") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text"))))) (ELet false (PVar "spelled") (ELam ((PVar "body")) (ELam ((PVar "w")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "w")) (EVar "body")) (EApp (EApp (EVar "contains") (EApp (EVar "capitalize") (EVar "w"))) (EVar "body"))))) (ELet false (PVar "holds") (ELam ((PVar "body")) (EIf (EVar "described") (EApp (EApp (EVar "all") (EApp (EVar "spelled") (EVar "body"))) (EVar "words")) (EBinOp "||" (EApp (EApp (EVar "spelled") (EVar "body")) (EVar "part")) (EApp (EApp (EVar "contains") (EApp (EVar "toLower") (EVar "part"))) (EVar "body"))))) (ELet false (PVar "below") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (EBinOp "==" (EVar "part") (ELit (LString "")))) (EBinOp "==" (EVar "scope") (EVar "InLibrary"))) (EListLit) (EApp (EApp (EVar "othersWith") (EVar "home")) (EVar "holds"))) (ELet false (PVar "snap") (EMatch (EVar "below") (arm (PList (PVar "dir")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "described")) (EApp (EVar "isEmpty") (EApp (EApp (EVar "search") (EVar "home")) (EVar "wanted")))))) (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "dir"))) (arm PWild () (EVar "home"))) (ELet false (PVar "heldBelow") (EIf (EBinOp "==" (EApp (EVar "snapshotId") (EVar "snap")) (EApp (EVar "snapshotId") (EVar "home"))) (EVar "below") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "startOf") (EVar "snap")) (EApp (EApp (EVar "textField") (ELit (LString "cursor"))) (EVar "args")))) (ELam ((PVar "start")) (ELet false (PVar "named") (EIf (EVar "described") (EListLit) (EApp (EApp (EVar "search") (EVar "snap")) (EVar "wanted"))) (ELet false (PVar "byWords") (EBinOp "||" (EVar "described") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "named")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "words")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "text"))))) (ELet false (PVar "matched") (EIf (EVar "byWords") (EApp (EApp (EApp (EApp (EVar "searchWords") (EVar "snap")) (EVar "wanted")) (EVar "typed")) (EVar "words")) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EListLit)) (fa "wmHeld" (ELit (LInt 0)))))) (ELet false (PVar "found") (EIf (EVar "byWords") (EFieldAccess (EVar "matched") "wmSymbols") (EVar "named")) (ELet false (PVar "total") (EApp (EVar "length") (EVar "found")) (ELet false (PVar "inLibrary") (EIf (EBinOp "||" (EBinOp "||" (EVar "described") (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (EApp (EVar "isEmpty") (EVar "words"))) (ELit (LInt 0)) (EApp (EVar "length") (EApp (EApp (EVar "search") (EVar "snap")) (ERecordUpdate (EVar "wanted") ((fa "fiScope" (EVar "InLibrary")) (fa "fiExported" (EVar "True"))))))) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 50))) (ELit (LInt 500))) (EVar "args"))) (ELet false (PVar "page") (EApp (EApp (EApp (EVar "detailsOf") (EVar "docsAbove")) (EVar "snap")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "end") (EVar "start"))) (EApp (EApp (EVar "drop") (EVar "start")) (EVar "found")))) (ELet false (PVar "withBody") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "body"))) (EVar "False")) (EVar "args")) (EApp (EVar "Ok") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "snapshot")) (EApp (EVar "JString") (EApp (EVar "snapshotId") (EVar "snap")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "symbols")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "searchRow") (EVar "snap")) (EVar "withBody"))) (EVar "page"))))) (EIf (EVar "byWords") (EListLit (ETuple (ELit (LString "matchedWords")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "words")))) (ETuple (ELit (LString "wordsHeld")) (EApp (EVar "JInt") (EFieldAccess (EVar "matched") "wmHeld"))) (ETuple (ELit (LString "inSignature")) (EApp (EVar "JBool") (EVar "typed")))) (EListLit))) (EIf (EBinOp "<" (EVar "end") (EVar "total")) (EListLit (ETuple (ELit (LString "nextCursor")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotId") (EVar "snap")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "end")))) (ELit (LString "")))))) (EListLit))) (EIf (EApp (EVar "isEmpty") (EVar "heldBelow")) (EListLit) (EListLit (ETuple (ELit (LString "heldBelow")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "heldBelow"))))))) (EIf (EBinOp "==" (EVar "inLibrary") (ELit (LInt 0))) (EListLit) (EListLit (ETuple (ELit (LString "heldInLibrary")) (EApp (EVar "JInt") (EVar "inLibrary")))))) (EApp (EVar "incompleteFields") (EBinOp "++" (EApp (EVar "unparsedFields") (EVar "snap")) (EApp (EApp (EVar "otherProjectFields") (EVar "snap")) (EVar "scope")))))))))))))))))))))))))))))))))))))
(DTypeSig false "scopeOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Scope"))))
(DFunDef false "scopeOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "InProject")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "project")))) (EApp (EVar "Ok") (EVar "InProject")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "library")))) (EApp (EVar "Ok") (EVar "InLibrary")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "all")))) (EApp (EVar "Ok") (EVar "Everywhere")))
(DFunDef false "scopeOf" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: 'scope' is \"project\", \"library\" or \"all\", not '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "'")))))
(DTypeSig false "kindOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "SymbolKind")))))
(DFunDef false "kindOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "kindOf" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindName") (EVar "k")) (EVar "name")))) (EVar "symbolKinds")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "k")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: 'kind' is one of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "kindName")) (EVar "symbolKinds"))))) (ELit (LString ", not '"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig false "startOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "startOf" (PWild (PCon "None")) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "startOf" ((PVar "snap") (PCon "Some" (PVar "cursor"))) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "cursor")) (arm (PList (PVar "id") (PVar "place")) ((GBool (EBinOp "==" (EVar "id") (EApp (EVar "snapshotId") (EVar "snap"))))) (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EVar "Err") (EVar "staleCursor"))))) (arm PWild () (EApp (EVar "Err") (EVar "staleCursor")))))
(DTypeSig false "staleCursor" (TyCon "String"))
(DFunDef false "staleCursor" () (ELit (LString "medaka_find: this cursor belongs to other sources; repeat the search without 'cursor'")))
(DTypeSig false "searchRow" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Detail") (TyCon "Json")))))
(DFunDef false "searchRow" ((PVar "snap") (PVar "withBody") (PVar "d")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "d") "dtSymbol")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "identity")) (EVar "s")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "dtSite"))) (EListLit (ETuple (ELit (LString "signature")) (EApp (EVar "JString") (EFieldAccess (EVar "d") "dtSignature"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dtDoc") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "doc")) (EApp (EVar "JString") (EFieldAccess (EVar "d") "dtDoc")))))) (EIf (EVar "withBody") (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (EApp (EApp (EVar "declarationText") (EVar "snap")) (EVar "s"))))) (EListLit)))))))
(DTypeSig false "symbolFields" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "Option") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "symbolFields" ((PVar "snap") (PVar "uri") (PVar "s") (PVar "site")) (EBlock (DoLet false false (PAs "at" (PCon "Site" (PVar "path") PWild)) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EVar "site"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "handle")) (EApp (EVar "JString") (EApp (EApp (EVar "handleOf") (EVar "snap")) (EVar "s")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syModule")))) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) () (EListLit (ETuple (ELit (LString "owner")) (EApp (EVar "JString") (EVar "owner"))))) (arm (PCon "None") () (EListLit)))) (EListLit (ETuple (ELit (LString "public")) (EApp (EVar "JBool") (EFieldAccess (EVar "s") "syPublic"))) (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "at"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "lookup" false) (mem "sortOn" false) (mem "span" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("char") ((mem "toUpperAscii" false))))
(DUse false (UseGroup ("string") ((mem "capitalize" false) (mem "chars" false) (mem "contains" false) (mem "fromChars" false) (mem "join" false) (mem "lines" false) (mem "split" false) (mem "stripSuffix" false) (mem "toLower" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToUtf16Position" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "incompleteLines" false) (mem "intField" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Answer" true) (mem "Coverage" true) (mem "Detail" true) (mem "Filter" true) (mem "HandleError" true) (mem "Implementation" true) (mem "References" true) (mem "Scope" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "Tok" true) (mem "coverageOf" false) (mem "declarationText" false) (mem "codeTokens" false) (mem "definitionSite" false) (mem "detailsOf" false) (mem "handleOf" false) (mem "implementations" false) (mem "implSubjects" false) (mem "isUnaccounted" false) (mem "manifests" false) (mem "kindName" false) (mem "lineAt" false) (mem "named" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "references" false) (mem "resolveHandle" false) (mem "search" false) (mem "siteOrder" false) (mem "snapshotId" false) (mem "snapshotRoot" false) (mem "sourceText" false) (mem "symbolKinds" false) (mem "targetAt" false) (mem "tokenAt" false) (mem "tokensOnLine" false) (mem "unaccounted" false) (mem "allSymbols" false) (mem "hasIdentifier" false) (mem "othersWith" false))))
(DUse false (UseGroup ("tools" "doc") ((mem "docsAbove" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "word_search") ((mem "WordMatch" true) (mem "isTypeQuery" false) (mem "queryTerms" false) (mem "searchWords" false))))
(DTypeSig true "placeProperties" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "placeProperties" () (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "name"))) (ELit (LString "string"))) (ELit (LString "A declared name. To narrow it, write its module, its owner or a kind before it: `map.get`, `Map.get`, `Gate.name`, `field Gate.name`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "file"))) (ELit (LString "string"))) (ELit (LString "Alone: the file to outline. With `line`: the file. With `name` or `query`: a place in the project to look in (default: the server's project)."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "line"))) (ELit (LString "integer"))) (ELit (LString "With `file`, for a local or instead of `name`: the line, from 1."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "col"))) (ELit (LString "integer"))) (ELit (LString "The column on `line`, from 0, in UTF-16 units."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "symbol"))) (ELit (LString "string"))) (ELit (LString "The name on `line`, instead of `col`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "handle"))) (ELit (LString "string"))) (ELit (LString "Instead of a name or a place: the `handle` a `query` answer gave.")))))
(DTypeSig false "limitProperty" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "limitProperty" ((PVar "fallback")) (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most rows to return (default ")) (EApp (EVar "$core.display") (EVar "fallback"))) (ELit (LString ").")))))
(DTypeSig true "findSchema" (TyCon "Json"))
(DFunDef false "findSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "what"))) (ELit (LString "string"))) (ELit (LString "With a name or a place: \"uses\" (default, the declaration among them), \"definition\" or \"impls\". With a `file` alone, \"uses\": how much other files use each of its exports."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "query"))) (ELit (LString "string"))) (ELit (LString "Instead of `name`: part of a name, in any case, to list declarations; `module.name` narrows to a module; empty lists all. Several words, or a type, find the declarations whose name, signature or doc comment holds each word: `join strings separator`, `List a -> Int -> Option a`."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "kind"))) (ELit (LString "string"))) (ELit (LString "With `query`: value, type, interface, constructor, field, method or effect."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "scope"))) (ELit (LString "string"))) (ELit (LString "With `query`: \"project\" (default for a part of a name), \"library\" or \"all\" (default for several words)."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "exported"))) (ELit (LString "boolean"))) (ELit (LString "With `query`: exported names only."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "body"))) (ELit (LString "boolean"))) (ELit (LString "With `query`: include the source text."))) (EApp (EVar "limitProperty") (ELit (LString "1000 uses, 50 declarations"))) (EApp (EApp (EApp (EVar "property") (ELit (LString "cursor"))) (ELit (LString "string"))) (ELit (LString "With `query`: the `nextCursor` of the page before.")))))) (EListLit)))
(DTypeSig true "boolField" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "boolField" ((PVar "key") (PVar "fallback") (PVar "args")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "fallback"))))
(DTypeSig true "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "limitOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "Int")))))
(DFunDef false "limitOf" ((PVar "fallback") (PVar "most") (PVar "args")) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EMethodRef "min") (EVar "most")) (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args"))))))
(DData Private "Subject" () ((variant "BySymbol" (ConPos (TyCon "Snapshot") (TyCon "Symbol"))) (variant "ByPlace" (ConPos (TyCon "Place"))) (variant "Undecided" (ConPos (TyCon "Snapshot") (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))) ())
(DData Private "Place" () ((variant "Place" (ConNamed (field "plSnap" (TyCon "Snapshot")) (field "plFile" (TyCon "String")) (field "plPath" (TyCon "String")) (field "plText" (TyCon "String")) (field "plTokens" (TyApp (TyCon "List") (TyCon "Tok"))) (field "plLine" (TyCon "Int")) (field "plAt" (TyCon "At"))))) ())
(DData Private "At" () ((variant "AtColumn" (ConPos (TyCon "Int"))) (variant "AtName" (ConPos (TyCon "String")))) ())
(DTypeSig false "subjectOf" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Subject"))))))))
(DFunDef false "subjectOf" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "handle"))) (EVar "args")) (arm (PCon "Some" (PVar "handle")) () (EMatch (EApp (EApp (EApp (EVar "resolveHandle") (EVar "session")) (EVar "stdlibDir")) (EVar "handle")) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "symbol"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "snap")) (EVar "symbol")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "handleRefusal") (EVar "handle")) (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "None") () (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "name"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "written")) (PCon "None")) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))))) (DoLet false false (PVar "name") (EMatch (ETuple (EApp (EApp (EVar "named") (EVar "snap")) (EVar "written")) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (arm (PTuple (PList) (PCon "Some" (PVar "file"))) () (EApp (EApp (EApp (EVar "unqualified") (EVar "snap")) (EVar "file")) (EVar "written"))) (arm PWild () (EVar "written")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "declaredIn") (EVar "snap")) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (EApp (EApp (EVar "named") (EVar "snap")) (EVar "name"))) (arm (PList) () (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "below") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "snap")) (EVar "name"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EApp (EApp (EVar "nearNames") (EVar "snap")) (EVar "name"))))))) (arm (PList (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "snap")) (EVar "symbol")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Undecided") (EVar "snap")) (EApp (EVar "trim") (EVar "name"))) (EVar "several")))))))) (arm PWild () (EApp (EApp (EMethodRef "map") (EVar "ByPlace")) (EApp (EApp (EApp (EApp (EVar "placeOf") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))))))))
(DTypeSig false "missed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "missed" ((PVar "tool") (PVar "snap") (PVar "name") (PVar "more")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": nothing is declared with the name `"))) (EApp (EVar "$core.display") (EApp (EVar "trim") (EVar "name")))) (ELit (LString "` in the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " or in the library. "))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))
(DTypeSig false "below" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Subject")))))))))
(DFunDef false "below" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "trim") (EVar "name"))) (DoLet false false (PVar "segment") (EApp (EApp (EVar "optionOr") (EVar "written")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written"))))) (DoLet false false (PVar "word") (EApp (EApp (EVar "optionOr") (EVar "segment")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "segment"))))) (DoExpr (EMatch (EApp (EApp (EVar "othersWith") (EVar "snap")) (EApp (EVar "hasIdentifier") (EVar "word"))) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EApp (EApp (EVar "nearNames") (EVar "snap")) (EVar "name"))))) (arm (PList (PVar "dir")) () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EVar "named") (EVar "inner")) (EVar "name")) (arm (PList) () (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Nor in the project at ")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ", the one project below it with `"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` in a file. "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "nearNames") (EVar "inner")) (EVar "name")))) (ELit (LString "")))))) (arm (PList (PVar "symbol")) () (EApp (EVar "Ok") (EApp (EApp (EVar "BySymbol") (EVar "inner")) (EVar "symbol")))) (arm (PVar "several") () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "Undecided") (EVar "inner")) (EApp (EVar "trim") (EVar "name"))) (EVar "several")))))))) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "dirs")) (EVar "mostOthers")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "dirs")) (EVar "mostOthers"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "missed") (EVar "tool")) (EVar "snap")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString "` is in files of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "dirs"))))) (ELit (LString " projects below it, which were not searched: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostOthers")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Pass one as `file`"))))))))))))
(DTypeSig false "mostOthers" (TyCon "Int"))
(DFunDef false "mostOthers" () (ELit (LInt 6)))
(DTypeSig false "nearNames" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearNames" ((PVar "snap") (PVar "name")) (EBlock (DoLet false false (PVar "part") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "name")))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "search") (EVar "snap")) (ERecordCreate "Filter" ((fa "fiText" (EVar "part")) (fa "fiKind" (EVar "None")) (fa "fiScope" (EVar "Everywhere")) (fa "fiExported" (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EVar "take") (EVar "nearMost")) (EVar "found")) (arm (PList) () (ELit (LString "medaka_find {\"query\": ...} finds names by a part; a local is addressed by `file`, `line` and `symbol`"))) (arm (PVar "near") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "found")) (EVar "nearMost")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "found")) (EVar "nearMost"))))) (ELit (LString " more (medaka_find {\"query\": \""))) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString "\"} lists them)"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Declared names that hold `")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "addressOf") (EVar "found"))) (EVar "near"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Call again with one of them; a local is addressed by `file`, `line` and `symbol`"))))))))))
(DTypeSig false "nearMost" (TyCon "Int"))
(DFunDef false "nearMost" () (ELit (LInt 8)))
(DTypeSig false "declaredIn" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyEffect ("FileRead") None (TyApp (TyCon "List") (TyCon "Symbol")))))))
(DFunDef false "declaredIn" ((PVar "snap") (PVar "file") (PVar "symbols")) (EMatch (EApp (EApp (EMethodRef "andThen") (EVar "file")) (EApp (EVar "pathInSnapshot") (EVar "snap"))) (arm (PCon "None") () (EVar "symbols")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "pathOfSite") (EFieldAccess (EVar "s") "sySite")) (EVar "path")))) (EVar "symbols")) (arm (PList) () (EVar "symbols")) (arm (PVar "here") () (EVar "here"))))))
(DTypeSig false "unqualified" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyCon "String"))))))
(DFunDef false "unqualified" ((PVar "snap") (PVar "file") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "kind") (PVar "dotted")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "name"))) (arm (PList (PVar "word") (PVar "rest")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " "))) (EVar "rest"))) (arm PWild () (ETuple (ELit (LString "")) (EApp (EVar "trim") (EVar "name")))))) (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file"))) (EApp (EVar "sourceText") (EVar "snap"))))) (DoExpr (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "dotted")) (arm (PCons (PVar "qualifier") (PAs "rest" (PCons PWild PWild))) () (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "importedAs") (EVar "qualifier"))) (EApp (EVar "lines") (EVar "text"))) (arm (PCons (PVar "m") PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "."))) (EVar "rest")))) (ELit (LString "")))) (arm (PList) () (EVar "name")))) (arm PWild () (EVar "name"))))))
(DTypeSig false "importedAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "importedAs" ((PVar "qualifier") (PVar "line")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "line")))) (arm (PList (PLit (LString "import")) (PVar "path") (PLit (LString "as")) (PVar "alias")) () (EIf (EBinOp "==" (EVar "alias") (EVar "qualifier")) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (arm (PCons (PLit (LString "import")) (PCons (PVar "path") PWild)) () (EBlock (DoLet false false (PVar "m") (EMatch (EApp (EApp (EVar "split") (ELit (LString ".{"))) (EVar "path")) (arm (PCons (PVar "before") (PCons PWild PWild)) () (EVar "before")) (arm PWild () (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".*"))) (EVar "path")))))) (DoLet false false (PVar "derived") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "capitalized")) (EApp (EApp (EVar "split") (ELit (LString "_"))) (EApp (EApp (EVar "optionOr") (EVar "m")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "m")))))))) (DoExpr (EIf (EBinOp "==" (EVar "derived") (EVar "qualifier")) (EApp (EVar "Some") (EVar "m")) (EVar "None"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "capitalized" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalized" ((PVar "word")) (EMatch (EApp (EVar "chars") (EVar "word")) (arm (PCons (PVar "c") (PVar "rest")) () (EApp (EVar "fromChars") (EBinOp "::" (EApp (EVar "toUpperAscii") (EVar "c")) (EVar "rest")))) (arm (PList) () (ELit (LString "")))))
(DTypeSig false "undecided" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyCon "Json")))))
(DFunDef false "undecided" ((PVar "snap") (PVar "name") (PVar "symbols")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "symbols"))))) (ELit (LString " declarations are named `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; call again with the `name` of one"))))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "address")) (EApp (EVar "JString") (EApp (EApp (EVar "addressOf") (EVar "symbols")) (EVar "s")))) (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "identity")) (EVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s")))))))) (EVar "symbols")))))))
(DTypeSig false "addressOf" (TyFun (TyApp (TyCon "List") (TyCon "Symbol")) (TyFun (TyCon "Symbol") (TyCon "String"))))
(DFunDef false "addressOf" ((PVar "rivals") (PVar "s")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "syOrdinal") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "rivals"))) (DoLet false true (PVar "isAlone") (ELam ((PVar "spell")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "spell") (EVar "r")) (EApp (EVar "spell") (EVar "s"))))) (EVar "others"))))) (DoExpr (EIf (EApp (EVar "isAlone") (EVar "byModule")) (EApp (EVar "byModule") (EVar "s")) (EIf (EApp (EVar "isAlone") (EVar "byOwner")) (EApp (EVar "byOwner") (EVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "byOwner") (EVar "s")))) (ELit (LString ""))))))))
(DTypeSig false "byModule" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "byModule" ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString ""))))
(DTypeSig false "byOwner" (TyFun (TyCon "Symbol") (TyCon "String")))
(DFunDef false "byOwner" ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "byModule") (EVar "s")))))
(DTypeSig false "handleRefusal" (TyFun (TyCon "String") (TyFun (TyCon "HandleError") (TyCon "String"))))
(DFunDef false "handleRefusal" ((PVar "handle") (PCon "MalformedHandle")) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "handle"))) (ELit (LString "' is not a symbol handle; medaka_find {\"query\": \"<name>\"} gives handles"))))
(DFunDef false "handleRefusal" (PWild (PCon "StaleHandle" (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the handle for '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' belongs to other sources: a file changed since, or another server gave it. Search again with medaka_find {\"query\": \""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\"}"))))
(DTypeSig false "placeOf" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Place"))))))))
(DFunDef false "placeOf" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "file")) (PCon "Some" (PVar "line"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atOf") (EVar "tool")) (EVar "args"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": cannot read file '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam (PWild) (ELet false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file")) (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": '"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in"))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "tokens") (EApp (EVar "codeTokens") (EVar "text"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Place" ((fa "plSnap" (EVar "snap")) (fa "plFile" (EVar "file")) (fa "plPath" (EVar "path")) (fa "plText" (EVar "text")) (fa "plTokens" (EVar "tokens")) (fa "plLine" (EVar "line")) (fa "plAt" (EApp (EApp (EApp (EVar "settled") (EVar "text")) (EApp (EApp (EVar "tokensOnLine") (EVar "tokens")) (EVar "line"))) (EVar "at")))))))))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": missing or invalid argument — give a 'name' (string); or 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string); or a 'handle' (string)")))))))
(DTypeSig false "atOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "At") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "atOf" ((PVar "tool") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "nameOnLine") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "name"))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtName") (EVar "name")) (EApp (EVar "Some") (EVar "col"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtColumn") (EVar "col")) (EVar "None")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "name"))) () (EApp (EVar "Ok") (ETuple (EApp (EVar "AtName") (EVar "name")) (EVar "None"))))))
(DTypeSig false "nameOnLine" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "nameOnLine" ((PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PVar "symbol")) () (EApp (EVar "Some") (EVar "symbol"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "textField") (ELit (LString "name"))) (EVar "args"))) (ELam ((PVar "written")) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EVar "trim") (EVar "written"))))) (ELam ((PVar "w")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "w"))))))))))
(DTypeSig false "settled" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyTuple (TyCon "At") (TyApp (TyCon "Option") (TyCon "Int"))) (TyCon "At")))))
(DFunDef false "settled" ((PVar "text") (PVar "tokens") (PTuple (PCon "AtName" (PVar "name")) (PCon "Some" (PVar "col")))) (EBlock (DoLet false false (PVar "columns") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "columnsOf") (EVar "text")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")))) (EVar "tokens"))))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EMethodRef "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EVar "columns")) (arm (PCons (PVar "nearest") PWild) () (EApp (EVar "AtColumn") (EVar "nearest"))) (arm (PList) () (EApp (EVar "AtName") (EVar "name")))))))
(DFunDef false "settled" (PWild PWild (PTuple (PVar "at") PWild)) (EVar "at"))
(DTypeSig true "targetOfCall" (TyFun (TyCon "String") (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Snapshot") (TyCon "Target")))))))))
(DFunDef false "targetOfCall" ((PVar "tool") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (EVar "tool")) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EVar "Ok") (ETuple (EVar "snap") (EApp (EVar "OfSymbol") (EVar "symbol"))))) (arm (PCon "Undecided" PWild (PVar "name") (PVar "symbols")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "symbols"))))) (ELit (LString " declarations are named `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`; give `name` as one of "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "addressOf") (EVar "symbols"))) (EVar "symbols"))))) (ELit (LString ""))))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false false (PVar "answers") (EApp (EApp (EMethodRef "map") (EApp (EVar "answerAt") (EVar "place"))) (EApp (EVar "columnsAsked") (EVar "place")))) (DoLet false false (PVar "line") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "place") "plLine")))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'")))) (DoExpr (EMatch (EApp (EVar "uniqueAnswers") (EVar "answers")) (arm (PList (PCon "Names" (PVar "target"))) () (EApp (EVar "Ok") (ETuple (EFieldAccess (EVar "place") "plSnap") (EVar "target")))) (arm (PList (PCon "OneOf" (PVar "why") PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PList (PCon "Unbound" (PVar "name"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has no declaration in the project, its dependencies or the standard library"))))) (arm (PCons PWild (PCons PWild PWild)) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": that name stands for more than one thing on "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "; give `col`"))))) (arm PWild () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tool"))) (ELit (LString ": no symbol there on "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ": a type variable, an axis, a module's name or a keyword is none, and cannot be renamed; the names on it are "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString "")))))))))))))))
(DTypeSig false "columnsAsked" (TyFun (TyCon "Place") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "columnsAsked" ((PVar "place")) (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EListLit (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name"))))) (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText"))) (EApp (EMethodRef "map") (EVar "snd"))))))
(DTypeSig false "uniqueAnswers" (TyFun (TyApp (TyCon "List") (TyCon "Answer")) (TyApp (TyCon "List") (TyCon "Answer"))))
(DFunDef false "uniqueAnswers" ((PList)) (EListLit))
(DFunDef false "uniqueAnswers" ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false true (PVar "same") (ELam ((PVar "b")) (EMatch (ETuple (EVar "a") (EVar "b")) (arm (PTuple (PCon "Names" (PVar "x")) (PCon "Names" (PVar "y"))) () (EBinOp "==" (EApp (EVar "targetKey") (EVar "x")) (EApp (EVar "targetKey") (EVar "y")))) (arm (PTuple (PCon "Unbound" (PVar "x")) (PCon "Unbound" (PVar "y"))) () (EBinOp "==" (EVar "x") (EVar "y"))) (arm (PTuple (PCon "NoName") (PCon "NoName")) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EBinOp "::" (EVar "a") (EApp (EVar "uniqueAnswers") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "same") (EVar "b"))))) (EVar "rest")))))))
(DTypeSig false "targetKey" (TyFun (TyCon "Target") (TyCon "String")))
(DFunDef false "targetKey" ((PCon "OfSymbol" (PVar "s"))) (EApp (EVar "intToString") (EFieldAccess (EVar "s") "syOrdinal")))
(DFunDef false "targetKey" ((PCon "OfLocal" (PVar "key") PWild)) (EVar "key"))
(DTypeSig false "rangeOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "Json"))))
(DFunDef false "rangeOf" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "jRangeOfLoc") (EApp (EVar "indexSource") (EApp (EApp (EVar "textRead") (EVar "snap")) (EVar "path")))) (EVar "loc")))
(DTypeSig false "textRead" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "textRead" ((PVar "snap") (PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookup") (EVar "path")) (EApp (EVar "manifests") (EVar "snap")))))))
(DTypeSig true "location" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Site") (TyCon "Json")))))
(DFunDef false "location" ((PVar "snap") (PVar "uri") (PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "site")))) (EApp (EApp (EVar "lineField") (EVar "snap")) (EVar "site")))))
(DTypeSig false "lineField" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "lineField" ((PVar "snap") (PVar "site")) (EMatch (EApp (EApp (EVar "lineAt") (EVar "snap")) (EVar "site")) (arm (PCon "Some" (PVar "row")) () (EListLit (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EApp (EVar "shown") (EApp (EVar "trim") (EVar "row"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "mostShown" (TyCon "Int"))
(DFunDef false "mostShown" () (ELit (LInt 200)))
(DTypeSig false "shown" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shown" ((PVar "row")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "row")) (EVar "mostShown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "mostShown")) (EVar "row")))) (ELit (LString "…"))) (EVar "row")))
(DTypeSig true "documentUri" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "documentUri" ((PVar "path")) (EApp (EVar "uriOfPath") (EApp (EVar "mcpDocumentKey") (EVar "path"))))
(DTypeSig false "locations" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "locations" (PWild (PList)) (EListLit))
(DFunDef false "locations" ((PVar "snap") (PCons (PCon "Site" (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false false (PTuple (PVar "here") (PVar "later")) (EApp (EApp (EVar "span") (ELam ((PCon "Site" (PVar "p") PWild)) (EBinOp "==" (EVar "p") (EVar "path")))) (EVar "rest"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PAs "site" (PCon "Site" PWild (PVar "l")))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "documentUri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EMethodRef "index")) (EVar "l")))) (EApp (EApp (EVar "lineField") (EVar "snap")) (EVar "site")))))) (EBinOp "::" (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")) (EVar "here"))) (EApp (EApp (EVar "locations") (EVar "snap")) (EVar "later"))))))
(DTypeSig false "columnOf" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Tok") (TyCon "Int"))))
(DFunDef false "columnOf" ((PVar "index") (PVar "tok")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "tok") "tkLoc")) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "unit")) () (EApp (EVar "Some") (EVar "unit"))))))))))))
(DTypeSig true "identifiersOnLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "identifiersOnLine" ((PVar "text") (PVar "line")) (EApp (EApp (EVar "columnsOf") (EVar "text")) (EApp (EApp (EVar "tokensOnLine") (EApp (EVar "codeTokens") (EVar "text"))) (EVar "line"))))
(DTypeSig false "columnsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "columnsOf" ((PVar "text") (PVar "tokens")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "text"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EFieldAccess (EVar "t") "tkText") (EApp (EApp (EVar "columnOf") (EMethodRef "index")) (EVar "t"))))) (EVar "tokens")))))
(DTypeSig false "lineExists" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "lineExists" ((PVar "text") (PVar "line")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EApp (EVar "indexSource") (EVar "text"))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "missFields" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "missFields" ((PVar "place") (PVar "note")) (EBlock (DoLet false false (PVar "base") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EVar "note"))))) (DoExpr (EIf (EApp (EApp (EVar "lineExists") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plLine")) (EBinOp "++" (EVar "base") (EListLit (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))))) (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")))))))) (EVar "base")))))
(DTypeSig false "incompleteFields" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "incompleteFields" ((PList)) (EListLit))
(DFunDef false "incompleteFields" ((PVar "fields")) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EVar "fields")))))
(DTypeSig false "unparsedFields" (TyFun (TyCon "Snapshot") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "unparsedFields" ((PVar "snap")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "files") (EFieldAccess (EVar "coverage") "cvUnparsed")) (DoExpr (EBinOp "++" (EIf (EApp (EMethodRef "isEmpty") (EVar "files")) (EListLit) (EListLit (ETuple (ELit (LString "unparsedFiles")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EApp (EApp (EVar "take") (EVar "mostUnread")) (EVar "files"))))) (ETuple (ELit (LString "unparsedCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "files")))))) (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True")))))))))
(DTypeSig false "mostUnread" (TyCon "Int"))
(DFunDef false "mostUnread" () (ELit (LInt 5)))
(DTypeSig false "otherProjectsOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "otherProjectsOf" (PWild (PList)) (EListLit))
(DFunDef false "otherProjectsOf" ((PVar "most") (PVar "dirs")) (EBlock (DoLet false false (PVar "nearest") (EApp (EApp (EVar "sortOn") (ELam ((PVar "dir")) (ETuple (EApp (EMethodRef "length") (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "dir"))) (EVar "dir")))) (EVar "dirs"))) (DoExpr (EListLit (ETuple (ELit (LString "otherProjects")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EApp (EApp (EVar "take") (EVar "most")) (EVar "nearest"))))) (ETuple (ELit (LString "otherProjectsCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "dirs"))))))))
(DTypeSig false "otherProjectFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Scope") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "otherProjectFields" ((PVar "snap") (PVar "scope")) (EMatch (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvOthers") (arm PWild ((GBool (EBinOp "==" (EVar "scope") (EVar "InLibrary")))) (EListLit)) (arm (PVar "dirs") () (EApp (EApp (EVar "otherProjectsOf") (EVar "mostUnread")) (EVar "dirs")))))
(DTypeSig false "coverageFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "coverageFields" ((PVar "snap") (PVar "target") (PVar "unknown")) (EBinOp "++" (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EBinOp "++" (EApp (EVar "unparsedFields") (EVar "snap")) (EApp (EApp (EVar "dependentFields") (EVar "snap")) (EVar "s")))) (arm (PCon "OfLocal" PWild PWild) () (EListLit))) (EIf (EApp (EMethodRef "isEmpty") (EVar "unknown")) (EListLit) (EListLit (ETuple (ELit (LString "unresolvedNames")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (ELit (LInt 100))) (EVar "unknown"))))) (ETuple (ELit (LString "unresolvedCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "unknown"))))))))
(DTypeSig false "dependentFields" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "dependentFields" ((PVar "snap") (PVar "s")) (EMatch (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvDependents") (arm (PVar "dirs") ((GBool (EBinOp "&&" (EFieldAccess (EVar "s") "syPublic") (EApp (EVar "not") (EFieldAccess (EVar "s") "syLibrary"))))) (EApp (EApp (EVar "otherProjectsOf") (ELit (LInt 20))) (EVar "dirs"))) (arm PWild () (EListLit))))
(DTypeSig true "definitionReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "definitionReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EApp (EVar "definitionOf") (EVar "snap")) (EVar "identity")) (EApp (EVar "OfSymbol") (EVar "symbol")))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EApp (EVar "definitionAt") (EVar "place")) (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EApp (EVar "definitionAt") (EVar "place")))))))))))
(DTypeSig false "overColumns" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Json"))) (TyEffect () (Some "e") (TyCon "Json"))))))
(DFunDef false "overColumns" ((PVar "place") (PVar "name") (PVar "answer")) (EBlock (DoLet false false (PVar "line") (EFieldAccess (EVar "place") "plLine")) (DoLet false false (PVar "columns") (EApp (EApp (EVar "columnsOf") (EFieldAccess (EVar "place") "plText")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EVar "name")))) (EApp (EApp (EVar "tokensOnLine") (EFieldAccess (EVar "place") "plTokens")) (EVar "line"))))) (DoExpr (EMatch (EVar "columns") (arm (PList) () (EIf (EApp (EApp (EVar "lineExists") (EFieldAccess (EVar "place") "plText")) (EVar "line")) (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no identifier named '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'"))))) (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " does not exist in '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "'"))))))) (arm (PList (PTuple PWild (PVar "col"))) () (EApp (EVar "answer") (EVar "col"))) (arm (PVar "many") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "col"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EApp (EVar "answer") (EVar "col"))))))) (EVar "many")))))))))))
(DTypeSig false "answerAt" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyCon "Answer"))))
(DFunDef false "answerAt" ((PVar "place") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EVar "col")) (arm (PCon "None") () (EVar "NoName")) (arm (PCon "Some" (PVar "tok")) () (EApp (EApp (EApp (EApp (EVar "targetAt") (EFieldAccess (EVar "place") "plSnap")) (EFieldAccess (EVar "place") "plPath")) (EFieldAccess (EVar "place") "plTokens")) (EVar "tok")))))
(DTypeSig false "asAsked" (TyFun (TyCon "Place") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asAsked" ((PVar "place") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EFieldAccess (EVar "place") "plPath")) (EFieldAccess (EVar "place") "plFile") (EVar "path")))
(DTypeSig false "definitionAt" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "definitionAt" ((PVar "place") (PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PVar "target")) () (EApp (EApp (EApp (EVar "definitionOf") (EFieldAccess (EVar "place") "plSnap")) (EApp (EVar "asAsked") (EVar "place"))) (EVar "target"))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))
(DTypeSig false "definitionOf" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Target") (TyCon "Json")))))
(DFunDef false "definitionOf" ((PVar "snap") (PVar "uri") (PVar "target")) (EMatch (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EVar "target")) (arm (PCon "Some" (PVar "site")) () (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "uri")) (EVar "site"))))) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (ELit (LString "a local binding of its own declaration, whose place this index does not have")))))))))
(DTypeSig false "missOrMany" (TyFun (TyCon "Place") (TyFun (TyCon "Int") (TyFun (TyCon "Answer") (TyCon "Json")))))
(DFunDef false "missOrMany" ((PVar "place") (PVar "col") (PVar "answer")) (EBlock (DoLet false false (PVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EFieldAccess (EVar "place") "plLine") (ELit (LInt 1)))))) (ELit (LString " col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EVar "answer") (arm (PCon "OneOf" (PVar "why") (PVar "targets")) () (EBlock (DoLet false false (PVar "snap") (EFieldAccess (EVar "place") "plSnap")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EVar "why"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "targetRow") (EVar "snap")) (EApp (EVar "asAsked") (EVar "place")))) (EVar "targets"))))) (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EVar "snap")))))))) (arm (PCon "Unbound" (PVar "name")) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " has no declaration in the project, its dependencies or the standard library")))) (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EFieldAccess (EVar "place") "plSnap")))))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EMatch (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "place") "plText")) (EFieldAccess (EVar "place") "plTokens")) (EFieldAccess (EVar "place") "plLine")) (EVar "col")) (arm (PCon "Some" (PVar "tok")) ((GBool (EApp (EApp (EApp (EVar "isUnaccounted") (EFieldAccess (EVar "place") "plSnap")) (EFieldAccess (EVar "place") "plPath")) (EVar "tok")))) (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText"))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "note") (EMatch (EVar "unknown") (arm PWild ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "place") "plPath")))) (EFieldAccess (EApp (EVar "coverageOf") (EFieldAccess (EVar "place") "plSnap")) "cvUnparsed")))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EFieldAccess (EVar "place") "plFile"))) (ELit (LString "' does not parse, so what its names mean is not known; medaka_check says why")))) (arm (PCon "Some" (PVar "name")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "what `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " names is not known to this index; medaka_explain gives its type")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "no symbol at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EVar "note"))))))))))
(DTypeSig false "targetRow" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Target") (TyCon "Json")))))
(DFunDef false "targetRow" ((PVar "snap") (PVar "uri") (PCon "OfSymbol" (PVar "s"))) (EApp (EVar "jObject") (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "uri")) (EVar "s")) (EApp (EApp (EVar "definitionSite") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))))
(DFunDef false "targetRow" (PWild PWild (PCon "OfLocal" PWild (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (ELit (LString "local")))))))
(DTypeSig true "fileUsesReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "fileUsesReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "medaka_find: the uses of a file's exports need the `file`")))) (arm (PCon "Some" (PVar "file")) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in"))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "pathOfSite") (EFieldAccess (EVar "s") "sySite")) (EVar "path")))) (EApp (EVar "allSymbols") (EVar "snap")))) (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "usedElsewhere") (EVar "snap")) (EVar "path"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syPublic"))) (EVar "declared")))) (DoLet false false (PVar "unused") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))) (EBinOp "==" (EFieldAccess (EVar "r") "euDoubtful") (ELit (LInt 0)))))) (EVar "rows"))) (DoLet false false (PVar "doubtful") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "r") "euDoubtful") (ELit (LInt 0)))))) (EVar "rows"))) (DoLet false false (PVar "used") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp ">" (EFieldAccess (EVar "r") "euUses") (ELit (LInt 0))))) (EVar "rows"))) (DoLet false true (PVar "named") (ELam ((PVar "r")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "option") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName")) (ELam ((PVar "owner")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName"))) (ELit (LString ""))))) (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syOwner"))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syKind") (arm (PCon "KindValue") () (EVar "owned")) (arm (PVar "kind") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owned"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EVar "kind")))) (ELit (LString ")"))))))))) (DoLet false true (PVar "section") (ELam ((PVar "title")) (ELam ((PVar "found")) (ELam ((PVar "render")) (EMatch (EVar "found") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "found"))))) (ELit (LString "):"))) (EApp (EVar "render") (EVar "found"))))))))) (DoLet false false (PVar "missing") (EApp (EVar "incompleteFields") (EApp (EVar "unparsedFields") (EVar "snap")))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " exports "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "rows"))))) (ELit (LString " names. Their uses in the other files of the project at "))) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString ", an import of a name counted as a use:")))) (DoLet false false (PVar "text") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "incompleteLines") (EApp (EVar "jObject") (EVar "missing"))) (EListLit (EVar "headline"))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Used by no other file"))) (EVar "unused")) (ELam ((PVar "found")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "named")) (EVar "found"))))) (ELit (LString ""))))))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Not decided"))) (EVar "doubtful")) (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "r")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "euDoubtful")))) (ELit (LString " places elsewhere are spelled like it and the index does not say what they mean"))))))) (EApp (EApp (EApp (EVar "section") (ELit (LString "Used by other files"))) (EVar "used")) (EApp (EMethodRef "map") (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "r")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "euUses")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EVar "r") "euFiles")) (ELit (LString "file"))) (ELit (LString "files"))))) (ELit (LString ""))))))))) (DoLet false true (PVar "row") (ELam ((PVar "r")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EFieldAccess (EVar "r") "euSymbol") "syKind")))) (ETuple (ELit (LString "uses")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euUses"))) (ETuple (ELit (LString "files")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euFiles"))) (ETuple (ELit (LString "doubtful")) (EApp (EVar "JInt") (EFieldAccess (EVar "r") "euDoubtful"))))))) (DoExpr (EApp (EVar "Ok") (ETuple (EVar "text") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "file"))) (ETuple (ELit (LString "exports")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "row")) (EVar "rows")))) (ETuple (ELit (LString "private")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EMethodRef "length") (EVar "declared")) (EApp (EMethodRef "length") (EVar "rows")))))) (EVar "missing"))))))))))))))
(DData Private "ExportUse" () ((variant "ExportUse" (ConNamed (field "euSymbol" (TyCon "Symbol")) (field "euUses" (TyCon "Int")) (field "euFiles" (TyCon "Int")) (field "euDoubtful" (TyCon "Int"))))) ())
(DTypeSig false "usedElsewhere" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "Symbol") (TyCon "ExportUse")))))
(DFunDef false "usedElsewhere" ((PVar "snap") (PVar "path") (PVar "s")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EVar "False")) (EApp (EVar "OfSymbol") (EVar "s")))) (DoLet false false (PVar "elsewhere") (EApp (EMethodRef "filter") (ELam ((PVar "site")) (EBinOp "/=" (EApp (EVar "pathOfSite") (EVar "site")) (EVar "path"))))) (DoLet false false (PVar "sites") (EApp (EVar "elsewhere") (EApp (EApp (EVar "mergeSites") (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EFieldAccess (EVar "found") "rfOperators"))) (EFieldAccess (EVar "found") "rfImports")))) (DoExpr (ERecordCreate "ExportUse" ((fa "euSymbol" (EVar "s")) (fa "euUses" (EApp (EMethodRef "length") (EVar "sites"))) (fa "euFiles" (EApp (EMethodRef "length") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EVar "pathOfSite")) (EVar "sites"))))) (fa "euDoubtful" (EBinOp "+" (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "elsewhere") (EFieldAccess (EVar "found") "rfPossible"))) (EApp (EMethodRef "length") (EApp (EVar "elsewhere") (EFieldAccess (EVar "found") "rfUnaccounted")))) (EApp (EMethodRef "length") (EApp (EVar "elsewhere") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "found") "rfUnplaced")))))))))))
(DTypeSig false "pathOfSite" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "pathOfSite" ((PCon "Site" (PVar "path") PWild)) (EVar "path"))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "one") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") PWild (PVar "many")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString ""))))
(DTypeSig true "referencesReply" (TyFun (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site")))))) (TyFun (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")))) (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))))
(DFunDef false "referencesReply" ((PVar "readers") (PVar "mentions") (PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (ELet false (PVar "answer") (ELam ((PVar "snap")) (ELam ((PVar "target")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "includeDeclaration"))) (EVar "True")) (EVar "args"))) (EVar "target"))) (DoLet false false (PTuple (PVar "decided") (PVar "elsewhere")) (EMatch (EFieldAccess (EVar "found") "rfPossible") (arm (PList) () (ETuple (EVar "found") (ELit (LInt 0)))) (arm (PVar "possible") () (EMatch (EApp (EApp (EVar "readers") (EVar "snap")) (EVar "target")) (arm (PCon "Some" (PVar "read")) () (ETuple (ERecordUpdate (EVar "found") ((fa "rfSites" (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EApp (EApp (EVar "sortOn") (EVar "siteOrder")) (EVar "read")))) (fa "rfPossible" (EListLit)))) (EBinOp "-" (EApp (EMethodRef "length") (EVar "possible")) (EApp (EMethodRef "length") (EVar "read"))))) (arm (PCon "None") () (ETuple (EVar "found") (ELit (LInt 0)))))))) (DoLet false false (PVar "mentioned") (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EApp (EVar "mentions") (EVar "snap")) (EFieldAccess (EVar "s") "syName"))) (arm (PCon "OfLocal" PWild PWild) () (ETuple (EListLit) (ELit (LInt 0)) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesOf") (EVar "snap")) (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 1000))) (ELit (LInt 100000))) (EVar "args"))) (EVar "target")) (EVar "decided")) (EVar "elsewhere")) (EVar "mentioned")))))) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EVar "answer") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "symbol")))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false true (PVar "at") (ELam ((PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PVar "target")) () (EApp (EApp (EVar "answer") (EFieldAccess (EVar "place") "plSnap")) (EVar "target"))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))) (DoExpr (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EVar "at") (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EVar "at")))))))))))))
(DTypeSig false "referencesOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Target") (TyFun (TyCon "References") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Int") (TyCon "Int")) (TyCon "Json"))))))))
(DFunDef false "referencesOf" ((PVar "snap") (PVar "limit") (PVar "target") (PVar "found") (PVar "elsewhere") (PTuple (PVar "named") (PVar "worded") (PVar "unread"))) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "mergeSites") (EApp (EApp (EVar "mergeSites") (EFieldAccess (EVar "found") "rfSites")) (EFieldAccess (EVar "found") "rfOperators"))) (EFieldAccess (EVar "found") "rfImports"))) (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EVar "sites"))) (DoLet false false (PVar "rows") (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "limit")) (EVar "sites"))))) (DoLet false false (PVar "missing") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EIf (EBinOp ">" (EVar "total") (EVar "limit")) (EListLit (ETuple (ELit (LString "limitReached")) (EApp (EVar "JInt") (EVar "limit"))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EVar "total")))) (EListLit)) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "rfUnplaced")) (EListLit) (EListLit (ETuple (ELit (LString "unplacedUses")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "unplacedRow")) (EApp (EApp (EVar "take") (EVar "limit")) (EFieldAccess (EVar "found") "rfUnplaced")))))))) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "rfPossible")) (EListLit) (EListLit (ETuple (ELit (LString "possibleFieldUses")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "found") "rfPossible")))) (ETuple (ELit (LString "possibleUses")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "limit")) (EFieldAccess (EVar "found") "rfPossible"))))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (ELit (LString "possibleFieldUses counts accesses to a field of this name that may be another record's, or the read of a `Ref`; the type before the `.` decides. A check of the project tells them apart when the project has no errors of its own"))))))) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "found") "rfSpellings")) (EListLit) (EListLit (ETuple (ELit (LString "usesWithoutName")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EFieldAccess (EVar "found") "rfSpellings"))))))) (EApp (EApp (EApp (EVar "coverageFields") (EVar "snap")) (EVar "target")) (EFieldAccess (EVar "found") "rfUnaccounted")))) (DoLet false false (PVar "decided") (EMatch (EVar "elsewhere") (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (ETuple (ELit (LString "otherRecordsUses")) (EApp (EVar "JInt") (EVar "n"))))))) (DoLet false false (PVar "unused") (EMatch (ETuple (EVar "total") (EVar "target")) (arm (PTuple (PLit (LInt 0)) (PCon "OfSymbol" (PVar "s"))) ((GBool (EApp (EMethodRef "isEmpty") (EVar "missing")))) (EListLit (ETuple (ELit (LString "unused")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` of "))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "s") "syLibrary") (ELit (LString "the library's ")) (ELit (LString ""))))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "declared") (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) ((GBool (EFieldAccess (EVar "s") "syLibrary"))) (EListLit (ETuple (ELit (LString "libraryDeclaration")) (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri")) (EFieldAccess (EVar "s") "sySite"))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "mentioned") (EIf (EBinOp ">" (EVar "unread") (ELit (LInt 0))) (EListLit (ETuple (ELit (LString "mentions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "unreadFiles")) (EApp (EVar "JInt") (EVar "unread"))))))) (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "named")) (EBinOp "==" (EVar "worded") (ELit (LInt 0)))) (EListLit) (EListLit (ETuple (ELit (LString "mentions")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "named")) (EApp (EVar "jArray") (EApp (EApp (EVar "locations") (EVar "snap")) (EApp (EApp (EVar "take") (EVar "mostMentions")) (EVar "named"))))) (ETuple (ELit (LString "namedCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "named")))) (ETuple (ELit (LString "others")) (EApp (EVar "JInt") (EVar "worded")))))))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "missing")) (EApp (EMethodRef "isEmpty") (EVar "decided"))) (EApp (EMethodRef "isEmpty") (EVar "unused"))) (EApp (EMethodRef "isEmpty") (EVar "declared"))) (EApp (EMethodRef "isEmpty") (EVar "mentioned"))) (EVar "rows") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "locations")) (EVar "rows"))) (EVar "declared")) (EVar "unused")) (EVar "decided")) (EVar "mentioned")) (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EVar "missing")))))))))))
(DTypeSig false "mostMentions" (TyCon "Int"))
(DFunDef false "mostMentions" () (ELit (LInt 40)))
(DTypeSig false "unplacedRow" (TyFun (TyTuple (TyCon "Site") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "unplacedRow" ((PTuple (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "first") PWild (PVar "last") PWild)) (PVar "count"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "documentUri") (EVar "path")))) (ETuple (ELit (LString "firstLine")) (EApp (EVar "JInt") (EBinOp "-" (EVar "first") (ELit (LInt 1))))) (ETuple (ELit (LString "lastLine")) (EApp (EVar "JInt") (EBinOp "-" (EVar "last") (ELit (LInt 1))))) (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EDictApp "count"))))))
(DTypeSig false "mergeSites" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "mergeSites" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeSites" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeSites" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "siteOrder") (EVar "x")) (EApp (EVar "siteOrder") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeSites") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeSites") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys")))))
(DTypeSig true "implementationsReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "implementationsReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "subjectOf") (ELit (LString "medaka_find"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (ELam ((PVar "subject")) (ELet false (PVar "limit") (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 200))) (ELit (LInt 100000))) (EVar "args")) (EApp (EVar "Ok") (EMatch (EVar "subject") (arm (PCon "BySymbol" (PVar "snap") (PVar "symbol")) () (EApp (EApp (EApp (EVar "implementationsOf") (EVar "snap")) (EVar "limit")) (EVar "symbol"))) (arm (PCon "Undecided" (PVar "snap") (PVar "name") (PVar "symbols")) () (EApp (EApp (EApp (EVar "undecided") (EVar "snap")) (EVar "name")) (EVar "symbols"))) (arm (PCon "ByPlace" (PVar "place")) () (EBlock (DoLet false true (PVar "at") (ELam ((PVar "col")) (EMatch (EApp (EApp (EVar "answerAt") (EVar "place")) (EVar "col")) (arm (PCon "Names" (PCon "OfSymbol" (PVar "s"))) () (EApp (EApp (EApp (EVar "implementationsOf") (EFieldAccess (EVar "place") "plSnap")) (EVar "limit")) (EVar "s"))) (arm (PCon "Names" (PCon "OfLocal" PWild (PVar "name"))) () (EApp (EVar "jObject") (EApp (EApp (EVar "missFields") (EVar "place")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a local binding")))))) (arm (PVar "other") () (EApp (EApp (EApp (EVar "missOrMany") (EVar "place")) (EVar "col")) (EVar "other")))))) (DoExpr (EMatch (EFieldAccess (EVar "place") "plAt") (arm (PCon "AtColumn" (PVar "col")) () (EApp (EVar "at") (EVar "col"))) (arm (PCon "AtName" (PVar "name")) () (EApp (EApp (EApp (EVar "overColumns") (EVar "place")) (EVar "name")) (EVar "at")))))))))))))
(DTypeSig false "implementationsOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Symbol") (TyCon "Json")))))
(DFunDef false "implementationsOf" ((PVar "snap") (PVar "limit") (PVar "symbol")) (EMatch (EApp (EApp (EVar "implementations") (EVar "snap")) (EVar "symbol")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "implementations")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "symbol") "syName"))) (ELit (LString "` is a "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "symbol") "syKind")))) (ELit (LString "; an interface, one of its methods, or a type has implementations")))))))) (arm (PCon "Some" (PVar "rows")) () (EBlock (DoLet false false (PVar "missing") (EBinOp "++" (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "rows")) (EVar "limit")) (EListLit (ETuple (ELit (LString "limitReached")) (EApp (EVar "JInt") (EVar "limit")))) (EListLit)) (EApp (EApp (EApp (EVar "coverageFields") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "symbol"))) (EApp (EApp (EVar "unaccountedImpls") (EVar "snap")) (EVar "symbol"))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "symbol") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EVar "symbol") "syKind")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "rows")))) (ETuple (ELit (LString "implementations")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "implementationRow") (EVar "snap")) (EBinOp "==" (EFieldAccess (EVar "symbol") "syKind") (EVar "KindMethod")))) (EApp (EApp (EVar "take") (EVar "limit")) (EVar "rows")))))) (EApp (EVar "incompleteFields") (EVar "missing")))))))))
(DTypeSig false "unaccountedImpls" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "unaccountedImpls" ((PVar "snap") (PVar "symbol")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EVar "unaccounted") (EVar "snap")) (EApp (EVar "OfSymbol") (EVar "s"))))) (EApp (EApp (EVar "implSubjects") (EVar "snap")) (EVar "symbol"))))
(DTypeSig false "implementationRow" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Implementation") (TyCon "Json")))))
(DFunDef false "implementationRow" ((PVar "snap") (PVar "ofMethod") (PVar "i")) (EBlock (DoLet false false (PVar "method") (EMatch (EFieldAccess (EVar "i") "imMethod") (arm (PCon "Some" (PVar "site")) () (EListLit (ETuple (ELit (LString "method")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "site"))))) (arm (PCon "None") () (EIf (EVar "ofMethod") (EListLit (ETuple (ELit (LString "usesDefault")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))))) (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "i") "imSite")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "header")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "imHeader"))) (ETuple (ELit (LString "interface")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "imInterface"))) (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EFieldAccess (EVar "i") "imSite")))) (EVar "method")) (EApp (EApp (EVar "flag") (ELit (LString "derived"))) (EFieldAccess (EVar "i") "imDerived"))) (EApp (EApp (EVar "flag") (ELit (LString "library"))) (EFieldAccess (EVar "i") "imLibrary")))))))
(DTypeSig false "flag" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "flag" ((PVar "name") (PVar "on")) (EIf (EVar "on") (EListLit (ETuple (EVar "name") (EApp (EVar "JBool") (EVar "True")))) (EListLit)))
(DTypeSig true "asksForSearch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "asksForSearch" ((PVar "args")) (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "args"))))
(DTypeSig true "searchReply" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "searchReply" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (ELet false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "fieldStr") (ELit (LString "query"))) (EVar "args"))) (ELet false (PVar "words") (EApp (EVar "queryTerms") (EVar "text")) (ELet false (PVar "typed") (EApp (EVar "isTypeQuery") (EVar "text")) (ELet false (PVar "described") (EBinOp "&&" (EBinOp "||" (EVar "typed") (EApp (EApp (EVar "contains") (ELit (LString " "))) (EApp (EVar "trim") (EVar "text")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "words")))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "scopeOf") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (ELam ((PVar "asked")) (ELet false (PVar "scope") (EIf (EBinOp "&&" (EVar "described") (EApp (EVar "isNone") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (EVar "Everywhere") (EVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EApp (EApp (EVar "textField") (ELit (LString "kind"))) (EVar "args")))) (ELam ((PVar "kind")) (ELet false (PVar "exportedOnly") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "exported"))) (EVar "False")) (EVar "args")) (ELet false (PVar "wanted") (ERecordCreate "Filter" ((fa "fiText" (EVar "text")) (fa "fiKind" (EVar "kind")) (fa "fiScope" (EVar "scope")) (fa "fiExported" (EVar "exportedOnly")))) (ELet false (PVar "home") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")))) (ELet false (PVar "part") (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EApp (EVar "trim") (EVar "text"))))) (ELet false (PVar "spelled") (ELam ((PVar "body")) (ELam ((PVar "w")) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "w")) (EVar "body")) (EApp (EApp (EVar "contains") (EApp (EVar "capitalize") (EVar "w"))) (EVar "body"))))) (ELet false (PVar "holds") (ELam ((PVar "body")) (EIf (EVar "described") (EApp (EApp (EDictApp "all") (EApp (EVar "spelled") (EVar "body"))) (EVar "words")) (EBinOp "||" (EApp (EApp (EVar "spelled") (EVar "body")) (EVar "part")) (EApp (EApp (EVar "contains") (EApp (EVar "toLower") (EVar "part"))) (EVar "body"))))) (ELet false (PVar "below") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args"))) (EBinOp "==" (EVar "part") (ELit (LString "")))) (EBinOp "==" (EVar "scope") (EVar "InLibrary"))) (EListLit) (EApp (EApp (EVar "othersWith") (EVar "home")) (EVar "holds"))) (ELet false (PVar "snap") (EMatch (EVar "below") (arm (PList (PVar "dir")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EVar "described")) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "search") (EVar "home")) (EVar "wanted")))))) (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "dir"))) (arm PWild () (EVar "home"))) (ELet false (PVar "heldBelow") (EIf (EBinOp "==" (EApp (EVar "snapshotId") (EVar "snap")) (EApp (EVar "snapshotId") (EVar "home"))) (EVar "below") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "startOf") (EVar "snap")) (EApp (EApp (EVar "textField") (ELit (LString "cursor"))) (EVar "args")))) (ELam ((PVar "start")) (ELet false (PVar "named") (EIf (EVar "described") (EListLit) (EApp (EApp (EVar "search") (EVar "snap")) (EVar "wanted"))) (ELet false (PVar "byWords") (EBinOp "||" (EVar "described") (EBinOp "&&" (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "named")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "words")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "text"))))) (ELet false (PVar "matched") (EIf (EVar "byWords") (EApp (EApp (EApp (EApp (EVar "searchWords") (EVar "snap")) (EVar "wanted")) (EVar "typed")) (EVar "words")) (ERecordCreate "WordMatch" ((fa "wmSymbols" (EListLit)) (fa "wmHeld" (ELit (LInt 0)))))) (ELet false (PVar "found") (EIf (EVar "byWords") (EFieldAccess (EVar "matched") "wmSymbols") (EVar "named")) (ELet false (PVar "total") (EApp (EMethodRef "length") (EVar "found")) (ELet false (PVar "inLibrary") (EIf (EBinOp "||" (EBinOp "||" (EVar "described") (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "scope"))) (EVar "args")))) (EApp (EMethodRef "isEmpty") (EVar "words"))) (ELit (LInt 0)) (EApp (EMethodRef "length") (EApp (EApp (EVar "search") (EVar "snap")) (ERecordUpdate (EVar "wanted") ((fa "fiScope" (EVar "InLibrary")) (fa "fiExported" (EVar "True"))))))) (ELet false (PVar "end") (EBinOp "+" (EVar "start") (EApp (EApp (EApp (EVar "limitOf") (ELit (LInt 50))) (ELit (LInt 500))) (EVar "args"))) (ELet false (PVar "page") (EApp (EApp (EApp (EVar "detailsOf") (EVar "docsAbove")) (EVar "snap")) (EApp (EApp (EVar "take") (EBinOp "-" (EVar "end") (EVar "start"))) (EApp (EApp (EVar "drop") (EVar "start")) (EVar "found")))) (ELet false (PVar "withBody") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "body"))) (EVar "False")) (EVar "args")) (EApp (EVar "Ok") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "snapshot")) (EApp (EVar "JString") (EApp (EVar "snapshotId") (EVar "snap")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "symbols")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "searchRow") (EVar "snap")) (EVar "withBody"))) (EVar "page"))))) (EIf (EVar "byWords") (EListLit (ETuple (ELit (LString "matchedWords")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "words")))) (ETuple (ELit (LString "wordsHeld")) (EApp (EVar "JInt") (EFieldAccess (EVar "matched") "wmHeld"))) (ETuple (ELit (LString "inSignature")) (EApp (EVar "JBool") (EVar "typed")))) (EListLit))) (EIf (EBinOp "<" (EVar "end") (EVar "total")) (EListLit (ETuple (ELit (LString "nextCursor")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotId") (EVar "snap")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "end")))) (ELit (LString "")))))) (EListLit))) (EIf (EApp (EMethodRef "isEmpty") (EVar "heldBelow")) (EListLit) (EListLit (ETuple (ELit (LString "heldBelow")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "heldBelow"))))))) (EIf (EBinOp "==" (EVar "inLibrary") (ELit (LInt 0))) (EListLit) (EListLit (ETuple (ELit (LString "heldInLibrary")) (EApp (EVar "JInt") (EVar "inLibrary")))))) (EApp (EVar "incompleteFields") (EBinOp "++" (EApp (EVar "unparsedFields") (EVar "snap")) (EApp (EApp (EVar "otherProjectFields") (EVar "snap")) (EVar "scope")))))))))))))))))))))))))))))))))))))
(DTypeSig false "scopeOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Scope"))))
(DFunDef false "scopeOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "InProject")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "project")))) (EApp (EVar "Ok") (EVar "InProject")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "library")))) (EApp (EVar "Ok") (EVar "InLibrary")))
(DFunDef false "scopeOf" ((PCon "Some" (PLit (LString "all")))) (EApp (EVar "Ok") (EVar "Everywhere")))
(DFunDef false "scopeOf" ((PCon "Some" (PVar "other"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: 'scope' is \"project\", \"library\" or \"all\", not '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "'")))))
(DTypeSig false "kindOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "SymbolKind")))))
(DFunDef false "kindOf" ((PCon "None")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "kindOf" ((PCon "Some" (PVar "name"))) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "k")) (EBinOp "==" (EApp (EVar "kindName") (EVar "k")) (EVar "name")))) (EVar "symbolKinds")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "k")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: 'kind' is one of ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "kindName")) (EVar "symbolKinds"))))) (ELit (LString ", not '"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig false "startOf" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "startOf" (PWild (PCon "None")) (EApp (EVar "Ok") (ELit (LInt 0))))
(DFunDef false "startOf" ((PVar "snap") (PCon "Some" (PVar "cursor"))) (EMatch (EApp (EApp (EVar "split") (ELit (LString ":"))) (EVar "cursor")) (arm (PList (PVar "id") (PVar "place")) ((GBool (EBinOp "==" (EVar "id") (EApp (EVar "snapshotId") (EVar "snap"))))) (EMatch (EApp (EVar "stringToInt") (EVar "place")) (arm (PCon "Some" (PVar "n")) ((GBool (EBinOp ">=" (EVar "n") (ELit (LInt 0))))) (EApp (EVar "Ok") (EVar "n"))) (arm PWild () (EApp (EVar "Err") (EVar "staleCursor"))))) (arm PWild () (EApp (EVar "Err") (EVar "staleCursor")))))
(DTypeSig false "staleCursor" (TyCon "String"))
(DFunDef false "staleCursor" () (ELit (LString "medaka_find: this cursor belongs to other sources; repeat the search without 'cursor'")))
(DTypeSig false "searchRow" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Detail") (TyCon "Json")))))
(DFunDef false "searchRow" ((PVar "snap") (PVar "withBody") (PVar "d")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EVar "d") "dtSymbol")) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "symbolFields") (EVar "snap")) (EVar "identity")) (EVar "s")) (EApp (EVar "Some") (EFieldAccess (EVar "d") "dtSite"))) (EListLit (ETuple (ELit (LString "signature")) (EApp (EVar "JString") (EFieldAccess (EVar "d") "dtSignature"))))) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "dtDoc") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "doc")) (EApp (EVar "JString") (EFieldAccess (EVar "d") "dtDoc")))))) (EIf (EVar "withBody") (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (EApp (EApp (EVar "declarationText") (EVar "snap")) (EVar "s"))))) (EListLit)))))))
(DTypeSig false "symbolFields" (TyFun (TyCon "Snapshot") (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Symbol") (TyFun (TyApp (TyCon "Option") (TyCon "Site")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))))
(DFunDef false "symbolFields" ((PVar "snap") (PVar "uri") (PVar "s") (PVar "site")) (EBlock (DoLet false false (PAs "at" (PCon "Site" (PVar "path") PWild)) (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "s") "sySite")) (EVar "site"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "handle")) (EApp (EVar "JString") (EApp (EApp (EVar "handleOf") (EVar "snap")) (EVar "s")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syName"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EFieldAccess (EVar "s") "syModule")))) (EMatch (EFieldAccess (EVar "s") "syOwner") (arm (PCon "Some" (PVar "owner")) () (EListLit (ETuple (ELit (LString "owner")) (EApp (EVar "JString") (EVar "owner"))))) (arm (PCon "None") () (EListLit)))) (EListLit (ETuple (ELit (LString "public")) (EApp (EVar "JBool") (EFieldAccess (EVar "s") "syPublic"))) (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uri") (EVar "path")))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "rangeOf") (EVar "snap")) (EVar "at"))))))))
