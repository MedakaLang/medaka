# META
source_lines=857
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_edits.mdk — the MCP tools that change sources: medaka_preview_edit
-- and medaka_rename.  Their schemas, the decoding of their arguments, and their answers.
--
-- A preview writes nothing.  A rename writes its edits once they are checked, unless it
-- is asked for a dry run.  An answer says what the edits do to the diagnostics of the
-- files that depend on them, and the edits themselves where they were not written, each
-- file's with the digest of the text it was computed from.  A project that changed while
-- the call ran gets a refusal, not an answer about sources that are gone.

import driver.diagnostics.{cjFileEntry, diagIsError}
import frontend.ast.{Loc(..)}
import json.{Json(..), asArray, asString, get, jArray, jObject}
import list.{groupBy, lookup, take}
import string.{join, startsWith, stripCR, toLower}
import support.path.{baseName, canonicalOrSelf, dirOf, hostTextAt}
import support.source_index.{SourceIndex, indexSource}
import tools.agent_rename.{Refusal(..), Rename(..), planRename}
import tools.agent_symbols.{
  Coverage(..), Session, Site(..), Snapshot, Symbol(..), Target(..), allSymbols,
  coverageOf, isCurrent, openSnapshot, pathInSnapshot, snapshotRoot, sourceText
}
import tools.change_check.{ChangeCheck(..), Toolchain(..), checkChange}
import tools.declaration_edits.{Action(..), declarationEdit}
import tools.diagnostic_delta.{
  Delta(..), Finding(..), Matching(..), Unclear(..)
}
import tools.field_uses.{FieldCheck(..)}
import tools.lsp_positions.{jRangeOfLoc, lspPositionToOffset}
import tools.mcp_navigation.{
  boolField, documentUri, intField, location, placeProperties, targetOfCall,
  textField
}
import tools.mcp_reply.{ReplyBody(..), ToolReply(..)}
import tools.mcp_schema.{objectSchema, property}
import tools.mcp_summary.{
  counted, editText, fileLines, items, locationText, severityCounts
}
import tools.source_edits.{EditError(..)}
import tools.text_edits.{
  FileEdit(..), TextEdit(..), editFile, movedLoc, renamedLocs, textDigest
}

-- ── schemas ──────────────────────────────────────────────────────────────────

defaultLimit : Int
defaultLimit = 5000

limitProperty : (String, Json)
limitProperty =
  property
    "limit"
    "integer"
    "Most files the checks of dependents may load, before and after each (default \{intToString defaultLimit}). What is left out is listed."

export
previewDescription : String
previewDescription =
  "What a change of one file would do to the diagnostics of that file and of the files that import it: new, gone, unchanged. Give `edits` of `file`, or an `action` on the declaration at a position or `handle`. Writes nothing: apply the returned edits yourself if the file still has their `digest`. `incomplete` lists what was not checked."

export
previewSchema : Json
previewSchema =
  objectSchema
    (placeProperties
      ++ [
        (
          "edits",
          jObject [
            ("type", JString "array"),
            (
              "items",
              objectSchema
                [
                  (
                    "range",
                    jObject [
                      ("type", JString "object"),
                      (
                        "description",
                        JString
                          "{start: {line, character}, end: {line, character}}, both from 0, UTF-16.",
                      ),
                    ],
                  ),
                  property "replacement" "string" "The new text.",
                  property "expected" "string" "The text now in the range.",
                ]
                ["range", "replacement"],
            ),
            (
              "description",
              JString
                "Changes of `file`, all against its present text. Each needs `expected`, unless `digest` is given.",
            ),
          ],
        ),
        property
          "digest"
          "string"
          "With `edits`: the SHA-256 of the file they were made for.",
        property
          "action"
          "string"
          "Instead of `edits`: \"replace\", \"insertAfter\" or \"remove\" a whole top-level declaration.",
        property "text" "string" "With 'action': the new source.",
        limitProperty,
      ])
    []

export
renameDescription : String
renameDescription =
  "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. The word in comments and strings stays, and is listed."

export
renameSchema : Json
renameSchema = objectSchema (placeProperties
  ++ [
    property "newName" "string" "The new name.",
    property "dryRun" "boolean" "Write nothing and return the edits instead.",
    limitProperty,
  ]) [
  "newName",
]

-- ── answers ──────────────────────────────────────────────────────────────────

argumentError : String -> ToolReply
argumentError message =
  ToolReply { body = PlainText message, isError = True, notices = [] }

-- A change that is not proposed, with the reason for programs and for people.
refused : String -> String -> List Json -> List (String, Json) -> ToolReply
refused code why places more =
  let doc =
    jObject
      (("refused", JBool True)
        :: ("code", JString code)
        :: ("reason", JString why)
        :: ("places", jArray places)
        :: more)
  let at = match places
    [] => []
    _ => ["At \{join ", " (map locationText places)}."]
  let found = match more
    [] => []
    _ => flatMap fileLines (flatMap (key => items key (jObject more)) ["new"])
  ToolReply {
    body = Worded (join "\n" ("REFUSED (\{code}): \{why}." :: at ++ found)) doc,
    isError = True,
    notices = [],
  }

filesChanged : ToolReply
filesChanged =
  refused
    "filesChanged"
    "a file of the project changed while this call ran, so its answer is about sources that are gone; call again"
    []
    []

-- One file's edits: the file, the digest of the text they are for, and `edits`.
export
fileEditJson : FileEdit -> Json
fileEditJson e =
  let index = indexSource e.feBefore
  jObject [
    ("file", JString e.fePath),
    ("digest", JString e.feDigest),
    ("edits", jArray (map (textEditJson index) e.feEdits)),
  ]

textEditJson : SourceIndex -> TextEdit -> Json
textEditJson index e = jObject [
  ("range", jRangeOfLoc index e.teAt),
  ("replacement", JString e.teNew),
]

export
fileEditLines : Json -> List String
fileEditLines file =
  let text key = optionOr "?" (andThen (get key file) asString)
  "\{text "file"} (sha256 \{text "digest"}):"
    :: map (e => "  \{editText e}") (items "edits" file)

-- ── the delta ────────────────────────────────────────────────────────────────

-- Findings as `{"file", "diagnostics"}` entries, ranges in the texts [textAt] gives.
export
findingFiles : (String -> String) -> List Finding -> Json
findingFiles textAt findings =
  findings
    |> groupBy (a b => a.fdFile == b.fdFile)
    |> filterMap (group => match group
      first :: _ =>
        let diags = map (f => f.fdDiag) group
        Some (cjFileEntry first.fdFile (textAt first.fdFile) diags)
      [] => None)
    |> jArray

-- The delta's members of an answer, and its lines.
data DeltaReport = DeltaReport {
  drFields : List (String, Json),
  drLines : List String,
}

mostKept : Int
mostKept = 50

mostNames : Int
mostNames = 50

mostNotLoaded : Int
mostNotLoaded = 10

-- What no part of `checked` or `incomplete` is about, said when an exported name changes.
notSearched : Snapshot -> String
notSearched snap =
  "An exported name changes. Only the project at \{snapshotRoot snap} was searched: not projects outside it that depend on it, and not directories whose name starts with `.`"

-- [isExported] says that a name other projects can import changes.  The diagnostics the
-- change leaves as they were are counted, and listed too when [listsKept].  [reachesAll]
-- says the edits are right in every file of the project whatever the checks read, as
-- those of a rename are: a dependent no check loaded is then named, and is no gap in
-- the answer.
deltaReport : Snapshot ->
  List FileEdit ->
  ChangeCheck ->
  Bool ->
  Bool ->
  Bool ->
  <IO> DeltaReport
deltaReport snap edits check isExported listsKept reachesAll =
  let textBefore path = optionOr "" (sourceText snap path)
  let textAfter path = match find (e => e.fePath == path) edits
    Some e => e.feAfter
    None => textBefore path
  let delta = check.ccDelta
  let kept = map snd delta.dlKept
  let added = findingFiles textAfter delta.dlNew
  let gone = findingFiles textBefore delta.dlGone
  let keptFiles = findingFiles textAfter (take mostKept kept)
  let unclear =
    map
      (u => (
        findingFiles textBefore u.ucBefore,
        findingFiles textAfter u.ucAfter,
      ))
      delta.dlUnclear
  let notLoaded = if reachesAll then check.ccUnchecked else []
  let missing =
    incompleteOf
      snap
      (if reachesAll then { check | ccUnchecked = [] } else check)
      (findingFiles textBefore check.ccUnknown)
  let checked = length check.ccChecked
  let profile = match check.ccProfile
    Some name => JString name
    None => JNull
  DeltaReport {
    drFields =
      [
          ("new", added),
          ("gone", gone),
          ("unchangedCount", JInt (length kept)),
          ("unchanged", keptFiles),
        ]
        ++ (if isEmpty unclear then
          []
        else
          [
            (
              "unclear",
              jArray
                (map ((b, a) => jObject [("before", b), ("after", a)]) unclear),
            ),
          ])
        ++ [
          (
            "checked",
            jObject
              ([
                  ("entries", names (take mostNames check.ccEntries)),
                  ("entryCount", JInt (length check.ccEntries)),
                  ("fileCount", JInt checked),
                  ("files", names (take mostNames check.ccChecked)),
                  ("profile", profile),
                  ("compiler", JString (buildFingerprint ())),
                ]
                ++ (if isExported then
                  [("notSearched", JString (notSearched snap))]
                else
                  [])
                ++ (if isEmpty notLoaded then
                  []
                else
                  [
                    (
                      "notLoaded",
                      jObject [
                        ("count", JInt (length notLoaded)),
                        ("files", names (take mostNames notLoaded)),
                      ],
                    ),
                  ])),
          ),
        ]
        ++ (if isEmpty (fst missing) then
          []
        else
          [("incomplete", jObject (fst missing))]),
    drLines =
      [
          deltaHeadline delta kept,
          "Checked before and after, with this compiler\{profileText check.ccProfile}: \{counted checked "file"} of the project, as loaded by \{loadedBy check.ccEntries}.",
        ]
        ++ (if isExported then ["\{notSearched snap}."] else [])
        ++ (match notLoaded
          [] => []
          paths =>
            let n = length paths
            let verb = if n == 1 then "depends" else "depend"
            let more =
              if n > mostNotLoaded then
                " and \{intToString (n - mostNotLoaded)} more"
              else
                ""
            [
              "That check did not load \{counted n "other file"} that \{verb} on the change. The rename reaches them too, and every name in them means what it meant; `medaka_check` with them as `paths` checks their types: \{join ", " (take mostNotLoaded paths)}\{more}",
            ])
        ++ map (reason => "INCOMPLETE: \{reason}") (snd missing)
        ++ section "New" added
        ++ section "Gone (ranges in the text before)" gone
        ++ flatMap
          ((b, a) =>
            section
                "The edited text had these, and has the like now; whether they are the same is not known. Before"
                b
              ++ section "After" a)
          unclear
        ++ (if listsKept then
          section
            (if length kept > mostKept then
              "Unchanged, the first \{intToString mostKept}"
            else
              "Unchanged")
            keptFiles
        else
          []),
  }

names : List String -> Json
names xs = jArray (map JString xs)

export
profileText : Option String -> String
profileText None = " and no target profile"
profileText (Some name) = " under the profile \{name}"

deltaHeadline : Delta -> List Finding -> String
deltaHeadline delta kept =
  let added = map (f => f.fdDiag) delta.dlNew
  let errors = count diagIsError added
  let possible =
    count (f => diagIsError f.fdDiag) (flatMap (u => u.ucAfter) delta.dlUnclear)
  let news = match (length added, errors)
    (0, _) if possible > 0 =>
      "\{counted possible "ERROR"} THAT MAY BE NEW, on the edited text"
    (0, _) => "No new diagnostics"
    (n, 0) => "\{counted n "new warning"}"
    (n, e) if n == e => "\{counted e "NEW ERROR"}"
    (n, e) => "\{counted e "NEW ERROR"}, \{counted (n - e) "new warning"}"
  let unclear = match length delta.dlUnclear
    0 => ""
    n if possible > 0 && not (isEmpty added) =>
      ", \{counted n "group"} unclear with \{counted possible "ERROR"} THAT MAY BE NEW"
    n => ", \{counted n "group"} unclear"
  "\{news}, \{length delta.dlGone} gone, \{length kept} unchanged\{unclear}."

section : String -> Json -> List String
-- The programs and tests the checks loaded, by name while they are few.
loadedBy : List String -> String
loadedBy entries =
  if length entries <= mostLoaders then
    join ", " entries
  else
    "\{intToString (length entries)} programs and tests"

mostLoaders : Int
mostLoaders = 4

section title files = match toList (optionOr [||] (asArray files))
  [] => []
  entries => "\{title}:" :: flatMap fileLines entries

-- What the checks did not cover: the members of `incomplete`, and a line for each.
incompleteOf : Snapshot ->
  ChangeCheck ->
  Json ->
  <IO> (List (String, Json), List String)
incompleteOf snap check unknown =
  let coverage = coverageOf snap
  let unknownFiles = toList (optionOr [||] (asArray unknown))
  let parts = [
    listed
      "uncheckedDependents"
      (match check.ccLeft
        0 =>
          "these files depend on the change and were NOT checked (the checks made did not read them)"
        left =>
          "these files depend on the change and were NOT checked (that takes \{counted left "more check"} of a program, before and after; a larger `limit` makes more)")
      check.ccUnchecked,
    listed
      "programsCheckedAsModules"
      "these programs were checked as modules only, so whether what their `main` gives can be shown was not judged (`medaka_check` with them as `paths` judges it)"
      check.ccAsModules,
    listed
      "typesNotCheckedAfter"
      "after the change the types of these files were not checked, since a name or an import in them or below them does not resolve"
      check.ccUntypedAfter,
    listed
      "typesNotCheckedBefore"
      "before the change the types of these files were not checked, so what is new in them may be old"
      check.ccUntypedBefore,
    listed
      "unparsedFiles"
      "these files do not parse, so whether they depend on the change is not known"
      coverage.cvUnparsed,
    listed
      "dependentProjects"
      "these projects depend on this one and were not checked"
      coverage.cvDependents,
  ]
  let whole =
    if coverage.cvWhole then
      []
    else
      [
        (
          ("fileLimitReached", JBool True),
          "the project has more files than one call reads",
        ),
      ]
  let lost =
    if isEmpty unknownFiles then
      []
    else
      [
        (
          ("notSeenAfter", unknown),
          "\{severityCounts (flatMap (items "diagnostics") unknownFiles)} from before cannot be said to be gone, since their files' types were not checked after",
        ),
      ]
  let reasons = flatMap identity parts ++ whole ++ lost
  (map fst reasons, map snd reasons)

listed : String -> String -> List String -> List ((String, Json), String)
listed _ _ [] = []
listed key why paths =
  let total = length paths
  let shown = take mostNames paths
  let more =
    if total > mostNames then
      " and \{intToString (total - mostNames)} more"
    else
      ""
  [
    (
      (key, jObject [("count", JInt total), ("files", names shown)]),
      "\{why}: \{join ", " shown}\{more}",
    ),
  ]

-- ── medaka_preview_edit ──────────────────────────────────────────────────────

export
previewReply : Session -> Toolchain -> Json -> <IO> ToolReply
previewReply session toolchain args =
  match requestedEdit session toolchain.tcStdlibDir args
    Err reply => reply
    Ok (snap, edit) => match preludeFile toolchain edit.fePath
      Some why => refused "prelude" why [] []
      None =>
        let matching = Matching {
          maMove = movesOf (e => toList << movedLoc e) [edit],
          maByMessage = True,
        }
        let check = checkChange toolchain snap (limitOf args) matching [edit]
        let report =
          deltaReport snap [edit] check (changesExport snap edit) True False
        if not (isCurrent toolchain.tcStdlibDir snap) then
          filesChanged
        else
          let file = fileEditJson edit
          let doc = jObject (("files", jArray [file]) :: report.drFields)
          let lines =
            report.drLines
              ++ ["Nothing was written. To make the change:"]
              ++ fileEditLines file
          ToolReply {
            body = Worded (join "\n" lines) doc,
            isError = False,
            notices = [],
          }

limitOf : Json -> Int
limitOf args = max 1 (optionOr defaultLimit (intField "limit" args))

movesOf : (FileEdit -> Loc -> List Loc) ->
  List FileEdit ->
  String ->
  Loc ->
  List Loc
movesOf moved edits =
  let moves = map (e => (e.fePath, moved e)) edits
  path loc => match lookup path moves
    Some move => move loc
    None => [loc]

-- Whether [edit] writes in the lines of a declaration other projects can import.  Text
-- put after a declaration is not in its lines.
changesExport : Snapshot -> FileEdit -> Bool
changesExport snap edit =
  let touches (first, last) e =
    let (Loc _ sl _ el ec) = e.teAt
    let isAfter = e.teFrom == e.teTo && startsWith "\n" (stripCR e.teNew)
    let end = if ec == 0 && el > sl then el - 1 else el
    not isAfter && sl <= last && first <= end
  let isTouched s =
    let (Site path _) = s.sySite
    s.syPublic
      && path == edit.fePath
      && any (row => any (touches row) edit.feEdits) s.syRows
  any isTouched (allSymbols snap)

requestedEdit : Session ->
  String ->
  Json ->
  <IO> Result ToolReply (Snapshot, FileEdit)
requestedEdit session stdlibDir args = match (
  andThen (get "edits" args) asArray,
  textField "action" args,
)
  (Some _, Some _) =>
    Err
      (argumentError "medaka_preview_edit: give 'edits' or 'action', not both")
  (Some edits, None) => rangeEdit session stdlibDir args (toList edits)
  (None, Some name) => do
    action <- mapErr argumentError (actionOf name args)
    (snap, target) <- mapErr
      argumentError
      (targetOfCall "medaka_preview_edit" session stdlibDir args)
    match target
      OfLocal _ name =>
        Err
          (argumentError
            "medaka_preview_edit: `\{name}` is a local; edit it by range")
      OfSymbol s =>
        let text = optionOr "" (textField "text" args)
        map
          (edit => (snap, edit))
          (mapErr
            (why => argumentError "medaka_preview_edit: \{why}")
            (declarationEdit snap s action text))
  (None, None) =>
    Err
      (argumentError
        "medaka_preview_edit: missing argument — give 'file' with 'edits', or an 'action' with a 'handle' or a position")

actionOf : String -> Json -> Result String Action
actionOf name args = match (name, textField "text" args)
  ("remove", _) => Ok Remove
  ("replace", Some _) => Ok Replace
  ("insertAfter", Some _) => Ok InsertAfter
  ("replace" | "insertAfter", None) =>
    Err "medaka_preview_edit: '\{name}' needs 'text'"
  _ =>
    Err
      "medaka_preview_edit: 'action' is \"replace\", \"insertAfter\" or \"remove\", not '\{name}'"

rangeEdit : Session ->
  String ->
  Json ->
  List Json ->
  <IO> Result ToolReply (Snapshot, FileEdit)
rangeEdit session stdlibDir args edits = match textField "file" args
  None => Err (argumentError "medaka_preview_edit: 'edits' needs 'file'")
  Some file => match readFile file
    Err e =>
      Err
        (argumentError
          "medaka_preview_edit: cannot read file '\{file}': \{hostTextAt file e}")
    Ok _ =>
      let snap = openSnapshot session stdlibDir file
      match pathInSnapshot snap file
        None =>
          Err
            (argumentError
              "medaka_preview_edit: '\{file}' is not a .mdk file of the project it is in")
        Some path =>
          let source = optionOr "" (sourceText snap path)
          let index = indexSource source
          let known = map toLower (textField "digest" args)
          if isEmpty edits then
            Err (argumentError "medaka_preview_edit: 'edits' is empty")
          else if known /= None && known /= Some (textDigest source) then
            Err
              (refused
                "staleDigest"
                "'\{file}' is not the text with this digest any more; read it again"
                []
                [("digest", JString (textDigest source))])
          else do
            parts <- resultsOf (editPart file index source (isSome known)) edits
            edit <- mapErr (editFault file) (editFile path source parts)
            Ok (snap, edit)

resultsOf : (a -> Result e b) -> List a -> Result e (List b)
resultsOf _ [] = Ok []
resultsOf f (x :: xs) = do
  y <- f x
  ys <- resultsOf f xs
  Ok (y :: ys)

-- One `{range, replacement, expected}` as offsets.
editPart : String ->
  SourceIndex ->
  String ->
  Bool ->
  Json ->
  Result ToolReply (Int, Int, String)
editPart file index source hasDigest edit =
  let at end = do
    range <- get "range" edit
    position <- get end range
    lspPositionToOffset index position
  match (
    at "start",
    at "end",
    andThen (get "replacement" edit) asString,
    andThen (get "expected" edit) asString,
  )
    (Some from, Some to, Some new, expected) if from <= to =>
      let present = stringSlice from to source
      match expected
        Some text if text /= present =>
          Err
            (refused
              "unexpectedText"
              "'\{file}' does not hold the `expected` text in this range; it holds `\{present}`"
              []
              [])
        None if not hasDigest =>
          Err
            (argumentError
              "medaka_preview_edit: an edit needs `expected`, the text now in its range, or the call the file's `digest`")
        _ => Ok (from, to, new)
    _ =>
      Err
        (argumentError
          "medaka_preview_edit: an edit is {range: {start, end}, replacement, expected}, with a range inside '\{file}'")

editFault : String -> EditError -> ToolReply
editFault file OverlappingEdits =
  argumentError "medaka_preview_edit: two edits of '\{file}' overlap"
editFault file _ =
  argumentError "medaka_preview_edit: an edit is outside '\{file}'"

-- Every check reads the prelude as this compiler's own, so a change of it has no before
-- and after here.
preludeFile : Toolchain -> String -> <IO> Option String
preludeFile toolchain path =
  let here =
    canonicalOrSelf (dirOf path) == canonicalOrSelf toolchain.tcStdlibDir
  if here && any (== baseName path) ["core.mdk", "runtime.mdk"] then
    Some
      "'\{path}' is the prelude every file reads, and a change of it cannot be previewed"
  else
    None

-- ── medaka_rename ────────────────────────────────────────────────────────────

export
renameReply : Session -> Toolchain -> Json -> <IO> ToolReply
renameReply session toolchain args =
  let stdlibDir = toolchain.tcStdlibDir
  match (
    textField "newName" args,
    targetOfCall "medaka_rename" session stdlibDir args,
  )
    (None, _) =>
      argumentError "medaka_rename: missing argument — give 'newName'"
    (_, Err why) => argumentError why
    (Some new, Ok (snap, target)) =>
      let check = renameCheck toolchain snap (limitOf args) (Ref None)
      match planRename (fieldCheck << check) stdlibDir snap target new
        Err r =>
          refused
            r.rfCode
            r.rfWhy
            (map (location snap documentUri) r.rfPlaces)
            []
        Ok plan =>
          renamed
            toolchain.tcStdlibDir
            snap
            (boolField "dryRun" False args)
            plan
            (check plan.rnEdits)

-- The check of a rename's edits.  A rename of a field asks for the check of several
-- sets of edits, and the answer needs that of the last, which [last] keeps.
renameCheck : Toolchain ->
  Snapshot ->
  Int ->
  Ref (Option (List (String, String), ChangeCheck)) ->
  List FileEdit ->
  <IO> ChangeCheck
renameCheck toolchain snap limit last edits =
  let texts = map (e => (e.fePath, e.feAfter)) edits
  match !last
    Some (held, check) if held == texts => check
    _ =>
      let check =
        checkChange
          toolchain
          snap
          limit
          Matching { maMove = movesOf renamedLocs edits, maByMessage = False }
          edits
      last := Some (texts, check)
      check

errorsAmong : List Finding -> List Finding
errorsAmong = filter (f => diagIsError f.fdDiag)

-- What a check says to the question of which uses read a renamed field.  Its errors
-- tell only when they are all the rename's.  A file whose names do not resolve has no
-- types checked, which is one round's state while the check has errors, and a file
-- that went unread when it has none.
fieldCheck : ChangeCheck -> FieldCheck
fieldCheck check =
  let delta = check.ccDelta
  let before =
    errorsAmong
      (map fst delta.dlKept
        ++ delta.dlGone
        ++ check.ccUnknown
        ++ flatMap (u => u.ucBefore) delta.dlUnclear)
  let errors =
    errorsAmong (delta.dlNew ++ flatMap (u => u.ucAfter) delta.dlUnclear)
  let untyped =
    if isEmpty errors then check.ccUntypedBefore ++ check.ccUntypedAfter else []
  let whyNot =
    if isEmpty before then
      None
    else
      Some
        "the project has \{counted (length before) "error"} now, so the errors of a check would not tell: correct them and call again"
  FieldCheck {
    fcErrors = errors,
    fcWhyNot = whyNot,
    fcUnread = check.ccUnchecked ++ untyped,
  }

-- Writes each file's new text.  The files a failure names are as they were, and the
-- others are renamed, which is said, since a project half renamed does not check.
written : List FileEdit -> <IO> List (String, String)
written edits =
  filterMap
    (e => match writeFile e.fePath e.feAfter
      Ok _ => None
      Err why => Some (e.fePath, hostTextAt e.fePath why))
    edits

renamed : String -> Snapshot -> Bool -> Rename -> ChangeCheck -> <IO> ToolReply
renamed stdlibDir snap dryRun plan check =
  let edits = plan.rnEdits
  let errors =
    errorsAmong
      (check.ccDelta.dlNew ++ flatMap (u => u.ucAfter) check.ccDelta.dlUnclear)
  if not (isCurrent stdlibDir snap) then
    filesChanged
  else if not (isEmpty errors) then
    let textAfter path = match find (e => e.fePath == path) edits
      Some e => e.feAfter
      None => optionOr "" (sourceText snap path)
    refused
      "newErrors"
      "the renamed project would have \{counted (length errors) "new error"} (ranges in the renamed text)"
      []
      [("new", findingFiles textAfter errors)]
  else
    -- A rename with a use that only a check can place, in a file no check read, is
    -- refused (`tools.agent_rename`), so the index decides every edit in such a file.
    let report = deltaReport snap edits check plan.rnExported dryRun True
    let files = map fileEditJson edits
    let mentions = map (location snap documentUri) plan.rnMentions
    let failures = if dryRun then [] else written edits
    let doc =
      jObject
        (("renamed", JString plan.rnNames)
          :: ("newName", JString plan.rnNew)
          :: ("written", JBool (not dryRun && isEmpty failures))
          :: ("files", jArray files)
          :: ("keptUses", JInt (length plan.rnKept))
          :: ("mentionCount", JInt (length mentions))
          :: ("mentions", jArray (take mostNames mentions))
          :: report.drFields)
    let total = sum (map (e => length e.feEdits) edits)
    let said = match mentions
      [] => []
      _ =>
        "`\{plan.rnOld}` stays as it is in \{counted (length mentions) "comment or string place"} (a doctest among them would fail):"
          :: map (m => "  \{mentionText m}") (take mostNames mentions)
    let kept = match plan.rnKept
      [] => []
      uses => [
        "\{counted (length uses) "other use"} of a field `\{plan.rnOld}` read another record or a `Ref`, as the check of each found, and keep the name.",
      ]
    let size = "\{counted total "edit"} in \{counted (length edits) "file"}"
    let subject = "\{plan.rnNames} to `\{plan.rnNew}`"
    let lines = match failures
      _ if dryRun =>
        "Would rename \{subject}: \{size}. Every use still means what it meant."
          :: report.drLines
            ++ kept
            ++ said
            ++ [
              "Nothing was written (`dryRun`). To make the change, apply all of:",
            ]
            ++ flatMap fileEditLines files
      [] =>
        "Renamed \{subject}: \{size}, written. Every use still means what it meant."
          :: report.drLines
            ++ kept
            ++ said
            ++ ("Files written:" :: map editedLine edits)
      _ =>
        "RENAMED IN PART: \{subject}. \{counted (length failures) "file"} of \{intToString (length edits)} could not be written and are as they were; the others are renamed, so the project does not check until these are done:"
          :: map ((path, why) => "  \{path}: \{why}") failures
            ++ ["The edits of every file:"]
            ++ flatMap fileEditLines files
    ToolReply {
      body = Worded (join "\n" lines) doc,
      isError = not (isEmpty failures),
      notices = [],
    }

-- A mention with the line it is on.
mentionText : Json -> String
mentionText place = match andThen (get "text" place) asString
  Some text => "\{locationText place}  \{text}"
  None => locationText place

editedLine : FileEdit -> String
editedLine e = "  \{e.fePath} (\{intToString (length e.feEdits)})"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "cjFileEntry" false) (mem "diagIsError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "lookup" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "stripCR" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "Refusal" true) (mem "Rename" true) (mem "planRename" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "Target" true) (mem "allSymbols" false) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "Toolchain" true) (mem "checkChange" false))))
(DUse false (UseGroup ("tools" "declaration_edits") ((mem "Action" true) (mem "declarationEdit" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Matching" true) (mem "Unclear" true))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false) (mem "documentUri" false) (mem "intField" false) (mem "location" false) (mem "placeProperties" false) (mem "targetOfCall" false) (mem "textField" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "editText" false) (mem "fileLines" false) (mem "items" false) (mem "locationText" false) (mem "severityCounts" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "EditError" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "editFile" false) (mem "movedLoc" false) (mem "renamedLocs" false) (mem "textDigest" false))))
(DTypeSig false "defaultLimit" (TyCon "Int"))
(DFunDef false "defaultLimit" () (ELit (LInt 5000)))
(DTypeSig false "limitProperty" (TyTuple (TyCon "String") (TyCon "Json")))
(DFunDef false "limitProperty" () (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most files the checks of dependents may load, before and after each (default ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "defaultLimit")))) (ELit (LString "). What is left out is listed.")))))
(DTypeSig true "previewDescription" (TyCon "String"))
(DFunDef false "previewDescription" () (ELit (LString "What a change of one file would do to the diagnostics of that file and of the files that import it: new, gone, unchanged. Give `edits` of `file`, or an `action` on the declaration at a position or `handle`. Writes nothing: apply the returned edits yourself if the file still has their `digest`. `incomplete` lists what was not checked.")))
(DTypeSig true "previewSchema" (TyCon "Json"))
(DFunDef false "previewSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (ETuple (ELit (LString "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EApp (EVar "objectSchema") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "{start: {line, character}, end: {line, character}}, both from 0, UTF-16."))))))) (EApp (EApp (EApp (EVar "property") (ELit (LString "replacement"))) (ELit (LString "string"))) (ELit (LString "The new text."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "expected"))) (ELit (LString "string"))) (ELit (LString "The text now in the range."))))) (EListLit (ELit (LString "range")) (ELit (LString "replacement"))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Changes of `file`, all against its present text. Each needs `expected`, unless `digest` is given."))))))) (EApp (EApp (EApp (EVar "property") (ELit (LString "digest"))) (ELit (LString "string"))) (ELit (LString "With `edits`: the SHA-256 of the file they were made for."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "action"))) (ELit (LString "string"))) (ELit (LString "Instead of `edits`: \"replace\", \"insertAfter\" or \"remove\" a whole top-level declaration."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "text"))) (ELit (LString "string"))) (ELit (LString "With 'action': the new source."))) (EVar "limitProperty")))) (EListLit)))
(DTypeSig true "renameDescription" (TyCon "String"))
(DFunDef false "renameDescription" () (ELit (LString "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. The word in comments and strings stays, and is listed.")))
(DTypeSig true "renameSchema" (TyCon "Json"))
(DFunDef false "renameSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "newName"))) (ELit (LString "string"))) (ELit (LString "The new name."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "dryRun"))) (ELit (LString "boolean"))) (ELit (LString "Write nothing and return the edits instead."))) (EVar "limitProperty")))) (EListLit (ELit (LString "newName")))))
(DTypeSig false "argumentError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "argumentError" ((PVar "message")) (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "PlainText") (EVar "message"))) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "refused" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "ToolReply"))))))
(DFunDef false "refused" ((PVar "code") (PVar "why") (PVar "places") (PVar "more")) (EBlock (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "refused")) (EApp (EVar "JBool") (EVar "True"))) (EBinOp "::" (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EVar "code"))) (EBinOp "::" (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "why"))) (EBinOp "::" (ETuple (ELit (LString "places")) (EApp (EVar "jArray") (EVar "places"))) (EVar "more"))))))) (DoLet false false (PVar "at") (EMatch (EVar "places") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "locationText")) (EVar "places"))))) (ELit (LString "."))))))) (DoLet false false (PVar "found") (EMatch (EVar "more") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "items") (EVar "key")) (EApp (EVar "jObject") (EVar "more"))))) (EListLit (ELit (LString "new")))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "REFUSED (")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "."))) (EBinOp "++" (EVar "at") (EVar "found"))))) (EVar "doc"))) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))))
(DTypeSig false "filesChanged" (TyCon "ToolReply"))
(DFunDef false "filesChanged" () (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "filesChanged"))) (ELit (LString "a file of the project changed while this call ran, so its answer is about sources that are gone; call again"))) (EListLit)) (EListLit)))
(DTypeSig true "fileEditJson" (TyFun (TyCon "FileEdit") (TyCon "Json")))
(DFunDef false "fileEditJson" ((PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "e") "feBefore"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "fePath"))) (ETuple (ELit (LString "digest")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "feDigest"))) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EVar "textEditJson") (EVar "index"))) (EFieldAccess (EVar "e") "feEdits")))))))))
(DTypeSig false "textEditJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "TextEdit") (TyCon "Json"))))
(DFunDef false "textEditJson" ((PVar "index") (PVar "e")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EVar "index")) (EFieldAccess (EVar "e") "teAt"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "teNew"))))))
(DTypeSig true "fileEditLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileEditLines" ((PVar "file")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "file"))) (EVar "asString"))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "file"))))) (ELit (LString " (sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "digest"))))) (ELit (LString "):"))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "editText") (EVar "e")))) (ELit (LString ""))))) (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "file")))))))
(DTypeSig true "findingFiles" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Json"))))
(DFunDef false "findingFiles" ((PVar "textAt") (PVar "findings")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "findings") (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "fdFile") (EFieldAccess (EVar "b") "fdFile"))))) (EApp (EVar "filterMap") (ELam ((PVar "group")) (EMatch (EVar "group") (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdDiag"))) (EVar "group"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "cjFileEntry") (EFieldAccess (EVar "first") "fdFile")) (EApp (EVar "textAt") (EFieldAccess (EVar "first") "fdFile"))) (EVar "diags")))))) (arm (PList) () (EVar "None")))))) (EVar "jArray")))
(DData Private "DeltaReport" () ((variant "DeltaReport" (ConNamed (field "drFields" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "drLines" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostKept" (TyCon "Int"))
(DFunDef false "mostKept" () (ELit (LInt 50)))
(DTypeSig false "mostNames" (TyCon "Int"))
(DFunDef false "mostNames" () (ELit (LInt 50)))
(DTypeSig false "mostNotLoaded" (TyCon "Int"))
(DFunDef false "mostNotLoaded" () (ELit (LInt 10)))
(DTypeSig false "notSearched" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "notSearched" ((PVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "An exported name changes. Only the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " was searched: not projects outside it that depend on it, and not directories whose name starts with `.`"))))
(DTypeSig false "deltaReport" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "DeltaReport")))))))))
(DFunDef false "deltaReport" ((PVar "snap") (PVar "edits") (PVar "check") (PVar "isExported") (PVar "listsKept") (PVar "reachesAll")) (EBlock (DoLet false true (PVar "textBefore") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EVar "textBefore") (EVar "path")))))) (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "delta") "dlKept"))) (DoLet false false (PVar "added") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "delta") "dlGone"))) (DoLet false false (PVar "keptFiles") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EApp (EApp (EVar "take") (EVar "mostKept")) (EVar "kept")))) (DoLet false false (PVar "unclear") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ETuple (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "u") "ucBefore")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "u") "ucAfter"))))) (EFieldAccess (EVar "delta") "dlUnclear"))) (DoLet false false (PVar "notLoaded") (EIf (EVar "reachesAll") (EFieldAccess (EVar "check") "ccUnchecked") (EListLit))) (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "incompleteOf") (EVar "snap")) (EIf (EVar "reachesAll") (ERecordUpdate (EVar "check") ((fa "ccUnchecked" (EListLit)))) (EVar "check"))) (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "check") "ccUnknown")))) (DoLet false false (PVar "checked") (EApp (EVar "length") (EFieldAccess (EVar "check") "ccChecked"))) (DoLet false false (PVar "profile") (EMatch (EFieldAccess (EVar "check") "ccProfile") (arm (PCon "Some" (PVar "name")) () (EApp (EVar "JString") (EVar "name"))) (arm (PCon "None") () (EVar "JNull")))) (DoExpr (ERecordCreate "DeltaReport" ((fa "drFields" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "new")) (EVar "added")) (ETuple (ELit (LString "gone")) (EVar "gone")) (ETuple (ELit (LString "unchangedCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "kept")))) (ETuple (ELit (LString "unchanged")) (EVar "keptFiles"))) (EIf (EApp (EVar "isEmpty") (EVar "unclear")) (EListLit) (EListLit (ETuple (ELit (LString "unclear")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "a"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "before")) (EVar "b")) (ETuple (ELit (LString "after")) (EVar "a")))))) (EVar "unclear"))))))) (EListLit (ETuple (ELit (LString "checked")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "entryCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "fileCount")) (EApp (EVar "JInt") (EVar "checked"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccChecked")))) (ETuple (ELit (LString "profile")) (EVar "profile")) (ETuple (ELit (LString "compiler")) (EApp (EVar "JString") (EApp (EVar "buildFingerprint") (ELit LUnit))))) (EIf (EVar "isExported") (EListLit (ETuple (ELit (LString "notSearched")) (EApp (EVar "JString") (EApp (EVar "notSearched") (EVar "snap"))))) (EListLit))) (EIf (EApp (EVar "isEmpty") (EVar "notLoaded")) (EListLit) (EListLit (ETuple (ELit (LString "notLoaded")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "notLoaded")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "notLoaded")))))))))))))) (EIf (EApp (EVar "isEmpty") (EApp (EVar "fst") (EVar "missing"))) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EApp (EVar "fst") (EVar "missing")))))))) (fa "drLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "deltaHeadline") (EVar "delta")) (EVar "kept")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked before and after, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString ".")))) (EIf (EVar "isExported") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "notSearched") (EVar "snap")))) (ELit (LString ".")))) (EListLit))) (EMatch (EVar "notLoaded") (arm (PList) () (EListLit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "paths"))) (DoLet false false (PVar "verb") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "depends")) (ELit (LString "depend")))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "n") (EVar "mostNotLoaded")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "mostNotLoaded"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That check did not load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "other file"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " on the change. The rename reaches them too, and every name in them means what it meant; `medaka_check` with them as `paths` checks their types: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNotLoaded")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "snd") (EVar "missing")))) (EApp (EApp (EVar "section") (ELit (LString "New"))) (EVar "added"))) (EApp (EApp (EVar "section") (ELit (LString "Gone (ranges in the text before)"))) (EVar "gone"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "b") (PVar "a"))) (EBinOp "++" (EApp (EApp (EVar "section") (ELit (LString "The edited text had these, and has the like now; whether they are the same is not known. Before"))) (EVar "b")) (EApp (EApp (EVar "section") (ELit (LString "After"))) (EVar "a"))))) (EVar "unclear"))) (EIf (EVar "listsKept") (EApp (EApp (EVar "section") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "kept")) (EVar "mostKept")) (EBinOp "++" (EBinOp "++" (ELit (LString "Unchanged, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))) (ELit (LString "Unchanged")))) (EVar "keptFiles")) (EListLit)))))))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "xs"))))
(DTypeSig true "profileText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "profileText" ((PCon "None")) (ELit (LString " and no target profile")))
(DFunDef false "profileText" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString " under the profile ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "deltaHeadline" (TyFun (TyCon "Delta") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "deltaHeadline" ((PVar "delta") (PVar "kept")) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdDiag"))) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "count") (EVar "diagIsError")) (EVar "added"))) (DoLet false false (PVar "possible") (EApp (EApp (EVar "count") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear")))) (DoLet false false (PVar "news") (EMatch (ETuple (EApp (EVar "length") (EVar "added")) (EVar "errors")) (arm (PTuple (PLit (LInt 0)) PWild) ((GBool (EBinOp ">" (EVar "possible") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW, on the edited text")))) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "No new diagnostics"))) (arm (PTuple (PVar "n") (PLit (LInt 0))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "new warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) ((GBool (EBinOp "==" (EVar "n") (EVar "e")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EBinOp "-" (EVar "n") (EVar "e"))) (ELit (LString "new warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "unclear") (EMatch (EApp (EVar "length") (EFieldAccess (EVar "delta") "dlUnclear")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "possible") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "added")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "news"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EFieldAccess (EVar "delta") "dlGone")))) (ELit (LString " gone, "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "kept")))) (ELit (LString " unchanged"))) (EApp (EVar "$core.display") (EVar "unclear"))) (ELit (LString "."))))))
(DTypeSig false "section" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DTypeSig false "loadedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "loadedBy" ((PVar "entries")) (EIf (EBinOp "<=" (EApp (EVar "length") (EVar "entries")) (EVar "mostLoaders")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "entries")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "entries"))))) (ELit (LString " programs and tests")))))
(DTypeSig false "mostLoaders" (TyCon "Int"))
(DFunDef false "mostLoaders" () (ELit (LInt 4)))
(DFunDef false "section" ((PVar "title") (PVar "files")) (EMatch (EApp (EVar "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "files")))) (arm (PList) () (EListLit)) (arm (PVar "entries") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ":"))) (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "entries"))))))
(DTypeSig false "incompleteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "incompleteOf" ((PVar "snap") (PVar "check") (PVar "unknown")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "unknownFiles") (EApp (EVar "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "unknown"))))) (DoLet false false (PVar "parts") (EListLit (EApp (EApp (EApp (EVar "listed") (ELit (LString "uncheckedDependents"))) (EMatch (EFieldAccess (EVar "check") "ccLeft") (arm (PLit (LInt 0)) () (ELit (LString "these files depend on the change and were NOT checked (the checks made did not read them)"))) (arm (PVar "left") () (EBinOp "++" (EBinOp "++" (ELit (LString "these files depend on the change and were NOT checked (that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program, before and after; a larger `limit` makes more)")))))) (EFieldAccess (EVar "check") "ccUnchecked")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "programsCheckedAsModules"))) (ELit (LString "these programs were checked as modules only, so whether what their `main` gives can be shown was not judged (`medaka_check` with them as `paths` judges it)"))) (EFieldAccess (EVar "check") "ccAsModules")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedAfter"))) (ELit (LString "after the change the types of these files were not checked, since a name or an import in them or below them does not resolve"))) (EFieldAccess (EVar "check") "ccUntypedAfter")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedBefore"))) (ELit (LString "before the change the types of these files were not checked, so what is new in them may be old"))) (EFieldAccess (EVar "check") "ccUntypedBefore")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "unparsedFiles"))) (ELit (LString "these files do not parse, so whether they depend on the change is not known"))) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "dependentProjects"))) (ELit (LString "these projects depend on this one and were not checked"))) (EFieldAccess (EVar "coverage") "cvDependents")))) (DoLet false false (PVar "whole") (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True"))) (ELit (LString "the project has more files than one call reads")))))) (DoLet false false (PVar "lost") (EIf (EApp (EVar "isEmpty") (EVar "unknownFiles")) (EListLit) (EListLit (ETuple (ETuple (ELit (LString "notSeenAfter")) (EVar "unknown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EApp (EApp (EVar "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "unknownFiles"))))) (ELit (LString " from before cannot be said to be gone, since their files' types were not checked after"))))))) (DoLet false false (PVar "reasons") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "parts")) (EVar "whole")) (EVar "lost"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "reasons")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "reasons"))))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))))))
(DFunDef false "listed" (PWild PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "key") (PVar "why") (PVar "paths")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "length") (EVar "paths"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "paths"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EVar "mostNames")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EVar "mostNames"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (ETuple (ETuple (EVar "key") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "shown")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))
(DTypeSig true "previewReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "previewReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "requestedEdit") (EVar "session")) (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "args")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "edit"))) () (EMatch (EApp (EApp (EVar "preludeFile") (EVar "toolchain")) (EFieldAccess (EVar "edit") "fePath")) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "prelude"))) (EVar "why")) (EListLit)) (EListLit))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "matching") (ERecordCreate "Matching" ((fa "maMove" (EApp (EApp (EVar "movesOf") (ELam ((PVar "e")) (EBinOp "<<" (EVar "toList") (EApp (EVar "movedLoc") (EVar "e"))))) (EListLit (EVar "edit")))) (fa "maByMessage" (EVar "True"))))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkChange") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EVar "matching")) (EListLit (EVar "edit")))) (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EListLit (EVar "edit"))) (EVar "check")) (EApp (EApp (EVar "changesExport") (EVar "snap")) (EVar "edit"))) (EVar "True")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EBlock (DoLet false false (PVar "file") (EApp (EVar "fileEditJson") (EVar "edit"))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit (EVar "file")))) (EFieldAccess (EVar "report") "drFields")))) (DoLet false false (PVar "lines") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EListLit (ELit (LString "Nothing was written. To make the change:")))) (EApp (EVar "fileEditLines") (EVar "file")))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EVar "False")) (fa "notices" (EListLit))))))))))))))
(DTypeSig false "limitOf" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "limitOf" ((PVar "args")) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "defaultLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args")))))
(DTypeSig false "movesOf" (TyFun (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))))))
(DFunDef false "movesOf" ((PVar "moved") (PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "moved") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig false "changesExport" (TyFun (TyCon "Snapshot") (TyFun (TyCon "FileEdit") (TyCon "Bool"))))
(DFunDef false "changesExport" ((PVar "snap") (PVar "edit")) (EBlock (DoLet false true (PVar "touches") (ELam ((PTuple (PVar "first") (PVar "last"))) (ELam ((PVar "e")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") PWild (PVar "el") (PVar "ec")) (EFieldAccess (EVar "e") "teAt")) (DoLet false false (PVar "isAfter") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "teFrom") (EFieldAccess (EVar "e") "teTo")) (EApp (EApp (EVar "startsWith") (ELit (LString "\n"))) (EApp (EVar "stripCR") (EFieldAccess (EVar "e") "teNew"))))) (DoLet false false (PVar "end") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ec") (ELit (LInt 0))) (EBinOp ">" (EVar "el") (EVar "sl"))) (EBinOp "-" (EVar "el") (ELit (LInt 1))) (EVar "el"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "isAfter")) (EBinOp "<=" (EVar "sl") (EVar "last"))) (EBinOp "<=" (EVar "first") (EVar "end")))))))) (DoLet false true (PVar "isTouched") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "s") "syPublic") (EBinOp "==" (EVar "path") (EFieldAccess (EVar "edit") "fePath"))) (EApp (EApp (EVar "any") (ELam ((PVar "row")) (EApp (EApp (EVar "any") (EApp (EVar "touches") (EVar "row"))) (EFieldAccess (EVar "edit") "feEdits")))) (EFieldAccess (EVar "s") "syRows"))))))) (DoExpr (EApp (EApp (EVar "any") (EVar "isTouched")) (EApp (EVar "allSymbols") (EVar "snap"))))))
(DTypeSig false "requestedEdit" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Snapshot") (TyCon "FileEdit"))))))))
(DFunDef false "requestedEdit" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "args"))) (EVar "asArray")) (EApp (EApp (EVar "textField") (ELit (LString "action"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: give 'edits' or 'action', not both"))))) (arm (PTuple (PCon "Some" (PVar "edits")) (PCon "None")) () (EApp (EApp (EApp (EApp (EVar "rangeEdit") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (EApp (EVar "toList") (EVar "edits")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "name"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "argumentError")) (EApp (EApp (EVar "actionOf") (EVar "name")) (EVar "args")))) (ELam ((PVar "action")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "argumentError")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_preview_edit"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "snap") (PVar "target")) () (EMatch (EVar "target") (arm (PCon "OfLocal" PWild (PVar "name")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a local; edit it by range")))))) (arm (PCon "OfSymbol" (PVar "s")) () (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "args")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "edit")) (ETuple (EVar "snap") (EVar "edit")))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EApp (EApp (EApp (EVar "declarationEdit") (EVar "snap")) (EVar "s")) (EVar "action")) (EVar "text"))))))))))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: missing argument — give 'file' with 'edits', or an 'action' with a 'handle' or a position")))))))
(DTypeSig false "actionOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Action")))))
(DFunDef false "actionOf" ((PVar "name") (PVar "args")) (EMatch (ETuple (EVar "name") (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "args"))) (arm (PTuple (PLit (LString "remove")) PWild) () (EApp (EVar "Ok") (EVar "Remove"))) (arm (PTuple (PLit (LString "replace")) (PCon "Some" PWild)) () (EApp (EVar "Ok") (EVar "Replace"))) (arm (PTuple (PLit (LString "insertAfter")) (PCon "Some" PWild)) () (EApp (EVar "Ok") (EVar "InsertAfter"))) (arm (PTuple (POr (PLit (LString "replace")) (PLit (LString "insertAfter"))) (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' needs 'text'"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: 'action' is \"replace\", \"insertAfter\" or \"remove\", not '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig false "rangeEdit" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Snapshot") (TyCon "FileEdit")))))))))
(DFunDef false "rangeEdit" ((PVar "session") (PVar "stdlibDir") (PVar "args") (PVar "edits")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: 'edits' needs 'file'"))))) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in")))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "map") (EVar "toLower")) (EApp (EApp (EVar "textField") (ELit (LString "digest"))) (EVar "args")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "edits")) (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: 'edits' is empty")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "known") (EVar "None")) (EBinOp "/=" (EVar "known") (EApp (EVar "Some") (EApp (EVar "textDigest") (EVar "source"))))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "staleDigest"))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not the text with this digest any more; read it again")))) (EListLit)) (EListLit (ETuple (ELit (LString "digest")) (EApp (EVar "JString") (EApp (EVar "textDigest") (EVar "source"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resultsOf") (EApp (EApp (EApp (EApp (EVar "editPart") (EVar "file")) (EVar "index")) (EVar "source")) (EApp (EVar "isSome") (EVar "known")))) (EVar "edits"))) (ELam ((PVar "parts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "editFault") (EVar "file"))) (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "source")) (EVar "parts")))) (ELam ((PVar "edit")) (EApp (EVar "Ok") (ETuple (EVar "snap") (EVar "edit"))))))))))))))))))))
(DTypeSig false "resultsOf" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "resultsOf" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "resultsOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resultsOf") (EVar "f")) (EVar "xs"))) (ELam ((PVar "ys")) (EApp (EVar "Ok") (EBinOp "::" (EVar "y") (EVar "ys"))))))))
(DTypeSig false "editPart" (TyFun (TyCon "String") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "editPart" ((PVar "file") (PVar "index") (PVar "source") (PVar "hasDigest") (PVar "edit")) (EBlock (DoLet false true (PVar "at") (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "edit"))) (ELam ((PVar "range")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "end")) (EVar "range"))) (ELam ((PVar "position")) (EApp (EApp (EVar "lspPositionToOffset") (EVar "index")) (EVar "position")))))))) (DoExpr (EMatch (ETuple (EApp (EVar "at") (ELit (LString "start"))) (EApp (EVar "at") (ELit (LString "end"))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "replacement"))) (EVar "edit"))) (EVar "asString")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "expected"))) (EVar "edit"))) (EVar "asString"))) (arm (PTuple (PCon "Some" (PVar "from")) (PCon "Some" (PVar "to")) (PCon "Some" (PVar "new")) (PVar "expected")) ((GBool (EBinOp "<=" (EVar "from") (EVar "to")))) (EBlock (DoLet false false (PVar "present") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "source"))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "present")))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "unexpectedText"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' does not hold the `expected` text in this range; it holds `"))) (EApp (EVar "$core.display") (EVar "present"))) (ELit (LString "`")))) (EListLit)) (EListLit)))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EVar "hasDigest")))) (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: an edit needs `expected`, the text now in its range, or the call the file's `digest`"))))) (arm PWild () (EApp (EVar "Ok") (ETuple (EVar "from") (EVar "to") (EVar "new")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: an edit is {range: {start, end}, replacement, expected}, with a range inside '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "'"))))))))))
(DTypeSig false "editFault" (TyFun (TyCon "String") (TyFun (TyCon "EditError") (TyCon "ToolReply"))))
(DFunDef false "editFault" ((PVar "file") (PCon "OverlappingEdits")) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: two edits of '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' overlap")))))
(DFunDef false "editFault" ((PVar "file") PWild) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: an edit is outside '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "'")))))
(DTypeSig false "preludeFile" (TyFun (TyCon "Toolchain") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeFile" ((PVar "toolchain") (PVar "path")) (EBlock (DoLet false false (PVar "here") (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")))) (DoExpr (EIf (EBinOp "&&" (EVar "here") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "baseName") (EVar "path"))))) (EListLit (ELit (LString "core.mdk")) (ELit (LString "runtime.mdk"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is the prelude every file reads, and a change of it cannot be previewed")))) (EVar "None")))))
(DTypeSig true "renameReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "renameReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "newName"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_rename"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "argumentError") (ELit (LString "medaka_rename: missing argument — give 'newName'")))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "argumentError") (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "new")) (PCon "Ok" (PTuple (PVar "snap") (PVar "target")))) () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "stdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new")) (arm (PCon "Err" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "refused") (EFieldAccess (EVar "r") "rfCode")) (EFieldAccess (EVar "r") "rfWhy")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "r") "rfPlaces"))) (EListLit))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EApp (EVar "renamed") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "dryRun"))) (EVar "False")) (EVar "args"))) (EVar "plan")) (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))))
(DTypeSig false "renameCheck" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkChange") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (ERecordCreate "Matching" ((fa "maMove" (EApp (EApp (EVar "movesOf") (EVar "renamedLocs")) (EVar "edits"))) (fa "maByMessage" (EVar "False"))))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EVar "delta") "dlNew") (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "untyped") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EVar "isEmpty") (EVar "before")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "before"))) (ELit (LString "error"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
(DTypeSig false "written" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "written" ((PVar "edits")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "e") "fePath")) (EVar "why")))))))) (EVar "edits")))
(DTypeSig false "renamed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyFun (TyCon "ChangeCheck") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "renamed" ((PVar "stdlibDir") (PVar "snap") (PVar "dryRun") (PVar "plan") (PVar "check")) (EBlock (DoLet false false (PVar "edits") (EFieldAccess (EVar "plan") "rnEdits")) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "errors"))) (EBlock (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "newErrors"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "errors"))) (ELit (LString "new error"))))) (ELit (LString " (ranges in the renamed text)")))) (EListLit)) (EListLit (ETuple (ELit (LString "new")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EVar "errors"))))))) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EVar "edits")) (EVar "check")) (EFieldAccess (EVar "plan") "rnExported")) (EVar "dryRun")) (EVar "True"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "fileEditJson")) (EVar "edits"))) (DoLet false false (PVar "mentions") (EApp (EApp (EVar "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "plan") "rnMentions"))) (DoLet false false (PVar "failures") (EIf (EVar "dryRun") (EListLit) (EApp (EVar "written") (EVar "edits")))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "renamed")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNames"))) (EBinOp "::" (ETuple (ELit (LString "newName")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNew"))) (EBinOp "::" (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "dryRun")) (EApp (EVar "isEmpty") (EVar "failures"))))) (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (EBinOp "::" (ETuple (ELit (LString "keptUses")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "plan") "rnKept")))) (EBinOp "::" (ETuple (ELit (LString "mentionCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "mentions")))) (EBinOp "::" (ETuple (ELit (LString "mentions")) (EApp (EVar "jArray") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "mentions")))) (EFieldAccess (EVar "report") "drFields")))))))))) (DoLet false false (PVar "total") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "length") (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits")))) (DoLet false false (PVar "said") (EMatch (EVar "mentions") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` stays as it is in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "mentions"))) (ELit (LString "comment or string place"))))) (ELit (LString " (a doctest among them would fail):"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "mentionText") (EVar "m")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "mentions"))))))) (DoLet false false (PVar "kept") (EMatch (EFieldAccess (EVar "plan") "rnKept") (arm (PList) () (EListLit)) (arm (PVar "uses") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "uses"))) (ELit (LString "other use"))))) (ELit (LString " of a field `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` read another record or a `Ref`, as the check of each found, and keep the name."))))))) (DoLet false false (PVar "size") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "edit"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "edits"))) (ELit (LString "file"))))) (ELit (LString "")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNames"))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNew"))) (ELit (LString "`")))) (DoLet false false (PVar "lines") (EMatch (EVar "failures") (arm PWild ((GBool (EVar "dryRun"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Would rename ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ". Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EVar "said")) (EListLit (ELit (LString "Nothing was written (`dryRun`). To make the change, apply all of:")))) (EApp (EApp (EVar "flatMap") (EVar "fileEditLines")) (EVar "files"))))) (arm (PList) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Renamed ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ", written. Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EVar "said")) (EBinOp "::" (ELit (LString "Files written:")) (EApp (EApp (EVar "map") (EVar "editedLine")) (EVar "edits")))))) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RENAMED IN PART: ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "failures"))) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "edits"))))) (ELit (LString " could not be written and are as they were; the others are renamed, so the project does not check until these are done:"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "failures")) (EListLit (ELit (LString "The edits of every file:")))) (EApp (EApp (EVar "flatMap") (EVar "fileEditLines")) (EVar "files"))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "failures")))) (fa "notices" (EListLit)))))))))))
(DTypeSig false "mentionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "mentionText" ((PVar "place")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "text"))) (EVar "place"))) (EVar "asString")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "locationText") (EVar "place")))))
(DTypeSig false "editedLine" (TyFun (TyCon "FileEdit") (TyCon "String")))
(DFunDef false "editedLine" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "fePath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EFieldAccess (EVar "e") "feEdits"))))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "cjFileEntry" false) (mem "diagIsError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "lookup" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "startsWith" false) (mem "stripCR" false) (mem "toLower" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "Refusal" true) (mem "Rename" true) (mem "planRename" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "Target" true) (mem "allSymbols" false) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "Toolchain" true) (mem "checkChange" false))))
(DUse false (UseGroup ("tools" "declaration_edits") ((mem "Action" true) (mem "declarationEdit" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Matching" true) (mem "Unclear" true))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false) (mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false) (mem "documentUri" false) (mem "intField" false) (mem "location" false) (mem "placeProperties" false) (mem "targetOfCall" false) (mem "textField" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "editText" false) (mem "fileLines" false) (mem "items" false) (mem "locationText" false) (mem "severityCounts" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "EditError" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "editFile" false) (mem "movedLoc" false) (mem "renamedLocs" false) (mem "textDigest" false))))
(DTypeSig false "defaultLimit" (TyCon "Int"))
(DFunDef false "defaultLimit" () (ELit (LInt 5000)))
(DTypeSig false "limitProperty" (TyTuple (TyCon "String") (TyCon "Json")))
(DFunDef false "limitProperty" () (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most files the checks of dependents may load, before and after each (default ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "defaultLimit")))) (ELit (LString "). What is left out is listed.")))))
(DTypeSig true "previewDescription" (TyCon "String"))
(DFunDef false "previewDescription" () (ELit (LString "What a change of one file would do to the diagnostics of that file and of the files that import it: new, gone, unchanged. Give `edits` of `file`, or an `action` on the declaration at a position or `handle`. Writes nothing: apply the returned edits yourself if the file still has their `digest`. `incomplete` lists what was not checked.")))
(DTypeSig true "previewSchema" (TyCon "Json"))
(DFunDef false "previewSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (ETuple (ELit (LString "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EApp (EVar "objectSchema") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "{start: {line, character}, end: {line, character}}, both from 0, UTF-16."))))))) (EApp (EApp (EApp (EVar "property") (ELit (LString "replacement"))) (ELit (LString "string"))) (ELit (LString "The new text."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "expected"))) (ELit (LString "string"))) (ELit (LString "The text now in the range."))))) (EListLit (ELit (LString "range")) (ELit (LString "replacement"))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Changes of `file`, all against its present text. Each needs `expected`, unless `digest` is given."))))))) (EApp (EApp (EApp (EVar "property") (ELit (LString "digest"))) (ELit (LString "string"))) (ELit (LString "With `edits`: the SHA-256 of the file they were made for."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "action"))) (ELit (LString "string"))) (ELit (LString "Instead of `edits`: \"replace\", \"insertAfter\" or \"remove\" a whole top-level declaration."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "text"))) (ELit (LString "string"))) (ELit (LString "With 'action': the new source."))) (EVar "limitProperty")))) (EListLit)))
(DTypeSig true "renameDescription" (TyCon "String"))
(DFunDef false "renameDescription" () (ELit (LString "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. The word in comments and strings stays, and is listed.")))
(DTypeSig true "renameSchema" (TyCon "Json"))
(DFunDef false "renameSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "newName"))) (ELit (LString "string"))) (ELit (LString "The new name."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "dryRun"))) (ELit (LString "boolean"))) (ELit (LString "Write nothing and return the edits instead."))) (EVar "limitProperty")))) (EListLit (ELit (LString "newName")))))
(DTypeSig false "argumentError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "argumentError" ((PVar "message")) (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "PlainText") (EVar "message"))) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "refused" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "ToolReply"))))))
(DFunDef false "refused" ((PVar "code") (PVar "why") (PVar "places") (PVar "more")) (EBlock (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "refused")) (EApp (EVar "JBool") (EVar "True"))) (EBinOp "::" (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EVar "code"))) (EBinOp "::" (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EVar "why"))) (EBinOp "::" (ETuple (ELit (LString "places")) (EApp (EVar "jArray") (EVar "places"))) (EVar "more"))))))) (DoLet false false (PVar "at") (EMatch (EVar "places") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "locationText")) (EVar "places"))))) (ELit (LString "."))))))) (DoLet false false (PVar "found") (EMatch (EVar "more") (arm (PList) () (EListLit)) (arm PWild () (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "items") (EVar "key")) (EApp (EVar "jObject") (EVar "more"))))) (EListLit (ELit (LString "new")))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "REFUSED (")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "."))) (EBinOp "++" (EVar "at") (EVar "found"))))) (EVar "doc"))) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))))
(DTypeSig false "filesChanged" (TyCon "ToolReply"))
(DFunDef false "filesChanged" () (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "filesChanged"))) (ELit (LString "a file of the project changed while this call ran, so its answer is about sources that are gone; call again"))) (EListLit)) (EListLit)))
(DTypeSig true "fileEditJson" (TyFun (TyCon "FileEdit") (TyCon "Json")))
(DFunDef false "fileEditJson" ((PVar "e")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "e") "feBefore"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "fePath"))) (ETuple (ELit (LString "digest")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "feDigest"))) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "textEditJson") (EMethodRef "index"))) (EFieldAccess (EVar "e") "feEdits")))))))))
(DTypeSig false "textEditJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "TextEdit") (TyCon "Json"))))
(DFunDef false "textEditJson" ((PVar "index") (PVar "e")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EMethodRef "index")) (EFieldAccess (EVar "e") "teAt"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "teNew"))))))
(DTypeSig true "fileEditLines" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fileEditLines" ((PVar "file")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString "?"))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "file"))) (EVar "asString"))))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "file"))))) (ELit (LString " (sha256 "))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "digest"))))) (ELit (LString "):"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "editText") (EVar "e")))) (ELit (LString ""))))) (EApp (EApp (EVar "items") (ELit (LString "edits"))) (EVar "file")))))))
(DTypeSig true "findingFiles" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Json"))))
(DFunDef false "findingFiles" ((PVar "textAt") (PVar "findings")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "findings") (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "fdFile") (EFieldAccess (EVar "b") "fdFile"))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "group")) (EMatch (EVar "group") (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "diags") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdDiag"))) (EVar "group"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "cjFileEntry") (EFieldAccess (EVar "first") "fdFile")) (EApp (EVar "textAt") (EFieldAccess (EVar "first") "fdFile"))) (EVar "diags")))))) (arm (PList) () (EVar "None")))))) (EVar "jArray")))
(DData Private "DeltaReport" () ((variant "DeltaReport" (ConNamed (field "drFields" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "drLines" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostKept" (TyCon "Int"))
(DFunDef false "mostKept" () (ELit (LInt 50)))
(DTypeSig false "mostNames" (TyCon "Int"))
(DFunDef false "mostNames" () (ELit (LInt 50)))
(DTypeSig false "mostNotLoaded" (TyCon "Int"))
(DFunDef false "mostNotLoaded" () (ELit (LInt 10)))
(DTypeSig false "notSearched" (TyFun (TyCon "Snapshot") (TyCon "String")))
(DFunDef false "notSearched" ((PVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "An exported name changes. Only the project at ")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString " was searched: not projects outside it that depend on it, and not directories whose name starts with `.`"))))
(DTypeSig false "deltaReport" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "DeltaReport")))))))))
(DFunDef false "deltaReport" ((PVar "snap") (PVar "edits") (PVar "check") (PVar "isExported") (PVar "listsKept") (PVar "reachesAll")) (EBlock (DoLet false true (PVar "textBefore") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EVar "textBefore") (EVar "path")))))) (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "delta") "dlKept"))) (DoLet false false (PVar "added") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "delta") "dlGone"))) (DoLet false false (PVar "keptFiles") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EApp (EApp (EVar "take") (EVar "mostKept")) (EVar "kept")))) (DoLet false false (PVar "unclear") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ETuple (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "u") "ucBefore")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "u") "ucAfter"))))) (EFieldAccess (EVar "delta") "dlUnclear"))) (DoLet false false (PVar "notLoaded") (EIf (EVar "reachesAll") (EFieldAccess (EVar "check") "ccUnchecked") (EListLit))) (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "incompleteOf") (EVar "snap")) (EIf (EVar "reachesAll") (ERecordUpdate (EVar "check") ((fa "ccUnchecked" (EListLit)))) (EVar "check"))) (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "check") "ccUnknown")))) (DoLet false false (PVar "checked") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "ccChecked"))) (DoLet false false (PVar "profile") (EMatch (EFieldAccess (EVar "check") "ccProfile") (arm (PCon "Some" (PVar "name")) () (EApp (EVar "JString") (EVar "name"))) (arm (PCon "None") () (EVar "JNull")))) (DoExpr (ERecordCreate "DeltaReport" ((fa "drFields" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "new")) (EVar "added")) (ETuple (ELit (LString "gone")) (EVar "gone")) (ETuple (ELit (LString "unchangedCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "kept")))) (ETuple (ELit (LString "unchanged")) (EVar "keptFiles"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "unclear")) (EListLit) (EListLit (ETuple (ELit (LString "unclear")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "a"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "before")) (EVar "b")) (ETuple (ELit (LString "after")) (EVar "a")))))) (EVar "unclear"))))))) (EListLit (ETuple (ELit (LString "checked")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "entryCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "fileCount")) (EApp (EVar "JInt") (EVar "checked"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccChecked")))) (ETuple (ELit (LString "profile")) (EVar "profile")) (ETuple (ELit (LString "compiler")) (EApp (EVar "JString") (EApp (EVar "buildFingerprint") (ELit LUnit))))) (EIf (EVar "isExported") (EListLit (ETuple (ELit (LString "notSearched")) (EApp (EVar "JString") (EApp (EVar "notSearched") (EVar "snap"))))) (EListLit))) (EIf (EApp (EMethodRef "isEmpty") (EVar "notLoaded")) (EListLit) (EListLit (ETuple (ELit (LString "notLoaded")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "notLoaded")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "notLoaded")))))))))))))) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "fst") (EVar "missing"))) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EApp (EVar "fst") (EVar "missing")))))))) (fa "drLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "deltaHeadline") (EVar "delta")) (EVar "kept")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked before and after, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString ".")))) (EIf (EVar "isExported") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "notSearched") (EVar "snap")))) (ELit (LString ".")))) (EListLit))) (EMatch (EVar "notLoaded") (arm (PList) () (EListLit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "paths"))) (DoLet false false (PVar "verb") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "depends")) (ELit (LString "depend")))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "n") (EVar "mostNotLoaded")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "mostNotLoaded"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That check did not load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "other file"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " on the change. The rename reaches them too, and every name in them means what it meant; `medaka_check` with them as `paths` checks their types: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNotLoaded")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "snd") (EVar "missing")))) (EApp (EApp (EVar "section") (ELit (LString "New"))) (EVar "added"))) (EApp (EApp (EVar "section") (ELit (LString "Gone (ranges in the text before)"))) (EVar "gone"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "b") (PVar "a"))) (EBinOp "++" (EApp (EApp (EVar "section") (ELit (LString "The edited text had these, and has the like now; whether they are the same is not known. Before"))) (EVar "b")) (EApp (EApp (EVar "section") (ELit (LString "After"))) (EVar "a"))))) (EVar "unclear"))) (EIf (EVar "listsKept") (EApp (EApp (EVar "section") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "kept")) (EVar "mostKept")) (EBinOp "++" (EBinOp "++" (ELit (LString "Unchanged, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))) (ELit (LString "Unchanged")))) (EVar "keptFiles")) (EListLit)))))))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "xs"))))
(DTypeSig true "profileText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "profileText" ((PCon "None")) (ELit (LString " and no target profile")))
(DFunDef false "profileText" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString " under the profile ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "deltaHeadline" (TyFun (TyCon "Delta") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "deltaHeadline" ((PVar "delta") (PVar "kept")) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdDiag"))) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "errors") (EApp (EApp (EDictApp "count") (EVar "diagIsError")) (EVar "added"))) (DoLet false false (PVar "possible") (EApp (EApp (EDictApp "count") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear")))) (DoLet false false (PVar "news") (EMatch (ETuple (EApp (EMethodRef "length") (EVar "added")) (EVar "errors")) (arm (PTuple (PLit (LInt 0)) PWild) ((GBool (EBinOp ">" (EVar "possible") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW, on the edited text")))) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "No new diagnostics"))) (arm (PTuple (PVar "n") (PLit (LInt 0))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "new warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) ((GBool (EBinOp "==" (EVar "n") (EVar "e")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EBinOp "-" (EVar "n") (EVar "e"))) (ELit (LString "new warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "unclear") (EMatch (EApp (EMethodRef "length") (EFieldAccess (EVar "delta") "dlUnclear")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "possible") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "added")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "news"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EFieldAccess (EVar "delta") "dlGone")))) (ELit (LString " gone, "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "kept")))) (ELit (LString " unchanged"))) (EApp (EVar "$core.display") (EVar "unclear"))) (ELit (LString "."))))))
(DTypeSig false "section" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DTypeSig false "loadedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "loadedBy" ((PVar "entries")) (EIf (EBinOp "<=" (EApp (EMethodRef "length") (EVar "entries")) (EVar "mostLoaders")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "entries")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "entries"))))) (ELit (LString " programs and tests")))))
(DTypeSig false "mostLoaders" (TyCon "Int"))
(DFunDef false "mostLoaders" () (ELit (LInt 4)))
(DFunDef false "section" ((PVar "title") (PVar "files")) (EMatch (EApp (EMethodRef "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "files")))) (arm (PList) () (EListLit)) (arm (PVar "entries") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ":"))) (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "entries"))))))
(DTypeSig false "incompleteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "incompleteOf" ((PVar "snap") (PVar "check") (PVar "unknown")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "unknownFiles") (EApp (EMethodRef "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "unknown"))))) (DoLet false false (PVar "parts") (EListLit (EApp (EApp (EApp (EVar "listed") (ELit (LString "uncheckedDependents"))) (EMatch (EFieldAccess (EVar "check") "ccLeft") (arm (PLit (LInt 0)) () (ELit (LString "these files depend on the change and were NOT checked (the checks made did not read them)"))) (arm (PVar "left") () (EBinOp "++" (EBinOp "++" (ELit (LString "these files depend on the change and were NOT checked (that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program, before and after; a larger `limit` makes more)")))))) (EFieldAccess (EVar "check") "ccUnchecked")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "programsCheckedAsModules"))) (ELit (LString "these programs were checked as modules only, so whether what their `main` gives can be shown was not judged (`medaka_check` with them as `paths` judges it)"))) (EFieldAccess (EVar "check") "ccAsModules")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedAfter"))) (ELit (LString "after the change the types of these files were not checked, since a name or an import in them or below them does not resolve"))) (EFieldAccess (EVar "check") "ccUntypedAfter")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedBefore"))) (ELit (LString "before the change the types of these files were not checked, so what is new in them may be old"))) (EFieldAccess (EVar "check") "ccUntypedBefore")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "unparsedFiles"))) (ELit (LString "these files do not parse, so whether they depend on the change is not known"))) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "dependentProjects"))) (ELit (LString "these projects depend on this one and were not checked"))) (EFieldAccess (EVar "coverage") "cvDependents")))) (DoLet false false (PVar "whole") (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True"))) (ELit (LString "the project has more files than one call reads")))))) (DoLet false false (PVar "lost") (EIf (EApp (EMethodRef "isEmpty") (EVar "unknownFiles")) (EListLit) (EListLit (ETuple (ETuple (ELit (LString "notSeenAfter")) (EVar "unknown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "unknownFiles"))))) (ELit (LString " from before cannot be said to be gone, since their files' types were not checked after"))))))) (DoLet false false (PVar "reasons") (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "parts")) (EVar "whole")) (EVar "lost"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "reasons")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "reasons"))))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))))))
(DFunDef false "listed" (PWild PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "key") (PVar "why") (PVar "paths")) (EBlock (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EVar "paths"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "paths"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EVar "mostNames")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EVar "mostNames"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (ETuple (ETuple (EVar "key") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "shown")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))
(DTypeSig true "previewReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "previewReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "requestedEdit") (EVar "session")) (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "args")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "edit"))) () (EMatch (EApp (EApp (EVar "preludeFile") (EVar "toolchain")) (EFieldAccess (EVar "edit") "fePath")) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "prelude"))) (EVar "why")) (EListLit)) (EListLit))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "matching") (ERecordCreate "Matching" ((fa "maMove" (EApp (EApp (EVar "movesOf") (ELam ((PVar "e")) (EBinOp "<<" (EMethodRef "toList") (EApp (EVar "movedLoc") (EVar "e"))))) (EListLit (EVar "edit")))) (fa "maByMessage" (EVar "True"))))) (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkChange") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EVar "matching")) (EListLit (EVar "edit")))) (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EListLit (EVar "edit"))) (EVar "check")) (EApp (EApp (EVar "changesExport") (EVar "snap")) (EVar "edit"))) (EVar "True")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EBlock (DoLet false false (PVar "file") (EApp (EVar "fileEditJson") (EVar "edit"))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit (EVar "file")))) (EFieldAccess (EVar "report") "drFields")))) (DoLet false false (PVar "lines") (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EListLit (ELit (LString "Nothing was written. To make the change:")))) (EApp (EVar "fileEditLines") (EVar "file")))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EVar "False")) (fa "notices" (EListLit))))))))))))))
(DTypeSig false "limitOf" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "limitOf" ((PVar "args")) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "defaultLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args")))))
(DTypeSig false "movesOf" (TyFun (TyFun (TyCon "FileEdit") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))))))
(DFunDef false "movesOf" ((PVar "moved") (PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "moved") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig false "changesExport" (TyFun (TyCon "Snapshot") (TyFun (TyCon "FileEdit") (TyCon "Bool"))))
(DFunDef false "changesExport" ((PVar "snap") (PVar "edit")) (EBlock (DoLet false true (PVar "touches") (ELam ((PTuple (PVar "first") (PVar "last"))) (ELam ((PVar "e")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "sl") PWild (PVar "el") (PVar "ec")) (EFieldAccess (EVar "e") "teAt")) (DoLet false false (PVar "isAfter") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "e") "teFrom") (EFieldAccess (EVar "e") "teTo")) (EApp (EApp (EVar "startsWith") (ELit (LString "\n"))) (EApp (EVar "stripCR") (EFieldAccess (EVar "e") "teNew"))))) (DoLet false false (PVar "end") (EIf (EBinOp "&&" (EBinOp "==" (EVar "ec") (ELit (LInt 0))) (EBinOp ">" (EVar "el") (EVar "sl"))) (EBinOp "-" (EVar "el") (ELit (LInt 1))) (EVar "el"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "isAfter")) (EBinOp "<=" (EVar "sl") (EVar "last"))) (EBinOp "<=" (EVar "first") (EVar "end")))))))) (DoLet false true (PVar "isTouched") (ELam ((PVar "s")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "s") "syPublic") (EBinOp "==" (EVar "path") (EFieldAccess (EVar "edit") "fePath"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "row")) (EApp (EApp (EDictApp "any") (EApp (EVar "touches") (EVar "row"))) (EFieldAccess (EVar "edit") "feEdits")))) (EFieldAccess (EVar "s") "syRows"))))))) (DoExpr (EApp (EApp (EDictApp "any") (EVar "isTouched")) (EApp (EVar "allSymbols") (EVar "snap"))))))
(DTypeSig false "requestedEdit" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Snapshot") (TyCon "FileEdit"))))))))
(DFunDef false "requestedEdit" ((PVar "session") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "edits"))) (EVar "args"))) (EVar "asArray")) (EApp (EApp (EVar "textField") (ELit (LString "action"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: give 'edits' or 'action', not both"))))) (arm (PTuple (PCon "Some" (PVar "edits")) (PCon "None")) () (EApp (EApp (EApp (EApp (EVar "rangeEdit") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (EApp (EMethodRef "toList") (EVar "edits")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "name"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "argumentError")) (EApp (EApp (EVar "actionOf") (EVar "name")) (EVar "args")))) (ELam ((PVar "action")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "argumentError")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_preview_edit"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "snap") (PVar "target")) () (EMatch (EVar "target") (arm (PCon "OfLocal" PWild (PVar "name")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is a local; edit it by range")))))) (arm (PCon "OfSymbol" (PVar "s")) () (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "args")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "edit")) (ETuple (EVar "snap") (EVar "edit")))) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))) (EApp (EApp (EApp (EApp (EVar "declarationEdit") (EVar "snap")) (EVar "s")) (EVar "action")) (EVar "text"))))))))))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: missing argument — give 'file' with 'edits', or an 'action' with a 'handle' or a position")))))))
(DTypeSig false "actionOf" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Action")))))
(DFunDef false "actionOf" ((PVar "name") (PVar "args")) (EMatch (ETuple (EVar "name") (EApp (EApp (EVar "textField") (ELit (LString "text"))) (EVar "args"))) (arm (PTuple (PLit (LString "remove")) PWild) () (EApp (EVar "Ok") (EVar "Remove"))) (arm (PTuple (PLit (LString "replace")) (PCon "Some" PWild)) () (EApp (EVar "Ok") (EVar "Replace"))) (arm (PTuple (PLit (LString "insertAfter")) (PCon "Some" PWild)) () (EApp (EVar "Ok") (EVar "InsertAfter"))) (arm (PTuple (POr (PLit (LString "replace")) (PLit (LString "insertAfter"))) (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' needs 'text'"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: 'action' is \"replace\", \"insertAfter\" or \"remove\", not '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig false "rangeEdit" (TyFun (TyCon "Session") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Snapshot") (TyCon "FileEdit")))))))))
(DFunDef false "rangeEdit" ((PVar "session") (PVar "stdlibDir") (PVar "args") (PVar "edits")) (EMatch (EApp (EApp (EVar "textField") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: 'edits' needs 'file'"))))) (arm (PCon "Some" (PVar "file")) () (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: cannot read file '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "file")) (EVar "e")))) (ELit (LString "")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "file")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not a .mdk file of the project it is in")))))) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")))) (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PVar "known") (EApp (EApp (EMethodRef "map") (EVar "toLower")) (EApp (EApp (EVar "textField") (ELit (LString "digest"))) (EVar "args")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "edits")) (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: 'edits' is empty")))) (EIf (EBinOp "&&" (EBinOp "/=" (EVar "known") (EVar "None")) (EBinOp "/=" (EVar "known") (EApp (EVar "Some") (EApp (EVar "textDigest") (EVar "source"))))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "staleDigest"))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' is not the text with this digest any more; read it again")))) (EListLit)) (EListLit (ETuple (ELit (LString "digest")) (EApp (EVar "JString") (EApp (EVar "textDigest") (EVar "source"))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resultsOf") (EApp (EApp (EApp (EApp (EVar "editPart") (EVar "file")) (EMethodRef "index")) (EVar "source")) (EApp (EVar "isSome") (EVar "known")))) (EVar "edits"))) (ELam ((PVar "parts")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "editFault") (EVar "file"))) (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "source")) (EVar "parts")))) (ELam ((PVar "edit")) (EApp (EVar "Ok") (ETuple (EVar "snap") (EVar "edit"))))))))))))))))))))
(DTypeSig false "resultsOf" (TyFun (TyFun (TyVar "a") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "resultsOf" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "resultsOf" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resultsOf") (EVar "f")) (EVar "xs"))) (ELam ((PVar "ys")) (EApp (EVar "Ok") (EBinOp "::" (EVar "y") (EVar "ys"))))))))
(DTypeSig false "editPart" (TyFun (TyCon "String") (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))))))
(DFunDef false "editPart" ((PVar "file") (PVar "index") (PVar "source") (PVar "hasDigest") (PVar "edit")) (EBlock (DoLet false true (PVar "at") (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "edit"))) (ELam ((PVar "range")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "end")) (EVar "range"))) (ELam ((PVar "position")) (EApp (EApp (EVar "lspPositionToOffset") (EMethodRef "index")) (EVar "position")))))))) (DoExpr (EMatch (ETuple (EApp (EVar "at") (ELit (LString "start"))) (EApp (EVar "at") (ELit (LString "end"))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "replacement"))) (EVar "edit"))) (EVar "asString")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "expected"))) (EVar "edit"))) (EVar "asString"))) (arm (PTuple (PCon "Some" (PVar "from")) (PCon "Some" (PVar "to")) (PCon "Some" (PVar "new")) (PVar "expected")) ((GBool (EBinOp "<=" (EVar "from") (EVar "to")))) (EBlock (DoLet false false (PVar "present") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "source"))) (DoExpr (EMatch (EVar "expected") (arm (PCon "Some" (PVar "text")) ((GBool (EBinOp "/=" (EVar "text") (EVar "present")))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "unexpectedText"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' does not hold the `expected` text in this range; it holds `"))) (EApp (EVar "$core.display") (EVar "present"))) (ELit (LString "`")))) (EListLit)) (EListLit)))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EVar "hasDigest")))) (EApp (EVar "Err") (EApp (EVar "argumentError") (ELit (LString "medaka_preview_edit: an edit needs `expected`, the text now in its range, or the call the file's `digest`"))))) (arm PWild () (EApp (EVar "Ok") (ETuple (EVar "from") (EVar "to") (EVar "new")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: an edit is {range: {start, end}, replacement, expected}, with a range inside '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "'"))))))))))
(DTypeSig false "editFault" (TyFun (TyCon "String") (TyFun (TyCon "EditError") (TyCon "ToolReply"))))
(DFunDef false "editFault" ((PVar "file") (PCon "OverlappingEdits")) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: two edits of '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "' overlap")))))
(DFunDef false "editFault" ((PVar "file") PWild) (EApp (EVar "argumentError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_preview_edit: an edit is outside '")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "'")))))
(DTypeSig false "preludeFile" (TyFun (TyCon "Toolchain") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeFile" ((PVar "toolchain") (PVar "path")) (EBlock (DoLet false false (PVar "here") (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirOf") (EVar "path"))) (EApp (EVar "canonicalOrSelf") (EFieldAccess (EVar "toolchain") "tcStdlibDir")))) (DoExpr (EIf (EBinOp "&&" (EVar "here") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EApp (EVar "baseName") (EVar "path"))))) (EListLit (ELit (LString "core.mdk")) (ELit (LString "runtime.mdk"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is the prelude every file reads, and a change of it cannot be previewed")))) (EVar "None")))))
(DTypeSig true "renameReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "renameReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "newName"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_rename"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "argumentError") (ELit (LString "medaka_rename: missing argument — give 'newName'")))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "argumentError") (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "new")) (PCon "Ok" (PTuple (PVar "snap") (PVar "target")))) () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "stdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new")) (arm (PCon "Err" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "refused") (EFieldAccess (EVar "r") "rfCode")) (EFieldAccess (EVar "r") "rfWhy")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "r") "rfPlaces"))) (EListLit))) (arm (PCon "Ok" (PVar "plan")) () (EApp (EApp (EApp (EApp (EApp (EVar "renamed") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "dryRun"))) (EVar "False")) (EVar "args"))) (EVar "plan")) (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))))
(DTypeSig false "renameCheck" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkChange") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (ERecordCreate "Matching" ((fa "maMove" (EApp (EApp (EVar "movesOf") (EVar "renamedLocs")) (EVar "edits"))) (fa "maByMessage" (EVar "False"))))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EVar "delta") "dlNew") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "untyped") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EMethodRef "isEmpty") (EVar "before")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "before"))) (ELit (LString "error"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
(DTypeSig false "written" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "written" ((PVar "edits")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "e") "fePath")) (EVar "why")))))))) (EVar "edits")))
(DTypeSig false "renamed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyFun (TyCon "ChangeCheck") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "renamed" ((PVar "stdlibDir") (PVar "snap") (PVar "dryRun") (PVar "plan") (PVar "check")) (EBlock (DoLet false false (PVar "edits") (EFieldAccess (EVar "plan") "rnEdits")) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "errors"))) (EBlock (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "newErrors"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "errors"))) (ELit (LString "new error"))))) (ELit (LString " (ranges in the renamed text)")))) (EListLit)) (EListLit (ETuple (ELit (LString "new")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EVar "errors"))))))) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EVar "edits")) (EVar "check")) (EFieldAccess (EVar "plan") "rnExported")) (EVar "dryRun")) (EVar "True"))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "fileEditJson")) (EVar "edits"))) (DoLet false false (PVar "mentions") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "plan") "rnMentions"))) (DoLet false false (PVar "failures") (EIf (EVar "dryRun") (EListLit) (EApp (EVar "written") (EVar "edits")))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "renamed")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNames"))) (EBinOp "::" (ETuple (ELit (LString "newName")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNew"))) (EBinOp "::" (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "dryRun")) (EApp (EMethodRef "isEmpty") (EVar "failures"))))) (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (EBinOp "::" (ETuple (ELit (LString "keptUses")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "rnKept")))) (EBinOp "::" (ETuple (ELit (LString "mentionCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "mentions")))) (EBinOp "::" (ETuple (ELit (LString "mentions")) (EApp (EVar "jArray") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "mentions")))) (EFieldAccess (EVar "report") "drFields")))))))))) (DoLet false false (PVar "total") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits")))) (DoLet false false (PVar "said") (EMatch (EVar "mentions") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` stays as it is in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "mentions"))) (ELit (LString "comment or string place"))))) (ELit (LString " (a doctest among them would fail):"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "mentionText") (EVar "m")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "mentions"))))))) (DoLet false false (PVar "kept") (EMatch (EFieldAccess (EVar "plan") "rnKept") (arm (PList) () (EListLit)) (arm (PVar "uses") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "uses"))) (ELit (LString "other use"))))) (ELit (LString " of a field `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` read another record or a `Ref`, as the check of each found, and keep the name."))))))) (DoLet false false (PVar "size") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "edit"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "edits"))) (ELit (LString "file"))))) (ELit (LString "")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNames"))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNew"))) (ELit (LString "`")))) (DoLet false false (PVar "lines") (EMatch (EVar "failures") (arm PWild ((GBool (EVar "dryRun"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Would rename ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ". Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EVar "said")) (EListLit (ELit (LString "Nothing was written (`dryRun`). To make the change, apply all of:")))) (EApp (EApp (EDictApp "flatMap") (EVar "fileEditLines")) (EVar "files"))))) (arm (PList) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Renamed ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ", written. Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EVar "said")) (EBinOp "::" (ELit (LString "Files written:")) (EApp (EApp (EMethodRef "map") (EVar "editedLine")) (EVar "edits")))))) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RENAMED IN PART: ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "failures"))) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "edits"))))) (ELit (LString " could not be written and are as they were; the others are renamed, so the project does not check until these are done:"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "failures")) (EListLit (ELit (LString "The edits of every file:")))) (EApp (EApp (EDictApp "flatMap") (EVar "fileEditLines")) (EVar "files"))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "failures")))) (fa "notices" (EListLit)))))))))))
(DTypeSig false "mentionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "mentionText" ((PVar "place")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "text"))) (EVar "place"))) (EVar "asString")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "locationText") (EVar "place")))))
(DTypeSig false "editedLine" (TyFun (TyCon "FileEdit") (TyCon "String")))
(DFunDef false "editedLine" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "fePath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "feEdits"))))) (ELit (LString ")"))))
