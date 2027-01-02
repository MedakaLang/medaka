# META
source_lines=1203
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_dispatch.mdk — the MCP tool `medaka_explain`: its input
-- schema, the check it observes, and its answer as JSON and as text.  What a position
-- belongs to and what may be said of it is `tools/agent_explain.mdk`'s.
import types.tc_dispatch_evidence.{dispatchTrace}
import driver.diagnostics.{
  CheckDrive(..), FileDiags(..), Diag(..), diagIsError, eachPlace
}
import driver.diag_json.{cjFileEntry}
import tools.mcp_summary.{intField}
import driver.interface_files.{PreludeInputs(..)}
import driver.check_json.{
  CheckFiles(..), CheckJson(..), checkJsonFileParts, sourceCheckFiles
}
import frontend.ast.{Decl(..), ImplSource(..), Loc(..), bareDecl}
import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.parser.{
  DeclPos, declPosEndLine, declPosLine, parseWithPositionsOpt, positionsDecls
}
import json.{Json(..), asArray, asInt, get, jArray, jObject, parse}
import map as Map
import list.{last, lookup, partition, sort, sortOn, take, unique, zip, zipWith}
import path.{stem}
import string.{join, startsWith, stripPrefix, trim}
import support.path.{hostTextAt}
import support.source_index.{
  SourceIndex, indexSource, offsetToSourcePosition, offsetToUtf16Position,
  sourcePositionToOffset, utf16PositionToOffset
}
import tools.agent_explain.{
  Answer(..), Failure(..), Finding(..), Observation(..), Place(..), Verdict(..),
  explainAll, explainAt
}
import tools.lsp_message.{fieldStr}
import tools.lsp_placement.{mcpDocumentKey, uriOfPath}
import tools.lsp_positions.{locToLspRange}
import tools.mcp_schema.{objectSchema, property}
import tools.target_gate.{entryTargetRefusal}
import types.dispatch_evidence.{
  DispatchSite(..), Evidence(..), GivenFacts(..), Goal(..), ImplFacts(..),
  ImplHead(..), InstanceFacts(..), InterfaceId(..), MethodBody(..),
  ModuleDispatches(..), NoEvidenceReason(..), Owner(..), Premise(..),
  SitePlace(..), SiteUse(..), goalText
}

-- ── the call ─────────────────────────────────────────────────────────────────

export
explainDescription : String
explainDescription =
  "Which `impl` a method, operator or literal uses and why, or why none was chosen, from the typechecker's own record: right for overlapping impls, default methods and derived instances, where reading the source is not. `file` alone: every dispatch of the file. With `line`: those of the line. With `col` or `symbol` too: that one, and its type."

export
explainSchema : Json
explainSchema =
  objectSchema
    [
      property "file" "string" "The .mdk file.",
      property "line" "integer" "From 1.",
      property "col" "integer" "From 0, in UTF-16 units.",
      property
        "symbol"
        "string"
        "The name, operator or literal on `line`, instead of `col`.",
    ]
    ["file"]

{- | Answer one call: a text and the document it says, or what is wrong with the
   arguments. -}
export
explainReply : PreludeInputs -> Json -> <IO> Result String (String, Json)
explainReply prelude args = match (
  fieldStr "file" args,
  intField "line" args,
)
  (Some file, line) if not (saysWhere args) => do
    src <- mapErr
      (e => "medaka_explain: cannot read file '\{file}': \{hostTextAt file e}")
      (readFile file)
    Ok
      (dispatchTable
        prelude.pnStdlibDir
        (check prelude file)
        (indexSource src)
        file
        line)
  (Some file, Some line) => do
    at <- atOf args
    src <- mapErr
      (e => "medaka_explain: cannot read file '\{file}': \{hostTextAt file e}")
      (readFile file)
    let index = indexSource src
    let tokens = tokensOf src
    match columnsAt index tokens line at
      -- A name the line does not have is often one that does not resolve where the
      -- caller looked, so the answer has what the program's errors are as well.
      [] =>
        let (text, fields) =
          missing file line at (tokensOnLine index tokens line)
        let checked = check prelude file
        let (errorLines, errorFields) = errorNote checked
        let (refusedLines, refusedFields) = refusalNote checked
        Ok (
          join "\n" (text :: errorLines ++ refusedLines),
          jObject (fields ++ errorFields ++ refusedFields),
        )
      columns =>
        let checked = check prelude file
        let answers = map (answerAt checked index tokens file line) columns
        Ok (match (answers, at)
          ([answer], _) => answer
          (_, ByColumn _) => noneThere file line at
          (_, BySymbol token | Nearest token _) =>
            several token columns answers)
  _ =>
    Err
      "medaka_explain: missing or invalid argument: requires 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"

-- Whether a call names one place of a line.  Without one it asks for every dispatch of
-- the line, or of the file.
export
saysWhere : Json -> Bool
saysWhere args = match (intField "col" args, fieldStr "symbol" args)
  (None, None | Some "") => False
  _ => True

-- Two ways to say where on a line, neither a failure of the other.
-- lint-disable-next-line rule-clone-type
data At = ByColumn Int | BySymbol String | Nearest String Int

atOf : Json -> Result String At
atOf args = match (intField "col" args, fieldStr "symbol" args)
  (Some col, None | Some "") => Ok (ByColumn col)
  (None, Some token) if token /= "" => Ok (BySymbol token)
  -- With both, the name decides and the column chooses among its places.
  (Some col, Some token) => Ok (Nearest token col)
  _ =>
    Err
      "medaka_explain: provide exactly one of 'col' (integer) or 'symbol' (string)"

-- ── tokens ───────────────────────────────────────────────────────────────────

data Tok = Tok { tkText : String, tkStart : Int, tkEnd : Int }

tokensOf : String -> List Tok
tokensOf src =
  let (_, spans) = tokenizeWithOffsetPairs src
  filterMap
    ((start, end) =>
      let text = stringSlice start end src
      if trim text == "" then
        None
      else
        Some Tok { tkText = text, tkStart = start, tkEnd = end })
    spans

tokensOnLine : SourceIndex -> List Tok -> Int -> List (Int, String)
tokensOnLine index tokens line =
  filterMap
    (t => match offsetToUtf16Position index t.tkStart
      Some (l, col) if l == line => Some (col, t.tkText)
      _ => None)
    tokens

-- The columns a call asks about: none where the line has no such column or token.
columnsAt : SourceIndex -> List Tok -> Int -> At -> List Int
columnsAt index _ line (ByColumn col) =
  option [] (_ => [col]) (utf16PositionToOffset index line col)
columnsAt index tokens line (BySymbol token) = columnsOf index tokens line token
columnsAt index tokens line (Nearest token col) =
  let named = columnsOf index tokens line token
  match sortOn (at => abs (at - col)) named
    nearest :: _ => [nearest]
    [] => option [] (_ => [col]) (utf16PositionToOffset index line col)

-- Whether [token] is a token of line [line] of [src], a name or not.
export
isTokenOnLine : String -> Int -> String -> Bool
isTokenOnLine src line token =
  not (isEmpty (columnsOf (indexSource src) (tokensOf src) line token))

-- The columns of the token [token] on a line.
columnsOf : SourceIndex -> List Tok -> Int -> String -> List Int
columnsOf index tokens line token =
  map fst (filter ((_, text) => text == token) (tokensOnLine index tokens line))

-- The token at a column, or the one that ends there; a column in no token is itself.
placeAt : SourceIndex -> List Tok -> Int -> Int -> Option Place
placeAt index tokens line col = do
  offset <- utf16PositionToOffset index line col
  let inside = find (t => t.tkStart <= offset && offset < t.tkEnd) tokens
  let (start, text) = match orElse inside (find (t => t.tkEnd == offset) tokens)
    Some t => (t.tkStart, t.tkText)
    None => (offset, "")
  (sourceLine, sourceCol) <- offsetToSourcePosition index start
  Some Place { plLine = sourceLine, plCol = sourceCol, plToken = text }

-- ── the check ────────────────────────────────────────────────────────────────

data Checked = Checked {
  ckObserved : Observation,
  -- the file by the id of each module the check read
  ckFiles : List (String, String),
  -- the errors of the file asked about, with its text and its declarations
  ckErrors : List Diag,
  ckText : String,
  ckDeclared : List Declared,
  -- the errors of other files, each with its file, and those of a file that
  -- does not parse, as an answer carries them
  ckOther : List Json,
  -- the refusals of the project's target profile, of a program with no error
  ckRefused : Int,
}

-- One check of [file] from source, traced, as `medaka check` runs it.
check : PreludeInputs -> String -> <IO> Checked
check prelude file =
  let record = Ref []
  let files = { sourceCheckFiles | cfTrace = Some (dispatchTrace record) }
  let (found, rejected, drive) = checkJsonFileParts files False prelude file
  -- The entry is the last module of a graph and the last file of its diagnostics.
  let entry = map fst (andThen drive (d => last d.cdMods))
  -- The parts name the entry by the key they carry.  A load that fails
  -- reports the file at fault alone, which can be one the entry imports.
  let (text, errors, others) = match found
    CjRendered rendered => ("", [], renderedErrors file rendered)
    CjParts key reported =>
      let errorsOf at = filter diagIsError at.diags
      let (own, rest) = partition (at => at.path == key) reported
      (
        join "" (map (at => at.source) (take 1 own)),
        flatMap errorsOf own,
        flatMap
          (at =>
            map (errorRow (Some at.path)) (flatMap eachPlace (errorsOf at)))
          rest,
      )
  -- `medaka check` judges a program with no error by its target, and so does this.
  let refused = match drive
    Some judged if not rejected =>
      length (entryTargetRefusal prelude file judged.cdPaths judged)
    _ => 0
  Checked {
    ckObserved = Observation {
      obSites = andThen entry (sitesOf !record),
      obErrors = if rejected then max 1 (length errors + length others) else 0,
    },
    ckFiles =
      ("core", "\{prelude.pnStdlibDir}/core.mdk")
        :: option [] (id => [(id, file)]) entry
          ++ option [] (d => d.cdPaths) drive,
    ckErrors = errors,
    ckText = text,
    ckDeclared = if isEmpty errors then [] else declarationsOf text,
    ckOther = others,
    ckRefused = refused,
  }

-- The dispatches of the module [id], or `None` where the check recorded nothing of it.
sitesOf : List ModuleDispatches -> String -> Option (List DispatchSite)
sitesOf record id = match filter (m => m.mdModule == id) record
  [] => None
  found => Some (flatMap (m => m.mdSites) found)

-- ── answers ──────────────────────────────────────────────────────────────────

-- `missing` as an answer, where the line's tokens are not known.
noneThere : String -> Int -> At -> (String, Json)
noneThere file line at =
  let (text, fields) = missing file line at []
  (text, jObject fields)

missing : String ->
  Int ->
  At ->
  List (Int, String) ->
  (String, List (String, Json))
missing file line at tokens =
  let what = match at
    ByColumn col => "position \{line + 1}:\{col}"
    BySymbol token | Nearest token _ => "token `\{token}` on line \{line + 1}"
  let reason = "'\{file}' has no \{what}"
  let onLine =
    joinedOr "none" ", " (map ((col, text) => "`\{text}` (col \{col})") tokens)
  (
    "\{reason}. Tokens on the line: \{onLine}.",
    [
      ("answer", JString "no_such_position"),
      ("reason", JString reason),
      (
        "tokensOnLine",
        jArray
          (map
            ((col, text) => jObject [("text", JString text), ("col", JInt col)])
            tokens),
      ),
    ],
  )

-- One answer per place a token has on the line.
several : String -> List Int -> List (String, Json) -> (String, Json)
several token columns answers = (
  join
    "\n"
    ("`\{token}` is on the line more than once."
      :: zipWith (col (text, _) => "At col \{col}: \{text}") columns answers),
  jObject [
    ("ambiguous", JBool True),
    ("symbol", JString token),
    (
      "matches",
      jArray
        (zipWith
          (col (_, doc) => jObject [("col", JInt col), ("result", doc)])
          columns
          answers),
    ),
  ],
)

answerAt : Checked ->
  SourceIndex ->
  List Tok ->
  String ->
  Int ->
  Int ->
  <IO> (String, Json)
answerAt checked index tokens file line col =
  match placeAt index tokens line col
    None => noneThere file line (ByColumn col)
    Some place => match explainAt checked.ckObserved place
      Dispatches here named =>
        let sources = sourcesFor checked (here ++ named)
        let errors = errorPart checked place
        (
          join
            "\n"
            (headline (length here) (length named)
              :: fst errors
                ++ flatMap (findingLines index sources) (here ++ named)),
          jObject
            ([
                ("answer", JString "dispatches"),
                (
                  "dispatches",
                  jArray (map (findingJson index sources) here),
                ),
              ]
              ++ listField "unplaced" (map (findingJson index sources) named)
              ++ snd errors),
        )
      NoDispatch =>
        let others = dispatchesOnLine checked index line
        let (refusedLines, refusedFields) = refusalNote checked
        refusal
          "no_dispatch"
          "no interface method, operator or literal is dispatched at \{line + 1}:\{col}, in a program without errors"
          ("On this line: \{joinedOr "none" ", " (map fst others)}."
            :: refusedLines)
          (("dispatchesOnLine", jArray (map snd others)) :: refusedFields)
      NotKnown beside count =>
        let sources = sourcesFor checked beside
        let (refusedLines, refusedFields) = refusalNote checked
        let shown = match beside
          [] => []
          _ =>
            "Those beside this position:"
              :: flatMap (findingLines index sources) beside
        refusal
          "not_known"
          "no dispatch was recorded at \{line + 1}:\{col} itself, but the compiler does not record the token of a method called for a notation (`x <- e`, `a[i]`, an interpolated string), and \{counted count "use" "uses"} of this module may belong to this one"
          (shown ++ refusedLines)
          (listField "possible" (map (findingJson index sources) beside)
            ++ refusedFields)
      ErrorsHide =>
        let (lines, fields) = errorPart checked place
        refusal
          "withheld"
          "no dispatch was recorded at \{line + 1}:\{col}, and the program has errors, so one may be missing"
          lines
          fields
      NotObserved =>
        refusal
          "not_observed"
          "the check recorded nothing for this file, so nothing is known of its dispatches"
          []
          []

-- The most dispatches one answer lists.  A file has more than a reader takes in; the
-- answer then says to ask for a line.
tableMost : Int
tableMost = 120

{- | Every dispatch of [file], or of its [line], in source order.

   Of a whole file, those the library alone answers are counted and not listed: an
   operation the target supplies for a primitive type, or a library impl for a
   library type, as for a number literal or the `String` handed to `println`.  A file
   has hundreds, and the question is about the project's impls. -}
dispatchTable : String ->
  Checked ->
  SourceIndex ->
  String ->
  Option Int ->
  <IO> (String, Json)
dispatchTable stdlibDir checked index file line =
  match explainAll checked.ckObserved
    None =>
      if checked.ckObserved.obErrors > 0 then
        refusal
          "withheld"
          "the program has errors, so its dispatches are not known"
          (map errorLine checked.ckErrors)
          []
      else
        refusal
          "not_observed"
          "the check recorded nothing for this file, so nothing is known of its dispatches"
          []
          []
    Some all =>
      let placed =
        sortOn
          fst
          (map
            ((finding@(Finding site _)) => (
              startOf index site.dsPlace,
              finding,
            ))
            all)
      let wanted = match line
        Some at => filter (((l, _), _) => l == at) placed
        None => placed
      let isLibrary m =
        option False (startsWith "\{stdlibDir}/") (lookup m checked.ckFiles)
      let (library, chosen) = match line
        Some _ => ([], wanted)
        None =>
          partition ((_, finding) => libraryAlone isLibrary finding) wanted
      let shown = map snd (take tableMost chosen)
      let sources = sourcesFor checked shown
      let scope = match line
        Some at => "on line \{intToString (at + 1)} of \{file}"
        None => "in \{file}"
      let left = length chosen - length shown
      let notes =
        (if isEmpty library then
            []
          else
            [
              "Not listed: \{counted (length library) "dispatch" "dispatches"} that the library alone answers, as for a number literal or the `String` handed to `println`. Give a `line` to see those of the line.",
            ])
          ++ (if left > 0 then
            [
              "\{intToString left} more further down are not listed: give a `line`.",
            ]
          else
            [])
      let (errorLines, errorFields) = errorNote checked
      let (refusalLines, refusalFields) = refusalNote checked
      let decided =
        if isEmpty errorLines then ", as the typechecker decided them" else ""
      (
        join
          "\n"
          ("\{counted (length chosen) "dispatch" "dispatches"} \{scope}\{decided}."
            :: errorLines
              ++ refusalLines
              ++ flatMap (findingLines index sources) shown
              ++ notes),
        jObject
          ([
              ("answer", JString "dispatches"),
              ("dispatches", jArray (map (findingJson index sources) shown)),
              ("total", JInt (length chosen)),
            ]
            ++ (if isEmpty library then
              []
            else
              [("libraryAlone", JInt (length library))])
            ++ errorFields
            ++ refusalFields),
      )

-- Whether the library alone answers a dispatch: an operation of the target, or a
-- library impl whose own requirements the library answers too.
libraryAlone : (String -> Bool) -> Finding -> Bool
libraryAlone isLibrary (Finding _ (Decided evidence)) =
  byLibrary isLibrary evidence
libraryAlone _ _ = False

byLibrary : (String -> Bool) -> Evidence -> Bool
byLibrary _ (BuiltIn _) = True
byLibrary isLibrary (FromInstance ins) =
  isLibrary ins.insImpl.implModule
    && all
      ((Premise _ evidence) => match evidence
        NoEvidence _ => True
        other => byLibrary isLibrary other)
      (ins.insRequires ++ ins.insSupers)
byLibrary _ (FromGiven _ _ | NoEvidence _) = False

-- Where a dispatch starts, as a line and column from 0; one without a position sorts
-- after the others.
startOf : SourceIndex -> SitePlace -> (Int, Int)
startOf index place =
  let found = do
    (Loc _ l c _ _) <- spanOf place
    offset <- sourcePositionToOffset index l c
    offsetToUtf16Position index offset
  optionOr (1000000000, 0) found

refusal : String ->
  String ->
  List String ->
  List (String, Json) ->
  (String, Json)
refusal answer reason lines fields = (
  join "\n" ("\{answer}: \{reason}." :: lines),
  jObject ([("answer", JString answer), ("reason", JString reason)] ++ fields),
)

headline : Int -> Int -> String
headline here named =
  let rest =
    if named > 0 then
      ", but \{named} of the same name whose position the compiler did not record"
    else
      ""
  "\{counted here "dispatch" "dispatches"} here\{rest}."

counted : Int -> String -> String -> String
counted 1 one _ = "1 \{one}"
counted n _ many = "\{n} \{many}"

joinedOr : String -> String -> List String -> String
joinedOr none _ [] = none
joinedOr _ sep parts = join sep parts

listField : String -> List Json -> List (String, Json)
listField _ [] = []
listField name items = [(name, jArray items)]

-- What a program with errors adds to any answer: that it has them, and why
-- evidence is held back.  Nothing for a program that checks.
errorNote : Checked -> (List String, List (String, Json))
errorNote checked =
  if checked.ckObserved.obErrors == 0 then
    ([], [])
  else
    let reason =
      "the program has \{counted checked.ckObserved.obErrors "error" "errors"}, and an error can change what the compiler chose anywhere, so only the goals it could not answer are shown; medaka_check lists the errors"
    (
      ["Note: \{reason}."],
      [
          ("errorCount", JInt checked.ckObserved.obErrors),
          ("withheldBecause", JString reason),
        ]
        ++ listField
          "firstErrors"
          (take
            firstErrorsShown
            (map errorAt (placedErrors checked) ++ checked.ckOther)),
    )

-- The errors of a file that an answer about one place of it carries.
firstErrorsShown : Int
firstErrorsShown = 3

-- The errors of the file asked about, one for each place of a mistake.
placedErrors : Checked -> List Diag
placedErrors checked = flatMap eachPlace checked.ckErrors

-- An error of the file asked about as an answer carries it: where it is,
-- from 1 and from 0 as the check prints it, and the start of what it says.
errorAt : Diag -> Json
errorAt = errorRow None

-- An error as an answer carries it, with its file where that is not the one
-- asked about.
errorRow : Option String -> Diag -> Json
errorRow file (Diag _ _ message loc _ _ _) =
  jObject
    (option [] (path => [("file", JString path)]) file
      ++ (match loc
        Some (Loc _ line col _ _) => [("line", JInt line), ("col", JInt col)]
        None => [])
      ++ [("message", JString (shortMessage message))])

shortMessage : String -> String
shortMessage message =
  if stringLength message > longestMessage then
    "\{stringSlice 0 longestMessage message}..."
  else
    message

-- The errors of a check that is reported whole, as a file that does not
-- parse is: each as an answer carries it, with its file where that is not
-- [asked].
renderedErrors : String -> String -> List Json
renderedErrors asked rendered = match parse rendered
  Err _ => []
  Ok doc =>
    let listed key j = option [] toList (andThen (get key j) asArray)
    flatMap
      (entry =>
        let file = match get "file" entry
          Some (JString path) if path /= asked => Some path
          _ => None
        filterMap (renderedRow file) (listed "diagnostics" entry))
      (listed "files" doc)

renderedRow : Option String -> Json -> Option Json
renderedRow file d = match (get "severity" d, get "message" d)
  (Some (JInt 1), Some (JString message)) =>
    let start = andThen (get "range" d) (get "start")
    let number key = andThen (andThen start (get key)) asInt
    Some
      (jObject
        (option [] (path => [("file", JString path)]) file
          ++ (match (number "line", number "character")
            (Some line, Some col) =>
              [("line", JInt (line + 1)), ("col", JInt col)]
            _ => [])
          ++ [("message", JString (shortMessage message))]))
  _ => None

-- The most of an error's message an answer about a place carries: medaka_check
-- has the whole of it.
longestMessage : Int
longestMessage = 200

-- An error of an answer as a line of text, indented under what it belongs to.
export
errorAtLine : Json -> String
errorAtLine row =
  let number key = andThen (get key row) asInt
  let message = match get "message" row
    Some (JString text) => text
    _ => "?"
  let file = match get "file" row
    Some (JString path) => "\{path}:"
    _ => ""
  match (number "line", number "col")
    (Some line, Some col) => "  \{file}\{line}:\{col}: \{message}"
    _ => "  \{file} \{message}"

-- What a program the target profile refuses adds to any answer.  Its types and
-- dispatches are those of a program with no error, so nothing is held back, and
-- `medaka check` exits 1 on it all the same.
refusalNote : Checked -> (List String, List (String, Json))
refusalNote checked =
  if checked.ckRefused == 0 then
    ([], [])
  else
    let reason =
      "the project's target profile refuses this program, so `medaka check` exits 1 on it with \{counted checked.ckRefused "error" "errors"} that medaka_check lists; what is given here is as the check decided it"
    (
      ["Note: \{reason}."],
      [
        ("targetRefusals", JInt checked.ckRefused),
        ("refusedBecause", JString reason),
      ],
    )

-- What a program with errors adds to an answer: why evidence is held back, and the
-- errors reported over the place.
errorPart : Checked -> Place -> (List String, List (String, Json))
errorPart checked place =
  if checked.ckObserved.obErrors == 0 then
    refusalNote checked
  else
    let (note, fields) = errorNote checked
    let over = filter (errorCovers place) (placedErrors checked)
    let refused = refusedDeclarations checked place
    (
      note ++ map errorLine over ++ flatMap refusedLines refused,
      fields
        ++ (match over
          [] => []
          _ =>
            option
              []
              (diags => [("diagnostics", diags)])
              (get "diagnostics" (cjFileEntry "" checked.ckText over)))
        ++ listField "refusedDeclarations" refused,
    )

-- A top-level declaration: its name where it binds one, the first and last
-- line of each of its parts, in order, and whether a signature of the name is
-- written.  A name's signature and all of its clauses are one declaration,
-- wherever in the file they stand.  Lines are from 1.
data Declared = Declared {
  dcName : Option String,
  dcParts : List (Int, Int),
  dcSigned : Bool,
}

-- The line a declaration starts at.
declaredAt : Declared -> Int
declaredAt decl = match decl.dcParts
  (first, _) :: _ => first
  [] => 0

-- Whether [line] is in a part of [decl].
inDeclared : Declared -> Int -> Bool
inDeclared decl line =
  any ((first, last) => first <= line && line <= last) decl.dcParts

-- The declarations of [text], each where its first part is.
declarationsOf : String -> List Declared
declarationsOf text = match parseWithPositionsOpt text
  None => []
  Some (decls, positions) =>
    let rows = map declaredBy (zip decls (positionsDecls positions))
    let whole =
      fold
        (acc row => match row.dcName
          Some name => Map.insert name (joined (Map.get name acc) row) acc
          None => acc)
        Map.empty
        rows
    filterMap
      (row => match row.dcName
        None => Some row
        Some name => match Map.get name whole
          Some all if declaredAt all == declaredAt row => Some all
          _ => None)
      rows

joined : Option Declared -> Declared -> Declared
joined None row = row
joined (Some before) row = { before |
  dcParts = before.dcParts ++ row.dcParts,
  dcSigned = before.dcSigned || row.dcSigned,
}

declaredBy : (Decl, DeclPos) -> Declared
declaredBy (decl, at) =
  let (name, signed) = match bareDecl decl
    DTypeSig _ bound _ _ => (Some bound, True)
    DFunDef _ bound _ _ _ _ => (Some bound, False)
    _ => (None, False)
  Declared {
    dcName = name,
    dcParts = [(declPosLine at, declPosEndLine at)],
    dcSigned = signed,
  }

-- The declarations [place] asks about that have an error of their own: the
-- one its token names, then the one its line is in, so two at most.  The type
-- given for such a name is not one the check accepted.  A token at column 0
-- of a part of the declaration of its name is that declaration; elsewhere a
-- local may have the name.  An error over the place itself is the answer's
-- "error here", and is not said again.
refusedDeclarations : Checked -> Place -> List Json
refusedDeclarations checked place =
  let errors = filter (d => not (errorCovers place d)) (placedErrors checked)
  let inside decl =
    filter
      (d => match d
        Diag _ _ _ (Some (Loc _ line _ _ _)) _ _ _ => inDeclared decl line
        _ => False)
      errors
  let holds decl = inDeclared decl place.plLine
  let names decl = place.plToken /= "" && decl.dcName == Some place.plToken
  let askedAs decl =
    if not (names decl) then
      "enclosing"
    else if holds decl && place.plCol == 0 then
      "declaration"
    else
      "name"
  let row decl = match inside decl
    [] => None
    found =>
      Some
        (jObject
          (option [] (name => [("name", JString name)]) decl.dcName
            ++ [
              ("line", JInt (declaredAt decl)),
              ("signed", JBool decl.dcSigned),
              ("asked", JString (askedAs decl)),
              ("errorCount", JInt (length found)),
              ("errors", jArray (map errorAt (take firstErrorsShown found))),
            ]))
  let (named, others) = partition names checked.ckDeclared
  filterMap row (named ++ filter holds others)

-- What an answer says of a declaration with an error of its own.
export
refusedLines : Json -> List String
refusedLines row =
  let line = optionOr 0 (andThen (get "line" row) asInt)
  let name = match get "name" row
    Some (JString text) => "`\{text}`, declared at line \{line}"
    _ => "the declaration that starts at line \{line}"
  let unchecked = "the type given for it is not one the check accepted"
  let lead = match get "asked" row
    Some (JString "declaration") =>
      "\{name}, has an error of its own, so \{unchecked}:"
    Some (JString "name") =>
      "A top-level \{name}, has an error of its own. Where this name is that one, \{unchecked}:"
    _ => "This place is in \{name}, which has an error of its own:"
  let shown = option [] toList (andThen (get "errors" row) asArray)
  let more = optionOr 0 (andThen (get "errorCount" row) asInt) - length shown
  lead
    :: map errorAtLine shown
      ++ (if more > 0 then ["  and \{more} more"] else [])

errorCovers : Place -> Diag -> Bool
errorCovers place (Diag _ _ _ loc _ _ _) = match loc
  Some (Loc _ line col endLine endCol) =>
    let at = (place.plLine, place.plCol)
    (line, col) <= at && at < (endLine, endCol)
  None => False

errorLine : Diag -> String
errorLine (Diag _ _ message _ _ _ _) = "error here: \{message}"

spanOf : SitePlace -> Option Loc
spanOf (AtToken at) = Some at
spanOf (InNotation at) = at
spanOf Unplaced = None

-- The dispatches that start on a line, by column and use.
dispatchesOnLine : Checked -> SourceIndex -> Int -> List (String, Json)
dispatchesOnLine checked index line =
  let starts =
    filterMap
      (s => do
        (Loc _ l c _ _) <- spanOf s.dsPlace
        offset <- sourcePositionToOffset index l c
        (at, col) <- offsetToUtf16Position index offset
        if at == line then
          Some (col, atWord s.dsPlace, useText s.dsUse)
        else
          None)
      (optionOr [] checked.ckObserved.obSites)
  map
    ((col, at, use) => (
      "\{use} (\{at} \{col})",
      jObject [("use", JString use), (at, JInt col)],
    ))
    (sort (unique starts))

-- What the column of a dispatch on a line is: its token's, or that of an expression beside
-- a notation.
atWord : SitePlace -> String
atWord (InNotation _) = "beside"
atWord (AtToken _ | Unplaced) = "col"

-- ── sources ──────────────────────────────────────────────────────────────────

-- The files that positions in an answer point into, by module id.
data Sources = Sources {
  scNames : String -> String,
  scFiles : List (String, (String, SourceIndex)),
}

-- A file checked alone has no module id of its own: it goes by its file's name.
sourcesFor : Checked -> List Finding -> <IO> Sources
sourcesFor checked findings =
  let modules = unique (flatMap findingModules findings)
  Sources {
    scNames =
      id => match lookup id checked.ckFiles
        Some file if id == "__user__" => stem file
        _ => id,
    scFiles =
      filterMap
        (id => do
          file <- lookup id checked.ckFiles
          text <- okOption (readFile file)
          Some (id, (uriOfPath (mcpDocumentKey file), indexSource text)))
        modules,
  }

okOption : Result e a -> Option a
okOption (Ok x) = Some x
okOption (Err _) = None

findingModules : Finding -> List String
findingModules (Finding _ verdict) = match verdict
  Decided evidence => evidenceModules evidence
  NotDecided failures => flatMap ((Failure _ why) => reasonModules why) failures
  Withheld => []

evidenceModules : Evidence -> List String
evidenceModules (FromInstance ins) =
  ins.insImpl.implModule
    :: map (i => i.implModule) (optionOr [] ins.insCandidates)
      ++ flatMap
        ((Premise _ evidence) => evidenceModules evidence)
        (ins.insRequires ++ ins.insSupers)
evidenceModules (NoEvidence why) = reasonModules why
evidenceModules (FromGiven _ _ | BuiltIn _) = []

reasonModules : NoEvidenceReason -> List String
reasonModules (AmbiguousInstances impls) = map (i => i.implModule) impls
reasonModules _ = []

-- ── wording ──────────────────────────────────────────────────────────────────

useText : SiteUse -> String
useText (MethodUse name) = "method `\{name}`"
useText (OperatorUse method) = "operator (method `\{method}`)"
useText ArithmeticUse = "arithmetic operator"
useText LiteralUse = "literal"
useText (CallConstraint callee _) = "constraint of the call to `\{callee}`"
useText (MethodConstraint method _) =
  "constraint of the method `\{method}` itself"

ownerText : Sources -> Owner -> String
ownerText _ InModule = "module level"
ownerText _ (InBinding name) = "`\{name}`"
ownerText _ (InLocal name) = "the local `\{name}`"
ownerText _ (InImplMethod head name) =
  "`\{name}` of `\{implKind head.headSource} \{head.headText}`"
ownerText _ (InDefaultBody iface name) =
  "the default body of `\{iface.interfaceName}.\{name}`"
ownerText _ (InProp name) = "prop \"\{name}\""
ownerText _ (InTest name) = "test \"\{name}\""

-- The file of an impl, and the span the compiler has for it.  The prelude is parsed without
-- positions, which leaves the span of a name empty.
implPlace : Sources -> ImplFacts -> Option (String, Option Json)
implPlace sources facts =
  map
    ((uri, index) =>
      let range = do
        loc@(Loc _ line col endLine endCol) <- match facts.implSource
          WrittenImpl at | DerivedImpl at => at
        if (line, col) < (endLine, endCol) then
          locToLspRange index loc
        else
          None
      (uri, range))
    (lookup facts.implModule sources.scFiles)

implKind : ImplSource -> String
implKind (WrittenImpl _) = "impl"
implKind (DerivedImpl _) = "derived impl"

pathOf : String -> String
pathOf uri = optionOr uri (stripPrefix "file://" uri)

implText : Sources -> ImplFacts -> String
implText sources facts =
  let context = match facts.implRequires
    [] => ""
    some => " requires \{join ", " some}"
  let place = match implPlace sources facts
    Some (uri, Some range) => " at \{pathOf uri}:\{startText range}"
    Some (uri, None) => " in \{pathOf uri}"
    None => ""
  "`\{implKind facts.implSource} \{facts.implHead}\{context}` of module `\{sources.scNames facts.implModule}`\{place}"

startText : Json -> String
startText range = optionOr "?" (do
  start <- get "start" range
  line <- intField "line" start
  col <- intField "character" start
  Some "\{line + 1}:\{col}")

rangeText : Json -> String
rangeText range =
  optionOrElse
    (_ => startText range)
    (do
      end <- get "end" range
      Some "\{startText range}-\{startText (jObject [("start", end)])}")

evidenceText : Sources -> Evidence -> String
evidenceText sources (FromInstance ins) =
  let chosen = implText sources ins.insImpl
  if ins.insShown then
    "\{chosen}, as above"
  else match ins.insCandidates
    None => chosen
    Some [_] => "\{chosen}, the only impl whose head matches"
    Some several =>
      let others = filter (i => i.implId /= ins.insImpl.implId) several
      "\{chosen}, the most specific of \{length several} whose heads match; the others: \{join "; " (map (implText sources) others)}"
evidenceText sources (FromGiven given path) =
  let owner = ownerText sources given.givenOwner
  let how = if given.givenDeclared then "declared" else "inferred"
  let stated = match given.givenPosition
    Some i => "constraint \{i + 1} \{how} for \{owner}"
    None => "the interface \{owner} is written for"
  let through = match path
    [] => ""
    _ =>
      ", through its superinterface \{join ", then " (map (i => "`\{i.interfaceName}`") path)}"
  "no impl is chosen here: `\{goalText given.givenPredicate}` is \{stated}, and whoever uses it supplies the impl\{through}"
evidenceText _ (BuiltIn head) = "built in on \{head}; no impl is called"
evidenceText sources (NoEvidence NotCarried) =
  "not needed here: \{reasonText sources NotCarried}"
evidenceText sources (NoEvidence why) = "not decided: \{reasonText sources why}"

reasonText : Sources -> NoEvidenceReason -> String
reasonText _ NoInstance =
  "no impl whose head matches is in scope: this module, what it imports, directly or not, and the prelude were searched"
reasonText sources (AmbiguousInstances impls) =
  "\{length impls} impls match and none is the most specific: \{join "; " (map (implText sources) impls)}"
reasonText _ UndecidedInterface =
  "the compiler did not settle which interface this use belongs to"
reasonText _ NoRoute =
  "the compiler recorded no answer for this goal, so this tool cannot say which impl runs"
reasonText _ NotCarried =
  "this call reads nothing through it, so its dictionary leaves it out; that says nothing about whether it holds"
reasonText _ Unexplained =
  "the compiler has an answer here that this tool cannot name; this does not mean there is no impl"

verdictText : Sources -> Verdict -> List String
verdictText sources (Decided evidence) =
  evidenceText sources evidence :: premiseLines sources evidence
verdictText sources (NotDecided failures) =
  map
    ((Failure goal why) => match goal
      Some g => "`\{goalText g}` not decided: \{reasonText sources why}"
      None => "not decided: \{reasonText sources why}")
    failures
verdictText _ Withheld = [
  "withheld: what the compiler recorded here is not shown, because the program has errors",
]

premiseLines : Sources -> Evidence -> List String
premiseLines sources (FromInstance ins) =
  let lines =
    label (Premise goal evidence) =>
      "\{label} `\{goalText goal}`: \{evidenceText sources evidence}"
        :: premiseLines sources evidence
  map
    (line => "  \{line}")
    (flatMap (lines "its `requires`") ins.insRequires
      ++ flatMap (lines "its superinterface") ins.insSupers)
premiseLines _ (FromGiven _ _ | BuiltIn _ | NoEvidence _) = []

-- Which module declares each type a goal names, the prelude's left out: a name
-- alone does not say it where two modules declare a type of the name.
typesText : Sources -> Goal -> String
typesText sources goal = match filter ((_, m) => m /= "core") goal.goalTypes
  [] => ""
  types =>
    " (\{join "; " (map ((name, m) => "`\{name}` of module `\{sources.scNames m}`") types)})"

findingLines : SourceIndex -> Sources -> Finding -> List String
findingLines index sources (Finding site verdict) =
  let range = andThen (spanOf site.dsPlace) (locToLspRange index)
  let place = match (range, site.dsPlace)
    (Some at, InNotation _) => "(by \{rangeText at})"
    (Some at, _) => rangeText at
    (None, _) => "(no position)"
  let goal =
    option
      ""
      (g => ", goal `\{goalText g}`\{typesText sources g}")
      (shownGoal site verdict)
  let body = match (verdict, site.dsBody)
    (Decided _, Some DefaultBody) => [
      "  the impl does not define the method: the interface's default body runs",
    ]
    _ => []
  "\{place} \{useText site.dsUse} in \{ownerText sources site.dsOwner}\{goal}"
    :: map (line => "  \{line}") (verdictText sources verdict) ++ body

-- The goal of a dispatch whose answer is withheld is withheld too: the error may have shaped
-- its types.
shownGoal : DispatchSite -> Verdict -> Option Goal
shownGoal _ Withheld = None
shownGoal site (Decided _ | NotDecided _) = site.dsGoal

-- ── JSON ─────────────────────────────────────────────────────────────────────

findingJson : SourceIndex -> Sources -> Finding -> Json
findingJson index sources (Finding site verdict) =
  jObject
    (useFields site.dsUse
      ++ option
        []
        (range => [(rangeField site.dsPlace, range)])
        (andThen (spanOf site.dsPlace) (locToLspRange index))
      ++ [("within", JString (ownerText sources site.dsOwner))]
      ++ option [] (goalFields sources) (shownGoal site verdict)
      ++ verdictFields sources verdict
      ++ (match (verdict, site.dsBody)
        (Decided _, Some DefaultBody) => [("body", JString "interface_default")]
        (Decided _, Some SuppliedBody) => [("body", JString "impl")]
        _ => []))

-- A notation's method has the range of something beside the notation.
rangeField : SitePlace -> String
rangeField (InNotation _) = "beside"
rangeField (AtToken _ | Unplaced) = "range"

useFields : SiteUse -> List (String, Json)
useFields use =
  let row kind name slot =
    [("use", JString kind)]
      ++ option [] (n => [("name", JString n)]) name
      ++ option [] (i => [("constraint", JInt i)]) slot
  match use
    MethodUse name => row "method" (Some name) None
    OperatorUse method => row "operator" (Some method) None
    ArithmeticUse => row "arithmetic" None None
    LiteralUse => row "literal" None None
    CallConstraint callee slot =>
      row "call_constraint" (Some callee) (Some slot)
    MethodConstraint method slot =>
      row "method_constraint" (Some method) (Some slot)

goalFields : Sources -> Goal -> List (String, Json)
goalFields sources goal =
  ("goal", JString (goalText goal))
    :: (
      "goalTypes",
      jArray
        (map
          ((name, m) => jObject [
            ("type", JString name),
            ("module", JString (sources.scNames m)),
          ])
          goal.goalTypes),
    )
    :: option
      []
      (m => [("interfaceModule", JString (sources.scNames m))])
      goal.goalInterface.interfaceModule

verdictFields : Sources -> Verdict -> List (String, Json)
verdictFields sources (Decided evidence) = evidenceFields sources evidence
verdictFields sources (NotDecided failures) = [
  ("status", JString "not_decided"),
  (
    "unmet",
    jArray
      (map
        ((Failure goal why) =>
          jObject
            (option [] (goalFields sources) goal ++ reasonFields sources why))
        failures),
  ),
]
verdictFields _ Withheld = [("status", JString "withheld")]

evidenceFields : Sources -> Evidence -> List (String, Json)
evidenceFields sources (FromInstance ins) =
  [("status", JString "impl"), ("impl", implJson sources ins.insImpl)]
    ++ (match ins.insCandidates
      Some (several@(_ :: _ :: _)) =>
        [("mostSpecificOf", jArray (map (implJson sources) several))]
      _ => [])
    ++ (if ins.insShown then [("shownAbove", JBool True)] else [])
    ++ listField "requires" (map (premiseJson sources) ins.insRequires)
    ++ listField "superinterfaces" (map (premiseJson sources) ins.insSupers)
evidenceFields sources (FromGiven given path) = [
  ("status", JString "given"),
  (
    "given",
    jObject
      (goalFields sources given.givenPredicate
        ++ [
          ("of", JString (ownerText sources given.givenOwner)),
          ("declared", JBool given.givenDeclared),
        ]
        ++ option [] (i => [("constraint", JInt i)]) given.givenPosition
        ++ listField "through" (map (i => JString i.interfaceName) path)),
  ),
]
evidenceFields _ (BuiltIn head) =
  [("status", JString "builtin"), ("type", JString head)]
evidenceFields sources (NoEvidence why) =
  let status = if why == NotCarried then "not_carried" else "not_decided"
  ("status", JString status) :: reasonFields sources why

premiseJson : Sources -> Premise -> Json
premiseJson sources (Premise goal evidence) =
  jObject (goalFields sources goal ++ evidenceFields sources evidence)

reasonFields : Sources -> NoEvidenceReason -> List (String, Json)
reasonFields sources why =
  ("reason", JString (reasonText sources why))
    :: (match why
      AmbiguousInstances impls =>
        listField "candidates" (map (implJson sources) impls)
      _ => [])

implJson : Sources -> ImplFacts -> Json
implJson sources facts =
  jObject
    ([
        ("head", JString facts.implHead),
        ("module", JString (sources.scNames facts.implModule)),
      ]
      ++ listField "requires" (map JString facts.implRequires)
      ++ option
        []
        ((uri, range) =>
          ("uri", JString uri) :: option [] (r => [("range", r)]) range)
        (implPlace sources facts)
      ++ (match facts.implSource
        DerivedImpl _ => [("derived", JBool True)]
        WrittenImpl _ => []))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_dispatch_evidence") ((mem "dispatchTrace" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "FileDiags" true) (mem "Diag" true) (mem "diagIsError" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFileEntry" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "CheckJson" true) (mem "checkJsonFileParts" false) (mem "sourceCheckFiles" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ImplSource" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosEndLine" false) (mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "lookup" false) (mem "partition" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false) (mem "zipWith" false))))
(DUse false (UseGroup ("path") ((mem "stem" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_explain") ((mem "Answer" true) (mem "Failure" true) (mem "Finding" true) (mem "Observation" true) (mem "Place" true) (mem "Verdict" true) (mem "explainAll" false) (mem "explainAt" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "entryTargetRefusal" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "GivenFacts" true) (mem "Goal" true) (mem "ImplFacts" true) (mem "ImplHead" true) (mem "InstanceFacts" true) (mem "InterfaceId" true) (mem "MethodBody" true) (mem "ModuleDispatches" true) (mem "NoEvidenceReason" true) (mem "Owner" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true) (mem "goalText" false))))
(DTypeSig true "explainDescription" (TyCon "String"))
(DFunDef false "explainDescription" () (ELit (LString "Which `impl` a method, operator or literal uses and why, or why none was chosen, from the typechecker's own record: right for overlapping impls, default methods and derived instances, where reading the source is not. `file` alone: every dispatch of the file. With `line`: those of the line. With `col` or `symbol` too: that one, and its type.")))
(DTypeSig true "explainSchema" (TyCon "Json"))
(DFunDef false "explainSchema" () (EApp (EApp (EVar "objectSchema") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "file"))) (ELit (LString "string"))) (ELit (LString "The .mdk file."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "line"))) (ELit (LString "integer"))) (ELit (LString "From 1."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "col"))) (ELit (LString "integer"))) (ELit (LString "From 0, in UTF-16 units."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "symbol"))) (ELit (LString "string"))) (ELit (LString "The name, operator or literal on `line`, instead of `col`."))))) (EListLit (ELit (LString "file")))))
(DTypeSig true "explainReply" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "explainReply" ((PVar "prelude") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "file")) (PVar "line")) ((GBool (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_explain: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "src")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTable") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (EApp (EVar "indexSource") (EVar "src"))) (EVar "file")) (EVar "line")))))) (arm (PTuple (PCon "Some" (PVar "file")) (PCon "Some" (PVar "line"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "atOf") (EVar "args"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_explain: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "src")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (ELet false (PVar "tokens") (EApp (EVar "tokensOf") (EVar "src")) (EMatch (EApp (EApp (EApp (EApp (EVar "columnsAt") (EVar "index")) (EVar "tokens")) (EVar "line")) (EVar "at")) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "text") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "missing") (EVar "file")) (EVar "line")) (EVar "at")) (EApp (EApp (EApp (EVar "tokensOnLine") (EVar "index")) (EVar "tokens")) (EVar "line")))) (DoLet false false (PVar "checked") (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (DoLet false false (PTuple (PVar "errorLines") (PVar "errorFields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EVar "text") (EBinOp "++" (EVar "errorLines") (EVar "refusedLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EVar "fields") (EVar "errorFields")) (EVar "refusedFields")))))))) (arm (PVar "columns") () (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (DoLet false false (PVar "answers") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "answerAt") (EVar "checked")) (EVar "index")) (EVar "tokens")) (EVar "file")) (EVar "line"))) (EVar "columns"))) (DoExpr (EApp (EVar "Ok") (EMatch (ETuple (EVar "answers") (EVar "at")) (arm (PTuple (PList (PVar "answer")) PWild) () (EVar "answer")) (arm (PTuple PWild (PCon "ByColumn" PWild)) () (EApp (EApp (EApp (EVar "noneThere") (EVar "file")) (EVar "line")) (EVar "at"))) (arm (PTuple PWild (POr (PCon "BySymbol" (PVar "token")) (PCon "Nearest" (PVar "token") PWild))) () (EApp (EApp (EApp (EVar "several") (EVar "token")) (EVar "columns")) (EVar "answers")))))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka_explain: missing or invalid argument: requires 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig true "saysWhere" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysWhere" ((PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args"))) (arm (PTuple (PCon "None") (POr (PCon "None") (PCon "Some" (PLit (LString ""))))) () (EVar "False")) (arm PWild () (EVar "True"))))
(DData Private "At" () ((variant "ByColumn" (ConPos (TyCon "Int"))) (variant "BySymbol" (ConPos (TyCon "String"))) (variant "Nearest" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig false "atOf" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "At"))))
(DFunDef false "atOf" ((PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (POr (PCon "None") (PCon "Some" (PLit (LString ""))))) () (EApp (EVar "Ok") (EApp (EVar "ByColumn") (EVar "col")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "token"))) ((GBool (EBinOp "/=" (EVar "token") (ELit (LString ""))))) (EApp (EVar "Ok") (EApp (EVar "BySymbol") (EVar "token")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "token"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "Nearest") (EVar "token")) (EVar "col")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka_explain: provide exactly one of 'col' (integer) or 'symbol' (string)"))))))
(DData Private "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkStart" (TyCon "Int")) (field "tkEnd" (TyCon "Int"))))) ())
(DTypeSig false "tokensOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "tokensOf" ((PVar "src")) (EBlock (DoLet false false (PTuple PWild (PVar "spans")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "start") (PVar "end"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "text")) (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkStart" (EVar "start")) (fa "tkEnd" (EVar "end")))))))))) (EVar "spans")))))
(DTypeSig false "tokensOnLine" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "tokensOnLine" ((PVar "index") (PVar "tokens") (PVar "line")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "t")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EFieldAccess (EVar "t") "tkStart")) (arm (PCon "Some" (PTuple (PVar "l") (PVar "col"))) ((GBool (EBinOp "==" (EVar "l") (EVar "line")))) (EApp (EVar "Some") (ETuple (EVar "col") (EFieldAccess (EVar "t") "tkText")))) (arm PWild () (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "columnsAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "columnsAt" ((PVar "index") PWild (PVar "line") (PCon "ByColumn" (PVar "col"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam (PWild) (EListLit (EVar "col")))) (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))))
(DFunDef false "columnsAt" ((PVar "index") (PVar "tokens") (PVar "line") (PCon "BySymbol" (PVar "token"))) (EApp (EApp (EApp (EApp (EVar "columnsOf") (EVar "index")) (EVar "tokens")) (EVar "line")) (EVar "token")))
(DFunDef false "columnsAt" ((PVar "index") (PVar "tokens") (PVar "line") (PCon "Nearest" (PVar "token") (PVar "col"))) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EApp (EApp (EVar "columnsOf") (EVar "index")) (EVar "tokens")) (EVar "line")) (EVar "token"))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "at")) (EApp (EVar "abs") (EBinOp "-" (EVar "at") (EVar "col"))))) (EVar "named")) (arm (PCons (PVar "nearest") PWild) () (EListLit (EVar "nearest"))) (arm (PList) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam (PWild) (EListLit (EVar "col")))) (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))))))))
(DTypeSig true "isTokenOnLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isTokenOnLine" ((PVar "src") (PVar "line") (PVar "token")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EApp (EVar "columnsOf") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "tokensOf") (EVar "src"))) (EVar "line")) (EVar "token")))))
(DTypeSig false "columnsOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "columnsOf" ((PVar "index") (PVar "tokens") (PVar "line") (PVar "token")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "text"))) (EBinOp "==" (EVar "text") (EVar "token")))) (EApp (EApp (EApp (EVar "tokensOnLine") (EVar "index")) (EVar "tokens")) (EVar "line")))))
(DTypeSig false "placeAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Place")))))))
(DFunDef false "placeAt" ((PVar "index") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EVar "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (ELet false (PVar "inside") (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "t") "tkStart") (EVar "offset")) (EBinOp "<" (EVar "offset") (EFieldAccess (EVar "t") "tkEnd"))))) (EVar "tokens")) (ELet false (PTuple (PVar "start") (PVar "text")) (EMatch (EApp (EApp (EVar "orElse") (EVar "inside")) (EApp (EApp (EVar "find") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkEnd") (EVar "offset")))) (EVar "tokens"))) (arm (PCon "Some" (PVar "t")) () (ETuple (EFieldAccess (EVar "t") "tkStart") (EFieldAccess (EVar "t") "tkText"))) (arm (PCon "None") () (ETuple (EVar "offset") (ELit (LString ""))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sourceLine") (PVar "sourceCol")) () (EApp (EVar "Some") (ERecordCreate "Place" ((fa "plLine" (EVar "sourceLine")) (fa "plCol" (EVar "sourceCol")) (fa "plToken" (EVar "text"))))))))))))))
(DData Private "Checked" () ((variant "Checked" (ConNamed (field "ckObserved" (TyCon "Observation")) (field "ckFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "ckErrors" (TyApp (TyCon "List") (TyCon "Diag"))) (field "ckText" (TyCon "String")) (field "ckDeclared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "ckOther" (TyApp (TyCon "List") (TyCon "Json"))) (field "ckRefused" (TyCon "Int"))))) ())
(DTypeSig false "check" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked")))))
(DFunDef false "check" ((PVar "prelude") (PVar "file")) (EBlock (DoLet false false (PVar "record") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "files") (ERecordUpdate (EVar "sourceCheckFiles") ((fa "cfTrace" (EApp (EVar "Some") (EApp (EVar "dispatchTrace") (EVar "record"))))))) (DoLet false false (PTuple (PVar "found") (PVar "rejected") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "prelude")) (EVar "file"))) (DoLet false false (PVar "entry") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "andThen") (EVar "drive")) (ELam ((PVar "d")) (EApp (EVar "last") (EFieldAccess (EVar "d") "cdMods")))))) (DoLet false false (PTuple (PVar "text") (PVar "errors") (PVar "others")) (EMatch (EVar "found") (arm (PCon "CjRendered" (PVar "rendered")) () (ETuple (ELit (LString "")) (EListLit) (EApp (EApp (EVar "renderedErrors") (EVar "file")) (EVar "rendered")))) (arm (PCon "CjParts" (PVar "key") (PVar "reported")) () (EBlock (DoLet false true (PVar "errorsOf") (ELam ((PVar "at")) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EFieldAccess (EVar "at") "diags")))) (DoLet false false (PTuple (PVar "own") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PVar "at")) (EBinOp "==" (EFieldAccess (EVar "at") "path") (EVar "key")))) (EVar "reported"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "at")) (EFieldAccess (EVar "at") "source"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "own")))) (EApp (EApp (EVar "flatMap") (EVar "errorsOf")) (EVar "own")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "at")) (EApp (EApp (EVar "map") (EApp (EVar "errorRow") (EApp (EVar "Some") (EFieldAccess (EVar "at") "path")))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EApp (EVar "errorsOf") (EVar "at")))))) (EVar "rest")))))))) (DoLet false false (PVar "refused") (EMatch (EVar "drive") (arm (PCon "Some" (PVar "judged")) ((GBool (EApp (EVar "not") (EVar "rejected")))) (EApp (EVar "length") (EApp (EApp (EApp (EApp (EVar "entryTargetRefusal") (EVar "prelude")) (EVar "file")) (EFieldAccess (EVar "judged") "cdPaths")) (EVar "judged")))) (arm PWild () (ELit (LInt 0))))) (DoExpr (ERecordCreate "Checked" ((fa "ckObserved" (ERecordCreate "Observation" ((fa "obSites" (EApp (EApp (EVar "andThen") (EVar "entry")) (EApp (EVar "sitesOf") (EUnOp "!" (EVar "record"))))) (fa "obErrors" (EIf (EVar "rejected") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EBinOp "+" (EApp (EVar "length") (EVar "errors")) (EApp (EVar "length") (EVar "others")))) (ELit (LInt 0))))))) (fa "ckFiles" (EBinOp "::" (ETuple (ELit (LString "core")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (ELit (LString "/core.mdk")))) (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "id")) (EListLit (ETuple (EVar "id") (EVar "file"))))) (EVar "entry")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EFieldAccess (EVar "d") "cdPaths"))) (EVar "drive"))))) (fa "ckErrors" (EVar "errors")) (fa "ckText" (EVar "text")) (fa "ckDeclared" (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EListLit) (EApp (EVar "declarationsOf") (EVar "text")))) (fa "ckOther" (EVar "others")) (fa "ckRefused" (EVar "refused")))))))
(DTypeSig false "sitesOf" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDispatches")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite"))))))
(DFunDef false "sitesOf" ((PVar "record") (PVar "id")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "mdModule") (EVar "id")))) (EVar "record")) (arm (PList) () (EVar "None")) (arm (PVar "found") () (EApp (EVar "Some") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mdSites"))) (EVar "found"))))))
(DTypeSig false "noneThere" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "noneThere" ((PVar "file") (PVar "line") (PVar "at")) (EBlock (DoLet false false (PTuple (PVar "text") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "missing") (EVar "file")) (EVar "line")) (EVar "at")) (EListLit))) (DoExpr (ETuple (EVar "text") (EApp (EVar "jObject") (EVar "fields"))))))
(DTypeSig false "missing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))))
(DFunDef false "missing" ((PVar "file") (PVar "line") (PVar "at") (PVar "tokens")) (EBlock (DoLet false false (PVar "what") (EMatch (EVar "at") (arm (PCon "ByColumn" (PVar "col")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "position ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm (POr (PCon "BySymbol" (PVar "token")) (PCon "Nearest" (PVar "token") PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "token `")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString "")))))) (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' has no "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))) (DoLet false false (PVar "onLine") (EApp (EApp (EApp (EVar "joinedOr") (ELit (LString "none"))) (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "col") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` (col "))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))))) (EVar "tokens")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". Tokens on the line: "))) (EApp (EVar "$core.display") (EVar "onLine"))) (ELit (LString "."))) (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "no_such_position")))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "reason"))) (ETuple (ELit (LString "tokensOnLine")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "col") (PVar "text"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))))) (EVar "tokens")))))))))
(DTypeSig false "several" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "several" ((PVar "token") (PVar "columns") (PVar "answers")) (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString "` is on the line more than once."))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "col") (PTuple (PVar "text") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EVar "columns")) (EVar "answers")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "token"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "col") (PTuple PWild (PVar "doc"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EVar "doc")))))) (EVar "columns")) (EVar "answers"))))))))
(DTypeSig false "answerAt" (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Json"))))))))))
(DFunDef false "answerAt" ((PVar "checked") (PVar "index") (PVar "tokens") (PVar "file") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EVar "placeAt") (EVar "index")) (EVar "tokens")) (EVar "line")) (EVar "col")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "noneThere") (EVar "file")) (EVar "line")) (EApp (EVar "ByColumn") (EVar "col")))) (arm (PCon "Some" (PVar "place")) () (EMatch (EApp (EApp (EVar "explainAt") (EFieldAccess (EVar "checked") "ckObserved")) (EVar "place")) (arm (PCon "Dispatches" (PVar "here") (PVar "named")) () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EBinOp "++" (EVar "here") (EVar "named")))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "errorPart") (EVar "checked")) (EVar "place"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EApp (EVar "headline") (EApp (EVar "length") (EVar "here"))) (EApp (EVar "length") (EVar "named"))) (EBinOp "++" (EApp (EVar "fst") (EVar "errors")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "findingLines") (EVar "index")) (EVar "sources"))) (EBinOp "++" (EVar "here") (EVar "named")))))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "dispatches")))) (ETuple (ELit (LString "dispatches")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "findingJson") (EVar "index")) (EVar "sources"))) (EVar "here"))))) (EApp (EApp (EVar "listField") (ELit (LString "unplaced"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "findingJson") (EVar "index")) (EVar "sources"))) (EVar "named")))) (EApp (EVar "snd") (EVar "errors")))))))) (arm (PCon "NoDispatch") () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EApp (EVar "dispatchesOnLine") (EVar "checked")) (EVar "index")) (EVar "line"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "no_dispatch"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no interface method, operator or literal is dispatched at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ", in a program without errors")))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "On this line: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "joinedOr") (ELit (LString "none"))) (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "others"))))) (ELit (LString "."))) (EVar "refusedLines"))) (EBinOp "::" (ETuple (ELit (LString "dispatchesOnLine")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "others")))) (EVar "refusedFields")))))) (arm (PCon "NotKnown" (PVar "beside") (PVar "count")) () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EVar "beside"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoLet false false (PVar "shown") (EMatch (EVar "beside") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (ELit (LString "Those beside this position:")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "findingLines") (EVar "index")) (EVar "sources"))) (EVar "beside")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_known"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no dispatch was recorded at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString " itself, but the compiler does not record the token of a method called for a notation (`x <- e`, `a[i]`, an interpolated string), and "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EVar "count")) (ELit (LString "use"))) (ELit (LString "uses"))))) (ELit (LString " of this module may belong to this one")))) (EBinOp "++" (EVar "shown") (EVar "refusedLines"))) (EBinOp "++" (EApp (EApp (EVar "listField") (ELit (LString "possible"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "findingJson") (EVar "index")) (EVar "sources"))) (EVar "beside"))) (EVar "refusedFields")))))) (arm (PCon "ErrorsHide") () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "fields")) (EApp (EApp (EVar "errorPart") (EVar "checked")) (EVar "place"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "withheld"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no dispatch was recorded at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ", and the program has errors, so one may be missing")))) (EVar "lines")) (EVar "fields"))))) (arm (PCon "NotObserved") () (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_observed"))) (ELit (LString "the check recorded nothing for this file, so nothing is known of its dispatches"))) (EListLit)) (EListLit)))))))
(DTypeSig false "tableMost" (TyCon "Int"))
(DFunDef false "tableMost" () (ELit (LInt 120)))
(DTypeSig false "dispatchTable" (TyFun (TyCon "String") (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Json")))))))))
(DFunDef false "dispatchTable" ((PVar "stdlibDir") (PVar "checked") (PVar "index") (PVar "file") (PVar "line")) (EMatch (EApp (EVar "explainAll") (EFieldAccess (EVar "checked") "ckObserved")) (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "withheld"))) (ELit (LString "the program has errors, so its dispatches are not known"))) (EApp (EApp (EVar "map") (EVar "errorLine")) (EFieldAccess (EVar "checked") "ckErrors"))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_observed"))) (ELit (LString "the check recorded nothing for this file, so nothing is known of its dispatches"))) (EListLit)) (EListLit)))) (arm (PCon "Some" (PVar "all")) () (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "map") (ELam ((PAs "finding" (PCon "Finding" (PVar "site") PWild))) (ETuple (EApp (EApp (EVar "startOf") (EVar "index")) (EFieldAccess (EVar "site") "dsPlace")) (EVar "finding")))) (EVar "all")))) (DoLet false false (PVar "wanted") (EMatch (EVar "line") (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EVar "filter") (ELam ((PTuple (PTuple (PVar "l") PWild) PWild)) (EBinOp "==" (EVar "l") (EVar "at")))) (EVar "placed"))) (arm (PCon "None") () (EVar "placed")))) (DoLet false true (PVar "isLibrary") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "m")) (EFieldAccess (EVar "checked") "ckFiles"))))) (DoLet false false (PTuple (PVar "library") (PVar "chosen")) (EMatch (EVar "line") (arm (PCon "Some" PWild) () (ETuple (EListLit) (EVar "wanted"))) (arm (PCon "None") () (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "finding"))) (EApp (EApp (EVar "libraryAlone") (EVar "isLibrary")) (EVar "finding")))) (EVar "wanted"))))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "take") (EVar "tableMost")) (EVar "chosen")))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EVar "shown"))) (DoLet false false (PVar "scope") (EMatch (EVar "line") (arm (PCon "Some" (PVar "at")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "on line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "at") (ELit (LInt 1)))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))) (DoLet false false (PVar "left") (EBinOp "-" (EApp (EVar "length") (EVar "chosen")) (EApp (EVar "length") (EVar "shown")))) (DoLet false false (PVar "notes") (EBinOp "++" (EIf (EApp (EVar "isEmpty") (EVar "library")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Not listed: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "library"))) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " that the library alone answers, as for a number literal or the `String` handed to `println`. Give a `line` to see those of the line."))))) (EIf (EBinOp ">" (EVar "left") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "left")))) (ELit (LString " more further down are not listed: give a `line`.")))) (EListLit)))) (DoLet false false (PTuple (PVar "errorLines") (PVar "errorFields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PTuple (PVar "refusalLines") (PVar "refusalFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoLet false false (PVar "decided") (EIf (EApp (EVar "isEmpty") (EVar "errorLines")) (ELit (LString ", as the typechecker decided them")) (ELit (LString "")))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "chosen"))) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "decided"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "errorLines") (EVar "refusalLines")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "findingLines") (EVar "index")) (EVar "sources"))) (EVar "shown"))) (EVar "notes")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "dispatches")))) (ETuple (ELit (LString "dispatches")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EApp (EVar "findingJson") (EVar "index")) (EVar "sources"))) (EVar "shown")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "chosen"))))) (EIf (EApp (EVar "isEmpty") (EVar "library")) (EListLit) (EListLit (ETuple (ELit (LString "libraryAlone")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "library"))))))) (EVar "errorFields")) (EVar "refusalFields")))))))))
(DTypeSig false "libraryAlone" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "libraryAlone" ((PVar "isLibrary") (PCon "Finding" PWild (PCon "Decided" (PVar "evidence")))) (EApp (EApp (EVar "byLibrary") (EVar "isLibrary")) (EVar "evidence")))
(DFunDef false "libraryAlone" (PWild PWild) (EVar "False"))
(DTypeSig false "byLibrary" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Evidence") (TyCon "Bool"))))
(DFunDef false "byLibrary" (PWild (PCon "BuiltIn" PWild)) (EVar "True"))
(DFunDef false "byLibrary" ((PVar "isLibrary") (PCon "FromInstance" (PVar "ins"))) (EBinOp "&&" (EApp (EVar "isLibrary") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implModule")) (EApp (EApp (EVar "all") (ELam ((PCon "Premise" PWild (PVar "evidence"))) (EMatch (EVar "evidence") (arm (PCon "NoEvidence" PWild) () (EVar "True")) (arm (PVar "other") () (EApp (EApp (EVar "byLibrary") (EVar "isLibrary")) (EVar "other")))))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers")))))
(DFunDef false "byLibrary" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "NoEvidence" PWild))) (EVar "False"))
(DTypeSig false "startOf" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "SitePlace") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "startOf" ((PVar "index") (PVar "place")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "place"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "l")) (EVar "c"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset"))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1000000000)) (ELit (LInt 0)))) (EVar "found")))))
(DTypeSig false "refusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "refusal" ((PVar "answer") (PVar "reason") (PVar "lines") (PVar "fields")) (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "answer"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "."))) (EVar "lines"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (EVar "answer"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "reason")))) (EVar "fields")))))
(DTypeSig false "headline" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "headline" ((PVar "here") (PVar "named")) (EBlock (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "named") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString ", but ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " of the same name whose position the compiler did not record"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EVar "here")) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " here"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "."))))))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "one") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") PWild (PVar "many")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString ""))))
(DTypeSig false "joinedOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "joinedOr" ((PVar "none") PWild (PList)) (EVar "none"))
(DFunDef false "joinedOr" (PWild (PVar "sep") (PVar "parts")) (EApp (EApp (EVar "join") (EVar "sep")) (EVar "parts")))
(DTypeSig false "listField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "listField" (PWild (PList)) (EListLit))
(DFunDef false "listField" ((PVar "name") (PVar "items")) (EListLit (ETuple (EVar "name") (EApp (EVar "jArray") (EVar "items")))))
(DTypeSig false "errorNote" (TyFun (TyCon "Checked") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "errorNote" ((PVar "checked")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (ELit (LString "the program has ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors")) (ELit (LString "error"))) (ELit (LString "errors"))))) (ELit (LString ", and an error can change what the compiler chose anywhere, so only the goals it could not answer are shown; medaka_check lists the errors")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Note: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ".")))) (EBinOp "++" (EListLit (ETuple (ELit (LString "errorCount")) (EApp (EVar "JInt") (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors"))) (ETuple (ELit (LString "withheldBecause")) (EApp (EVar "JString") (EVar "reason")))) (EApp (EApp (EVar "listField") (ELit (LString "firstErrors"))) (EApp (EApp (EVar "take") (EVar "firstErrorsShown")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "errorAt")) (EApp (EVar "placedErrors") (EVar "checked"))) (EFieldAccess (EVar "checked") "ckOther"))))))))))
(DTypeSig false "firstErrorsShown" (TyCon "Int"))
(DFunDef false "firstErrorsShown" () (ELit (LInt 3)))
(DTypeSig false "placedErrors" (TyFun (TyCon "Checked") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "placedErrors" ((PVar "checked")) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EFieldAccess (EVar "checked") "ckErrors")))
(DTypeSig false "errorAt" (TyFun (TyCon "Diag") (TyCon "Json")))
(DFunDef false "errorAt" () (EApp (EVar "errorRow") (EVar "None")))
(DTypeSig false "errorRow" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "errorRow" ((PVar "file") (PCon "Diag" PWild PWild (PVar "message") (PVar "loc") PWild PWild PWild)) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "path")) (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path")))))) (EVar "file")) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))) (arm (PCon "None") () (EListLit)))) (EListLit (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EVar "shortMessage") (EVar "message"))))))))
(DTypeSig false "shortMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortMessage" ((PVar "message")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "message")) (EVar "longestMessage")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "longestMessage")) (EVar "message")))) (ELit (LString "..."))) (EVar "message")))
(DTypeSig false "renderedErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "renderedErrors" ((PVar "asked") (PVar "rendered")) (EMatch (EApp (EVar "parse") (EVar "rendered")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray")))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "file") (EMatch (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry")) (arm (PCon "Some" (PCon "JString" (PVar "path"))) ((GBool (EBinOp "/=" (EVar "path") (EVar "asked")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EVar "renderedRow") (EVar "file"))) (EApp (EApp (EVar "listed") (ELit (LString "diagnostics"))) (EVar "entry"))))))) (EApp (EApp (EVar "listed") (ELit (LString "files"))) (EVar "doc"))))))))
(DTypeSig false "renderedRow" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "renderedRow" ((PVar "file") (PVar "d")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d")) (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d"))) (arm (PTuple (PCon "Some" (PCon "JInt" (PLit (LInt 1)))) (PCon "Some" (PCon "JString" (PVar "message")))) () (EBlock (DoLet false false (PVar "start") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))) (EApp (EVar "get") (ELit (LString "start"))))) (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EVar "start")) (EApp (EVar "get") (EVar "key")))) (EVar "asInt")))) (DoExpr (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "path")) (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path")))))) (EVar "file")) (EMatch (ETuple (EApp (EVar "number") (ELit (LString "line"))) (EApp (EVar "number") (ELit (LString "character")))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))) (arm PWild () (EListLit)))) (EListLit (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EVar "shortMessage") (EVar "message"))))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "longestMessage" (TyCon "Int"))
(DFunDef false "longestMessage" () (ELit (LInt 200)))
(DTypeSig true "errorAtLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorAtLine" ((PVar "row")) (EBlock (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "row"))) (EVar "asInt")))) (DoLet false false (PVar "message") (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EVar "text")) (arm PWild () (ELit (LString "?"))))) (DoLet false false (PVar "file") (EMatch (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "path"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EApp (EVar "number") (ELit (LString "line"))) (EApp (EVar "number") (ELit (LString "col")))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))))))
(DTypeSig false "refusalNote" (TyFun (TyCon "Checked") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "refusalNote" ((PVar "checked")) (EIf (EBinOp "==" (EFieldAccess (EVar "checked") "ckRefused") (ELit (LInt 0))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (ELit (LString "the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EVar "checked") "ckRefused")) (ELit (LString "error"))) (ELit (LString "errors"))))) (ELit (LString " that medaka_check lists; what is given here is as the check decided it")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Note: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ".")))) (EListLit (ETuple (ELit (LString "targetRefusals")) (EApp (EVar "JInt") (EFieldAccess (EVar "checked") "ckRefused"))) (ETuple (ELit (LString "refusedBecause")) (EApp (EVar "JString") (EVar "reason")))))))))
(DTypeSig false "errorPart" (TyFun (TyCon "Checked") (TyFun (TyCon "Place") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "errorPart" ((PVar "checked") (PVar "place")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (EApp (EVar "refusalNote") (EVar "checked")) (EBlock (DoLet false false (PTuple (PVar "note") (PVar "fields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PVar "over") (EApp (EApp (EVar "filter") (EApp (EVar "errorCovers") (EVar "place"))) (EApp (EVar "placedErrors") (EVar "checked")))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "refusedDeclarations") (EVar "checked")) (EVar "place"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "note") (EApp (EApp (EVar "map") (EVar "errorLine")) (EVar "over"))) (EApp (EApp (EVar "flatMap") (EVar "refusedLines")) (EVar "refused"))) (EBinOp "++" (EBinOp "++" (EVar "fields") (EMatch (EVar "over") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "diags")) (EListLit (ETuple (ELit (LString "diagnostics")) (EVar "diags"))))) (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EApp (EApp (EApp (EVar "cjFileEntry") (ELit (LString ""))) (EFieldAccess (EVar "checked") "ckText")) (EVar "over"))))))) (EApp (EApp (EVar "listField") (ELit (LString "refusedDeclarations"))) (EVar "refused"))))))))
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcParts" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "dcSigned" (TyCon "Bool"))))) ())
(DTypeSig false "declaredAt" (TyFun (TyCon "Declared") (TyCon "Int")))
(DFunDef false "declaredAt" ((PVar "decl")) (EMatch (EFieldAccess (EVar "decl") "dcParts") (arm (PCons (PTuple (PVar "first") PWild) PWild) () (EVar "first")) (arm (PList) () (ELit (LInt 0)))))
(DTypeSig false "inDeclared" (TyFun (TyCon "Declared") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inDeclared" ((PVar "decl") (PVar "line")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "first") (PVar "last"))) (EBinOp "&&" (EBinOp "<=" (EVar "first") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "last"))))) (EFieldAccess (EVar "decl") "dcParts")))
(DTypeSig false "declarationsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))
(DFunDef false "declarationsOf" ((PVar "text")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "text")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "map") (EVar "declaredBy")) (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))))) (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "dcName") (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "Map.insert") (EVar "name")) (EApp (EApp (EVar "joined") (EApp (EApp (EVar "Map.get") (EVar "name")) (EVar "acc"))) (EVar "row"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "Map.empty")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "dcName") (arm (PCon "None") () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EVar "Map.get") (EVar "name")) (EVar "whole")) (arm (PCon "Some" (PVar "all")) ((GBool (EBinOp "==" (EApp (EVar "declaredAt") (EVar "all")) (EApp (EVar "declaredAt") (EVar "row"))))) (EApp (EVar "Some") (EVar "all"))) (arm PWild () (EVar "None"))))))) (EVar "rows")))))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "Option") (TyCon "Declared")) (TyFun (TyCon "Declared") (TyCon "Declared"))))
(DFunDef false "joined" ((PCon "None") (PVar "row")) (EVar "row"))
(DFunDef false "joined" ((PCon "Some" (PVar "before")) (PVar "row")) (ERecordUpdate (EVar "before") ((fa "dcParts" (EBinOp "++" (EFieldAccess (EVar "before") "dcParts") (EFieldAccess (EVar "row") "dcParts"))) (fa "dcSigned" (EBinOp "||" (EFieldAccess (EVar "before") "dcSigned") (EFieldAccess (EVar "row") "dcSigned"))))))
(DTypeSig false "declaredBy" (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Declared")))
(DFunDef false "declaredBy" ((PTuple (PVar "decl") (PVar "at"))) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "signed")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "bound") PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "bound")) (EVar "True"))) (arm (PCon "DFunDef" PWild (PVar "bound") PWild PWild PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "bound")) (EVar "False"))) (arm PWild () (ETuple (EVar "None") (EVar "False"))))) (DoExpr (ERecordCreate "Declared" ((fa "dcName" (EVar "name")) (fa "dcParts" (EListLit (ETuple (EApp (EVar "declPosLine") (EVar "at")) (EApp (EVar "declPosEndLine") (EVar "at"))))) (fa "dcSigned" (EVar "signed")))))))
(DTypeSig false "refusedDeclarations" (TyFun (TyCon "Checked") (TyFun (TyCon "Place") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "refusedDeclarations" ((PVar "checked") (PVar "place")) (EBlock (DoLet false false (PVar "errors") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "errorCovers") (EVar "place")) (EVar "d"))))) (EApp (EVar "placedErrors") (EVar "checked")))) (DoLet false true (PVar "inside") (ELam ((PVar "decl")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) PWild PWild PWild) () (EApp (EApp (EVar "inDeclared") (EVar "decl")) (EVar "line"))) (arm PWild () (EVar "False"))))) (EVar "errors")))) (DoLet false true (PVar "holds") (ELam ((PVar "decl")) (EApp (EApp (EVar "inDeclared") (EVar "decl")) (EFieldAccess (EVar "place") "plLine")))) (DoLet false true (PVar "names") (ELam ((PVar "decl")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "place") "plToken") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "decl") "dcName") (EApp (EVar "Some") (EFieldAccess (EVar "place") "plToken")))))) (DoLet false true (PVar "askedAs") (ELam ((PVar "decl")) (EIf (EApp (EVar "not") (EApp (EVar "names") (EVar "decl"))) (ELit (LString "enclosing")) (EIf (EBinOp "&&" (EApp (EVar "holds") (EVar "decl")) (EBinOp "==" (EFieldAccess (EVar "place") "plCol") (ELit (LInt 0)))) (ELit (LString "declaration")) (ELit (LString "name")))))) (DoLet false true (PVar "row") (ELam ((PVar "decl")) (EMatch (EApp (EVar "inside") (EVar "decl")) (arm (PList) () (EVar "None")) (arm (PVar "found") () (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "name")) (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name")))))) (EFieldAccess (EVar "decl") "dcName")) (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "declaredAt") (EVar "decl")))) (ETuple (ELit (LString "signed")) (EApp (EVar "JBool") (EFieldAccess (EVar "decl") "dcSigned"))) (ETuple (ELit (LString "asked")) (EApp (EVar "JString") (EApp (EVar "askedAs") (EVar "decl")))) (ETuple (ELit (LString "errorCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "found")))) (ETuple (ELit (LString "errors")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "errorAt")) (EApp (EApp (EVar "take") (EVar "firstErrorsShown")) (EVar "found"))))))))))))) (DoLet false false (PTuple (PVar "named") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "names")) (EFieldAccess (EVar "checked") "ckDeclared"))) (DoExpr (EApp (EApp (EVar "filterMap") (EVar "row")) (EBinOp "++" (EVar "named") (EApp (EApp (EVar "filter") (EVar "holds")) (EVar "others")))))))
(DTypeSig true "refusedLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refusedLines" ((PVar "row")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "line"))) (EVar "row"))) (EVar "asInt")))) (DoLet false false (PVar "name") (EMatch (EApp (EApp (EVar "get") (ELit (LString "name"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "`, declared at line "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration that starts at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))))) (DoLet false false (PVar "unchecked") (ELit (LString "the type given for it is not one the check accepted"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EVar "get") (ELit (LString "asked"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PLit (LString "declaration")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", has an error of its own, so "))) (EApp (EVar "$core.display") (EVar "unchecked"))) (ELit (LString ":")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "name")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "A top-level ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", has an error of its own. Where this name is that one, "))) (EApp (EVar "$core.display") (EVar "unchecked"))) (ELit (LString ":")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "This place is in ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", which has an error of its own:")))))) (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "errors"))) (EVar "row"))) (EVar "asArray")))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "errorCount"))) (EVar "row"))) (EVar "asInt"))) (EApp (EVar "length") (EVar "shown")))) (DoExpr (EBinOp "::" (EVar "lead") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "errorAtLine")) (EVar "shown")) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " more")))) (EListLit)))))))
(DTypeSig false "errorCovers" (TyFun (TyCon "Place") (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "errorCovers" ((PVar "place") (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild)) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "errorLine" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "errorLine" ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))
(DTypeSig false "spanOf" (TyFun (TyCon "SitePlace") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "spanOf" ((PCon "AtToken" (PVar "at"))) (EApp (EVar "Some") (EVar "at")))
(DFunDef false "spanOf" ((PCon "InNotation" (PVar "at"))) (EVar "at"))
(DFunDef false "spanOf" ((PCon "Unplaced")) (EVar "None"))
(DTypeSig false "dispatchesOnLine" (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "dispatchesOnLine" ((PVar "checked") (PVar "index") (PVar "line")) (EBlock (DoLet false false (PVar "starts") (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "s") "dsPlace"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "l")) (EVar "c"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "at") (PVar "col")) () (EIf (EBinOp "==" (EVar "at") (EVar "line")) (EApp (EVar "Some") (ETuple (EVar "col") (EApp (EVar "atWord") (EFieldAccess (EVar "s") "dsPlace")) (EApp (EVar "useText") (EFieldAccess (EVar "s") "dsUse")))) (EVar "None")))))))))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obSites")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "col") (PVar "at") (PVar "use"))) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "use"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "use")) (EApp (EVar "JString") (EVar "use"))) (ETuple (EVar "at") (EApp (EVar "JInt") (EVar "col")))))))) (EApp (EVar "sort") (EApp (EVar "unique") (EVar "starts")))))))
(DTypeSig false "atWord" (TyFun (TyCon "SitePlace") (TyCon "String")))
(DFunDef false "atWord" ((PCon "InNotation" PWild)) (ELit (LString "beside")))
(DFunDef false "atWord" ((POr (PCon "AtToken" PWild) (PCon "Unplaced"))) (ELit (LString "col")))
(DData Private "Sources" () ((variant "Sources" (ConNamed (field "scNames" (TyFun (TyCon "String") (TyCon "String"))) (field "scFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "SourceIndex")))))))) ())
(DTypeSig false "sourcesFor" (TyFun (TyCon "Checked") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Sources")))))
(DFunDef false "sourcesFor" ((PVar "checked") (PVar "findings")) (EBlock (DoLet false false (PVar "modules") (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (EVar "findingModules")) (EVar "findings")))) (DoExpr (ERecordCreate "Sources" ((fa "scNames" (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "lookup") (EVar "id")) (EFieldAccess (EVar "checked") "ckFiles")) (arm (PCon "Some" (PVar "file")) ((GBool (EBinOp "==" (EVar "id") (ELit (LString "__user__"))))) (EApp (EVar "stem") (EVar "file"))) (arm PWild () (EVar "id"))))) (fa "scFiles" (EApp (EApp (EVar "filterMap") (ELam ((PVar "id")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "id")) (EFieldAccess (EVar "checked") "ckFiles"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOption") (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "text")) (EApp (EVar "Some") (ETuple (EVar "id") (ETuple (EApp (EVar "uriOfPath") (EApp (EVar "mcpDocumentKey") (EVar "file"))) (EApp (EVar "indexSource") (EVar "text"))))))))))) (EVar "modules"))))))))
(DTypeSig false "okOption" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOption" ((PCon "Ok" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "okOption" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "findingModules" (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "findingModules" ((PCon "Finding" PWild (PVar "verdict"))) (EMatch (EVar "verdict") (arm (PCon "Decided" (PVar "evidence")) () (EApp (EVar "evidenceModules") (EVar "evidence"))) (arm (PCon "NotDecided" (PVar "failures")) () (EApp (EApp (EVar "flatMap") (ELam ((PCon "Failure" PWild (PVar "why"))) (EApp (EVar "reasonModules") (EVar "why")))) (EVar "failures"))) (arm (PCon "Withheld") () (EListLit))))
(DTypeSig false "evidenceModules" (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "evidenceModules" ((PCon "FromInstance" (PVar "ins"))) (EBinOp "::" (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implModule") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "implModule"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EVar "ins") "insCandidates"))) (EApp (EApp (EVar "flatMap") (ELam ((PCon "Premise" PWild (PVar "evidence"))) (EApp (EVar "evidenceModules") (EVar "evidence")))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers"))))))
(DFunDef false "evidenceModules" ((PCon "NoEvidence" (PVar "why"))) (EApp (EVar "reasonModules") (EVar "why")))
(DFunDef false "evidenceModules" ((POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild))) (EListLit))
(DTypeSig false "reasonModules" (TyFun (TyCon "NoEvidenceReason") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reasonModules" ((PCon "AmbiguousInstances" (PVar "impls"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "implModule"))) (EVar "impls")))
(DFunDef false "reasonModules" (PWild) (EListLit))
(DTypeSig false "useText" (TyFun (TyCon "SiteUse") (TyCon "String")))
(DFunDef false "useText" ((PCon "MethodUse" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "useText" ((PCon "OperatorUse" (PVar "method"))) (EBinOp "++" (EBinOp "++" (ELit (LString "operator (method `")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`)"))))
(DFunDef false "useText" ((PCon "ArithmeticUse")) (ELit (LString "arithmetic operator")))
(DFunDef false "useText" ((PCon "LiteralUse")) (ELit (LString "literal")))
(DFunDef false "useText" ((PCon "CallConstraint" (PVar "callee") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "constraint of the call to `")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "`"))))
(DFunDef false "useText" ((PCon "MethodConstraint" (PVar "method") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "constraint of the method `")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "` itself"))))
(DTypeSig false "ownerText" (TyFun (TyCon "Sources") (TyFun (TyCon "Owner") (TyCon "String"))))
(DFunDef false "ownerText" (PWild (PCon "InModule")) (ELit (LString "module level")))
(DFunDef false "ownerText" (PWild (PCon "InBinding" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InLocal" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InImplMethod" (PVar "head") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "implKind") (EFieldAccess (EVar "head") "headSource")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "head") "headText"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InDefaultBody" (PVar "iface") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the default body of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "interfaceName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InProp" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "prop \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))))
(DFunDef false "ownerText" (PWild (PCon "InTest" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "test \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))))
(DTypeSig false "implPlace" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "implPlace" ((PVar "sources") (PVar "facts")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "uri") (PVar "index"))) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "facts") "implSource") (arm (POr (PCon "WrittenImpl" (PVar "at")) (PCon "DerivedImpl" (PVar "at"))) () (EVar "at")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PAs "loc" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EIf (EBinOp "<" (ETuple (EVar "line") (EVar "col")) (ETuple (EVar "endLine") (EVar "endCol"))) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "loc")) (EVar "None"))))))) (DoExpr (ETuple (EVar "uri") (EVar "range")))))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "facts") "implModule")) (EFieldAccess (EVar "sources") "scFiles"))))
(DTypeSig false "implKind" (TyFun (TyCon "ImplSource") (TyCon "String")))
(DFunDef false "implKind" ((PCon "WrittenImpl" PWild)) (ELit (LString "impl")))
(DFunDef false "implKind" ((PCon "DerivedImpl" PWild)) (ELit (LString "derived impl")))
(DTypeSig false "pathOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathOf" ((PVar "uri")) (EApp (EApp (EVar "optionOr") (EVar "uri")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri"))))
(DTypeSig false "implText" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyCon "String"))))
(DFunDef false "implText" ((PVar "sources") (PVar "facts")) (EBlock (DoLet false false (PVar "context") (EMatch (EFieldAccess (EVar "facts") "implRequires") (arm (PList) () (ELit (LString ""))) (arm (PVar "some") () (EBinOp "++" (EBinOp "++" (ELit (LString " requires ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "some")))) (ELit (LString "")))))) (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "implPlace") (EVar "sources")) (EVar "facts")) (arm (PCon "Some" (PTuple (PVar "uri") (PCon "Some" (PVar "range")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " at ")) (EApp (EVar "$core.display") (EApp (EVar "pathOf") (EVar "uri")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "startText") (EVar "range")))) (ELit (LString "")))) (arm (PCon "Some" (PTuple (PVar "uri") (PCon "None"))) () (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EVar "pathOf") (EVar "uri")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "implKind") (EFieldAccess (EVar "facts") "implSource")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "facts") "implHead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "context"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "sources") "scNames") (EFieldAccess (EVar "facts") "implModule")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))))))
(DTypeSig false "startText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "startText" ((PVar "range")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "start"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "start"))) (ELam ((PVar "col")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))))))))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "rangeText" ((PVar "range")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "startText") (EVar "range")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "range"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "startText") (EVar "range")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "startText") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EVar "end"))))))) (ELit (LString ""))))))))
(DTypeSig false "evidenceText" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyCon "String"))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBlock (DoLet false false (PVar "chosen") (EApp (EApp (EVar "implText") (EVar "sources")) (EFieldAccess (EVar "ins") "insImpl"))) (DoExpr (EIf (EFieldAccess (EVar "ins") "insShown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", as above"))) (EMatch (EFieldAccess (EVar "ins") "insCandidates") (arm (PCon "None") () (EVar "chosen")) (arm (PCon "Some" (PList PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", the only impl whose head matches")))) (arm (PCon "Some" (PVar "several")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "i")) (EBinOp "/=" (EFieldAccess (EVar "i") "implId") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implId")))) (EVar "several"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", the most specific of "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "several")))) (ELit (LString " whose heads match; the others: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EApp (EVar "implText") (EVar "sources"))) (EVar "others"))))) (ELit (LString "")))))))))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "FromGiven" (PVar "given") (PVar "path"))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "given") "givenOwner"))) (DoLet false false (PVar "how") (EIf (EFieldAccess (EVar "given") "givenDeclared") (ELit (LString "declared")) (ELit (LString "inferred")))) (DoLet false false (PVar "stated") (EMatch (EFieldAccess (EVar "given") "givenPosition") (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constraint ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "how"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the interface ")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " is written for")))))) (DoLet false false (PVar "through") (EMatch (EVar "path") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString ", through its superinterface ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", then "))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "interfaceName"))) (ELit (LString "`"))))) (EVar "path"))))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl is chosen here: `")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EFieldAccess (EVar "given") "givenPredicate")))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EVar "stated"))) (ELit (LString ", and whoever uses it supplies the impl"))) (EApp (EVar "$core.display") (EVar "through"))) (ELit (LString ""))))))
(DFunDef false "evidenceText" (PWild (PCon "BuiltIn" (PVar "head"))) (EBinOp "++" (EBinOp "++" (ELit (LString "built in on ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl is called"))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "NoEvidence" (PCon "NotCarried"))) (EBinOp "++" (EBinOp "++" (ELit (LString "not needed here: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "NotCarried")))) (ELit (LString ""))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "NoEvidence" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "not decided: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString ""))))
(DTypeSig false "reasonText" (TyFun (TyCon "Sources") (TyFun (TyCon "NoEvidenceReason") (TyCon "String"))))
(DFunDef false "reasonText" (PWild (PCon "NoInstance")) (ELit (LString "no impl whose head matches is in scope: this module, what it imports, directly or not, and the prelude were searched")))
(DFunDef false "reasonText" ((PVar "sources") (PCon "AmbiguousInstances" (PVar "impls"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "impls")))) (ELit (LString " impls match and none is the most specific: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EVar "map") (EApp (EVar "implText") (EVar "sources"))) (EVar "impls"))))) (ELit (LString ""))))
(DFunDef false "reasonText" (PWild (PCon "UndecidedInterface")) (ELit (LString "the compiler did not settle which interface this use belongs to")))
(DFunDef false "reasonText" (PWild (PCon "NoRoute")) (ELit (LString "the compiler recorded no answer for this goal, so this tool cannot say which impl runs")))
(DFunDef false "reasonText" (PWild (PCon "NotCarried")) (ELit (LString "this call reads nothing through it, so its dictionary leaves it out; that says nothing about whether it holds")))
(DFunDef false "reasonText" (PWild (PCon "Unexplained")) (ELit (LString "the compiler has an answer here that this tool cannot name; this does not mean there is no impl")))
(DTypeSig false "verdictText" (TyFun (TyCon "Sources") (TyFun (TyCon "Verdict") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "verdictText" ((PVar "sources") (PCon "Decided" (PVar "evidence"))) (EBinOp "::" (EApp (EApp (EVar "evidenceText") (EVar "sources")) (EVar "evidence")) (EApp (EApp (EVar "premiseLines") (EVar "sources")) (EVar "evidence"))))
(DFunDef false "verdictText" ((PVar "sources") (PCon "NotDecided" (PVar "failures"))) (EApp (EApp (EVar "map") (ELam ((PCon "Failure" (PVar "goal") (PVar "why"))) (EMatch (EVar "goal") (arm (PCon "Some" (PVar "g")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "g")))) (ELit (LString "` not decided: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "not decided: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString ""))))))) (EVar "failures")))
(DFunDef false "verdictText" (PWild (PCon "Withheld")) (EListLit (ELit (LString "withheld: what the compiler recorded here is not shown, because the program has errors"))))
(DTypeSig false "premiseLines" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "premiseLines" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBlock (DoLet false false (PVar "lines") (ELam ((PVar "label") (PCon "Premise" (PVar "goal") (PVar "evidence"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "goal")))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "evidenceText") (EVar "sources")) (EVar "evidence")))) (ELit (LString ""))) (EApp (EApp (EVar "premiseLines") (EVar "sources")) (EVar "evidence"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "lines") (ELit (LString "its `requires`")))) (EFieldAccess (EVar "ins") "insRequires")) (EApp (EApp (EVar "flatMap") (EApp (EVar "lines") (ELit (LString "its superinterface")))) (EFieldAccess (EVar "ins") "insSupers")))))))
(DFunDef false "premiseLines" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild) (PCon "NoEvidence" PWild))) (EListLit))
(DTypeSig false "typesText" (TyFun (TyCon "Sources") (TyFun (TyCon "Goal") (TyCon "String"))))
(DFunDef false "typesText" ((PVar "sources") (PVar "goal")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "m"))) (EBinOp "/=" (EVar "m") (ELit (LString "core"))))) (EFieldAccess (EVar "goal") "goalTypes")) (arm (PList) () (ELit (LString ""))) (arm (PVar "types") () (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "m"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m")))) (ELit (LString "`"))))) (EVar "types"))))) (ELit (LString ")"))))))
(DTypeSig false "findingLines" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Sources") (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "findingLines" ((PVar "index") (PVar "sources") (PCon "Finding" (PVar "site") (PVar "verdict"))) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "site") "dsPlace"))) (EApp (EVar "locToLspRange") (EVar "index")))) (DoLet false false (PVar "place") (EMatch (ETuple (EVar "range") (EFieldAccess (EVar "site") "dsPlace")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "InNotation" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(by ")) (EApp (EVar "$core.display") (EApp (EVar "rangeText") (EVar "at")))) (ELit (LString ")")))) (arm (PTuple (PCon "Some" (PVar "at")) PWild) () (EApp (EVar "rangeText") (EVar "at"))) (arm (PTuple (PCon "None") PWild) () (ELit (LString "(no position)"))))) (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", goal `")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "g")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "typesText") (EVar "sources")) (EVar "g")))) (ELit (LString ""))))) (EApp (EApp (EVar "shownGoal") (EVar "site")) (EVar "verdict")))) (DoLet false false (PVar "body") (EMatch (ETuple (EVar "verdict") (EFieldAccess (EVar "site") "dsBody")) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "DefaultBody"))) () (EListLit (ELit (LString "  the impl does not define the method: the interface's default body runs")))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "useText") (EFieldAccess (EVar "site") "dsUse")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "site") "dsOwner")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString ""))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (EApp (EApp (EVar "verdictText") (EVar "sources")) (EVar "verdict"))) (EVar "body"))))))
(DTypeSig false "shownGoal" (TyFun (TyCon "DispatchSite") (TyFun (TyCon "Verdict") (TyApp (TyCon "Option") (TyCon "Goal")))))
(DFunDef false "shownGoal" (PWild (PCon "Withheld")) (EVar "None"))
(DFunDef false "shownGoal" ((PVar "site") (POr (PCon "Decided" PWild) (PCon "NotDecided" PWild))) (EFieldAccess (EVar "site") "dsGoal"))
(DTypeSig false "findingJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Sources") (TyFun (TyCon "Finding") (TyCon "Json")))))
(DFunDef false "findingJson" ((PVar "index") (PVar "sources") (PCon "Finding" (PVar "site") (PVar "verdict"))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "useFields") (EFieldAccess (EVar "site") "dsUse")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "range")) (EListLit (ETuple (EApp (EVar "rangeField") (EFieldAccess (EVar "site") "dsPlace")) (EVar "range"))))) (EApp (EApp (EVar "andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "site") "dsPlace"))) (EApp (EVar "locToLspRange") (EVar "index"))))) (EListLit (ETuple (ELit (LString "within")) (EApp (EVar "JString") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "site") "dsOwner")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "goalFields") (EVar "sources"))) (EApp (EApp (EVar "shownGoal") (EVar "site")) (EVar "verdict")))) (EApp (EApp (EVar "verdictFields") (EVar "sources")) (EVar "verdict"))) (EMatch (ETuple (EVar "verdict") (EFieldAccess (EVar "site") "dsBody")) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "DefaultBody"))) () (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (ELit (LString "interface_default")))))) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "SuppliedBody"))) () (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (ELit (LString "impl")))))) (arm PWild () (EListLit))))))
(DTypeSig false "rangeField" (TyFun (TyCon "SitePlace") (TyCon "String")))
(DFunDef false "rangeField" ((PCon "InNotation" PWild)) (ELit (LString "beside")))
(DFunDef false "rangeField" ((POr (PCon "AtToken" PWild) (PCon "Unplaced"))) (ELit (LString "range")))
(DTypeSig false "useFields" (TyFun (TyCon "SiteUse") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "useFields" ((PVar "use")) (EBlock (DoLet false true (PVar "row") (ELam ((PVar "kind")) (ELam ((PVar "name")) (ELam ((PVar "slot")) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "use")) (EApp (EVar "JString") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "n")))))) (EVar "name"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "i")) (EListLit (ETuple (ELit (LString "constraint")) (EApp (EVar "JInt") (EVar "i")))))) (EVar "slot"))))))) (DoExpr (EMatch (EVar "use") (arm (PCon "MethodUse" (PVar "name")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "method"))) (EApp (EVar "Some") (EVar "name"))) (EVar "None"))) (arm (PCon "OperatorUse" (PVar "method")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "operator"))) (EApp (EVar "Some") (EVar "method"))) (EVar "None"))) (arm (PCon "ArithmeticUse") () (EApp (EApp (EApp (EVar "row") (ELit (LString "arithmetic"))) (EVar "None")) (EVar "None"))) (arm (PCon "LiteralUse") () (EApp (EApp (EApp (EVar "row") (ELit (LString "literal"))) (EVar "None")) (EVar "None"))) (arm (PCon "CallConstraint" (PVar "callee") (PVar "slot")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "call_constraint"))) (EApp (EVar "Some") (EVar "callee"))) (EApp (EVar "Some") (EVar "slot")))) (arm (PCon "MethodConstraint" (PVar "method") (PVar "slot")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "method_constraint"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EVar "Some") (EVar "slot"))))))))
(DTypeSig false "goalFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Goal") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "goalFields" ((PVar "sources") (PVar "goal")) (EBinOp "::" (ETuple (ELit (LString "goal")) (EApp (EVar "JString") (EApp (EVar "goalText") (EVar "goal")))) (EBinOp "::" (ETuple (ELit (LString "goalTypes")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "m"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m")))))))) (EFieldAccess (EVar "goal") "goalTypes")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "m")) (EListLit (ETuple (ELit (LString "interfaceModule")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m"))))))) (EFieldAccess (EFieldAccess (EVar "goal") "goalInterface") "interfaceModule")))))
(DTypeSig false "verdictFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Verdict") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "verdictFields" ((PVar "sources") (PCon "Decided" (PVar "evidence"))) (EApp (EApp (EVar "evidenceFields") (EVar "sources")) (EVar "evidence")))
(DFunDef false "verdictFields" ((PVar "sources") (PCon "NotDecided" (PVar "failures"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "not_decided")))) (ETuple (ELit (LString "unmet")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PCon "Failure" (PVar "goal") (PVar "why"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "goalFields") (EVar "sources"))) (EVar "goal")) (EApp (EApp (EVar "reasonFields") (EVar "sources")) (EVar "why")))))) (EVar "failures"))))))
(DFunDef false "verdictFields" (PWild (PCon "Withheld")) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "withheld"))))))
(DTypeSig false "evidenceFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "impl")))) (ETuple (ELit (LString "impl")) (EApp (EApp (EVar "implJson") (EVar "sources")) (EFieldAccess (EVar "ins") "insImpl")))) (EMatch (EFieldAccess (EVar "ins") "insCandidates") (arm (PCon "Some" (PAs "several" (PCons PWild (PCons PWild PWild)))) () (EListLit (ETuple (ELit (LString "mostSpecificOf")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EVar "implJson") (EVar "sources"))) (EVar "several")))))) (arm PWild () (EListLit)))) (EIf (EFieldAccess (EVar "ins") "insShown") (EListLit (ETuple (ELit (LString "shownAbove")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))) (EApp (EApp (EVar "listField") (ELit (LString "requires"))) (EApp (EApp (EVar "map") (EApp (EVar "premiseJson") (EVar "sources"))) (EFieldAccess (EVar "ins") "insRequires")))) (EApp (EApp (EVar "listField") (ELit (LString "superinterfaces"))) (EApp (EApp (EVar "map") (EApp (EVar "premiseJson") (EVar "sources"))) (EFieldAccess (EVar "ins") "insSupers")))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "FromGiven" (PVar "given") (PVar "path"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "given")))) (ETuple (ELit (LString "given")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "goalFields") (EVar "sources")) (EFieldAccess (EVar "given") "givenPredicate")) (EListLit (ETuple (ELit (LString "of")) (EApp (EVar "JString") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "given") "givenOwner")))) (ETuple (ELit (LString "declared")) (EApp (EVar "JBool") (EFieldAccess (EVar "given") "givenDeclared"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "i")) (EListLit (ETuple (ELit (LString "constraint")) (EApp (EVar "JInt") (EVar "i")))))) (EFieldAccess (EVar "given") "givenPosition"))) (EApp (EApp (EVar "listField") (ELit (LString "through"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "interfaceName")))) (EVar "path"))))))))
(DFunDef false "evidenceFields" (PWild (PCon "BuiltIn" (PVar "head"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "builtin")))) (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "head")))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "NoEvidence" (PVar "why"))) (EBlock (DoLet false false (PVar "status") (EIf (EBinOp "==" (EVar "why") (EVar "NotCarried")) (ELit (LString "not_carried")) (ELit (LString "not_decided")))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EVar "status"))) (EApp (EApp (EVar "reasonFields") (EVar "sources")) (EVar "why"))))))
(DTypeSig false "premiseJson" (TyFun (TyCon "Sources") (TyFun (TyCon "Premise") (TyCon "Json"))))
(DFunDef false "premiseJson" ((PVar "sources") (PCon "Premise" (PVar "goal") (PVar "evidence"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "goalFields") (EVar "sources")) (EVar "goal")) (EApp (EApp (EVar "evidenceFields") (EVar "sources")) (EVar "evidence")))))
(DTypeSig false "reasonFields" (TyFun (TyCon "Sources") (TyFun (TyCon "NoEvidenceReason") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "reasonFields" ((PVar "sources") (PVar "why")) (EBinOp "::" (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (EMatch (EVar "why") (arm (PCon "AmbiguousInstances" (PVar "impls")) () (EApp (EApp (EVar "listField") (ELit (LString "candidates"))) (EApp (EApp (EVar "map") (EApp (EVar "implJson") (EVar "sources"))) (EVar "impls")))) (arm PWild () (EListLit)))))
(DTypeSig false "implJson" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyCon "Json"))))
(DFunDef false "implJson" ((PVar "sources") (PVar "facts")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "head")) (EApp (EVar "JString") (EFieldAccess (EVar "facts") "implHead"))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EFieldAccess (EVar "facts") "implModule"))))) (EApp (EApp (EVar "listField") (ELit (LString "requires"))) (EApp (EApp (EVar "map") (EVar "JString")) (EFieldAccess (EVar "facts") "implRequires")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PTuple (PVar "uri") (PVar "range"))) (EBinOp "::" (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "r")) (EListLit (ETuple (ELit (LString "range")) (EVar "r"))))) (EVar "range"))))) (EApp (EApp (EVar "implPlace") (EVar "sources")) (EVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "implSource") (arm (PCon "DerivedImpl" PWild) () (EListLit (ETuple (ELit (LString "derived")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "WrittenImpl" PWild) () (EListLit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_dispatch_evidence") ((mem "dispatchTrace" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "CheckDrive" true) (mem "FileDiags" true) (mem "Diag" true) (mem "diagIsError" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjFileEntry" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckFiles" true) (mem "CheckJson" true) (mem "checkJsonFileParts" false) (mem "sourceCheckFiles" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "ImplSource" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "declPosEndLine" false) (mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asInt" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "lookup" false) (mem "partition" false) (mem "sort" false) (mem "sortOn" false) (mem "take" false) (mem "unique" false) (mem "zip" false) (mem "zipWith" false))))
(DUse false (UseGroup ("path") ((mem "stem" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "offsetToSourcePosition" false) (mem "offsetToUtf16Position" false) (mem "sourcePositionToOffset" false) (mem "utf16PositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_explain") ((mem "Answer" true) (mem "Failure" true) (mem "Finding" true) (mem "Observation" true) (mem "Place" true) (mem "Verdict" true) (mem "explainAll" false) (mem "explainAt" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "mcpDocumentKey" false) (mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "entryTargetRefusal" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "GivenFacts" true) (mem "Goal" true) (mem "ImplFacts" true) (mem "ImplHead" true) (mem "InstanceFacts" true) (mem "InterfaceId" true) (mem "MethodBody" true) (mem "ModuleDispatches" true) (mem "NoEvidenceReason" true) (mem "Owner" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true) (mem "goalText" false))))
(DTypeSig true "explainDescription" (TyCon "String"))
(DFunDef false "explainDescription" () (ELit (LString "Which `impl` a method, operator or literal uses and why, or why none was chosen, from the typechecker's own record: right for overlapping impls, default methods and derived instances, where reading the source is not. `file` alone: every dispatch of the file. With `line`: those of the line. With `col` or `symbol` too: that one, and its type.")))
(DTypeSig true "explainSchema" (TyCon "Json"))
(DFunDef false "explainSchema" () (EApp (EApp (EVar "objectSchema") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "file"))) (ELit (LString "string"))) (ELit (LString "The .mdk file."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "line"))) (ELit (LString "integer"))) (ELit (LString "From 1."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "col"))) (ELit (LString "integer"))) (ELit (LString "From 0, in UTF-16 units."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "symbol"))) (ELit (LString "string"))) (ELit (LString "The name, operator or literal on `line`, instead of `col`."))))) (EListLit (ELit (LString "file")))))
(DTypeSig true "explainReply" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "explainReply" ((PVar "prelude") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "file")) (PVar "line")) ((GBool (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_explain: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "src")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EApp (EVar "dispatchTable") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (EApp (EVar "indexSource") (EVar "src"))) (EVar "file")) (EVar "line")))))) (arm (PTuple (PCon "Some" (PVar "file")) (PCon "Some" (PVar "line"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "atOf") (EVar "args"))) (ELam ((PVar "at")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_explain: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "src")) (ELet false (PVar "index") (EApp (EVar "indexSource") (EVar "src")) (ELet false (PVar "tokens") (EApp (EVar "tokensOf") (EVar "src")) (EMatch (EApp (EApp (EApp (EApp (EVar "columnsAt") (EMethodRef "index")) (EVar "tokens")) (EVar "line")) (EVar "at")) (arm (PList) () (EBlock (DoLet false false (PTuple (PVar "text") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "missing") (EVar "file")) (EVar "line")) (EVar "at")) (EApp (EApp (EApp (EVar "tokensOnLine") (EMethodRef "index")) (EVar "tokens")) (EVar "line")))) (DoLet false false (PVar "checked") (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (DoLet false false (PTuple (PVar "errorLines") (PVar "errorFields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoExpr (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EVar "text") (EBinOp "++" (EVar "errorLines") (EVar "refusedLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EVar "fields") (EVar "errorFields")) (EVar "refusedFields")))))))) (arm (PVar "columns") () (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EVar "check") (EVar "prelude")) (EVar "file"))) (DoLet false false (PVar "answers") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "answerAt") (EVar "checked")) (EMethodRef "index")) (EVar "tokens")) (EVar "file")) (EVar "line"))) (EVar "columns"))) (DoExpr (EApp (EVar "Ok") (EMatch (ETuple (EVar "answers") (EVar "at")) (arm (PTuple (PList (PVar "answer")) PWild) () (EVar "answer")) (arm (PTuple PWild (PCon "ByColumn" PWild)) () (EApp (EApp (EApp (EVar "noneThere") (EVar "file")) (EVar "line")) (EVar "at"))) (arm (PTuple PWild (POr (PCon "BySymbol" (PVar "token")) (PCon "Nearest" (PVar "token") PWild))) () (EApp (EApp (EApp (EVar "several") (EVar "token")) (EVar "columns")) (EVar "answers")))))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka_explain: missing or invalid argument: requires 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig true "saysWhere" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysWhere" ((PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args"))) (arm (PTuple (PCon "None") (POr (PCon "None") (PCon "Some" (PLit (LString ""))))) () (EVar "False")) (arm PWild () (EVar "True"))))
(DData Private "At" () ((variant "ByColumn" (ConPos (TyCon "Int"))) (variant "BySymbol" (ConPos (TyCon "String"))) (variant "Nearest" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig false "atOf" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "At"))))
(DFunDef false "atOf" ((PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "intField") (ELit (LString "col"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (POr (PCon "None") (PCon "Some" (PLit (LString ""))))) () (EApp (EVar "Ok") (EApp (EVar "ByColumn") (EVar "col")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "token"))) ((GBool (EBinOp "/=" (EVar "token") (ELit (LString ""))))) (EApp (EVar "Ok") (EApp (EVar "BySymbol") (EVar "token")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "token"))) () (EApp (EVar "Ok") (EApp (EApp (EVar "Nearest") (EVar "token")) (EVar "col")))) (arm PWild () (EApp (EVar "Err") (ELit (LString "medaka_explain: provide exactly one of 'col' (integer) or 'symbol' (string)"))))))
(DData Private "Tok" () ((variant "Tok" (ConNamed (field "tkText" (TyCon "String")) (field "tkStart" (TyCon "Int")) (field "tkEnd" (TyCon "Int"))))) ())
(DTypeSig false "tokensOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "tokensOf" ((PVar "src")) (EBlock (DoLet false false (PTuple PWild (PVar "spans")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "start") (PVar "end"))) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "src"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "text")) (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "Tok" ((fa "tkText" (EVar "text")) (fa "tkStart" (EVar "start")) (fa "tkEnd" (EVar "end")))))))))) (EVar "spans")))))
(DTypeSig false "tokensOnLine" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "tokensOnLine" ((PVar "index") (PVar "tokens") (PVar "line")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "t")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EFieldAccess (EVar "t") "tkStart")) (arm (PCon "Some" (PTuple (PVar "l") (PVar "col"))) ((GBool (EBinOp "==" (EVar "l") (EVar "line")))) (EApp (EVar "Some") (ETuple (EVar "col") (EFieldAccess (EVar "t") "tkText")))) (arm PWild () (EVar "None"))))) (EVar "tokens")))
(DTypeSig false "columnsAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "columnsAt" ((PVar "index") PWild (PVar "line") (PCon "ByColumn" (PVar "col"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam (PWild) (EListLit (EVar "col")))) (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))))
(DFunDef false "columnsAt" ((PVar "index") (PVar "tokens") (PVar "line") (PCon "BySymbol" (PVar "token"))) (EApp (EApp (EApp (EApp (EVar "columnsOf") (EMethodRef "index")) (EVar "tokens")) (EVar "line")) (EVar "token")))
(DFunDef false "columnsAt" ((PVar "index") (PVar "tokens") (PVar "line") (PCon "Nearest" (PVar "token") (PVar "col"))) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EApp (EApp (EVar "columnsOf") (EMethodRef "index")) (EVar "tokens")) (EVar "line")) (EVar "token"))) (DoExpr (EMatch (EApp (EApp (EVar "sortOn") (ELam ((PVar "at")) (EApp (EMethodRef "abs") (EBinOp "-" (EVar "at") (EVar "col"))))) (EVar "named")) (arm (PCons (PVar "nearest") PWild) () (EListLit (EVar "nearest"))) (arm (PList) () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam (PWild) (EListLit (EVar "col")))) (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))))))))
(DTypeSig true "isTokenOnLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "isTokenOnLine" ((PVar "src") (PVar "line") (PVar "token")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EApp (EVar "columnsOf") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "tokensOf") (EVar "src"))) (EVar "line")) (EVar "token")))))
(DTypeSig false "columnsOf" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "columnsOf" ((PVar "index") (PVar "tokens") (PVar "line") (PVar "token")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "text"))) (EBinOp "==" (EVar "text") (EVar "token")))) (EApp (EApp (EApp (EVar "tokensOnLine") (EMethodRef "index")) (EVar "tokens")) (EVar "line")))))
(DTypeSig false "placeAt" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Place")))))))
(DFunDef false "placeAt" ((PVar "index") (PVar "tokens") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "utf16PositionToOffset") (EMethodRef "index")) (EVar "line")) (EVar "col"))) (ELam ((PVar "offset")) (ELet false (PVar "inside") (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "t") "tkStart") (EVar "offset")) (EBinOp "<" (EVar "offset") (EFieldAccess (EVar "t") "tkEnd"))))) (EVar "tokens")) (ELet false (PTuple (PVar "start") (PVar "text")) (EMatch (EApp (EApp (EMethodRef "orElse") (EVar "inside")) (EApp (EApp (EDictApp "find") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkEnd") (EVar "offset")))) (EVar "tokens"))) (arm (PCon "Some" (PVar "t")) () (ETuple (EFieldAccess (EVar "t") "tkStart") (EFieldAccess (EVar "t") "tkText"))) (arm (PCon "None") () (ETuple (EVar "offset") (ELit (LString ""))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sourceLine") (PVar "sourceCol")) () (EApp (EVar "Some") (ERecordCreate "Place" ((fa "plLine" (EVar "sourceLine")) (fa "plCol" (EVar "sourceCol")) (fa "plToken" (EVar "text"))))))))))))))
(DData Private "Checked" () ((variant "Checked" (ConNamed (field "ckObserved" (TyCon "Observation")) (field "ckFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "ckErrors" (TyApp (TyCon "List") (TyCon "Diag"))) (field "ckText" (TyCon "String")) (field "ckDeclared" (TyApp (TyCon "List") (TyCon "Declared"))) (field "ckOther" (TyApp (TyCon "List") (TyCon "Json"))) (field "ckRefused" (TyCon "Int"))))) ())
(DTypeSig false "check" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Checked")))))
(DFunDef false "check" ((PVar "prelude") (PVar "file")) (EBlock (DoLet false false (PVar "record") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "files") (ERecordUpdate (EVar "sourceCheckFiles") ((fa "cfTrace" (EApp (EVar "Some") (EApp (EVar "dispatchTrace") (EVar "record"))))))) (DoLet false false (PTuple (PVar "found") (PVar "rejected") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "prelude")) (EVar "file"))) (DoLet false false (PVar "entry") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "andThen") (EVar "drive")) (ELam ((PVar "d")) (EApp (EVar "last") (EFieldAccess (EVar "d") "cdMods")))))) (DoLet false false (PTuple (PVar "text") (PVar "errors") (PVar "others")) (EMatch (EVar "found") (arm (PCon "CjRendered" (PVar "rendered")) () (ETuple (ELit (LString "")) (EListLit) (EApp (EApp (EVar "renderedErrors") (EVar "file")) (EVar "rendered")))) (arm (PCon "CjParts" (PVar "key") (PVar "reported")) () (EBlock (DoLet false true (PVar "errorsOf") (ELam ((PVar "at")) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EFieldAccess (EVar "at") "diags")))) (DoLet false false (PTuple (PVar "own") (PVar "rest")) (EApp (EApp (EVar "partition") (ELam ((PVar "at")) (EBinOp "==" (EFieldAccess (EVar "at") "path") (EVar "key")))) (EVar "reported"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "at")) (EFieldAccess (EVar "at") "source"))) (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "own")))) (EApp (EApp (EDictApp "flatMap") (EVar "errorsOf")) (EVar "own")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "at")) (EApp (EApp (EMethodRef "map") (EApp (EVar "errorRow") (EApp (EVar "Some") (EFieldAccess (EVar "at") "path")))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EApp (EVar "errorsOf") (EVar "at")))))) (EVar "rest")))))))) (DoLet false false (PVar "refused") (EMatch (EVar "drive") (arm (PCon "Some" (PVar "judged")) ((GBool (EApp (EVar "not") (EVar "rejected")))) (EApp (EMethodRef "length") (EApp (EApp (EApp (EApp (EVar "entryTargetRefusal") (EVar "prelude")) (EVar "file")) (EFieldAccess (EVar "judged") "cdPaths")) (EVar "judged")))) (arm PWild () (ELit (LInt 0))))) (DoExpr (ERecordCreate "Checked" ((fa "ckObserved" (ERecordCreate "Observation" ((fa "obSites" (EApp (EApp (EMethodRef "andThen") (EVar "entry")) (EApp (EVar "sitesOf") (EUnOp "!" (EVar "record"))))) (fa "obErrors" (EIf (EVar "rejected") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EBinOp "+" (EApp (EMethodRef "length") (EVar "errors")) (EApp (EMethodRef "length") (EVar "others")))) (ELit (LInt 0))))))) (fa "ckFiles" (EBinOp "::" (ETuple (ELit (LString "core")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "prelude") "pnStdlibDir"))) (ELit (LString "/core.mdk")))) (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "id")) (EListLit (ETuple (EVar "id") (EVar "file"))))) (EVar "entry")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "d")) (EFieldAccess (EVar "d") "cdPaths"))) (EVar "drive"))))) (fa "ckErrors" (EVar "errors")) (fa "ckText" (EVar "text")) (fa "ckDeclared" (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EListLit) (EApp (EVar "declarationsOf") (EVar "text")))) (fa "ckOther" (EVar "others")) (fa "ckRefused" (EVar "refused")))))))
(DTypeSig false "sitesOf" (TyFun (TyApp (TyCon "List") (TyCon "ModuleDispatches")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite"))))))
(DFunDef false "sitesOf" ((PVar "record") (PVar "id")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "mdModule") (EVar "id")))) (EVar "record")) (arm (PList) () (EVar "None")) (arm (PVar "found") () (EApp (EVar "Some") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "mdSites"))) (EVar "found"))))))
(DTypeSig false "noneThere" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "noneThere" ((PVar "file") (PVar "line") (PVar "at")) (EBlock (DoLet false false (PTuple (PVar "text") (PVar "fields")) (EApp (EApp (EApp (EApp (EVar "missing") (EVar "file")) (EVar "line")) (EVar "at")) (EListLit))) (DoExpr (ETuple (EVar "text") (EApp (EVar "jObject") (EVar "fields"))))))
(DTypeSig false "missing" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "At") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))))
(DFunDef false "missing" ((PVar "file") (PVar "line") (PVar "at") (PVar "tokens")) (EBlock (DoLet false false (PVar "what") (EMatch (EVar "at") (arm (PCon "ByColumn" (PVar "col")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "position ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString "")))) (arm (POr (PCon "BySymbol" (PVar "token")) (PCon "Nearest" (PVar "token") PWild)) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "token `")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString "")))))) (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' has no "))) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString "")))) (DoLet false false (PVar "onLine") (EApp (EApp (EApp (EVar "joinedOr") (ELit (LString "none"))) (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "col") (PVar "text"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "` (col "))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))))) (EVar "tokens")))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ". Tokens on the line: "))) (EApp (EVar "$core.display") (EVar "onLine"))) (ELit (LString "."))) (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "no_such_position")))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "reason"))) (ETuple (ELit (LString "tokensOnLine")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "col") (PVar "text"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))))) (EVar "tokens")))))))))
(DTypeSig false "several" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "several" ((PVar "token") (PVar "columns") (PVar "answers")) (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString "` is on the line more than once."))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "col") (PTuple (PVar "text") PWild)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (EVar "columns")) (EVar "answers")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "token"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "col") (PTuple PWild (PVar "doc"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EVar "doc")))))) (EVar "columns")) (EVar "answers"))))))))
(DTypeSig false "answerAt" (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Json"))))))))))
(DFunDef false "answerAt" ((PVar "checked") (PVar "index") (PVar "tokens") (PVar "file") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EVar "placeAt") (EMethodRef "index")) (EVar "tokens")) (EVar "line")) (EVar "col")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "noneThere") (EVar "file")) (EVar "line")) (EApp (EVar "ByColumn") (EVar "col")))) (arm (PCon "Some" (PVar "place")) () (EMatch (EApp (EApp (EVar "explainAt") (EFieldAccess (EVar "checked") "ckObserved")) (EVar "place")) (arm (PCon "Dispatches" (PVar "here") (PVar "named")) () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EBinOp "++" (EVar "here") (EVar "named")))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "errorPart") (EVar "checked")) (EVar "place"))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EApp (EApp (EVar "headline") (EApp (EMethodRef "length") (EVar "here"))) (EApp (EMethodRef "length") (EVar "named"))) (EBinOp "++" (EApp (EVar "fst") (EVar "errors")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "findingLines") (EMethodRef "index")) (EVar "sources"))) (EBinOp "++" (EVar "here") (EVar "named")))))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "dispatches")))) (ETuple (ELit (LString "dispatches")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "findingJson") (EMethodRef "index")) (EVar "sources"))) (EVar "here"))))) (EApp (EApp (EVar "listField") (ELit (LString "unplaced"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "findingJson") (EMethodRef "index")) (EVar "sources"))) (EVar "named")))) (EApp (EVar "snd") (EVar "errors")))))))) (arm (PCon "NoDispatch") () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EApp (EVar "dispatchesOnLine") (EVar "checked")) (EMethodRef "index")) (EVar "line"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "no_dispatch"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no interface method, operator or literal is dispatched at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ", in a program without errors")))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "On this line: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "joinedOr") (ELit (LString "none"))) (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "others"))))) (ELit (LString "."))) (EVar "refusedLines"))) (EBinOp "::" (ETuple (ELit (LString "dispatchesOnLine")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "others")))) (EVar "refusedFields")))))) (arm (PCon "NotKnown" (PVar "beside") (PVar "count")) () (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EVar "beside"))) (DoLet false false (PTuple (PVar "refusedLines") (PVar "refusedFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoLet false false (PVar "shown") (EMatch (EVar "beside") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (ELit (LString "Those beside this position:")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "findingLines") (EMethodRef "index")) (EVar "sources"))) (EVar "beside")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_known"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no dispatch was recorded at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString " itself, but the compiler does not record the token of a method called for a notation (`x <- e`, `a[i]`, an interpolated string), and "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EDictApp "count")) (ELit (LString "use"))) (ELit (LString "uses"))))) (ELit (LString " of this module may belong to this one")))) (EBinOp "++" (EVar "shown") (EVar "refusedLines"))) (EBinOp "++" (EApp (EApp (EVar "listField") (ELit (LString "possible"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "findingJson") (EMethodRef "index")) (EVar "sources"))) (EVar "beside"))) (EVar "refusedFields")))))) (arm (PCon "ErrorsHide") () (EBlock (DoLet false false (PTuple (PVar "lines") (PVar "fields")) (EApp (EApp (EVar "errorPart") (EVar "checked")) (EVar "place"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "withheld"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no dispatch was recorded at ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ", and the program has errors, so one may be missing")))) (EVar "lines")) (EVar "fields"))))) (arm (PCon "NotObserved") () (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_observed"))) (ELit (LString "the check recorded nothing for this file, so nothing is known of its dispatches"))) (EListLit)) (EListLit)))))))
(DTypeSig false "tableMost" (TyCon "Int"))
(DFunDef false "tableMost" () (ELit (LInt 120)))
(DTypeSig false "dispatchTable" (TyFun (TyCon "String") (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Json")))))))))
(DFunDef false "dispatchTable" ((PVar "stdlibDir") (PVar "checked") (PVar "index") (PVar "file") (PVar "line")) (EMatch (EApp (EVar "explainAll") (EFieldAccess (EVar "checked") "ckObserved")) (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "withheld"))) (ELit (LString "the program has errors, so its dispatches are not known"))) (EApp (EApp (EMethodRef "map") (EVar "errorLine")) (EFieldAccess (EVar "checked") "ckErrors"))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "refusal") (ELit (LString "not_observed"))) (ELit (LString "the check recorded nothing for this file, so nothing is known of its dispatches"))) (EListLit)) (EListLit)))) (arm (PCon "Some" (PVar "all")) () (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EMethodRef "map") (ELam ((PAs "finding" (PCon "Finding" (PVar "site") PWild))) (ETuple (EApp (EApp (EVar "startOf") (EMethodRef "index")) (EFieldAccess (EVar "site") "dsPlace")) (EVar "finding")))) (EDictApp "all")))) (DoLet false false (PVar "wanted") (EMatch (EVar "line") (arm (PCon "Some" (PVar "at")) () (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PTuple (PVar "l") PWild) PWild)) (EBinOp "==" (EVar "l") (EVar "at")))) (EVar "placed"))) (arm (PCon "None") () (EVar "placed")))) (DoLet false true (PVar "isLibrary") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdlibDir"))) (ELit (LString "/"))))) (EApp (EApp (EVar "lookup") (EVar "m")) (EFieldAccess (EVar "checked") "ckFiles"))))) (DoLet false false (PTuple (PVar "library") (PVar "chosen")) (EMatch (EVar "line") (arm (PCon "Some" PWild) () (ETuple (EListLit) (EVar "wanted"))) (arm (PCon "None") () (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "finding"))) (EApp (EApp (EVar "libraryAlone") (EVar "isLibrary")) (EVar "finding")))) (EVar "wanted"))))) (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "take") (EVar "tableMost")) (EVar "chosen")))) (DoLet false false (PVar "sources") (EApp (EApp (EVar "sourcesFor") (EVar "checked")) (EVar "shown"))) (DoLet false false (PVar "scope") (EMatch (EVar "line") (arm (PCon "Some" (PVar "at")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "on line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "at") (ELit (LInt 1)))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "in ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "")))))) (DoLet false false (PVar "left") (EBinOp "-" (EApp (EMethodRef "length") (EVar "chosen")) (EApp (EMethodRef "length") (EVar "shown")))) (DoLet false false (PVar "notes") (EBinOp "++" (EIf (EApp (EMethodRef "isEmpty") (EVar "library")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Not listed: ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "library"))) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " that the library alone answers, as for a number literal or the `String` handed to `println`. Give a `line` to see those of the line."))))) (EIf (EBinOp ">" (EVar "left") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "left")))) (ELit (LString " more further down are not listed: give a `line`.")))) (EListLit)))) (DoLet false false (PTuple (PVar "errorLines") (PVar "errorFields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PTuple (PVar "refusalLines") (PVar "refusalFields")) (EApp (EVar "refusalNote") (EVar "checked"))) (DoLet false false (PVar "decided") (EIf (EApp (EMethodRef "isEmpty") (EVar "errorLines")) (ELit (LString ", as the typechecker decided them")) (ELit (LString "")))) (DoExpr (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "chosen"))) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "scope"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "decided"))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "errorLines") (EVar "refusalLines")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "findingLines") (EMethodRef "index")) (EVar "sources"))) (EVar "shown"))) (EVar "notes")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (ELit (LString "dispatches")))) (ETuple (ELit (LString "dispatches")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "findingJson") (EMethodRef "index")) (EVar "sources"))) (EVar "shown")))) (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "chosen"))))) (EIf (EApp (EMethodRef "isEmpty") (EVar "library")) (EListLit) (EListLit (ETuple (ELit (LString "libraryAlone")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "library"))))))) (EVar "errorFields")) (EVar "refusalFields")))))))))
(DTypeSig false "libraryAlone" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "libraryAlone" ((PVar "isLibrary") (PCon "Finding" PWild (PCon "Decided" (PVar "evidence")))) (EApp (EApp (EVar "byLibrary") (EVar "isLibrary")) (EVar "evidence")))
(DFunDef false "libraryAlone" (PWild PWild) (EVar "False"))
(DTypeSig false "byLibrary" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Evidence") (TyCon "Bool"))))
(DFunDef false "byLibrary" (PWild (PCon "BuiltIn" PWild)) (EVar "True"))
(DFunDef false "byLibrary" ((PVar "isLibrary") (PCon "FromInstance" (PVar "ins"))) (EBinOp "&&" (EApp (EVar "isLibrary") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implModule")) (EApp (EApp (EDictApp "all") (ELam ((PCon "Premise" PWild (PVar "evidence"))) (EMatch (EVar "evidence") (arm (PCon "NoEvidence" PWild) () (EVar "True")) (arm (PVar "other") () (EApp (EApp (EVar "byLibrary") (EVar "isLibrary")) (EVar "other")))))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers")))))
(DFunDef false "byLibrary" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "NoEvidence" PWild))) (EVar "False"))
(DTypeSig false "startOf" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "SitePlace") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "startOf" ((PVar "index") (PVar "place")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EVar "place"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "l")) (EVar "c"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset"))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1000000000)) (ELit (LInt 0)))) (EVar "found")))))
(DTypeSig false "refusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "refusal" ((PVar "answer") (PVar "reason") (PVar "lines") (PVar "fields")) (ETuple (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "answer"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString "."))) (EVar "lines"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "answer")) (EApp (EVar "JString") (EVar "answer"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "reason")))) (EVar "fields")))))
(DTypeSig false "headline" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "headline" ((PVar "here") (PVar "named")) (EBlock (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "named") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString ", but ")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString " of the same name whose position the compiler did not record"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EVar "here")) (ELit (LString "dispatch"))) (ELit (LString "dispatches"))))) (ELit (LString " here"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString "."))))))
(DTypeSig false "counted" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "counted" ((PLit (LInt 1)) (PVar "one") PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "1 ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString ""))))
(DFunDef false "counted" ((PVar "n") PWild (PVar "many")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "many"))) (ELit (LString ""))))
(DTypeSig false "joinedOr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "joinedOr" ((PVar "none") PWild (PList)) (EVar "none"))
(DFunDef false "joinedOr" (PWild (PVar "sep") (PVar "parts")) (EApp (EApp (EVar "join") (EVar "sep")) (EVar "parts")))
(DTypeSig false "listField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "listField" (PWild (PList)) (EListLit))
(DFunDef false "listField" ((PVar "name") (PVar "items")) (EListLit (ETuple (EVar "name") (EApp (EVar "jArray") (EVar "items")))))
(DTypeSig false "errorNote" (TyFun (TyCon "Checked") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "errorNote" ((PVar "checked")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (ELit (LString "the program has ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors")) (ELit (LString "error"))) (ELit (LString "errors"))))) (ELit (LString ", and an error can change what the compiler chose anywhere, so only the goals it could not answer are shown; medaka_check lists the errors")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Note: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ".")))) (EBinOp "++" (EListLit (ETuple (ELit (LString "errorCount")) (EApp (EVar "JInt") (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors"))) (ETuple (ELit (LString "withheldBecause")) (EApp (EVar "JString") (EVar "reason")))) (EApp (EApp (EVar "listField") (ELit (LString "firstErrors"))) (EApp (EApp (EVar "take") (EVar "firstErrorsShown")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "errorAt")) (EApp (EVar "placedErrors") (EVar "checked"))) (EFieldAccess (EVar "checked") "ckOther"))))))))))
(DTypeSig false "firstErrorsShown" (TyCon "Int"))
(DFunDef false "firstErrorsShown" () (ELit (LInt 3)))
(DTypeSig false "placedErrors" (TyFun (TyCon "Checked") (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "placedErrors" ((PVar "checked")) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EFieldAccess (EVar "checked") "ckErrors")))
(DTypeSig false "errorAt" (TyFun (TyCon "Diag") (TyCon "Json")))
(DFunDef false "errorAt" () (EApp (EVar "errorRow") (EVar "None")))
(DTypeSig false "errorRow" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "errorRow" ((PVar "file") (PCon "Diag" PWild PWild (PVar "message") (PVar "loc") PWild PWild PWild)) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "path")) (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path")))))) (EVar "file")) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild)) () (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))) (arm (PCon "None") () (EListLit)))) (EListLit (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EVar "shortMessage") (EVar "message"))))))))
(DTypeSig false "shortMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shortMessage" ((PVar "message")) (EIf (EBinOp ">" (EApp (EVar "stringLength") (EVar "message")) (EVar "longestMessage")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "longestMessage")) (EVar "message")))) (ELit (LString "..."))) (EVar "message")))
(DTypeSig false "renderedErrors" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "renderedErrors" ((PVar "asked") (PVar "rendered")) (EMatch (EApp (EVar "parse") (EVar "rendered")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (EVar "asArray")))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "file") (EMatch (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry")) (arm (PCon "Some" (PCon "JString" (PVar "path"))) ((GBool (EBinOp "/=" (EVar "path") (EVar "asked")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "renderedRow") (EVar "file"))) (EApp (EApp (EVar "listed") (ELit (LString "diagnostics"))) (EVar "entry"))))))) (EApp (EApp (EVar "listed") (ELit (LString "files"))) (EVar "doc"))))))))
(DTypeSig false "renderedRow" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "renderedRow" ((PVar "file") (PVar "d")) (EMatch (ETuple (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d")) (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d"))) (arm (PTuple (PCon "Some" (PCon "JInt" (PLit (LInt 1)))) (PCon "Some" (PCon "JString" (PVar "message")))) () (EBlock (DoLet false false (PVar "start") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))) (EApp (EVar "get") (ELit (LString "start"))))) (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EVar "start")) (EApp (EVar "get") (EVar "key")))) (EVar "asInt")))) (DoExpr (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "path")) (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path")))))) (EVar "file")) (EMatch (ETuple (EApp (EVar "number") (ELit (LString "line"))) (EApp (EVar "number") (ELit (LString "character")))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))))) (arm PWild () (EListLit)))) (EListLit (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EVar "shortMessage") (EVar "message"))))))))))) (arm PWild () (EVar "None"))))
(DTypeSig false "longestMessage" (TyCon "Int"))
(DFunDef false "longestMessage" () (ELit (LInt 200)))
(DTypeSig true "errorAtLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorAtLine" ((PVar "row")) (EBlock (DoLet false true (PVar "number") (ELam ((PVar "key")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "row"))) (EVar "asInt")))) (DoLet false false (PVar "message") (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EVar "text")) (arm PWild () (ELit (LString "?"))))) (DoLet false false (PVar "file") (EMatch (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "path"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EMatch (ETuple (EApp (EVar "number") (ELit (LString "line"))) (EApp (EVar "number") (ELit (LString "col")))) (arm (PTuple (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))))))
(DTypeSig false "refusalNote" (TyFun (TyCon "Checked") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "refusalNote" ((PVar "checked")) (EIf (EBinOp "==" (EFieldAccess (EVar "checked") "ckRefused") (ELit (LInt 0))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "reason") (EBinOp "++" (EBinOp "++" (ELit (LString "the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "counted") (EFieldAccess (EVar "checked") "ckRefused")) (ELit (LString "error"))) (ELit (LString "errors"))))) (ELit (LString " that medaka_check lists; what is given here is as the check decided it")))) (DoExpr (ETuple (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Note: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ".")))) (EListLit (ETuple (ELit (LString "targetRefusals")) (EApp (EVar "JInt") (EFieldAccess (EVar "checked") "ckRefused"))) (ETuple (ELit (LString "refusedBecause")) (EApp (EVar "JString") (EVar "reason")))))))))
(DTypeSig false "errorPart" (TyFun (TyCon "Checked") (TyFun (TyCon "Place") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "errorPart" ((PVar "checked") (PVar "place")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obErrors") (ELit (LInt 0))) (EApp (EVar "refusalNote") (EVar "checked")) (EBlock (DoLet false false (PTuple (PVar "note") (PVar "fields")) (EApp (EVar "errorNote") (EVar "checked"))) (DoLet false false (PVar "over") (EApp (EApp (EMethodRef "filter") (EApp (EVar "errorCovers") (EVar "place"))) (EApp (EVar "placedErrors") (EVar "checked")))) (DoLet false false (PVar "refused") (EApp (EApp (EVar "refusedDeclarations") (EVar "checked")) (EVar "place"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EVar "note") (EApp (EApp (EMethodRef "map") (EVar "errorLine")) (EVar "over"))) (EApp (EApp (EDictApp "flatMap") (EVar "refusedLines")) (EVar "refused"))) (EBinOp "++" (EBinOp "++" (EVar "fields") (EMatch (EVar "over") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "diags")) (EListLit (ETuple (ELit (LString "diagnostics")) (EVar "diags"))))) (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EApp (EApp (EApp (EVar "cjFileEntry") (ELit (LString ""))) (EFieldAccess (EVar "checked") "ckText")) (EVar "over"))))))) (EApp (EApp (EVar "listField") (ELit (LString "refusedDeclarations"))) (EVar "refused"))))))))
(DData Private "Declared" () ((variant "Declared" (ConNamed (field "dcName" (TyApp (TyCon "Option") (TyCon "String"))) (field "dcParts" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "dcSigned" (TyCon "Bool"))))) ())
(DTypeSig false "declaredAt" (TyFun (TyCon "Declared") (TyCon "Int")))
(DFunDef false "declaredAt" ((PVar "decl")) (EMatch (EFieldAccess (EVar "decl") "dcParts") (arm (PCons (PTuple (PVar "first") PWild) PWild) () (EVar "first")) (arm (PList) () (ELit (LInt 0)))))
(DTypeSig false "inDeclared" (TyFun (TyCon "Declared") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "inDeclared" ((PVar "decl") (PVar "line")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "first") (PVar "last"))) (EBinOp "&&" (EBinOp "<=" (EVar "first") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "last"))))) (EFieldAccess (EVar "decl") "dcParts")))
(DTypeSig false "declarationsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Declared"))))
(DFunDef false "declarationsOf" ((PVar "text")) (EMatch (EApp (EVar "parseWithPositionsOpt") (EVar "text")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "decls") (PVar "positions"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EMethodRef "map") (EVar "declaredBy")) (EApp (EApp (EVar "zip") (EVar "decls")) (EApp (EVar "positionsDecls") (EVar "positions"))))) (DoLet false false (PVar "whole") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "dcName") (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EApp (EVar "Map.insert") (EVar "name")) (EApp (EApp (EVar "joined") (EApp (EApp (EVar "Map.get") (EVar "name")) (EVar "acc"))) (EVar "row"))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "Map.empty")) (EVar "rows"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "dcName") (arm (PCon "None") () (EApp (EVar "Some") (EVar "row"))) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EVar "Map.get") (EVar "name")) (EVar "whole")) (arm (PCon "Some" (PVar "all")) ((GBool (EBinOp "==" (EApp (EVar "declaredAt") (EDictApp "all")) (EApp (EVar "declaredAt") (EVar "row"))))) (EApp (EVar "Some") (EDictApp "all"))) (arm PWild () (EVar "None"))))))) (EVar "rows")))))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "Option") (TyCon "Declared")) (TyFun (TyCon "Declared") (TyCon "Declared"))))
(DFunDef false "joined" ((PCon "None") (PVar "row")) (EVar "row"))
(DFunDef false "joined" ((PCon "Some" (PVar "before")) (PVar "row")) (ERecordUpdate (EVar "before") ((fa "dcParts" (EBinOp "++" (EFieldAccess (EVar "before") "dcParts") (EFieldAccess (EVar "row") "dcParts"))) (fa "dcSigned" (EBinOp "||" (EFieldAccess (EVar "before") "dcSigned") (EFieldAccess (EVar "row") "dcSigned"))))))
(DTypeSig false "declaredBy" (TyFun (TyTuple (TyCon "Decl") (TyCon "DeclPos")) (TyCon "Declared")))
(DFunDef false "declaredBy" ((PTuple (PVar "decl") (PVar "at"))) (EBlock (DoLet false false (PTuple (PVar "name") (PVar "signed")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTypeSig" PWild (PVar "bound") PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "bound")) (EVar "True"))) (arm (PCon "DFunDef" PWild (PVar "bound") PWild PWild PWild PWild) () (ETuple (EApp (EVar "Some") (EVar "bound")) (EVar "False"))) (arm PWild () (ETuple (EVar "None") (EVar "False"))))) (DoExpr (ERecordCreate "Declared" ((fa "dcName" (EVar "name")) (fa "dcParts" (EListLit (ETuple (EApp (EVar "declPosLine") (EVar "at")) (EApp (EVar "declPosEndLine") (EVar "at"))))) (fa "dcSigned" (EVar "signed")))))))
(DTypeSig false "refusedDeclarations" (TyFun (TyCon "Checked") (TyFun (TyCon "Place") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "refusedDeclarations" ((PVar "checked") (PVar "place")) (EBlock (DoLet false false (PVar "errors") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "errorCovers") (EVar "place")) (EVar "d"))))) (EApp (EVar "placedErrors") (EVar "checked")))) (DoLet false true (PVar "inside") (ELam ((PVar "decl")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)) PWild PWild PWild) () (EApp (EApp (EVar "inDeclared") (EVar "decl")) (EVar "line"))) (arm PWild () (EVar "False"))))) (EVar "errors")))) (DoLet false true (PVar "holds") (ELam ((PVar "decl")) (EApp (EApp (EVar "inDeclared") (EVar "decl")) (EFieldAccess (EVar "place") "plLine")))) (DoLet false true (PVar "names") (ELam ((PVar "decl")) (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "place") "plToken") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "decl") "dcName") (EApp (EVar "Some") (EFieldAccess (EVar "place") "plToken")))))) (DoLet false true (PVar "askedAs") (ELam ((PVar "decl")) (EIf (EApp (EVar "not") (EApp (EVar "names") (EVar "decl"))) (ELit (LString "enclosing")) (EIf (EBinOp "&&" (EApp (EVar "holds") (EVar "decl")) (EBinOp "==" (EFieldAccess (EVar "place") "plCol") (ELit (LInt 0)))) (ELit (LString "declaration")) (ELit (LString "name")))))) (DoLet false true (PVar "row") (ELam ((PVar "decl")) (EMatch (EApp (EVar "inside") (EVar "decl")) (arm (PList) () (EVar "None")) (arm (PVar "found") () (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "name")) (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name")))))) (EFieldAccess (EVar "decl") "dcName")) (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EApp (EVar "declaredAt") (EVar "decl")))) (ETuple (ELit (LString "signed")) (EApp (EVar "JBool") (EFieldAccess (EVar "decl") "dcSigned"))) (ETuple (ELit (LString "asked")) (EApp (EVar "JString") (EApp (EVar "askedAs") (EVar "decl")))) (ETuple (ELit (LString "errorCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "found")))) (ETuple (ELit (LString "errors")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "errorAt")) (EApp (EApp (EVar "take") (EVar "firstErrorsShown")) (EVar "found"))))))))))))) (DoLet false false (PTuple (PVar "named") (PVar "others")) (EApp (EApp (EVar "partition") (EVar "names")) (EFieldAccess (EVar "checked") "ckDeclared"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EVar "row")) (EBinOp "++" (EVar "named") (EApp (EApp (EMethodRef "filter") (EVar "holds")) (EVar "others")))))))
(DTypeSig true "refusedLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "refusedLines" ((PVar "row")) (EBlock (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "line"))) (EVar "row"))) (EVar "asInt")))) (DoLet false false (PVar "name") (EMatch (EApp (EApp (EVar "get") (ELit (LString "name"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PVar "text"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "`, declared at line "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration that starts at line ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "")))))) (DoLet false false (PVar "unchecked") (ELit (LString "the type given for it is not one the check accepted"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EVar "get") (ELit (LString "asked"))) (EVar "row")) (arm (PCon "Some" (PCon "JString" (PLit (LString "declaration")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", has an error of its own, so "))) (EApp (EVar "$core.display") (EVar "unchecked"))) (ELit (LString ":")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "name")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "A top-level ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", has an error of its own. Where this name is that one, "))) (EApp (EVar "$core.display") (EVar "unchecked"))) (ELit (LString ":")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "This place is in ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ", which has an error of its own:")))))) (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "errors"))) (EVar "row"))) (EVar "asArray")))) (DoLet false false (PVar "more") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "errorCount"))) (EVar "row"))) (EVar "asInt"))) (EApp (EMethodRef "length") (EVar "shown")))) (DoExpr (EBinOp "::" (EVar "lead") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "errorAtLine")) (EVar "shown")) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString " more")))) (EListLit)))))))
(DTypeSig false "errorCovers" (TyFun (TyCon "Place") (TyFun (TyCon "Diag") (TyCon "Bool"))))
(DFunDef false "errorCovers" ((PVar "place") (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild)) (EMatch (EVar "loc") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "errorLine" (TyFun (TyCon "Diag") (TyCon "String")))
(DFunDef false "errorLine" ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString ""))))
(DTypeSig false "spanOf" (TyFun (TyCon "SitePlace") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "spanOf" ((PCon "AtToken" (PVar "at"))) (EApp (EVar "Some") (EVar "at")))
(DFunDef false "spanOf" ((PCon "InNotation" (PVar "at"))) (EVar "at"))
(DFunDef false "spanOf" ((PCon "Unplaced")) (EVar "None"))
(DTypeSig false "dispatchesOnLine" (TyFun (TyCon "Checked") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))))
(DFunDef false "dispatchesOnLine" ((PVar "checked") (PVar "index") (PVar "line")) (EBlock (DoLet false false (PVar "starts") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "s") "dsPlace"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "l")) (EVar "c"))) (ELam ((PVar "offset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "at") (PVar "col")) () (EIf (EBinOp "==" (EVar "at") (EVar "line")) (EApp (EVar "Some") (ETuple (EVar "col") (EApp (EVar "atWord") (EFieldAccess (EVar "s") "dsPlace")) (EApp (EVar "useText") (EFieldAccess (EVar "s") "dsUse")))) (EVar "None")))))))))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EFieldAccess (EVar "checked") "ckObserved") "obSites")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "col") (PVar "at") (PVar "use"))) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "use"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ")"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "use")) (EApp (EVar "JString") (EVar "use"))) (ETuple (EVar "at") (EApp (EVar "JInt") (EVar "col")))))))) (EApp (EVar "sort") (EApp (EVar "unique") (EVar "starts")))))))
(DTypeSig false "atWord" (TyFun (TyCon "SitePlace") (TyCon "String")))
(DFunDef false "atWord" ((PCon "InNotation" PWild)) (ELit (LString "beside")))
(DFunDef false "atWord" ((POr (PCon "AtToken" PWild) (PCon "Unplaced"))) (ELit (LString "col")))
(DData Private "Sources" () ((variant "Sources" (ConNamed (field "scNames" (TyFun (TyCon "String") (TyCon "String"))) (field "scFiles" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "SourceIndex")))))))) ())
(DTypeSig false "sourcesFor" (TyFun (TyCon "Checked") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyEffect ("IO") None (TyCon "Sources")))))
(DFunDef false "sourcesFor" ((PVar "checked") (PVar "findings")) (EBlock (DoLet false false (PVar "modules") (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (EVar "findingModules")) (EVar "findings")))) (DoExpr (ERecordCreate "Sources" ((fa "scNames" (ELam ((PVar "id")) (EMatch (EApp (EApp (EVar "lookup") (EVar "id")) (EFieldAccess (EVar "checked") "ckFiles")) (arm (PCon "Some" (PVar "file")) ((GBool (EBinOp "==" (EVar "id") (ELit (LString "__user__"))))) (EApp (EVar "stem") (EVar "file"))) (arm PWild () (EVar "id"))))) (fa "scFiles" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "id")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "id")) (EFieldAccess (EVar "checked") "ckFiles"))) (ELam ((PVar "file")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOption") (EApp (EVar "readFile") (EVar "file")))) (ELam ((PVar "text")) (EApp (EVar "Some") (ETuple (EVar "id") (ETuple (EApp (EVar "uriOfPath") (EApp (EVar "mcpDocumentKey") (EVar "file"))) (EApp (EVar "indexSource") (EVar "text"))))))))))) (EVar "modules"))))))))
(DTypeSig false "okOption" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOption" ((PCon "Ok" (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "okOption" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "findingModules" (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "findingModules" ((PCon "Finding" PWild (PVar "verdict"))) (EMatch (EVar "verdict") (arm (PCon "Decided" (PVar "evidence")) () (EApp (EVar "evidenceModules") (EVar "evidence"))) (arm (PCon "NotDecided" (PVar "failures")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "Failure" PWild (PVar "why"))) (EApp (EVar "reasonModules") (EVar "why")))) (EVar "failures"))) (arm (PCon "Withheld") () (EListLit))))
(DTypeSig false "evidenceModules" (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "evidenceModules" ((PCon "FromInstance" (PVar "ins"))) (EBinOp "::" (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implModule") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "implModule"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EFieldAccess (EVar "ins") "insCandidates"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "Premise" PWild (PVar "evidence"))) (EApp (EVar "evidenceModules") (EVar "evidence")))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers"))))))
(DFunDef false "evidenceModules" ((PCon "NoEvidence" (PVar "why"))) (EApp (EVar "reasonModules") (EVar "why")))
(DFunDef false "evidenceModules" ((POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild))) (EListLit))
(DTypeSig false "reasonModules" (TyFun (TyCon "NoEvidenceReason") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reasonModules" ((PCon "AmbiguousInstances" (PVar "impls"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EFieldAccess (EVar "i") "implModule"))) (EVar "impls")))
(DFunDef false "reasonModules" (PWild) (EListLit))
(DTypeSig false "useText" (TyFun (TyCon "SiteUse") (TyCon "String")))
(DFunDef false "useText" ((PCon "MethodUse" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "method `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "useText" ((PCon "OperatorUse" (PVar "method"))) (EBinOp "++" (EBinOp "++" (ELit (LString "operator (method `")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "`)"))))
(DFunDef false "useText" ((PCon "ArithmeticUse")) (ELit (LString "arithmetic operator")))
(DFunDef false "useText" ((PCon "LiteralUse")) (ELit (LString "literal")))
(DFunDef false "useText" ((PCon "CallConstraint" (PVar "callee") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "constraint of the call to `")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString "`"))))
(DFunDef false "useText" ((PCon "MethodConstraint" (PVar "method") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "constraint of the method `")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "` itself"))))
(DTypeSig false "ownerText" (TyFun (TyCon "Sources") (TyFun (TyCon "Owner") (TyCon "String"))))
(DFunDef false "ownerText" (PWild (PCon "InModule")) (ELit (LString "module level")))
(DFunDef false "ownerText" (PWild (PCon "InBinding" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InLocal" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the local `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InImplMethod" (PVar "head") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "implKind") (EFieldAccess (EVar "head") "headSource")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "head") "headText"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InDefaultBody" (PVar "iface") (PVar "name"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the default body of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "interfaceName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))
(DFunDef false "ownerText" (PWild (PCon "InProp" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "prop \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))))
(DFunDef false "ownerText" (PWild (PCon "InTest" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "test \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))))
(DTypeSig false "implPlace" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "implPlace" ((PVar "sources") (PVar "facts")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "uri") (PVar "index"))) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "facts") "implSource") (arm (POr (PCon "WrittenImpl" (PVar "at")) (PCon "DerivedImpl" (PVar "at"))) () (EVar "at")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PAs "loc" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EIf (EBinOp "<" (ETuple (EVar "line") (EVar "col")) (ETuple (EVar "endLine") (EVar "endCol"))) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "loc")) (EVar "None"))))))) (DoExpr (ETuple (EVar "uri") (EVar "range")))))) (EApp (EApp (EVar "lookup") (EFieldAccess (EVar "facts") "implModule")) (EFieldAccess (EVar "sources") "scFiles"))))
(DTypeSig false "implKind" (TyFun (TyCon "ImplSource") (TyCon "String")))
(DFunDef false "implKind" ((PCon "WrittenImpl" PWild)) (ELit (LString "impl")))
(DFunDef false "implKind" ((PCon "DerivedImpl" PWild)) (ELit (LString "derived impl")))
(DTypeSig false "pathOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathOf" ((PVar "uri")) (EApp (EApp (EVar "optionOr") (EVar "uri")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "file://"))) (EVar "uri"))))
(DTypeSig false "implText" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyCon "String"))))
(DFunDef false "implText" ((PVar "sources") (PVar "facts")) (EBlock (DoLet false false (PVar "context") (EMatch (EFieldAccess (EVar "facts") "implRequires") (arm (PList) () (ELit (LString ""))) (arm (PVar "some") () (EBinOp "++" (EBinOp "++" (ELit (LString " requires ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "some")))) (ELit (LString "")))))) (DoLet false false (PVar "place") (EMatch (EApp (EApp (EVar "implPlace") (EVar "sources")) (EVar "facts")) (arm (PCon "Some" (PTuple (PVar "uri") (PCon "Some" (PVar "range")))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " at ")) (EApp (EVar "$core.display") (EApp (EVar "pathOf") (EVar "uri")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "startText") (EVar "range")))) (ELit (LString "")))) (arm (PCon "Some" (PTuple (PVar "uri") (PCon "None"))) () (EBinOp "++" (EBinOp "++" (ELit (LString " in ")) (EApp (EVar "$core.display") (EApp (EVar "pathOf") (EVar "uri")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "implKind") (EFieldAccess (EVar "facts") "implSource")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "facts") "implHead"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "context"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "sources") "scNames") (EFieldAccess (EVar "facts") "implModule")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString ""))))))
(DTypeSig false "startText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "startText" ((PVar "range")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "start"))) (ELam ((PVar "line")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "intField") (ELit (LString "character"))) (EVar "start"))) (ELam ((PVar "col")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "line") (ELit (LInt 1))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))))))))))
(DTypeSig false "rangeText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "rangeText" ((PVar "range")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "startText") (EVar "range")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "range"))) (ELam ((PVar "end")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "startText") (EVar "range")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "startText") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EVar "end"))))))) (ELit (LString ""))))))))
(DTypeSig false "evidenceText" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyCon "String"))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBlock (DoLet false false (PVar "chosen") (EApp (EApp (EVar "implText") (EVar "sources")) (EFieldAccess (EVar "ins") "insImpl"))) (DoExpr (EIf (EFieldAccess (EVar "ins") "insShown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", as above"))) (EMatch (EFieldAccess (EVar "ins") "insCandidates") (arm (PCon "None") () (EVar "chosen")) (arm (PCon "Some" (PList PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", the only impl whose head matches")))) (arm (PCon "Some" (PVar "several")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "i")) (EBinOp "/=" (EFieldAccess (EVar "i") "implId") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implId")))) (EVar "several"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "chosen"))) (ELit (LString ", the most specific of "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "several")))) (ELit (LString " whose heads match; the others: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "implText") (EVar "sources"))) (EVar "others"))))) (ELit (LString "")))))))))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "FromGiven" (PVar "given") (PVar "path"))) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "given") "givenOwner"))) (DoLet false false (PVar "how") (EIf (EFieldAccess (EVar "given") "givenDeclared") (ELit (LString "declared")) (ELit (LString "inferred")))) (DoLet false false (PVar "stated") (EMatch (EFieldAccess (EVar "given") "givenPosition") (arm (PCon "Some" (PVar "i")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "constraint ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "how"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the interface ")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " is written for")))))) (DoLet false false (PVar "through") (EMatch (EVar "path") (arm (PList) () (ELit (LString ""))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString ", through its superinterface ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", then "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "i") "interfaceName"))) (ELit (LString "`"))))) (EVar "path"))))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl is chosen here: `")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EFieldAccess (EVar "given") "givenPredicate")))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EVar "stated"))) (ELit (LString ", and whoever uses it supplies the impl"))) (EApp (EVar "$core.display") (EVar "through"))) (ELit (LString ""))))))
(DFunDef false "evidenceText" (PWild (PCon "BuiltIn" (PVar "head"))) (EBinOp "++" (EBinOp "++" (ELit (LString "built in on ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; no impl is called"))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "NoEvidence" (PCon "NotCarried"))) (EBinOp "++" (EBinOp "++" (ELit (LString "not needed here: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "NotCarried")))) (ELit (LString ""))))
(DFunDef false "evidenceText" ((PVar "sources") (PCon "NoEvidence" (PVar "why"))) (EBinOp "++" (EBinOp "++" (ELit (LString "not decided: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString ""))))
(DTypeSig false "reasonText" (TyFun (TyCon "Sources") (TyFun (TyCon "NoEvidenceReason") (TyCon "String"))))
(DFunDef false "reasonText" (PWild (PCon "NoInstance")) (ELit (LString "no impl whose head matches is in scope: this module, what it imports, directly or not, and the prelude were searched")))
(DFunDef false "reasonText" ((PVar "sources") (PCon "AmbiguousInstances" (PVar "impls"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "impls")))) (ELit (LString " impls match and none is the most specific: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "implText") (EVar "sources"))) (EVar "impls"))))) (ELit (LString ""))))
(DFunDef false "reasonText" (PWild (PCon "UndecidedInterface")) (ELit (LString "the compiler did not settle which interface this use belongs to")))
(DFunDef false "reasonText" (PWild (PCon "NoRoute")) (ELit (LString "the compiler recorded no answer for this goal, so this tool cannot say which impl runs")))
(DFunDef false "reasonText" (PWild (PCon "NotCarried")) (ELit (LString "this call reads nothing through it, so its dictionary leaves it out; that says nothing about whether it holds")))
(DFunDef false "reasonText" (PWild (PCon "Unexplained")) (ELit (LString "the compiler has an answer here that this tool cannot name; this does not mean there is no impl")))
(DTypeSig false "verdictText" (TyFun (TyCon "Sources") (TyFun (TyCon "Verdict") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "verdictText" ((PVar "sources") (PCon "Decided" (PVar "evidence"))) (EBinOp "::" (EApp (EApp (EVar "evidenceText") (EVar "sources")) (EVar "evidence")) (EApp (EApp (EVar "premiseLines") (EVar "sources")) (EVar "evidence"))))
(DFunDef false "verdictText" ((PVar "sources") (PCon "NotDecided" (PVar "failures"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Failure" (PVar "goal") (PVar "why"))) (EMatch (EVar "goal") (arm (PCon "Some" (PVar "g")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "g")))) (ELit (LString "` not decided: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "not decided: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (ELit (LString ""))))))) (EVar "failures")))
(DFunDef false "verdictText" (PWild (PCon "Withheld")) (EListLit (ELit (LString "withheld: what the compiler recorded here is not shown, because the program has errors"))))
(DTypeSig false "premiseLines" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "premiseLines" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBlock (DoLet false false (PVar "lines") (ELam ((PVar "label") (PCon "Premise" (PVar "goal") (PVar "evidence"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString " `"))) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "goal")))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "evidenceText") (EVar "sources")) (EVar "evidence")))) (ELit (LString ""))) (EApp (EApp (EVar "premiseLines") (EVar "sources")) (EVar "evidence"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "lines") (ELit (LString "its `requires`")))) (EFieldAccess (EVar "ins") "insRequires")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "lines") (ELit (LString "its superinterface")))) (EFieldAccess (EVar "ins") "insSupers")))))))
(DFunDef false "premiseLines" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild) (PCon "NoEvidence" PWild))) (EListLit))
(DTypeSig false "typesText" (TyFun (TyCon "Sources") (TyFun (TyCon "Goal") (TyCon "String"))))
(DFunDef false "typesText" ((PVar "sources") (PVar "goal")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "m"))) (EBinOp "/=" (EVar "m") (ELit (LString "core"))))) (EFieldAccess (EVar "goal") "goalTypes")) (arm (PList) () (ELit (LString ""))) (arm (PVar "types") () (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "m"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of module `"))) (EApp (EVar "$core.display") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m")))) (ELit (LString "`"))))) (EVar "types"))))) (ELit (LString ")"))))))
(DTypeSig false "findingLines" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Sources") (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "findingLines" ((PVar "index") (PVar "sources") (PCon "Finding" (PVar "site") (PVar "verdict"))) (EBlock (DoLet false false (PVar "range") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "site") "dsPlace"))) (EApp (EVar "locToLspRange") (EMethodRef "index")))) (DoLet false false (PVar "place") (EMatch (ETuple (EVar "range") (EFieldAccess (EVar "site") "dsPlace")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "InNotation" PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "(by ")) (EApp (EVar "$core.display") (EApp (EVar "rangeText") (EVar "at")))) (ELit (LString ")")))) (arm (PTuple (PCon "Some" (PVar "at")) PWild) () (EApp (EVar "rangeText") (EVar "at"))) (arm (PTuple (PCon "None") PWild) () (ELit (LString "(no position)"))))) (DoLet false false (PVar "goal") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "g")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", goal `")) (EApp (EVar "$core.display") (EApp (EVar "goalText") (EVar "g")))) (ELit (LString "`"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "typesText") (EVar "sources")) (EVar "g")))) (ELit (LString ""))))) (EApp (EApp (EVar "shownGoal") (EVar "site")) (EVar "verdict")))) (DoLet false false (PVar "body") (EMatch (ETuple (EVar "verdict") (EFieldAccess (EVar "site") "dsBody")) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "DefaultBody"))) () (EListLit (ELit (LString "  the impl does not define the method: the interface's default body runs")))) (arm PWild () (EListLit)))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "useText") (EFieldAccess (EVar "site") "dsUse")))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "site") "dsOwner")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "goal"))) (ELit (LString ""))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "line")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (EApp (EApp (EVar "verdictText") (EVar "sources")) (EVar "verdict"))) (EVar "body"))))))
(DTypeSig false "shownGoal" (TyFun (TyCon "DispatchSite") (TyFun (TyCon "Verdict") (TyApp (TyCon "Option") (TyCon "Goal")))))
(DFunDef false "shownGoal" (PWild (PCon "Withheld")) (EVar "None"))
(DFunDef false "shownGoal" ((PVar "site") (POr (PCon "Decided" PWild) (PCon "NotDecided" PWild))) (EFieldAccess (EVar "site") "dsGoal"))
(DTypeSig false "findingJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Sources") (TyFun (TyCon "Finding") (TyCon "Json")))))
(DFunDef false "findingJson" ((PVar "index") (PVar "sources") (PCon "Finding" (PVar "site") (PVar "verdict"))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "useFields") (EFieldAccess (EVar "site") "dsUse")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "range")) (EListLit (ETuple (EApp (EVar "rangeField") (EFieldAccess (EVar "site") "dsPlace")) (EVar "range"))))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "spanOf") (EFieldAccess (EVar "site") "dsPlace"))) (EApp (EVar "locToLspRange") (EMethodRef "index"))))) (EListLit (ETuple (ELit (LString "within")) (EApp (EVar "JString") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "site") "dsOwner")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "goalFields") (EVar "sources"))) (EApp (EApp (EVar "shownGoal") (EVar "site")) (EVar "verdict")))) (EApp (EApp (EVar "verdictFields") (EVar "sources")) (EVar "verdict"))) (EMatch (ETuple (EVar "verdict") (EFieldAccess (EVar "site") "dsBody")) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "DefaultBody"))) () (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (ELit (LString "interface_default")))))) (arm (PTuple (PCon "Decided" PWild) (PCon "Some" (PCon "SuppliedBody"))) () (EListLit (ETuple (ELit (LString "body")) (EApp (EVar "JString") (ELit (LString "impl")))))) (arm PWild () (EListLit))))))
(DTypeSig false "rangeField" (TyFun (TyCon "SitePlace") (TyCon "String")))
(DFunDef false "rangeField" ((PCon "InNotation" PWild)) (ELit (LString "beside")))
(DFunDef false "rangeField" ((POr (PCon "AtToken" PWild) (PCon "Unplaced"))) (ELit (LString "range")))
(DTypeSig false "useFields" (TyFun (TyCon "SiteUse") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "useFields" ((PVar "use")) (EBlock (DoLet false true (PVar "row") (ELam ((PVar "kind")) (ELam ((PVar "name")) (ELam ((PVar "slot")) (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "use")) (EApp (EVar "JString") (EVar "kind")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "n")))))) (EVar "name"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "i")) (EListLit (ETuple (ELit (LString "constraint")) (EApp (EVar "JInt") (EVar "i")))))) (EVar "slot"))))))) (DoExpr (EMatch (EVar "use") (arm (PCon "MethodUse" (PVar "name")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "method"))) (EApp (EVar "Some") (EVar "name"))) (EVar "None"))) (arm (PCon "OperatorUse" (PVar "method")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "operator"))) (EApp (EVar "Some") (EVar "method"))) (EVar "None"))) (arm (PCon "ArithmeticUse") () (EApp (EApp (EApp (EVar "row") (ELit (LString "arithmetic"))) (EVar "None")) (EVar "None"))) (arm (PCon "LiteralUse") () (EApp (EApp (EApp (EVar "row") (ELit (LString "literal"))) (EVar "None")) (EVar "None"))) (arm (PCon "CallConstraint" (PVar "callee") (PVar "slot")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "call_constraint"))) (EApp (EVar "Some") (EVar "callee"))) (EApp (EVar "Some") (EVar "slot")))) (arm (PCon "MethodConstraint" (PVar "method") (PVar "slot")) () (EApp (EApp (EApp (EVar "row") (ELit (LString "method_constraint"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EVar "Some") (EVar "slot"))))))))
(DTypeSig false "goalFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Goal") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "goalFields" ((PVar "sources") (PVar "goal")) (EBinOp "::" (ETuple (ELit (LString "goal")) (EApp (EVar "JString") (EApp (EVar "goalText") (EVar "goal")))) (EBinOp "::" (ETuple (ELit (LString "goalTypes")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "m"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m")))))))) (EFieldAccess (EVar "goal") "goalTypes")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "m")) (EListLit (ETuple (ELit (LString "interfaceModule")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EVar "m"))))))) (EFieldAccess (EFieldAccess (EVar "goal") "goalInterface") "interfaceModule")))))
(DTypeSig false "verdictFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Verdict") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "verdictFields" ((PVar "sources") (PCon "Decided" (PVar "evidence"))) (EApp (EApp (EVar "evidenceFields") (EVar "sources")) (EVar "evidence")))
(DFunDef false "verdictFields" ((PVar "sources") (PCon "NotDecided" (PVar "failures"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "not_decided")))) (ETuple (ELit (LString "unmet")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PCon "Failure" (PVar "goal") (PVar "why"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "goalFields") (EVar "sources"))) (EVar "goal")) (EApp (EApp (EVar "reasonFields") (EVar "sources")) (EVar "why")))))) (EVar "failures"))))))
(DFunDef false "verdictFields" (PWild (PCon "Withheld")) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "withheld"))))))
(DTypeSig false "evidenceFields" (TyFun (TyCon "Sources") (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "FromInstance" (PVar "ins"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "impl")))) (ETuple (ELit (LString "impl")) (EApp (EApp (EVar "implJson") (EVar "sources")) (EFieldAccess (EVar "ins") "insImpl")))) (EMatch (EFieldAccess (EVar "ins") "insCandidates") (arm (PCon "Some" (PAs "several" (PCons PWild (PCons PWild PWild)))) () (EListLit (ETuple (ELit (LString "mostSpecificOf")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "implJson") (EVar "sources"))) (EVar "several")))))) (arm PWild () (EListLit)))) (EIf (EFieldAccess (EVar "ins") "insShown") (EListLit (ETuple (ELit (LString "shownAbove")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))) (EApp (EApp (EVar "listField") (ELit (LString "requires"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "premiseJson") (EVar "sources"))) (EFieldAccess (EVar "ins") "insRequires")))) (EApp (EApp (EVar "listField") (ELit (LString "superinterfaces"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "premiseJson") (EVar "sources"))) (EFieldAccess (EVar "ins") "insSupers")))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "FromGiven" (PVar "given") (PVar "path"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "given")))) (ETuple (ELit (LString "given")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "goalFields") (EVar "sources")) (EFieldAccess (EVar "given") "givenPredicate")) (EListLit (ETuple (ELit (LString "of")) (EApp (EVar "JString") (EApp (EApp (EVar "ownerText") (EVar "sources")) (EFieldAccess (EVar "given") "givenOwner")))) (ETuple (ELit (LString "declared")) (EApp (EVar "JBool") (EFieldAccess (EVar "given") "givenDeclared"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "i")) (EListLit (ETuple (ELit (LString "constraint")) (EApp (EVar "JInt") (EVar "i")))))) (EFieldAccess (EVar "given") "givenPosition"))) (EApp (EApp (EVar "listField") (ELit (LString "through"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "JString") (EFieldAccess (EVar "i") "interfaceName")))) (EVar "path"))))))))
(DFunDef false "evidenceFields" (PWild (PCon "BuiltIn" (PVar "head"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (ELit (LString "builtin")))) (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "head")))))
(DFunDef false "evidenceFields" ((PVar "sources") (PCon "NoEvidence" (PVar "why"))) (EBlock (DoLet false false (PVar "status") (EIf (EBinOp "==" (EVar "why") (EVar "NotCarried")) (ELit (LString "not_carried")) (ELit (LString "not_decided")))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EVar "status"))) (EApp (EApp (EVar "reasonFields") (EVar "sources")) (EVar "why"))))))
(DTypeSig false "premiseJson" (TyFun (TyCon "Sources") (TyFun (TyCon "Premise") (TyCon "Json"))))
(DFunDef false "premiseJson" ((PVar "sources") (PCon "Premise" (PVar "goal") (PVar "evidence"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "goalFields") (EVar "sources")) (EVar "goal")) (EApp (EApp (EVar "evidenceFields") (EVar "sources")) (EVar "evidence")))))
(DTypeSig false "reasonFields" (TyFun (TyCon "Sources") (TyFun (TyCon "NoEvidenceReason") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "reasonFields" ((PVar "sources") (PVar "why")) (EBinOp "::" (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EApp (EVar "reasonText") (EVar "sources")) (EVar "why")))) (EMatch (EVar "why") (arm (PCon "AmbiguousInstances" (PVar "impls")) () (EApp (EApp (EVar "listField") (ELit (LString "candidates"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "implJson") (EVar "sources"))) (EVar "impls")))) (arm PWild () (EListLit)))))
(DTypeSig false "implJson" (TyFun (TyCon "Sources") (TyFun (TyCon "ImplFacts") (TyCon "Json"))))
(DFunDef false "implJson" ((PVar "sources") (PVar "facts")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "head")) (EApp (EVar "JString") (EFieldAccess (EVar "facts") "implHead"))) (ETuple (ELit (LString "module")) (EApp (EVar "JString") (EApp (EFieldAccess (EVar "sources") "scNames") (EFieldAccess (EVar "facts") "implModule"))))) (EApp (EApp (EVar "listField") (ELit (LString "requires"))) (EApp (EApp (EMethodRef "map") (EVar "JString")) (EFieldAccess (EVar "facts") "implRequires")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PTuple (PVar "uri") (PVar "range"))) (EBinOp "::" (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "r")) (EListLit (ETuple (ELit (LString "range")) (EVar "r"))))) (EVar "range"))))) (EApp (EApp (EVar "implPlace") (EVar "sources")) (EVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "implSource") (arm (PCon "DerivedImpl" PWild) () (EListLit (ETuple (ELit (LString "derived")) (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "WrittenImpl" PWild) () (EListLit))))))
