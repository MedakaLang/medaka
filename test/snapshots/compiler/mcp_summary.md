# META
source_lines=649
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_summary.mdk — an MCP tool's JSON answer as text.
--
-- Each function reads the document a tool computes and says the same thing in
-- lines a person or a model can act on without it: codes, ranges, messages,
-- fixes, and the source line of a use. This text is the whole answer of a
-- session that is not sent the document. Nothing is cut off. Three things are
-- shortened: files with no diagnostics are counted, not named, doctests that
-- passed are listed by line, and a use is placed by where it starts.
import json.{Json(..), asArray, asInt, asString, get, jObject, render}
import list.{groupBy, partition, take}
import string.{contains, replaceAll, stripPrefix}
import support.util.{joinWith}

-- # Reading a document

textField : String -> Json -> Option String
textField key j = andThen (get key j) asString

textOr : String -> String -> Json -> String
textOr absent key j = optionOr absent (textField key j)

export
intField : String -> Json -> Option Int
intField key j = andThen (get key j) asInt

countField : String -> Json -> Int
countField key j = optionOr 0 (intField key j)

export
items : String -> Json -> List Json
items key j = option [] toList (andThen (get key j) asArray)

isSet : String -> Json -> Bool
isSet key j = get key j == Some (JBool True)

-- # Wording

export
counted : Int -> String -> String
counted 1 noun = "1 \{noun}"
counted n noun = "\{n} \{noun}s"

-- A place in a text answer is `line:col` as `medaka check` prints it, the line from 1
-- and the column from 0, in UTF-16 units.  A document keeps the language server's
-- ranges, which count both from 0.

-- A multi-line message stays inside its own entry.
indented : String -> String
indented text = replaceAll "\n" "\n  " text

positionText : Json -> String
positionText p = match (intField "line" p, intField "character" p)
  (Some line, Some col) => "\{line + 1}:\{col}"
  _ => "?"

rangeText : Json -> Option String
rangeText j = do
  start <- get "start" j
  end <- get "end" j
  Some "\{positionText start}-\{positionText end}"

rangeOf : Json -> Option String
rangeOf j = andThen (get "range" j) rangeText

-- A file as a path a shell or a file reader takes: without the scheme of a URI.
pathText : Json -> String
pathText location =
  let uri = textOr "?" "uri" location
  optionOr uri (stripPrefix "file://" uri)

export
locationText : Json -> String
locationText location =
  "\{pathText location}:\{optionOr "?" (rangeOf location)}"

-- Where a location starts, and the source line there when the answer has it.
startLine : Json -> String
startLine location =
  let at = optionOr "?" (startOf "range" location)
  match textField "text" location
    Some text => "\{at}  \{text}"
    None => at

-- # Diagnostics

{- | A `{"files": [{"file", "diagnostics"}]}` document. -}
export
diagnosticsSummary : Json -> String
diagnosticsSummary doc =
  let files = items "files" doc
  match filter (file => not (isEmpty (items "diagnostics" file))) files
    [] if isEmpty files => "Nothing was checked: no file was given."
    [] => "No diagnostics\{cleanScope files}."
    faulty =>
      let found = flatMap (items "diagnostics") faulty
      let clean = length files - length faulty
      let rest =
        if clean == 0 then "" else " \{counted clean "other file"} had none."
      joinWith
        "\n"
        ("\{severityCounts found}.\{rest}" :: flatMap fileLines faulty)

cleanScope : List Json -> String
cleanScope [] = ""
cleanScope [file] = " in \{textOr "?" "file" file}"
cleanScope files = " in \{length files} files"

export
severityCounts : List Json -> String
severityCounts diagnostics =
  let mistakes = filter (not << isRepeat) diagnostics
  let errors = count isErrorDiagnostic mistakes
  let warnings = length mistakes - errors
  match (errors, warnings)
    (_, 0) => counted errors "error"
    (0, _) => counted warnings "warning"
    _ => "\{counted errors "error"}, \{counted warnings "warning"}"

-- Whether [d] is another place of the mistake that a diagnostic before it reports.
isRepeat : Json -> Bool
isRepeat d = isSome (get "repeatOf" d)

isErrorDiagnostic : Json -> Bool
isErrorDiagnostic d = intField "severity" d == Some 1

-- The diagnostics of one `{"file", "diagnostics"}` entry.
export
fileLines : Json -> List String
fileLines file =
  flatMap (diagnosticLines (textOr "?" "file" file)) (items "diagnostics" file)

diagnosticLines : String -> Json -> List String
diagnosticLines path d =
  let place = option "\{path} (no position)" (r => "\{path}:\{r}") (rangeOf d)
  let severity = if isErrorDiagnostic d then "error" else "warning"
  let message = textOr "" "message" d
  let help = match textField "help" d
    Some text if not (isRepeat d || contains text message) =>
      ["  help: \{indented text}"]
    _ => []
  let again =
    option "" (at => " (the mistake at \{at} again)") (startOf "repeatOf" d)
  "\{place} \{severity} \{textOr "?" "code" d}: \{indented message}\{again}"
    :: help ++ option [] (fix => [fixLine fix]) (get "fix" d)

-- A fix is one `{range, replacement}` or an `edits` list of them that apply
-- together.
fixLine : Json -> String
fixLine fix =
  let edits = match get "edits" fix
    None => [fix]
    Some _ => items "edits" fix
  let kind = option "" (text => " (\{text})") (textField "applicability" fix)
  "  fix\{kind}: \{joinWith "; " (map editText edits)}"

-- One `{range, replacement}`.
export
editText : Json -> String
editText edit =
  let replacement = render (JString (textOr "" "replacement" edit))
  "replace \{optionOr "?" (rangeOf edit)} with \{replacement}"

-- # Tests

{- | A medaka_test report. -}
export
testSummary : Json -> String
testSummary doc =
  let file = textOr "?" "file" doc
  let engine = engineText (textOr "?" "engine" doc)
  match textField "typeError" doc
    Some failure =>
      joinWith
        "\n"
        ("\{file}: FAILED before any test ran."
          :: (match items "typeDiagnostics" doc
            [] => [failure]
            files => flatMap fileLines files))
    None =>
      joinWith
        "\n"
        ("\{file}: \{outcome doc} under \{engine}."
          :: exampleLines (option [] (items "examples") (get "doctests" doc))
            ++ map propertyLine (items "properties" doc)
            ++ testLines (items "tests" doc)
            ++ map notRunLine (items "notRun" doc))

notRunLine : Json -> String
notRunLine row =
  "NOT RUN, line \{countField "line" row}: \{textOr "?" "text" row} (an example's line is `-- > expr`)"

-- A `test` declaration that did not pass, with what it compared; those that
-- passed are one line.
testLines : List Json -> List String
testLines tests =
  let (passed, others) =
    partition (t => textField "status" t == Some "pass") tests
  let passedLine = match passed
    [] => []
    _ => ["tests passed: \{length passed}"]
  flatMap failedTestLines others ++ passedLine

failedTestLines : Json -> List String
failedTestLines t =
  let issue = option "" (n => ", issue #\{n}") (intField "issue" t)
  -- The detail of a comparison says both sides, so they are not said twice.
  let said = match textField "detail" t
    Some _ => ["detail", "pin"]
    None => ["expected", "actual", "pin"]
  "test \{render (JString (textOr "?" "name" t))} at line \{countField "line" t} \{textOr "?" "status" t}\{issue}"
    :: flatMap
      (key =>
        option [] (text => ["  \{key}: \{indented text}"]) (textField key t))
      said

engineText : String -> String
engineText "eval" = "eval (the interpreter, not the native backend)"
engineText name = "the \{name} engine"

outcome : Json -> String
outcome doc = match get "summary" doc
  None => "no summary"
  Some summary =>
    let passed = countField "passed" summary
    let failed = countField "failed" summary
    let held = countField "knownRed" summary
    let verdict =
      if not (isSet "ok" summary) then
        "FAILED"
      else if passed + held == 0 then
        "nothing to run"
      else
        "ok"
    let known = if held == 0 then "" else ", \{held} known red"
    let missed = match length (items "notRun" doc)
      0 => ""
      n => ", \{n} not run"
    "\{verdict}, \{passed} passed, \{failed} failed\{known}\{missed}"

exampleLines : List Json -> List String
exampleLines examples =
  let (passed, others) =
    partition (e => textField "status" e == Some "pass") examples
  let passedLine = match passed
    [] => []
    _ => [
      "doctests passed, by line: \{joinWith ", " (map exampleLineNumber passed)}",
    ]
  flatMap failedExampleLines others ++ passedLine

exampleLineNumber : Json -> String
exampleLineNumber e = option "?" (n => display (n + 1)) (intField "line" e)

failedExampleLines : Json -> List String
failedExampleLines e =
  "doctest at line \{exampleLineNumber e} \{textOr "?" "status" e}: \{indented (textOr "" "input" e)}"
    :: flatMap
      (key =>
        option [] (text => ["  \{key}: \{indented text}"]) (textField key e))
      ["expected", "actual", "detail"]

propertyLine : Json -> String
propertyLine p =
  let status = textOr "?" "status" p
  let raw = match textField "rawStatus" p
    Some text if text /= status => ", ran as \{text}"
    _ => ""
  let kind = match get "failureKind" p
    None | Some JNull => ""
    Some why => ", \{render why}"
  let issue = option "" (n => ", issue #\{n}") (intField "issue" p)
  let detail = match textOr "" "detail" p
    "" => ""
    text => ": \{indented text}"
  let pin = option "" (text => "\n  pin: \{indented text}") (textField "pin" p)
  "property \{render (JString (textOr "?" "name" p))} \{status}\{raw}\{kind}\{issue}\{detail} (seed \{countField "seed" p}, cases \{countField "cases" p})\{pin}"

-- # Symbols and positions

{- | A medaka_find outline. -}
export
outlineSummary : Json -> String
outlineSummary doc =
  let symbols = items "symbols" doc
  let uri = option "?" pathText (get "origin" doc)
  let partial = match textField "completeness" doc
    Some "partial" => [
      "PARTIAL (\{textOr "?" "stop" doc}): the source was not read to its end, so declarations may be missing.",
    ]
    _ => []
  joinWith
    "\n"
    ("\{counted (length symbols) "declaration"} in \{uri}."
      :: partial
        ++ map regionLine (items "invalidRegions" doc)
        ++ flatMap (diagnosticLines uri) (items "diagnostics" doc)
        ++ flatMap (symbolLines "") symbols)

regionLine : Json -> String
regionLine region =
  "not read: \{optionOr "?" (rangeText region)} (\{textOr "?" "reason" region})"

-- A name's own position is given where the declaration does not start with it.
symbolLines : String -> Json -> List String
symbolLines indent symbol =
  let kind = option "?" symbolKind (intField "kind" symbol)
  let start = startOf "range" symbol
  let named = match startOf "selectionRange" symbol
    Some at if Some at /= start => ", name at \{at}"
    _ => ""
  "\{indent}\{textOr "?" "name" symbol} (\{kind}) \{optionOr "?" (rangeOf symbol)}\{named}"
    :: flatMap (symbolLines "\{indent}  ") (items "children" symbol)

startOf : String -> Json -> Option String
startOf key symbol = do
  range <- get key symbol
  map positionText (get "start" range)

-- The LSP symbol kinds `tools.syntax_queries` gives Medaka's declarations.
symbolKind : Int -> String
symbolKind 5 = "impl"
symbolKind 6 = "method"
symbolKind 8 = "field"
symbolKind 10 = "data"
symbolKind 11 = "interface"
symbolKind 12 = "function"
symbolKind 13 = "signature"
symbolKind 22 = "constructor"
symbolKind 23 = "newtype"
symbolKind 24 = "effect"
symbolKind 26 = "type alias"
symbolKind other = "symbol kind \{other}"

{- | A medaka_find answer: `locations`, or `matches` with a note or one
   entry per column. -}
export
definitionSummary : Json -> String
definitionSummary doc = joinWith "\n" (answerLines definitionLines doc)

{- | A medaka_find answer, one line per run of uses in one file. -}
export
referencesSummary : Json -> String
referencesSummary doc = joinWith "\n" (answerLines referencesLines doc)

{- | A medaka_find answer, one line per instance. -}
export
implementationsSummary : Json -> String
implementationsSummary doc =
  joinWith "\n" (answerLines implementationsLines doc)

-- An answer about a position. [found] says what was found; the other cases, which
-- every navigation tool has, are several identifiers of the name asked for, several
-- candidates for one identifier, and nothing.
answerLines : (Json -> List String) -> Json -> List String
answerLines found doc
  | not (isSet "ambiguous" doc) =
    incompleteLines doc
      ++ (if isSome (get "matches" doc) then missLines doc else found doc)
      ++ possibleLines doc
  | isSome (get "symbol" doc) =
    "'\{textOr "?" "symbol" doc}' is on the line more than once."
      :: flatMap (columnLines found) (items "matches" doc)
  | otherwise =
    "AMBIGUOUS: \{textOr "" "note" doc}."
      :: incompleteLines doc
        ++ flatMap (symbolRowLines False) (items "matches" doc)

columnLines : (Json -> List String) -> Json -> List String
columnLines found entry =
  let result = match get "result" entry
    Some (locations@(JArray _)) => jObject [("locations", locations)]
    Some answer => answer
    None => jObject []
  match answerLines found result
    [] => []
    first :: rest =>
      "col \{countField "col" entry}: \{first}" :: map (l => "  \{l}") rest

missLines : Json -> List String
missLines doc =
  let hint = match get "identifiersOnLine" doc
    None => ""
    Some _ =>
      " Identifiers on the line: \{identifiersText (items "identifiersOnLine" doc)}."
  ["\{textOr "nothing found" "note" doc}.\{hint}"]

definitionLines : Json -> List String
definitionLines doc =
  flatMap
    (location =>
      "Defined at \{locationText location}"
        :: option [] (text => ["  \{text}"]) (textField "text" location))
    (items "locations" doc)

referencesLines : Json -> List String
referencesLines doc =
  let locations = items "locations" doc
  let runs = groupBy (a b => textField "uri" a == textField "uri" b) locations
  let elsewhere = match intField "otherRecordsUses" doc
    None => []
    Some n => [
      "A check of the project decided which places name this field. Not listed, as they name another record's field of the same name or read a `Ref`: \{n}.",
    ]
  let declared = match get "libraryDeclaration" doc
    None => []
    Some place =>
      "A name of the library, declared at \{locationText place}. The library's own files are not listed."
        :: option [] (text => ["  \{text}"]) (textField "text" place)
  -- Said of an answer that lacks nothing, so that no search by text is made to
  -- see whether it does.
  let whole =
    if isSome (get "incomplete" doc) then
      ""
    else
      " No other use is in the project's code."
  match textField "unused" doc
    Some subject =>
      declared
        ++ ("No file of the project uses \{subject}." :: elsewhere)
        ++ mentionLines doc
    None =>
      declared
        ++ ("\{counted (length locations) "reference"} in \{counted (length runs) "file"}, each at the line:col it starts.\{whole}"
          :: flatMap referenceLines runs ++ elsewhere)
        ++ mentionLines doc

-- The comments and strings that hold the name: text, which is no use of it.
mentionLines : Json -> List String
mentionLines doc = match get "mentions" doc
  None => []
  Some held if (Some n) <- intField "unreadFiles" held => [
    "Comments and strings were not searched for the name: \{intToString n} files have its text, too many for one call to read them for it.",
  ]
  Some held =>
    let named = items "named" held
    let total = countField "namedCount" held
    let more =
      if total > length named then
        ["  and \{intToString (total - length named)} more"]
      else
        []
    let written = match total
      0 => []
      _ =>
        "Comments and strings write the name in \{counted total "place"}, where no binder says what it names:"
          :: flatMap
              referenceLines
              (groupBy (a b => textField "uri" a == textField "uri" b) named)
            ++ more
    let worded = match countField "others" held
      0 => []
      n => [
        "\{counted n (if total == 0 then "place" else "more place")} of comments and strings \{if n == 1 then "has" else "have"} the word, as a sentence may.",
      ]
    written ++ worded

implementationsLines : Json -> List String
implementationsLines doc = match textField "note" doc
  Some note => ["No implementations: \{note}."]
  None =>
    let subject = "\{textOr "?" "kind" doc} `\{textOr "?" "name" doc}`"
    "\{counted (countField "total" doc) "implementation"} for \{subject}."
      :: map implementationLine (items "implementations" doc)

implementationLine : Json -> String
implementationLine row =
  let clause = option "" (r => ", the method at \{r}") (methodRange row)
  let inherited =
    if isSet "usesDefault" row then
      ", which uses the interface's default"
    else
      ""
  let library = if isSet "library" row then " (library)" else ""
  "\{locationText row} \{textOr "?" "header" row}\{library}\{clause}\{inherited}"

methodRange : Json -> Option String
methodRange row = andThen (get "method" row) rangeText

{- | What an answer may lack, one line for each reason. They are an answer's
   first lines: a reader who stops at what was found has read them. -}
export
incompleteLines : Json -> List String
incompleteLines doc = match get "incomplete" doc
  None => []
  Some why =>
    map
      (reason => "INCOMPLETE: \{reason}")
      (limitReason why
        ++ unparsedReason why
        ++ (if isSet "fileLimitReached" why then
          ["the project has more files than one call reads"]
        else
          [])
        ++ otherProjectsReason why
        ++ unresolvedReason why
        ++ withoutNameReason why
        ++ map unplacedReason (items "unplacedUses" why)
        ++ possibleReason why)

-- The places `possibleReason` speaks of, which follow what was found.
possibleLines : Json -> List String
possibleLines doc =
  match option [] (items "possibleUses") (get "incomplete" doc)
    [] => []
    places =>
      "Not decided, as said above:"
        :: flatMap
          referenceLines
          (groupBy (a b => textField "uri" a == textField "uri" b) places)

limitReason : Json -> List String
limitReason why = match intField "limitReached" why
  None => []
  Some shown => ["these are the first \{shown}; pass a larger `limit` for more"]

unparsedReason : Json -> List String
unparsedReason why = match items "unparsedFiles" why
  [] => []
  files =>
    let total = countField "unparsedCount" why
    let more =
      if total > length files then " and \{total - length files} more" else ""
    [
      "nothing is known of what is in files that do not parse: \{joinWith ", " (filterMap asString files)}\{more}",
    ]

otherProjectsReason : Json -> List String
otherProjectsReason why = match items "otherProjects" why
  [] => []
  dirs =>
    let total = countField "otherProjectsCount" why
    let more =
      if total > length dirs then " and \{total - length dirs} more" else ""
    [
      "these directories are projects of their own and were not searched; pass one as `file`: \{joinWith ", " (filterMap asString dirs)}\{more}",
    ]

unresolvedReason : Json -> List String
unresolvedReason why = match items "unresolvedNames" why
  [] => []
  places => [
    "what this name means at these places is not known, so they may be further uses: \{joinWith ", " (map locationText places)}",
  ]

withoutNameReason : Json -> List String
withoutNameReason why = match items "usesWithoutName" why
  [] => []
  forms => [
    "uses that do not write the name are not listed: \{joinWith ", " (filterMap asString forms)}",
  ]

unplacedReason : Json -> String
unplacedReason row =
  "\{counted (countField "count" row) "more use"} somewhere in \{pathText row} lines \{countField "firstLine" row + 1}-\{countField "lastLine" row + 1}"

possibleReason : Json -> List String
possibleReason why = match intField "possibleFieldUses" why
  None => []
  Some n =>
    let places =
      if n == 1 then "1 more place reads" else "\{n} more places read"
    [
      "\{places} a field of this name, this one or another record's or the value of a `Ref`. The type before the `.` decides, and a check of the project could not tell them apart, which it does when the project has no errors of its own. They are listed last",
    ]

{- | A medaka_find search: each symbol with its place, handle, signature, doc
   comment and body. -}
export
searchSummary : Json -> String
searchSummary doc =
  let rows = items "symbols" doc
  let next =
    option
      []
      (cursor => ["More: repeat the call with `cursor` \{cursor}."])
      (textField "nextCursor" doc)
  let here = "\{length rows} here"
  let headline = match filterMap asString (items "matchedWords" doc)
    [] => "\{counted (countField "total" doc) "symbol"} found, \{here}."
    words =>
      let listed = joinWith ", " (map (w => "`\{w}`") words)
      let place =
        if get "inSignature" doc == Some (JBool True) then
          "the signature"
        else
          "the name, the signature or the doc comment"
      let held = countField "wordsHeld" doc
      if countField "total" doc == 0 then
        "No declaration has \{listed} in \{place}."
      else if held < length words then
        "No declaration has all of \{listed} in \{place}. \{counted (countField "total" doc) "declaration"} with \{intToString held} of them, \{here}."
      else
        "\{counted (countField "total" doc) "declaration"} with \{listed} in \{place}, \{here}."
  let below = match filterMap asString (items "heldBelow" doc)
    [] => []
    dirs =>
      let more =
        if length dirs > mostBelow then
          ", and \{intToString (length dirs - mostBelow)} more"
        else
          ""
      [
        "Not searched: the projects below this one. Of them, these have it in a file: \{joinWith ", " (take mostBelow dirs)}\{more}. Pass one as `file`.",
      ]
  let library = match countField "heldInLibrary" doc
    0 => []
    n => [
      "The library declares \{counted n "exported name"} that \{if n == 1 then "matches" else "match"}, not listed: pass `scope` \"library\" or \"all\".",
    ]
  joinWith
    "\n"
    (incompleteLines doc
      ++ (headline
        :: library ++ below ++ flatMap (symbolRowLines True) rows ++ next))

-- How many projects below a search names.
mostBelow : Int
mostBelow = 6

-- A symbol on a line of its own, with what the row says of it below when [whole].
symbolRowLines : Bool -> Json -> List String
symbolRowLines whole row =
  let owner = option "" (o => " of \{o}") (textField "owner" row)
  let place = match textField "uri" row
    None => ""
    Some _ => " in \{textOr "?" "module" row} at \{locationText row}"
  let secret =
    if get "public" row == Some (JBool False) then ", private" else ""
  let handle = match (textField "address" row, textField "handle" row)
    (Some address, _) => ", `name`: \{address}"
    (None, Some h) => ", handle \{h}"
    (None, None) => ""
  let below key =
    option [] (text => ["  \{key}: \{indented text}"]) (textField key row)
  "\{textOr "?" "name" row} (\{textOr "?" "kind" row}\{owner}\{secret})\{place}\{handle}"
    :: (if whole then flatMap below ["signature", "doc", "body"] else [])

identifiersText : List Json -> String
identifiersText [] = "(none)"
identifiersText ids =
  joinWith
    ", "
    (map (i => "\{textOr "?" "name" i} (col \{countField "col" i})") ids)

-- The uses in one file: its path, then a line for each.
referenceLines : List Json -> List String
referenceLines [] = []
referenceLines (uses@(first :: _)) =
  pathText first :: map (use => "  \{startLine use}") uses
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "partition" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig false "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))
(DTypeSig false "textOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String")))))
(DFunDef false "textOr" ((PVar "absent") (PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "absent")) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "j"))))
(DTypeSig true "intField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "intField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asInt")))
(DTypeSig false "countField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "intField") (EVar "key")) (EVar "j"))))
(DTypeSig true "items" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "items" ((PVar "key") (PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray"))))
(DTypeSig false "isSet" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isSet" ((PVar "key") (PVar "j")) (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig true "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") (PVar "noun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString "s"))))
(DTypeSig false "indented" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indented" ((PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\n  "))) (EVar "text")))
(DTypeSig false "positionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "positionText" ((PVar "p")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "p")) (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "p"))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm PWild () (ELit (LString "?")))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeText" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "j"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "j"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "start")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "end")))) (ELit (LString "")))))))))
(DTypeSig false "rangeOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeOf" ((PVar "j")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "j"))) (EVar "rangeText")))
(DTypeSig false "pathText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "pathText" ((PVar "location")) (EBlock (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "location"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "uri")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri"))))))
(DTypeSig true "locationText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "locationText" ((PVar "location")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "pathText") (EVar "location")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "location"))))) (ELit (LString ""))))
(DTypeSig false "startLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "startLine" ((PVar "location")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "location")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "location")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "at"))))))
(DTypeSig true "diagnosticsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "diagnosticsSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "doc"))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file")))))) (EVar "files")) (arm (PList) ((GBool (EApp (EVar "isEmpty") (EVar "files")))) (ELit (LString "Nothing was checked: no file was given."))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "No diagnostics")) (EApp (EVar "$core.display") (EApp (EVar "cleanScope") (EVar "files")))) (ELit (LString ".")))) (arm (PVar "faulty") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "faulty"))) (DoLet false false (PVar "clean") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (EApp (EVar "length") (EVar "faulty")))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EVar "clean") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "clean")) (ELit (LString "other file"))))) (ELit (LString " had none."))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EVar "found")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "faulty")))))))))))
(DTypeSig false "cleanScope" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "cleanScope" ((PList)) (ELit (LString "")))
(DFunDef false "cleanScope" ((PList (PVar "file"))) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (ELit (LString ""))))
(DFunDef false "cleanScope" ((PVar "files")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "files")))) (ELit (LString " files"))))
(DTypeSig true "severityCounts" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "severityCounts" ((PVar "diagnostics")) (EBlock (DoLet false false (PVar "mistakes") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isRepeat"))) (EVar "diagnostics"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "count") (EVar "isErrorDiagnostic")) (EVar "mistakes"))) (DoLet false false (PVar "warnings") (EBinOp "-" (EApp (EVar "length") (EVar "mistakes")) (EVar "errors"))) (DoExpr (EMatch (ETuple (EVar "errors") (EVar "warnings")) (arm (PTuple PWild (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) PWild) () (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning"))))) (ELit (LString ""))))))))
(DTypeSig false "isRepeat" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isRepeat" ((PVar "d")) (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "repeatOf"))) (EVar "d"))))
(DTypeSig false "isErrorDiagnostic" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isErrorDiagnostic" ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "intField") (ELit (LString "severity"))) (EVar "d")) (EApp (EVar "Some") (ELit (LInt 1)))))
(DTypeSig true "fileLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "file")) (EApp (EApp (EVar "flatMap") (EApp (EVar "diagnosticLines") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file"))))
(DTypeSig false "diagnosticLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "diagnosticLines" ((PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "option") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (no position)")))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "rangeOf") (EVar "d")))) (DoLet false false (PVar "severity") (EIf (EApp (EVar "isErrorDiagnostic") (EVar "d")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "message") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "message"))) (EVar "d"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "help"))) (EVar "d")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isRepeat") (EVar "d")) (EApp (EApp (EVar "contains") (EVar "text")) (EVar "message")))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  help: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "again") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString " (the mistake at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " again)"))))) (EApp (EApp (EVar "startOf") (ELit (LString "repeatOf"))) (EVar "d")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "severity"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "code"))) (EVar "d")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "message")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "again"))) (ELit (LString ""))) (EBinOp "++" (EVar "help") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "fix")) (EListLit (EApp (EVar "fixLine") (EVar "fix"))))) (EApp (EApp (EVar "get") (ELit (LString "fix"))) (EVar "d"))))))))
(DTypeSig false "fixLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fixLine" ((PVar "fix")) (EBlock (DoLet false false (PVar "edits") (EMatch (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "fix")) (arm (PCon "None") () (EListLit (EVar "fix"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "fix"))))) (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ")"))))) (EApp (EApp (EVar "textField") (ELit (LString "applicability"))) (EVar "fix")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  fix")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EVar "editText")) (EVar "edits"))))) (ELit (LString ""))))))
(DTypeSig true "editText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "editText" ((PVar "edit")) (EBlock (DoLet false false (PVar "replacement") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "replacement"))) (EVar "edit"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replace ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "edit"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "replacement"))) (ELit (LString ""))))))
(DTypeSig true "testSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "testSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "doc"))) (DoLet false false (PVar "engine") (EApp (EVar "engineText") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "engine"))) (EVar "doc")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "typeError"))) (EVar "doc")) (arm (PCon "Some" (PVar "failure")) () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": FAILED before any test ran."))) (EMatch (EApp (EApp (EVar "items") (ELit (LString "typeDiagnostics"))) (EVar "doc")) (arm (PList) () (EListLit (EVar "failure"))) (arm (PVar "files") () (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "files"))))))) (arm (PCon "None") () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "outcome") (EVar "doc")))) (ELit (LString " under "))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "exampleLines") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "doc")))) (EApp (EApp (EVar "map") (EVar "propertyLine")) (EApp (EApp (EVar "items") (ELit (LString "properties"))) (EVar "doc")))) (EApp (EVar "testLines") (EApp (EApp (EVar "items") (ELit (LString "tests"))) (EVar "doc")))) (EApp (EApp (EVar "map") (EVar "notRunLine")) (EApp (EApp (EVar "items") (ELit (LString "notRun"))) (EVar "doc")))))))))))
(DTypeSig false "notRunLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "notRunLine" ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NOT RUN, line ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "line"))) (EVar "row")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "text"))) (EVar "row")))) (ELit (LString " (an example's line is `-- > expr`)"))))
(DTypeSig false "testLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testLines" ((PVar "tests")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "t")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "t")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "tests"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "tests passed: ")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "passed")))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "failedTestLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "failedTestLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedTestLines" ((PVar "t")) (EBlock (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "t")))) (DoLet false false (PVar "said") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "detail"))) (EVar "t")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "detail")) (ELit (LString "pin")))) (arm (PCon "None") () (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "pin")))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "t")))))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "line"))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "t"))))) (EVar "said"))))))
(DTypeSig false "engineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "engineText" ((PLit (LString "eval"))) (ELit (LString "eval (the interpreter, not the native backend)")))
(DFunDef false "engineText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " engine"))))
(DTypeSig false "outcome" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outcome" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString "no summary"))) (arm (PCon "Some" (PVar "summary")) () (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countField") (ELit (LString "passed"))) (EVar "summary"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countField") (ELit (LString "failed"))) (EVar "summary"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "knownRed"))) (EVar "summary"))) (DoLet false false (PVar "verdict") (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ok"))) (EVar "summary"))) (ELit (LString "FAILED")) (EIf (EBinOp "==" (EBinOp "+" (EVar "passed") (EVar "held")) (ELit (LInt 0))) (ELit (LString "nothing to run")) (ELit (LString "ok"))))) (DoLet false false (PVar "known") (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " known red"))))) (DoLet false false (PVar "missed") (EMatch (EApp (EVar "length") (EApp (EApp (EVar "items") (ELit (LString "notRun"))) (EVar "doc"))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " not run")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "passed"))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EVar "failed"))) (ELit (LString " failed"))) (EApp (EVar "$core.display") (EVar "known"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "missed"))) (ELit (LString ""))))))))
(DTypeSig false "exampleLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exampleLines" ((PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "e")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "examples"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "doctests passed, by line: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "exampleLineNumber")) (EVar "passed"))))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "failedExampleLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "exampleLineNumber" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "exampleLineNumber" ((PVar "e")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (ELam ((PVar "n")) (EApp (EVar "display") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "e"))))
(DTypeSig false "failedExampleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedExampleLines" ((PVar "e")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "doctest at line ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLineNumber") (EVar "e")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "input"))) (EVar "e"))))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "e"))))) (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "detail"))))))
(DTypeSig false "propertyLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "propertyLine" ((PVar "p")) (EBlock (DoLet false false (PVar "status") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "p"))) (DoLet false false (PVar "raw") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "rawStatus"))) (EVar "p")) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "status")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", ran as ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "p")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull"))) () (ELit (LString ""))) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "why")))) (ELit (LString "")))))) (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "p")))) (DoLet false false (PVar "detail") (EMatch (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "detail"))) (EVar "p")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "text") () (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (DoLet false false (PVar "pin") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  pin: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "pin"))) (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "p")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString " (seed "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "seed"))) (EVar "p")))) (ELit (LString ", cases "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "cases"))) (EVar "p")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString ""))))))
(DTypeSig true "outlineSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outlineSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "symbols") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "pathText")) (EApp (EApp (EVar "get") (ELit (LString "origin"))) (EVar "doc")))) (DoLet false false (PVar "partial") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "completeness"))) (EVar "doc")) (arm (PCon "Some" (PLit (LString "partial"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "PARTIAL (")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "stop"))) (EVar "doc")))) (ELit (LString "): the source was not read to its end, so declarations may be missing."))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "symbols"))) (ELit (LString "declaration"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EVar "map") (EVar "regionLine")) (EApp (EApp (EVar "items") (ELit (LString "invalidRegions"))) (EVar "doc")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "diagnosticLines") (EVar "uri"))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "doc")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolLines") (ELit (LString "")))) (EVar "symbols"))))))))
(DTypeSig false "regionLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "regionLine" ((PVar "region")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "not read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeText") (EVar "region"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "reason"))) (EVar "region")))) (ELit (LString ")"))))
(DTypeSig false "symbolLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolLines" ((PVar "indent") (PVar "symbol")) (EBlock (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "symbolKind")) (EApp (EApp (EVar "intField") (ELit (LString "kind"))) (EVar "symbol")))) (DoLet false false (PVar "start") (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "symbol"))) (DoLet false false (PVar "named") (EMatch (EApp (EApp (EVar "startOf") (ELit (LString "selectionRange"))) (EVar "symbol")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "/=" (EApp (EVar "Some") (EVar "at")) (EVar "start")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", name at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "symbol")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "symbol"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolLines") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "  "))))) (EApp (EApp (EVar "items") (ELit (LString "children"))) (EVar "symbol")))))))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "startOf" ((PVar "key") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "symbol"))) (ELam ((PVar "range")) (EApp (EApp (EVar "map") (EVar "positionText")) (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))))))
(DTypeSig false "symbolKind" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "symbolKind" ((PLit (LInt 5))) (ELit (LString "impl")))
(DFunDef false "symbolKind" ((PLit (LInt 6))) (ELit (LString "method")))
(DFunDef false "symbolKind" ((PLit (LInt 8))) (ELit (LString "field")))
(DFunDef false "symbolKind" ((PLit (LInt 10))) (ELit (LString "data")))
(DFunDef false "symbolKind" ((PLit (LInt 11))) (ELit (LString "interface")))
(DFunDef false "symbolKind" ((PLit (LInt 12))) (ELit (LString "function")))
(DFunDef false "symbolKind" ((PLit (LInt 13))) (ELit (LString "signature")))
(DFunDef false "symbolKind" ((PLit (LInt 22))) (ELit (LString "constructor")))
(DFunDef false "symbolKind" ((PLit (LInt 23))) (ELit (LString "newtype")))
(DFunDef false "symbolKind" ((PLit (LInt 24))) (ELit (LString "effect")))
(DFunDef false "symbolKind" ((PLit (LInt 26))) (ELit (LString "type alias")))
(DFunDef false "symbolKind" ((PVar "other")) (EBinOp "++" (EBinOp "++" (ELit (LString "symbol kind ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ""))))
(DTypeSig true "definitionSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "definitionSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "definitionLines")) (EVar "doc"))))
(DTypeSig true "referencesSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "referencesSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "referencesLines")) (EVar "doc"))))
(DTypeSig true "implementationsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "implementationsSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "implementationsLines")) (EVar "doc"))))
(DTypeSig false "answerLines" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "answerLines" ((PVar "found") (PVar "doc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ambiguous"))) (EVar "doc"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EApp (EVar "missLines") (EVar "doc")) (EApp (EVar "found") (EVar "doc")))) (EApp (EVar "possibleLines") (EVar "doc"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "symbol"))) (EVar "doc"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "symbol"))) (EVar "doc")))) (ELit (LString "' is on the line more than once."))) (EApp (EApp (EVar "flatMap") (EApp (EVar "columnLines") (EVar "found"))) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc")))) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "AMBIGUOUS: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolRowLines") (EVar "False"))) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "columnLines" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "columnLines" ((PVar "found") (PVar "entry")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "entry")) (arm (PCon "Some" (PAs "locations" (PCon "JArray" PWild))) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "locations")) (EVar "locations"))))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit))))) (DoExpr (EMatch (EApp (EApp (EVar "answerLines") (EVar "found")) (EVar "result")) (arm (PList) () (EListLit)) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "entry")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))) (EVar "rest"))))))))
(DTypeSig false "missLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "missLines" ((PVar "doc")) (EBlock (DoLet false false (PVar "hint") (EMatch (EApp (EApp (EVar "get") (ELit (LString "identifiersOnLine"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " Identifiers on the line: ")) (EApp (EVar "$core.display") (EApp (EVar "identifiersText") (EApp (EApp (EVar "items") (ELit (LString "identifiersOnLine"))) (EVar "doc"))))) (ELit (LString ".")))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "nothing found"))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))))))
(DTypeSig false "definitionLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "definitionLines" ((PVar "doc")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "location")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "Defined at ")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "location")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "location")))))) (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))))
(DTypeSig false "referencesLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referencesLines" ((PVar "doc")) (EBlock (DoLet false false (PVar "locations") (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "locations"))) (DoLet false false (PVar "elsewhere") (EMatch (EApp (EApp (EVar "intField") (ELit (LString "otherRecordsUses"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "A check of the project decided which places name this field. Not listed, as they name another record's field of the same name or read a `Ref`: ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "."))))))) (DoLet false false (PVar "declared") (EMatch (EApp (EApp (EVar "get") (ELit (LString "libraryDeclaration"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "place")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "A name of the library, declared at ")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString ". The library's own files are not listed."))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "place"))))))) (DoLet false false (PVar "whole") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc"))) (ELit (LString "")) (ELit (LString " No other use is in the project's code.")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "unused"))) (EVar "doc")) (arm (PCon "Some" (PVar "subject")) () (EBinOp "++" (EBinOp "++" (EVar "declared") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "No file of the project uses ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "."))) (EVar "elsewhere"))) (EApp (EVar "mentionLines") (EVar "doc")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EVar "declared") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "locations"))) (ELit (LString "reference"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "runs"))) (ELit (LString "file"))))) (ELit (LString ", each at the line:col it starts."))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ""))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "referenceLines")) (EVar "runs")) (EVar "elsewhere")))) (EApp (EVar "mentionLines") (EVar "doc"))))))))
(DTypeSig false "mentionLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "mentionLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "mentions"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "held")) ((GBind (PCon "Some" (PVar "n")) (EApp (EApp (EVar "intField") (ELit (LString "unreadFiles"))) (EVar "held")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Comments and strings were not searched for the name: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files have its text, too many for one call to read them for it."))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "items") (ELit (LString "named"))) (EVar "held"))) (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "namedCount"))) (EVar "held"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EVar "length") (EVar "named"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EApp (EVar "length") (EVar "named")))))) (ELit (LString " more")))) (EListLit))) (DoLet false false (PVar "written") (EMatch (EVar "total") (arm (PLit (LInt 0)) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "Comments and strings write the name in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "place"))))) (ELit (LString ", where no binder says what it names:"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "referenceLines")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "named"))) (EVar "more")))))) (DoLet false false (PVar "worded") (EMatch (EApp (EApp (EVar "countField") (ELit (LString "others"))) (EVar "held")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (ELit (LString "place")) (ELit (LString "more place")))))) (ELit (LString " of comments and strings "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "has")) (ELit (LString "have"))))) (ELit (LString " the word, as a sentence may."))))))) (DoExpr (EBinOp "++" (EVar "written") (EVar "worded")))))))
(DTypeSig false "implementationsLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implementationsLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "note"))) (EVar "doc")) (arm (PCon "Some" (PVar "note")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "No implementations: ")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "."))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "kind"))) (EVar "doc")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "doc")))) (ELit (LString "`")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "implementation"))))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "."))) (EApp (EApp (EVar "map") (EVar "implementationLine")) (EApp (EApp (EVar "items") (ELit (LString "implementations"))) (EVar "doc")))))))))
(DTypeSig false "implementationLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "implementationLine" ((PVar "row")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString ", the method at ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "methodRange") (EVar "row")))) (DoLet false false (PVar "inherited") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "usesDefault"))) (EVar "row")) (ELit (LString ", which uses the interface's default")) (ELit (LString "")))) (DoLet false false (PVar "library") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "library"))) (EVar "row")) (ELit (LString " (library)")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "row")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "header"))) (EVar "row")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "library"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "inherited"))) (ELit (LString ""))))))
(DTypeSig false "methodRange" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodRange" ((PVar "row")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "method"))) (EVar "row"))) (EVar "rangeText")))
(DTypeSig true "incompleteLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "incompleteLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EVar "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "limitReason") (EVar "why")) (EApp (EVar "unparsedReason") (EVar "why"))) (EIf (EApp (EApp (EVar "isSet") (ELit (LString "fileLimitReached"))) (EVar "why")) (EListLit (ELit (LString "the project has more files than one call reads"))) (EListLit))) (EApp (EVar "otherProjectsReason") (EVar "why"))) (EApp (EVar "unresolvedReason") (EVar "why"))) (EApp (EVar "withoutNameReason") (EVar "why"))) (EApp (EApp (EVar "map") (EVar "unplacedReason")) (EApp (EApp (EVar "items") (ELit (LString "unplacedUses"))) (EVar "why")))) (EApp (EVar "possibleReason") (EVar "why")))))))
(DTypeSig false "possibleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "possibleLines" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "possibleUses")))) (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc"))) (arm (PList) () (EListLit)) (arm (PVar "places") () (EBinOp "::" (ELit (LString "Not decided, as said above:")) (EApp (EApp (EVar "flatMap") (EVar "referenceLines")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "places")))))))
(DTypeSig false "limitReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "limitReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "intField") (ELit (LString "limitReached"))) (EVar "why")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "shown")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "these are the first ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "; pass a larger `limit` for more")))))))
(DTypeSig false "unparsedReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unparsedReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "unparsedFiles"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EBlock (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "unparsedCount"))) (EVar "why"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EVar "length") (EVar "files"))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EBinOp "-" (EVar "total") (EApp (EVar "length") (EVar "files"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "nothing is known of what is in files that do not parse: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "filterMap") (EVar "asString")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))))
(DTypeSig false "otherProjectsReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "otherProjectsReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "otherProjects"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "otherProjectsCount"))) (EVar "why"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EVar "length") (EVar "dirs"))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EBinOp "-" (EVar "total") (EApp (EVar "length") (EVar "dirs"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "these directories are projects of their own and were not searched; pass one as `file`: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "filterMap") (EVar "asString")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))))
(DTypeSig false "unresolvedReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unresolvedReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "unresolvedNames"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "places") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "what this name means at these places is not known, so they may be further uses: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "locationText")) (EVar "places"))))) (ELit (LString "")))))))
(DTypeSig false "withoutNameReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withoutNameReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "usesWithoutName"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "forms") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "uses that do not write the name are not listed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "filterMap") (EVar "asString")) (EVar "forms"))))) (ELit (LString "")))))))
(DTypeSig false "unplacedReason" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "unplacedReason" ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "count"))) (EVar "row"))) (ELit (LString "more use"))))) (ELit (LString " somewhere in "))) (EApp (EVar "$core.display") (EApp (EVar "pathText") (EVar "row")))) (ELit (LString " lines "))) (EApp (EVar "$core.display") (EBinOp "+" (EApp (EApp (EVar "countField") (ELit (LString "firstLine"))) (EVar "row")) (ELit (LInt 1))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EBinOp "+" (EApp (EApp (EVar "countField") (ELit (LString "lastLine"))) (EVar "row")) (ELit (LInt 1))))) (ELit (LString ""))))
(DTypeSig false "possibleReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "possibleReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "intField") (ELit (LString "possibleFieldUses"))) (EVar "why")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "places") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "1 more place reads")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " more places read"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "places"))) (ELit (LString " a field of this name, this one or another record's or the value of a `Ref`. The type before the `.` decides, and a check of the project could not tell them apart, which it does when the project has no errors of its own. They are listed last")))))))))
(DTypeSig true "searchSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "searchSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "cursor")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "More: repeat the call with `cursor` ")) (EApp (EVar "$core.display") (EVar "cursor"))) (ELit (LString ".")))))) (EApp (EApp (EVar "textField") (ELit (LString "nextCursor"))) (EVar "doc")))) (DoLet false false (PVar "here") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "rows")))) (ELit (LString " here")))) (DoLet false false (PVar "headline") (EMatch (EApp (EApp (EVar "filterMap") (EVar "asString")) (EApp (EApp (EVar "items") (ELit (LString "matchedWords"))) (EVar "doc"))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "symbol"))))) (ELit (LString " found, "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ".")))) (arm (PVar "words") () (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "w")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`"))))) (EVar "words")))) (DoLet false false (PVar "place") (EIf (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "inSignature"))) (EVar "doc")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))) (ELit (LString "the signature")) (ELit (LString "the name, the signature or the doc comment")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "wordsHeld"))) (EVar "doc"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No declaration has ")) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "."))) (EIf (EBinOp "<" (EVar "held") (EApp (EVar "length") (EVar "words"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No declaration has all of ")) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "declaration"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "held")))) (ELit (LString " of them, "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "declaration"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ".")))))))))) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EVar "filterMap") (EVar "asString")) (EApp (EApp (EVar "items") (ELit (LString "heldBelow"))) (EVar "doc"))) (arm (PList) () (EListLit)) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "dirs")) (EVar "mostBelow")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "dirs")) (EVar "mostBelow"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Not searched: the projects below this one. Of them, these have it in a file: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostBelow")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Pass one as `file`."))))))))) (DoLet false false (PVar "library") (EMatch (EApp (EApp (EVar "countField") (ELit (LString "heldInLibrary"))) (EVar "doc")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The library declares ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "exported name"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "matches")) (ELit (LString "match"))))) (ELit (LString ", not listed: pass `scope` \"library\" or \"all\"."))))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EBinOp "::" (EVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "library") (EVar "below")) (EApp (EApp (EVar "flatMap") (EApp (EVar "symbolRowLines") (EVar "True"))) (EVar "rows"))) (EVar "next"))))))))
(DTypeSig false "mostBelow" (TyCon "Int"))
(DFunDef false "mostBelow" () (ELit (LInt 6)))
(DTypeSig false "symbolRowLines" (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolRowLines" ((PVar "whole") (PVar "row")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString " of ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "owner"))) (EVar "row")))) (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "row")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "module"))) (EVar "row")))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "row")))) (ELit (LString "")))))) (DoLet false false (PVar "secret") (EIf (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "public"))) (EVar "row")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "False")))) (ELit (LString ", private")) (ELit (LString "")))) (DoLet false false (PVar "handle") (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "address"))) (EVar "row")) (EApp (EApp (EVar "textField") (ELit (LString "handle"))) (EVar "row"))) (arm (PTuple (PCon "Some" (PVar "address")) PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString ", `name`: ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "h"))) () (EBinOp "++" (EBinOp "++" (ELit (LString ", handle ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "None")) () (ELit (LString ""))))) (DoLet false true (PVar "below") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "row"))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "kind"))) (EVar "row")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "secret"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "handle"))) (ELit (LString ""))) (EIf (EVar "whole") (EApp (EApp (EVar "flatMap") (EVar "below")) (EListLit (ELit (LString "signature")) (ELit (LString "doc")) (ELit (LString "body")))) (EListLit))))))
(DTypeSig false "identifiersText" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "identifiersText" ((PList)) (ELit (LString "(none)")))
(DFunDef false "identifiersText" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "i")))) (ELit (LString " (col "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "i")))) (ELit (LString ")"))))) (EVar "ids"))))
(DTypeSig false "referenceLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceLines" ((PList)) (EListLit))
(DFunDef false "referenceLines" ((PAs "uses" (PCons (PVar "first") PWild))) (EBinOp "::" (EApp (EVar "pathText") (EVar "first")) (EApp (EApp (EVar "map") (ELam ((PVar "use")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "startLine") (EVar "use")))) (ELit (LString ""))))) (EVar "uses"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "partition" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "replaceAll" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DTypeSig false "textField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "textField" ((PVar "key") (PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asString")))
(DTypeSig false "textOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String")))))
(DFunDef false "textOr" ((PVar "absent") (PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (EVar "absent")) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "j"))))
(DTypeSig true "intField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "intField" ((PVar "key") (PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asInt")))
(DTypeSig false "countField" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countField" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "intField") (EVar "key")) (EVar "j"))))
(DTypeSig true "items" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "items" ((PVar "key") (PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray"))))
(DTypeSig false "isSet" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool"))))
(DFunDef false "isSet" ((PVar "key") (PVar "j")) (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig true "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "noun")) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") (PVar "noun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString "s"))))
(DTypeSig false "indented" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indented" ((PVar "text")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\n  "))) (EVar "text")))
(DTypeSig false "positionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "positionText" ((PVar "p")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "p")) (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "p"))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm PWild () (ELit (LString "?")))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeText" ((PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "j"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "j"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "start")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "positionText") (EVar "end")))) (ELit (LString "")))))))))
(DTypeSig false "rangeOf" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "rangeOf" ((PVar "j")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "j"))) (EVar "rangeText")))
(DTypeSig false "pathText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "pathText" ((PVar "location")) (EBlock (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "uri"))) (EVar "location"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "uri")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri"))))))
(DTypeSig true "locationText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "locationText" ((PVar "location")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "pathText") (EVar "location")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "location"))))) (ELit (LString ""))))
(DTypeSig false "startLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "startLine" ((PVar "location")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "location")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "location")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EVar "at"))))))
(DTypeSig true "diagnosticsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "diagnosticsSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "doc"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file")))))) (EVar "files")) (arm (PList) ((GBool (EApp (EMethodRef "isEmpty") (EVar "files")))) (ELit (LString "Nothing was checked: no file was given."))) (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "No diagnostics")) (EApp (EVar "$core.display") (EApp (EVar "cleanScope") (EVar "files")))) (ELit (LString ".")))) (arm (PVar "faulty") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "faulty"))) (DoLet false false (PVar "clean") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (EApp (EMethodRef "length") (EVar "faulty")))) (DoLet false false (PVar "rest") (EIf (EBinOp "==" (EVar "clean") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString " ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "clean")) (ELit (LString "other file"))))) (ELit (LString " had none."))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EVar "found")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "faulty")))))))))))
(DTypeSig false "cleanScope" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "cleanScope" ((PList)) (ELit (LString "")))
(DFunDef false "cleanScope" ((PList (PVar "file"))) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (ELit (LString ""))))
(DFunDef false "cleanScope" ((PVar "files")) (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "files")))) (ELit (LString " files"))))
(DTypeSig true "severityCounts" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "severityCounts" ((PVar "diagnostics")) (EBlock (DoLet false false (PVar "mistakes") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isRepeat"))) (EVar "diagnostics"))) (DoLet false false (PVar "errors") (EApp (EApp (EDictApp "count") (EVar "isErrorDiagnostic")) (EVar "mistakes"))) (DoLet false false (PVar "warnings") (EBinOp "-" (EApp (EMethodRef "length") (EVar "mistakes")) (EVar "errors"))) (DoExpr (EMatch (ETuple (EVar "errors") (EVar "warnings")) (arm (PTuple PWild (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) PWild) () (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "errors")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "warnings")) (ELit (LString "warning"))))) (ELit (LString ""))))))))
(DTypeSig false "isRepeat" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isRepeat" ((PVar "d")) (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "repeatOf"))) (EVar "d"))))
(DTypeSig false "isErrorDiagnostic" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isErrorDiagnostic" ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "intField") (ELit (LString "severity"))) (EVar "d")) (EApp (EVar "Some") (ELit (LInt 1)))))
(DTypeSig true "fileLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileLines" ((PVar "file")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "diagnosticLines") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "file")))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "file"))))
(DTypeSig false "diagnosticLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "diagnosticLines" ((PVar "path") (PVar "d")) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EApp (EVar "option") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (no position)")))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "rangeOf") (EVar "d")))) (DoLet false false (PVar "severity") (EIf (EApp (EVar "isErrorDiagnostic") (EVar "d")) (ELit (LString "error")) (ELit (LString "warning")))) (DoLet false false (PVar "message") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "message"))) (EVar "d"))) (DoLet false false (PVar "help") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "help"))) (EVar "d")) (arm (PCon "Some" (PVar "text")) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isRepeat") (EVar "d")) (EApp (EApp (EVar "contains") (EVar "text")) (EVar "message")))))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  help: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (arm PWild () (EListLit)))) (DoLet false false (PVar "again") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "at")) (EBinOp "++" (EBinOp "++" (ELit (LString " (the mistake at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " again)"))))) (EApp (EApp (EVar "startOf") (ELit (LString "repeatOf"))) (EVar "d")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "severity"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "code"))) (EVar "d")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "message")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "again"))) (ELit (LString ""))) (EBinOp "++" (EVar "help") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "fix")) (EListLit (EApp (EVar "fixLine") (EVar "fix"))))) (EApp (EApp (EVar "get") (ELit (LString "fix"))) (EVar "d"))))))))
(DTypeSig false "fixLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "fixLine" ((PVar "fix")) (EBlock (DoLet false false (PVar "edits") (EMatch (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "fix")) (arm (PCon "None") () (EListLit (EVar "fix"))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "fix"))))) (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ")"))))) (EApp (EApp (EVar "textField") (ELit (LString "applicability"))) (EVar "fix")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  fix")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EVar "editText")) (EVar "edits"))))) (ELit (LString ""))))))
(DTypeSig true "editText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "editText" ((PVar "edit")) (EBlock (DoLet false false (PVar "replacement") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "replacement"))) (EVar "edit"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replace ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "edit"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "replacement"))) (ELit (LString ""))))))
(DTypeSig true "testSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "testSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "file"))) (EVar "doc"))) (DoLet false false (PVar "engine") (EApp (EVar "engineText") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "engine"))) (EVar "doc")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "typeError"))) (EVar "doc")) (arm (PCon "Some" (PVar "failure")) () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": FAILED before any test ran."))) (EMatch (EApp (EApp (EVar "items") (ELit (LString "typeDiagnostics"))) (EVar "doc")) (arm (PList) () (EListLit (EVar "failure"))) (arm (PVar "files") () (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "files"))))))) (arm (PCon "None") () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "outcome") (EVar "doc")))) (ELit (LString " under "))) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "exampleLines") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "examples")))) (EApp (EApp (EVar "get") (ELit (LString "doctests"))) (EVar "doc")))) (EApp (EApp (EMethodRef "map") (EVar "propertyLine")) (EApp (EApp (EVar "items") (ELit (LString "properties"))) (EVar "doc")))) (EApp (EVar "testLines") (EApp (EApp (EVar "items") (ELit (LString "tests"))) (EVar "doc")))) (EApp (EApp (EMethodRef "map") (EVar "notRunLine")) (EApp (EApp (EVar "items") (ELit (LString "notRun"))) (EVar "doc")))))))))))
(DTypeSig false "notRunLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "notRunLine" ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NOT RUN, line ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "line"))) (EVar "row")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "text"))) (EVar "row")))) (ELit (LString " (an example's line is `-- > expr`)"))))
(DTypeSig false "testLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testLines" ((PVar "tests")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "t")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "t")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "tests"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "tests passed: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "passed")))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "failedTestLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "failedTestLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedTestLines" ((PVar "t")) (EBlock (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "t")))) (DoLet false false (PVar "said") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "detail"))) (EVar "t")) (arm (PCon "Some" PWild) () (EListLit (ELit (LString "detail")) (ELit (LString "pin")))) (arm (PCon "None") () (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "pin")))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "test ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "t")))))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "line"))) (EVar "t")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "t")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "t"))))) (EVar "said"))))))
(DTypeSig false "engineText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "engineText" ((PLit (LString "eval"))) (ELit (LString "eval (the interpreter, not the native backend)")))
(DFunDef false "engineText" ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " engine"))))
(DTypeSig false "outcome" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outcome" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "summary"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString "no summary"))) (arm (PCon "Some" (PVar "summary")) () (EBlock (DoLet false false (PVar "passed") (EApp (EApp (EVar "countField") (ELit (LString "passed"))) (EVar "summary"))) (DoLet false false (PVar "failed") (EApp (EApp (EVar "countField") (ELit (LString "failed"))) (EVar "summary"))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "knownRed"))) (EVar "summary"))) (DoLet false false (PVar "verdict") (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ok"))) (EVar "summary"))) (ELit (LString "FAILED")) (EIf (EBinOp "==" (EBinOp "+" (EVar "passed") (EVar "held")) (ELit (LInt 0))) (ELit (LString "nothing to run")) (ELit (LString "ok"))))) (DoLet false false (PVar "known") (EIf (EBinOp "==" (EVar "held") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " known red"))))) (DoLet false false (PVar "missed") (EMatch (EApp (EMethodRef "length") (EApp (EApp (EVar "items") (ELit (LString "notRun"))) (EVar "doc"))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " not run")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "passed"))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EVar "failed"))) (ELit (LString " failed"))) (EApp (EVar "$core.display") (EVar "known"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "missed"))) (ELit (LString ""))))))))
(DTypeSig false "exampleLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exampleLines" ((PVar "examples")) (EBlock (DoLet false false (PTuple (PVar "passed") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "e")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "status"))) (EVar "e")) (EApp (EVar "Some") (ELit (LString "pass")))))) (EVar "examples"))) (DoLet false false (PVar "passedLine") (EMatch (EVar "passed") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "doctests passed, by line: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "exampleLineNumber")) (EVar "passed"))))) (ELit (LString ""))))))) (DoExpr (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "failedExampleLines")) (EVar "others")) (EVar "passedLine")))))
(DTypeSig false "exampleLineNumber" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "exampleLineNumber" ((PVar "e")) (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (ELam ((PVar "n")) (EApp (EMethodRef "display") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "e"))))
(DTypeSig false "failedExampleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failedExampleLines" ((PVar "e")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "doctest at line ")) (EApp (EVar "$core.display") (EApp (EVar "exampleLineNumber") (EVar "e")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "input"))) (EVar "e"))))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "e"))))) (EListLit (ELit (LString "expected")) (ELit (LString "actual")) (ELit (LString "detail"))))))
(DTypeSig false "propertyLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "propertyLine" ((PVar "p")) (EBlock (DoLet false false (PVar "status") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "status"))) (EVar "p"))) (DoLet false false (PVar "raw") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "rawStatus"))) (EVar "p")) (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "status")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", ran as ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoLet false false (PVar "kind") (EMatch (EApp (EApp (EVar "get") (ELit (LString "failureKind"))) (EVar "p")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull"))) () (ELit (LString ""))) (arm (PCon "Some" (PVar "why")) () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "why")))) (ELit (LString "")))))) (DoLet false false (PVar "issue") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString ", issue #")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (EApp (EApp (EVar "intField") (ELit (LString "issue"))) (EVar "p")))) (DoLet false false (PVar "detail") (EMatch (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "detail"))) (EVar "p")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "text") () (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (DoLet false false (PVar "pin") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "text")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  pin: ")) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "pin"))) (EVar "p")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "property ")) (EApp (EVar "$core.display") (EApp (EVar "render") (EApp (EVar "JString") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "p")))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "status"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "raw"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "issue"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "detail"))) (ELit (LString " (seed "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "seed"))) (EVar "p")))) (ELit (LString ", cases "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "cases"))) (EVar "p")))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "pin"))) (ELit (LString ""))))))
(DTypeSig true "outlineSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "outlineSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "symbols") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "uri") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "pathText")) (EApp (EApp (EVar "get") (ELit (LString "origin"))) (EVar "doc")))) (DoLet false false (PVar "partial") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "completeness"))) (EVar "doc")) (arm (PCon "Some" (PLit (LString "partial"))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "PARTIAL (")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "stop"))) (EVar "doc")))) (ELit (LString "): the source was not read to its end, so declarations may be missing."))))) (arm PWild () (EListLit)))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "symbols"))) (ELit (LString "declaration"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "uri"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "partial") (EApp (EApp (EMethodRef "map") (EVar "regionLine")) (EApp (EApp (EVar "items") (ELit (LString "invalidRegions"))) (EVar "doc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "diagnosticLines") (EVar "uri"))) (EApp (EApp (EVar "items") (ELit (LString "diagnostics"))) (EVar "doc")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolLines") (ELit (LString "")))) (EVar "symbols"))))))))
(DTypeSig false "regionLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "regionLine" ((PVar "region")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "not read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeText") (EVar "region"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "reason"))) (EVar "region")))) (ELit (LString ")"))))
(DTypeSig false "symbolLines" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolLines" ((PVar "indent") (PVar "symbol")) (EBlock (DoLet false false (PVar "kind") (EApp (EApp (EApp (EVar "option") (ELit (LString "?"))) (EVar "symbolKind")) (EApp (EApp (EVar "intField") (ELit (LString "kind"))) (EVar "symbol")))) (DoLet false false (PVar "start") (EApp (EApp (EVar "startOf") (ELit (LString "range"))) (EVar "symbol"))) (DoLet false false (PVar "named") (EMatch (EApp (EApp (EVar "startOf") (ELit (LString "selectionRange"))) (EVar "symbol")) (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "/=" (EApp (EVar "Some") (EVar "at")) (EVar "start")))) (EBinOp "++" (EBinOp "++" (ELit (LString ", name at ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "symbol")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EVar "rangeOf") (EVar "symbol"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString ""))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolLines") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "indent"))) (ELit (LString "  "))))) (EApp (EApp (EVar "items") (ELit (LString "children"))) (EVar "symbol")))))))
(DTypeSig false "startOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "startOf" ((PVar "key") (PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "symbol"))) (ELam ((PVar "range")) (EApp (EApp (EMethodRef "map") (EVar "positionText")) (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))))))
(DTypeSig false "symbolKind" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "symbolKind" ((PLit (LInt 5))) (ELit (LString "impl")))
(DFunDef false "symbolKind" ((PLit (LInt 6))) (ELit (LString "method")))
(DFunDef false "symbolKind" ((PLit (LInt 8))) (ELit (LString "field")))
(DFunDef false "symbolKind" ((PLit (LInt 10))) (ELit (LString "data")))
(DFunDef false "symbolKind" ((PLit (LInt 11))) (ELit (LString "interface")))
(DFunDef false "symbolKind" ((PLit (LInt 12))) (ELit (LString "function")))
(DFunDef false "symbolKind" ((PLit (LInt 13))) (ELit (LString "signature")))
(DFunDef false "symbolKind" ((PLit (LInt 22))) (ELit (LString "constructor")))
(DFunDef false "symbolKind" ((PLit (LInt 23))) (ELit (LString "newtype")))
(DFunDef false "symbolKind" ((PLit (LInt 24))) (ELit (LString "effect")))
(DFunDef false "symbolKind" ((PLit (LInt 26))) (ELit (LString "type alias")))
(DFunDef false "symbolKind" ((PVar "other")) (EBinOp "++" (EBinOp "++" (ELit (LString "symbol kind ")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ""))))
(DTypeSig true "definitionSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "definitionSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "definitionLines")) (EVar "doc"))))
(DTypeSig true "referencesSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "referencesSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "referencesLines")) (EVar "doc"))))
(DTypeSig true "implementationsSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "implementationsSummary" ((PVar "doc")) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "answerLines") (EVar "implementationsLines")) (EVar "doc"))))
(DTypeSig false "answerLines" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "answerLines" ((PVar "found") (PVar "doc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isSet") (ELit (LString "ambiguous"))) (EVar "doc"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EApp (EVar "missLines") (EVar "doc")) (EApp (EVar "found") (EVar "doc")))) (EApp (EVar "possibleLines") (EVar "doc"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "symbol"))) (EVar "doc"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "symbol"))) (EVar "doc")))) (ELit (LString "' is on the line more than once."))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "columnLines") (EVar "found"))) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc")))) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "AMBIGUOUS: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString ""))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolRowLines") (EVar "False"))) (EApp (EApp (EVar "items") (ELit (LString "matches"))) (EVar "doc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "columnLines" (TyFun (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "columnLines" ((PVar "found") (PVar "entry")) (EBlock (DoLet false false (PVar "result") (EMatch (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "entry")) (arm (PCon "Some" (PAs "locations" (PCon "JArray" PWild))) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "locations")) (EVar "locations"))))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit))))) (DoExpr (EMatch (EApp (EApp (EVar "answerLines") (EVar "found")) (EVar "result")) (arm (PList) () (EListLit)) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "entry")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ""))))) (EVar "rest"))))))))
(DTypeSig false "missLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "missLines" ((PVar "doc")) (EBlock (DoLet false false (PVar "hint") (EMatch (EApp (EApp (EVar "get") (ELit (LString "identifiersOnLine"))) (EVar "doc")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString " Identifiers on the line: ")) (EApp (EVar "$core.display") (EApp (EVar "identifiersText") (EApp (EApp (EVar "items") (ELit (LString "identifiersOnLine"))) (EVar "doc"))))) (ELit (LString ".")))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "nothing found"))) (ELit (LString "note"))) (EVar "doc")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "")))))))
(DTypeSig false "definitionLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "definitionLines" ((PVar "doc")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "location")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "Defined at ")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "location")))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "location")))))) (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))))
(DTypeSig false "referencesLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referencesLines" ((PVar "doc")) (EBlock (DoLet false false (PVar "locations") (EApp (EApp (EVar "items") (ELit (LString "locations"))) (EVar "doc"))) (DoLet false false (PVar "runs") (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "locations"))) (DoLet false false (PVar "elsewhere") (EMatch (EApp (EApp (EVar "intField") (ELit (LString "otherRecordsUses"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "A check of the project decided which places name this field. Not listed, as they name another record's field of the same name or read a `Ref`: ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "."))))))) (DoLet false false (PVar "declared") (EMatch (EApp (EApp (EVar "get") (ELit (LString "libraryDeclaration"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "place")) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "A name of the library, declared at ")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString ". The library's own files are not listed."))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "place"))))))) (DoLet false false (PVar "whole") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc"))) (ELit (LString "")) (ELit (LString " No other use is in the project's code.")))) (DoExpr (EMatch (EApp (EApp (EVar "textField") (ELit (LString "unused"))) (EVar "doc")) (arm (PCon "Some" (PVar "subject")) () (EBinOp "++" (EBinOp "++" (EVar "declared") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "No file of the project uses ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "."))) (EVar "elsewhere"))) (EApp (EVar "mentionLines") (EVar "doc")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EVar "declared") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "locations"))) (ELit (LString "reference"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "runs"))) (ELit (LString "file"))))) (ELit (LString ", each at the line:col it starts."))) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString ""))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "referenceLines")) (EVar "runs")) (EVar "elsewhere")))) (EApp (EVar "mentionLines") (EVar "doc"))))))))
(DTypeSig false "mentionLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "mentionLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "mentions"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "held")) ((GBind (PCon "Some" (PVar "n")) (EApp (EApp (EVar "intField") (ELit (LString "unreadFiles"))) (EVar "held")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Comments and strings were not searched for the name: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files have its text, too many for one call to read them for it."))))) (arm (PCon "Some" (PVar "held")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "items") (ELit (LString "named"))) (EVar "held"))) (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "namedCount"))) (EVar "held"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EMethodRef "length") (EVar "named"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EApp (EMethodRef "length") (EVar "named")))))) (ELit (LString " more")))) (EListLit))) (DoLet false false (PVar "written") (EMatch (EVar "total") (arm (PLit (LInt 0)) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "Comments and strings write the name in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "place"))))) (ELit (LString ", where no binder says what it names:"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "referenceLines")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "named"))) (EVar "more")))))) (DoLet false false (PVar "worded") (EMatch (EApp (EApp (EVar "countField") (ELit (LString "others"))) (EVar "held")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (ELit (LString "place")) (ELit (LString "more place")))))) (ELit (LString " of comments and strings "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "has")) (ELit (LString "have"))))) (ELit (LString " the word, as a sentence may."))))))) (DoExpr (EBinOp "++" (EVar "written") (EVar "worded")))))))
(DTypeSig false "implementationsLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "implementationsLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "note"))) (EVar "doc")) (arm (PCon "Some" (PVar "note")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "No implementations: ")) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "."))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "kind"))) (EVar "doc")))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "doc")))) (ELit (LString "`")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "implementation"))))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString "."))) (EApp (EApp (EMethodRef "map") (EVar "implementationLine")) (EApp (EApp (EVar "items") (ELit (LString "implementations"))) (EVar "doc")))))))))
(DTypeSig false "implementationLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "implementationLine" ((PVar "row")) (EBlock (DoLet false false (PVar "clause") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "r")) (EBinOp "++" (EBinOp "++" (ELit (LString ", the method at ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (EApp (EVar "methodRange") (EVar "row")))) (DoLet false false (PVar "inherited") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "usesDefault"))) (EVar "row")) (ELit (LString ", which uses the interface's default")) (ELit (LString "")))) (DoLet false false (PVar "library") (EIf (EApp (EApp (EVar "isSet") (ELit (LString "library"))) (EVar "row")) (ELit (LString " (library)")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "row")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "header"))) (EVar "row")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "library"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "clause"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "inherited"))) (ELit (LString ""))))))
(DTypeSig false "methodRange" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "methodRange" ((PVar "row")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "method"))) (EVar "row"))) (EVar "rangeText")))
(DTypeSig true "incompleteLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "incompleteLines" ((PVar "doc")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "limitReason") (EVar "why")) (EApp (EVar "unparsedReason") (EVar "why"))) (EIf (EApp (EApp (EVar "isSet") (ELit (LString "fileLimitReached"))) (EVar "why")) (EListLit (ELit (LString "the project has more files than one call reads"))) (EListLit))) (EApp (EVar "otherProjectsReason") (EVar "why"))) (EApp (EVar "unresolvedReason") (EVar "why"))) (EApp (EVar "withoutNameReason") (EVar "why"))) (EApp (EApp (EMethodRef "map") (EVar "unplacedReason")) (EApp (EApp (EVar "items") (ELit (LString "unplacedUses"))) (EVar "why")))) (EApp (EVar "possibleReason") (EVar "why")))))))
(DTypeSig false "possibleLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "possibleLines" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "items") (ELit (LString "possibleUses")))) (EApp (EApp (EVar "get") (ELit (LString "incomplete"))) (EVar "doc"))) (arm (PList) () (EListLit)) (arm (PVar "places") () (EBinOp "::" (ELit (LString "Not decided, as said above:")) (EApp (EApp (EDictApp "flatMap") (EVar "referenceLines")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "a")) (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "b"))))) (EVar "places")))))))
(DTypeSig false "limitReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "limitReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "intField") (ELit (LString "limitReached"))) (EVar "why")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "shown")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "these are the first ")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "; pass a larger `limit` for more")))))))
(DTypeSig false "unparsedReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unparsedReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "unparsedFiles"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "files") () (EBlock (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "unparsedCount"))) (EVar "why"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EMethodRef "length") (EVar "files"))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EBinOp "-" (EVar "total") (EApp (EMethodRef "length") (EVar "files"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "nothing is known of what is in files that do not parse: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))))
(DTypeSig false "otherProjectsReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "otherProjectsReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "otherProjects"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "total") (EApp (EApp (EVar "countField") (ELit (LString "otherProjectsCount"))) (EVar "why"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EApp (EMethodRef "length") (EVar "dirs"))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EBinOp "-" (EVar "total") (EApp (EMethodRef "length") (EVar "dirs"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "these directories are projects of their own and were not searched; pass one as `file`: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))))
(DTypeSig false "unresolvedReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "unresolvedReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "unresolvedNames"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "places") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "what this name means at these places is not known, so they may be further uses: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "locationText")) (EVar "places"))))) (ELit (LString "")))))))
(DTypeSig false "withoutNameReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withoutNameReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "items") (ELit (LString "usesWithoutName"))) (EVar "why")) (arm (PList) () (EListLit)) (arm (PVar "forms") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "uses that do not write the name are not listed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EVar "forms"))))) (ELit (LString "")))))))
(DTypeSig false "unplacedReason" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "unplacedReason" ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "count"))) (EVar "row"))) (ELit (LString "more use"))))) (ELit (LString " somewhere in "))) (EApp (EVar "$core.display") (EApp (EVar "pathText") (EVar "row")))) (ELit (LString " lines "))) (EApp (EVar "$core.display") (EBinOp "+" (EApp (EApp (EVar "countField") (ELit (LString "firstLine"))) (EVar "row")) (ELit (LInt 1))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EBinOp "+" (EApp (EApp (EVar "countField") (ELit (LString "lastLine"))) (EVar "row")) (ELit (LInt 1))))) (ELit (LString ""))))
(DTypeSig false "possibleReason" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "possibleReason" ((PVar "why")) (EMatch (EApp (EApp (EVar "intField") (ELit (LString "possibleFieldUses"))) (EVar "why")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "n")) () (EBlock (DoLet false false (PVar "places") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "1 more place reads")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " more places read"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "places"))) (ELit (LString " a field of this name, this one or another record's or the value of a `Ref`. The type before the `.` decides, and a check of the project could not tell them apart, which it does when the project has no errors of its own. They are listed last")))))))))
(DTypeSig true "searchSummary" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "searchSummary" ((PVar "doc")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "items") (ELit (LString "symbols"))) (EVar "doc"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "cursor")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "More: repeat the call with `cursor` ")) (EApp (EVar "$core.display") (EVar "cursor"))) (ELit (LString ".")))))) (EApp (EApp (EVar "textField") (ELit (LString "nextCursor"))) (EVar "doc")))) (DoLet false false (PVar "here") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "rows")))) (ELit (LString " here")))) (DoLet false false (PVar "headline") (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EApp (EApp (EVar "items") (ELit (LString "matchedWords"))) (EVar "doc"))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "symbol"))))) (ELit (LString " found, "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ".")))) (arm (PVar "words") () (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "`"))))) (EVar "words")))) (DoLet false false (PVar "place") (EIf (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "inSignature"))) (EVar "doc")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))) (ELit (LString "the signature")) (ELit (LString "the name, the signature or the doc comment")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "countField") (ELit (LString "wordsHeld"))) (EVar "doc"))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No declaration has ")) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "."))) (EIf (EBinOp "<" (EVar "held") (EApp (EMethodRef "length") (EVar "words"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "No declaration has all of ")) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "declaration"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "held")))) (ELit (LString " of them, "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EApp (EVar "countField") (ELit (LString "total"))) (EVar "doc"))) (ELit (LString "declaration"))))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "listed"))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString ".")))))))))) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "asString")) (EApp (EApp (EVar "items") (ELit (LString "heldBelow"))) (EVar "doc"))) (arm (PList) () (EListLit)) (arm (PVar "dirs") () (EBlock (DoLet false false (PVar "more") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "dirs")) (EVar "mostBelow")) (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "dirs")) (EVar "mostBelow"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Not searched: the projects below this one. Of them, these have it in a file: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostBelow")) (EVar "dirs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ". Pass one as `file`."))))))))) (DoLet false false (PVar "library") (EMatch (EApp (EApp (EVar "countField") (ELit (LString "heldInLibrary"))) (EVar "doc")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The library declares ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "exported name"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "matches")) (ELit (LString "match"))))) (ELit (LString ", not listed: pass `scope` \"library\" or \"all\"."))))))) (DoExpr (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EApp (EVar "incompleteLines") (EVar "doc")) (EBinOp "::" (EVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "library") (EVar "below")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "symbolRowLines") (EVar "True"))) (EVar "rows"))) (EVar "next"))))))))
(DTypeSig false "mostBelow" (TyCon "Int"))
(DFunDef false "mostBelow" () (ELit (LInt 6)))
(DTypeSig false "symbolRowLines" (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "symbolRowLines" ((PVar "whole") (PVar "row")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "o")) (EBinOp "++" (EBinOp "++" (ELit (LString " of ")) (EApp (EVar "$core.display") (EVar "o"))) (ELit (LString ""))))) (EApp (EApp (EVar "textField") (ELit (LString "owner"))) (EVar "row")))) (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "textField") (ELit (LString "uri"))) (EVar "row")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "module"))) (EVar "row")))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "row")))) (ELit (LString "")))))) (DoLet false false (PVar "secret") (EIf (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "public"))) (EVar "row")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "False")))) (ELit (LString ", private")) (ELit (LString "")))) (DoLet false false (PVar "handle") (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "address"))) (EVar "row")) (EApp (EApp (EVar "textField") (ELit (LString "handle"))) (EVar "row"))) (arm (PTuple (PCon "Some" (PVar "address")) PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString ", `name`: ")) (EApp (EVar "$core.display") (EVar "address"))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "h"))) () (EBinOp "++" (EBinOp "++" (ELit (LString ", handle ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString "")))) (arm (PTuple (PCon "None") (PCon "None")) () (ELit (LString ""))))) (DoLet false true (PVar "below") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "indented") (EVar "text")))) (ELit (LString "")))))) (EApp (EApp (EVar "textField") (EVar "key")) (EVar "row"))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "row")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "kind"))) (EVar "row")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "secret"))) (ELit (LString ")"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "handle"))) (ELit (LString ""))) (EIf (EVar "whole") (EApp (EApp (EDictApp "flatMap") (EVar "below")) (EListLit (ELit (LString "signature")) (ELit (LString "doc")) (ELit (LString "body")))) (EListLit))))))
(DTypeSig false "identifiersText" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "identifiersText" ((PList)) (ELit (LString "(none)")))
(DFunDef false "identifiersText" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "textOr") (ELit (LString "?"))) (ELit (LString "name"))) (EVar "i")))) (ELit (LString " (col "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "countField") (ELit (LString "col"))) (EVar "i")))) (ELit (LString ")"))))) (EVar "ids"))))
(DTypeSig false "referenceLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "referenceLines" ((PList)) (EListLit))
(DFunDef false "referenceLines" ((PAs "uses" (PCons (PVar "first") PWild))) (EBinOp "::" (EApp (EVar "pathText") (EVar "first")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "use")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "startLine") (EVar "use")))) (ELit (LString ""))))) (EVar "uses"))))
