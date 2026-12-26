# META
source_lines=707
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_edits.mdk — the MCP tool that changes sources, medaka_rename: its
-- schema, the decoding of its arguments, and its answer.
--
-- A rename writes its edits once they are checked, unless it is asked for a dry run.
-- The answer says what the edits do to the diagnostics of the files that depend on them,
-- and holds the edits, each file's with the digest of the text it was computed from.  A
-- project that changed while the call ran gets a refusal, not an answer about sources
-- that are gone.

import driver.diagnostics.{cjFileEntry, diagIsError}
import frontend.ast.{Loc(..)}
import frontend.lexer.{tokenizeWithOffsetPairs}
import json.{Json(..), asArray, asString, get, jArray, jObject}
import list.{groupBy, lookup, take}
import set.{Set, fromList as setOf, has}
import string.{join}
import support.path.{hostTextAt}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import support.source_index.{SourceIndex, indexSource}
import tools.agent_rename.{
  Refusal(..), Rename(..), otherMentions, planRename, readersOf, withProse
}
import tools.agent_symbols.{
  Coverage(..), Session, Site, Snapshot, Target, coverageOf, isCurrent,
  snapshotRoot, sourceText
}
import tools.change_check.{ChangeCheck(..), Toolchain(..), checkAfterFirst}
import tools.diagnostic_delta.{Delta(..), Finding(..), Unclear(..), mistakes}
import tools.field_uses.{FieldCheck(..)}
import tools.fmt.{formatSourceChecked, formattedParseFault}
import tools.lsp_positions.{jRangeOfLoc}
import tools.mcp_navigation.{
  boolField, documentUri, intField, location, placeProperties, targetOfCall,
  textField
}
import tools.mcp_reply.{ReplyBody(..), ToolReply(..)}
import tools.mcp_schema.{objectSchema, property}
import tools.mcp_summary.{
  counted, editText, fileLines, items, locationText, severityCounts
}
import tools.text_edits.{FileEdit(..), TextEdit(..), renamedLocs}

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
renameDescription : String
renameDescription =
  "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. A comment or a test title that can only be about it follows the rename where it writes the name as code; the other comment and string places stay and are listed."

export
renameSchema : Json
renameSchema = objectSchema (placeProperties
  ++ [
    property "newName" "string" "The new name.",
    property "dryRun" "boolean" "Write nothing and return the edits instead.",
    property
      "mentions"
      "boolean"
      "Whether comments and test titles follow, in files where the word can only be the renamed name. Left out: those that write it as code do. `true`: all of them. `false`: none.",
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
-- change leaves as they were are counted, and listed too when [listsKept].  A rename is
-- right in every file of the project whatever the checks read, so a dependent no check
-- loaded is named, and is no gap in the answer.
deltaReport : Snapshot ->
  List FileEdit ->
  ChangeCheck ->
  Bool ->
  Bool ->
  <IO> DeltaReport
deltaReport snap edits check isExported listsKept =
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
  let notLoaded = check.ccUnchecked
  let missing =
    incompleteOf snap check (findingFiles textBefore check.ccUnknown)
  let checked = length check.ccChecked
  let profile = match check.ccProfile
    Some name => JString name
    None => JNull
  DeltaReport {
    drFields =
      [
          ("new", added),
          ("gone", gone),
          ("unchangedCount", JInt (mistakes kept)),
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
                  ("compared", JBool check.ccCompared),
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
      map (reason => "INCOMPLETE: \{reason}") (snd missing)
        ++ [
          if check.ccCompared then
            deltaHeadline delta kept
          else
            afterHeadline kept,
          if check.ccCompared then
            "Checked before and after, with this compiler\{profileText check.ccProfile}: \{counted checked "file"} of the project, as loaded by \{loadedBy check.ccEntries}."
          else
            "Checked after the change, with this compiler\{profileText check.ccProfile}: \{counted checked "file"} of the project, as loaded by \{loadedBy check.ccEntries}. With no error after it, the project as it was needed no check.",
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
            (keptTitle check.ccCompared (length kept > mostKept))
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

-- The first line for a change whose sources alone were checked, and have no error.
afterHeadline : List Finding -> String
afterHeadline [] = "No diagnostics after the change."
afterHeadline kept =
  "No errors after the change, \{counted (length kept) "warning"}."

-- The title over the diagnostics that are there after a change as they were before
-- it, or, where the project before was not checked, over all that are there.
keptTitle : Bool -> Bool -> String
keptTitle True False = "Unchanged"
keptTitle True True = "Unchanged, the first \{intToString mostKept}"
keptTitle False False = "After the change"
keptTitle False True = "After the change, the first \{intToString mostKept}"

deltaHeadline : Delta -> List Finding -> String
deltaHeadline delta kept =
  let isError f = diagIsError f.fdDiag
  let errors = mistakes (filter isError delta.dlNew)
  let warnings = mistakes (filter (not << isError) delta.dlNew)
  let added = errors + warnings
  let possible =
    mistakes (filter isError (flatMap (u => u.ucAfter) delta.dlUnclear))
  let news = match (added, errors)
    (0, _) if possible > 0 =>
      "\{counted possible "ERROR"} THAT MAY BE NEW, on the edited text"
    (0, _) => "No new diagnostics"
    (n, 0) => "\{counted n "new warning"}"
    (n, e) if n == e => "\{counted e "NEW ERROR"}"
    (n, e) => "\{counted e "NEW ERROR"}, \{counted (n - e) "new warning"}"
  let unclear = match length delta.dlUnclear
    0 => ""
    n if possible > 0 && added > 0 =>
      ", \{counted n "group"} unclear with \{counted possible "ERROR"} THAT MAY BE NEW"
    n => ", \{counted n "group"} unclear"
  "\{news}, \{mistakes delta.dlGone} gone, \{mistakes kept} unchanged\{unclear}."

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

limitOf : Json -> Int
limitOf args = max 1 (optionOr defaultLimit (intField "limit" args))

-- Where a place of a file may be once [edits] rename in it.
movesOf : List FileEdit -> String -> Loc -> List Loc
movesOf edits =
  let moves = map (e => (e.fePath, renamedLocs e)) edits
  path loc => match lookup path moves
    Some move => move loc
    None => [loc]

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
        Ok found =>
          -- `mentions` is whether the comments and test titles that can only name it
          -- follow: left out, those written as code do.
          let plan = match get "mentions" args
            Some (JBool False) => found
            Some (JBool True) => withProse True found
            _ => withProse False found
          renamed
            toolchain.tcStdlibDir
            snap
            (boolField "dryRun" False args)
            plan
            (check plan.rnEdits)

{- | The uses that read the field of [target], among those of its name that the index
   cannot tell from another record's, by the checks a rename of the field makes.
   `None` where they decide nothing: the project has errors, or a use is in a file no
   check reads. -}
export
fieldReaders : Toolchain -> Snapshot -> Target -> <IO> Option (List Site)
fieldReaders toolchain snap target =
  let check = renameCheck toolchain snap defaultLimit (Ref None)
  readersOf (fieldCheck << check) snap target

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
      let check = checkAfterFirst toolchain snap limit (movesOf edits) edits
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
        "the project has \{counted (mistakes before) "error"} now, so the errors of a check would not tell: correct them and call again"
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
    (e => match rewriteSource e.fePath e.feBefore e.feAfter
      Ok _ => None
      Err why => Some (e.fePath, hostTextAt e.fePath why))
    edits

-- [text] as the formatter writes it, when it parses.
formattedText : String -> Option String
formattedText text = match tokenizeWithOffsetPairs text
  (toks, pairs) => match formatSourceChecked text toks pairs
    Ok formatted => Some formatted
    Err _ => None

-- [e] with its new text formatted, and whether that changed it: a longer name moves
-- a line past the width, and a file that was formatted before a rename is formatted
-- after it.  A file that was not formatted keeps the text of the edits alone, and so
-- does one of [located], whose diagnostics the reply places in that text, a
-- byte-pinned one, and one whose formatted text does not parse.
tidied : Set String -> FileEdit -> <IO> (FileEdit, Bool)
tidied located e = match formattedText e.feAfter
  Some after if after /= e.feAfter && not (has e.fePath located) =>
    if formattedText e.feBefore /= Some e.feBefore then
      (e, False)
    else if isSome (formattedParseFault after) then
      (e, False)
    else if isSome (pinnedRefusal e.fePath) then
      (e, False)
    else
      ({ e | feAfter = after }, True)
  _ => (e, False)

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
    let report = deltaReport snap edits check plan.rnExported dryRun
    let files = map fileEditJson edits
    let mentioned = length plan.rnMentions
    let stale = plan.rnStale
    let mentions =
      map (location snap documentUri) (take mostNames plan.rnMentions)
    let located =
      setOf
        (map (kept => (snd kept).fdFile) check.ccDelta.dlKept
          ++ flatMap
            (u => map (f => f.fdFile) u.ucAfter)
            check.ccDelta.dlUnclear)
    let tidy = map (tidied located) edits
    let formatted =
      filterMap ((e, moved) => if moved then Some e.fePath else None) tidy
    let failures = if dryRun then [] else written (map fst tidy)
    let doc =
      jObject
        (("renamed", JString plan.rnNames)
          :: ("newName", JString plan.rnNew)
          :: ("written", JBool (not dryRun && isEmpty failures))
          :: ("files", jArray files)
          :: ("formatted", jArray (map JString formatted))
          :: ("keptUses", JInt (length plan.rnKept))
          :: ("mentionCount", JInt mentioned)
          :: ("mentions", jArray mentions)
          :: ("mentionsEdited", JInt (length plan.rnProse))
          :: ("mentionsStale", JInt (length stale))
          :: report.drFields)
    let total = sum (map (e => length e.feEdits) edits)
    let shownOf sites =
      map
        (s => "  \{mentionText (location snap documentUri s)}")
        (take mostSaid sites)
    let others = otherMentions plan
    let followed = match plan.rnProse
      [] => []
      prose => [
        "The edits include \{counted (length prose) "comment or test-title place"} where `\{plan.rnOld}` could only be the renamed name.",
      ]
    let whyLeft =
      if isEmpty plan.rnMarked then
        "It is not written as code there and may be a word of a sentence, so it was left: `mentions: true` edits these with the rename."
      else
        "They were left, as `mentions: false` asked."
    let left = match stale
      [] => []
      _ =>
        "`\{plan.rnOld}` is still in \{counted (length stale) "comment or test-title place"} of files where every `\{plan.rnOld}` of the code \{if dryRun then "would be" else "was"} renamed, so it can only be the renamed name. \{whyLeft}"
          :: shownOf stale
    let said = match others
      [] => []
      _ =>
        "`\{plan.rnOld}` stays as it is in \{counted (length others) "comment or string place"}, which no rename edits: strings a program reads, a doctest's expected result, and files where `\{plan.rnOld}` is also another name. The first:"
          :: shownOf others
    let kept = match plan.rnKept
      [] => []
      uses => [
        "\{counted (length uses) "other use"} of a field `\{plan.rnOld}` read another record or a `Ref`, as the check of each found, and keep the name.",
      ]
    let layout = match formatted
      [] => []
      _ if dryRun => [
        "The new name moves lines past the width in \{counted (length formatted) "file"} formatted now. Format after applying the edits (medaka_check with `fix`): \{join ", " (take mostSaid formatted)}",
      ]
      _ => [
        "The new name moved lines past the width in \{counted (length formatted) "file"} formatted before the rename. Written formatted: \{join ", " (take mostSaid formatted)}",
      ]
    let size = "\{counted total "edit"} in \{counted (length edits) "file"}"
    let subject = "\{plan.rnNames} to `\{plan.rnNew}`"
    let lines = match failures
      _ if dryRun =>
        "Would rename \{subject}: \{size}. Every use still means what it meant."
          :: report.drLines
            ++ kept
            ++ [
              "Nothing was written (`dryRun`). To make the change, apply all of:",
            ]
            ++ flatMap fileEditLines files
            ++ layout
            ++ followed
            ++ left
            ++ said
      [] =>
        "Renamed \{subject}: \{size}, written. Every use still means what it meant."
          :: report.drLines
            ++ ("Files written:" :: map editedLine edits)
            ++ layout
            ++ kept
            ++ followed
            ++ left
            ++ said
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

-- How many of the places that keep the old word the answer's text shows; its
-- document holds more.
mostSaid : Int
mostSaid = 10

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
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "lookup" false) (mem "take" false))))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "fromList" false "setOf") (mem "has" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "Refusal" true) (mem "Rename" true) (mem "otherMentions" false) (mem "planRename" false) (mem "readersOf" false) (mem "withProse" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Site" false) (mem "Snapshot" false) (mem "Target" false) (mem "coverageOf" false) (mem "isCurrent" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "Toolchain" true) (mem "checkAfterFirst" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Unclear" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false) (mem "documentUri" false) (mem "intField" false) (mem "location" false) (mem "placeProperties" false) (mem "targetOfCall" false) (mem "textField" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "editText" false) (mem "fileLines" false) (mem "items" false) (mem "locationText" false) (mem "severityCounts" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "renamedLocs" false))))
(DTypeSig false "defaultLimit" (TyCon "Int"))
(DFunDef false "defaultLimit" () (ELit (LInt 5000)))
(DTypeSig false "limitProperty" (TyTuple (TyCon "String") (TyCon "Json")))
(DFunDef false "limitProperty" () (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most files the checks of dependents may load, before and after each (default ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "defaultLimit")))) (ELit (LString "). What is left out is listed.")))))
(DTypeSig true "renameDescription" (TyCon "String"))
(DFunDef false "renameDescription" () (ELit (LString "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. A comment or a test title that can only be about it follows the rename where it writes the name as code; the other comment and string places stay and are listed.")))
(DTypeSig true "renameSchema" (TyCon "Json"))
(DFunDef false "renameSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "newName"))) (ELit (LString "string"))) (ELit (LString "The new name."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "dryRun"))) (ELit (LString "boolean"))) (ELit (LString "Write nothing and return the edits instead."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "mentions"))) (ELit (LString "boolean"))) (ELit (LString "Whether comments and test titles follow, in files where the word can only be the renamed name. Left out: those that write it as code do. `true`: all of them. `false`: none."))) (EVar "limitProperty")))) (EListLit (ELit (LString "newName")))))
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
(DTypeSig false "deltaReport" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "DeltaReport"))))))))
(DFunDef false "deltaReport" ((PVar "snap") (PVar "edits") (PVar "check") (PVar "isExported") (PVar "listsKept")) (EBlock (DoLet false true (PVar "textBefore") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EVar "textBefore") (EVar "path")))))) (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "delta") "dlKept"))) (DoLet false false (PVar "added") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "delta") "dlGone"))) (DoLet false false (PVar "keptFiles") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EApp (EApp (EVar "take") (EVar "mostKept")) (EVar "kept")))) (DoLet false false (PVar "unclear") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (ETuple (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "u") "ucBefore")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "u") "ucAfter"))))) (EFieldAccess (EVar "delta") "dlUnclear"))) (DoLet false false (PVar "notLoaded") (EFieldAccess (EVar "check") "ccUnchecked")) (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "incompleteOf") (EVar "snap")) (EVar "check")) (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "check") "ccUnknown")))) (DoLet false false (PVar "checked") (EApp (EVar "length") (EFieldAccess (EVar "check") "ccChecked"))) (DoLet false false (PVar "profile") (EMatch (EFieldAccess (EVar "check") "ccProfile") (arm (PCon "Some" (PVar "name")) () (EApp (EVar "JString") (EVar "name"))) (arm (PCon "None") () (EVar "JNull")))) (DoExpr (ERecordCreate "DeltaReport" ((fa "drFields" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "new")) (EVar "added")) (ETuple (ELit (LString "gone")) (EVar "gone")) (ETuple (ELit (LString "unchangedCount")) (EApp (EVar "JInt") (EApp (EVar "mistakes") (EVar "kept")))) (ETuple (ELit (LString "unchanged")) (EVar "keptFiles"))) (EIf (EApp (EVar "isEmpty") (EVar "unclear")) (EListLit) (EListLit (ETuple (ELit (LString "unclear")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "a"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "before")) (EVar "b")) (ETuple (ELit (LString "after")) (EVar "a")))))) (EVar "unclear"))))))) (EListLit (ETuple (ELit (LString "checked")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "entryCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "fileCount")) (EApp (EVar "JInt") (EVar "checked"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccChecked")))) (ETuple (ELit (LString "profile")) (EVar "profile")) (ETuple (ELit (LString "compiler")) (EApp (EVar "JString") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ETuple (ELit (LString "compared")) (EApp (EVar "JBool") (EFieldAccess (EVar "check") "ccCompared")))) (EIf (EVar "isExported") (EListLit (ETuple (ELit (LString "notSearched")) (EApp (EVar "JString") (EApp (EVar "notSearched") (EVar "snap"))))) (EListLit))) (EIf (EApp (EVar "isEmpty") (EVar "notLoaded")) (EListLit) (EListLit (ETuple (ELit (LString "notLoaded")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "notLoaded")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "notLoaded")))))))))))))) (EIf (EApp (EVar "isEmpty") (EApp (EVar "fst") (EVar "missing"))) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EApp (EVar "fst") (EVar "missing")))))))) (fa "drLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "snd") (EVar "missing"))) (EListLit (EIf (EFieldAccess (EVar "check") "ccCompared") (EApp (EApp (EVar "deltaHeadline") (EVar "delta")) (EVar "kept")) (EApp (EVar "afterHeadline") (EVar "kept"))) (EIf (EFieldAccess (EVar "check") "ccCompared") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked before and after, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked after the change, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString ". With no error after it, the project as it was needed no check.")))))) (EIf (EVar "isExported") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "notSearched") (EVar "snap")))) (ELit (LString ".")))) (EListLit))) (EMatch (EVar "notLoaded") (arm (PList) () (EListLit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "paths"))) (DoLet false false (PVar "verb") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "depends")) (ELit (LString "depend")))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "n") (EVar "mostNotLoaded")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "mostNotLoaded"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That check did not load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "other file"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " on the change. The rename reaches them too, and every name in them means what it meant; `medaka_check` with them as `paths` checks their types: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNotLoaded")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "section") (ELit (LString "New"))) (EVar "added"))) (EApp (EApp (EVar "section") (ELit (LString "Gone (ranges in the text before)"))) (EVar "gone"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "b") (PVar "a"))) (EBinOp "++" (EApp (EApp (EVar "section") (ELit (LString "The edited text had these, and has the like now; whether they are the same is not known. Before"))) (EVar "b")) (EApp (EApp (EVar "section") (ELit (LString "After"))) (EVar "a"))))) (EVar "unclear"))) (EIf (EVar "listsKept") (EApp (EApp (EVar "section") (EApp (EApp (EVar "keptTitle") (EFieldAccess (EVar "check") "ccCompared")) (EBinOp ">" (EApp (EVar "length") (EVar "kept")) (EVar "mostKept")))) (EVar "keptFiles")) (EListLit)))))))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "xs"))))
(DTypeSig true "profileText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "profileText" ((PCon "None")) (ELit (LString " and no target profile")))
(DFunDef false "profileText" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString " under the profile ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "afterHeadline" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String")))
(DFunDef false "afterHeadline" ((PList)) (ELit (LString "No diagnostics after the change.")))
(DFunDef false "afterHeadline" ((PVar "kept")) (EBinOp "++" (EBinOp "++" (ELit (LString "No errors after the change, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "kept"))) (ELit (LString "warning"))))) (ELit (LString "."))))
(DTypeSig false "keptTitle" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "keptTitle" ((PCon "True") (PCon "False")) (ELit (LString "Unchanged")))
(DFunDef false "keptTitle" ((PCon "True") (PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "Unchanged, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))))
(DFunDef false "keptTitle" ((PCon "False") (PCon "False")) (ELit (LString "After the change")))
(DFunDef false "keptTitle" ((PCon "False") (PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "After the change, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))))
(DTypeSig false "deltaHeadline" (TyFun (TyCon "Delta") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "deltaHeadline" ((PVar "delta") (PVar "kept")) (EBlock (DoLet false true (PVar "isError") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (DoLet false false (PVar "errors") (EApp (EVar "mistakes") (EApp (EApp (EVar "filter") (EVar "isError")) (EFieldAccess (EVar "delta") "dlNew")))) (DoLet false false (PVar "warnings") (EApp (EVar "mistakes") (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isError"))) (EFieldAccess (EVar "delta") "dlNew")))) (DoLet false false (PVar "added") (EBinOp "+" (EVar "errors") (EVar "warnings"))) (DoLet false false (PVar "possible") (EApp (EVar "mistakes") (EApp (EApp (EVar "filter") (EVar "isError")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "news") (EMatch (ETuple (EVar "added") (EVar "errors")) (arm (PTuple (PLit (LInt 0)) PWild) ((GBool (EBinOp ">" (EVar "possible") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW, on the edited text")))) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "No new diagnostics"))) (arm (PTuple (PVar "n") (PLit (LInt 0))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "new warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) ((GBool (EBinOp "==" (EVar "n") (EVar "e")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EBinOp "-" (EVar "n") (EVar "e"))) (ELit (LString "new warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "unclear") (EMatch (EApp (EVar "length") (EFieldAccess (EVar "delta") "dlUnclear")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "possible") (ELit (LInt 0))) (EBinOp ">" (EVar "added") (ELit (LInt 0)))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "news"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "mistakes") (EFieldAccess (EVar "delta") "dlGone")))) (ELit (LString " gone, "))) (EApp (EVar "$core.display") (EApp (EVar "mistakes") (EVar "kept")))) (ELit (LString " unchanged"))) (EApp (EVar "$core.display") (EVar "unclear"))) (ELit (LString "."))))))
(DTypeSig false "section" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DTypeSig false "loadedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "loadedBy" ((PVar "entries")) (EIf (EBinOp "<=" (EApp (EVar "length") (EVar "entries")) (EVar "mostLoaders")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "entries")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "entries"))))) (ELit (LString " programs and tests")))))
(DTypeSig false "mostLoaders" (TyCon "Int"))
(DFunDef false "mostLoaders" () (ELit (LInt 4)))
(DFunDef false "section" ((PVar "title") (PVar "files")) (EMatch (EApp (EVar "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "files")))) (arm (PList) () (EListLit)) (arm (PVar "entries") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ":"))) (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EVar "entries"))))))
(DTypeSig false "incompleteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "incompleteOf" ((PVar "snap") (PVar "check") (PVar "unknown")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "unknownFiles") (EApp (EVar "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "unknown"))))) (DoLet false false (PVar "parts") (EListLit (EApp (EApp (EApp (EVar "listed") (ELit (LString "programsCheckedAsModules"))) (ELit (LString "these programs were checked as modules only, so whether what their `main` gives can be shown was not judged (`medaka_check` with them as `paths` judges it)"))) (EFieldAccess (EVar "check") "ccAsModules")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedAfter"))) (ELit (LString "after the change the types of these files were not checked, since a name or an import in them or below them does not resolve"))) (EFieldAccess (EVar "check") "ccUntypedAfter")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedBefore"))) (ELit (LString "before the change the types of these files were not checked, so what is new in them may be old"))) (EFieldAccess (EVar "check") "ccUntypedBefore")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "unparsedFiles"))) (ELit (LString "these files do not parse, so whether they depend on the change is not known"))) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "dependentProjects"))) (ELit (LString "these projects depend on this one and were not checked"))) (EFieldAccess (EVar "coverage") "cvDependents")))) (DoLet false false (PVar "whole") (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True"))) (ELit (LString "the project has more files than one call reads")))))) (DoLet false false (PVar "lost") (EIf (EApp (EVar "isEmpty") (EVar "unknownFiles")) (EListLit) (EListLit (ETuple (ETuple (ELit (LString "notSeenAfter")) (EVar "unknown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EApp (EApp (EVar "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "unknownFiles"))))) (ELit (LString " from before cannot be said to be gone, since their files' types were not checked after"))))))) (DoLet false false (PVar "reasons") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "identity")) (EVar "parts")) (EVar "whole")) (EVar "lost"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "reasons")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "reasons"))))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))))))
(DFunDef false "listed" (PWild PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "key") (PVar "why") (PVar "paths")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "length") (EVar "paths"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "paths"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EVar "mostNames")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EVar "mostNames"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (ETuple (ETuple (EVar "key") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "shown")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))
(DTypeSig false "limitOf" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "limitOf" ((PVar "args")) (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "defaultLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args")))))
(DTypeSig false "movesOf" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "movesOf" ((PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "renamedLocs") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig true "renameReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "renameReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "newName"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_rename"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "argumentError") (ELit (LString "medaka_rename: missing argument — give 'newName'")))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "argumentError") (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "new")) (PCon "Ok" (PTuple (PVar "snap") (PVar "target")))) () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "stdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new")) (arm (PCon "Err" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "refused") (EFieldAccess (EVar "r") "rfCode")) (EFieldAccess (EVar "r") "rfWhy")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "r") "rfPlaces"))) (EListLit))) (arm (PCon "Ok" (PVar "found")) () (EBlock (DoLet false false (PVar "plan") (EMatch (EApp (EApp (EVar "get") (ELit (LString "mentions"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PCon "False"))) () (EVar "found")) (arm (PCon "Some" (PCon "JBool" (PCon "True"))) () (EApp (EApp (EVar "withProse") (EVar "True")) (EVar "found"))) (arm PWild () (EApp (EApp (EVar "withProse") (EVar "False")) (EVar "found"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "renamed") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "dryRun"))) (EVar "False")) (EVar "args"))) (EVar "plan")) (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))))))
(DTypeSig true "fieldReaders" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "fieldReaders" ((PVar "toolchain") (PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "readersOf") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "snap")) (EVar "target")))))
(DTypeSig false "renameCheck" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkAfterFirst") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "movesOf") (EVar "edits"))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EVar "delta") "dlNew") (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "untyped") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EVar "isEmpty") (EVar "before")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "mistakes") (EVar "before"))) (ELit (LString "error"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
(DTypeSig false "written" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "written" ((PVar "edits")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feBefore")) (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "e") "fePath")) (EVar "why")))))))) (EVar "edits")))
(DTypeSig false "formattedText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formattedText" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "text")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Some") (EVar "formatted"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "tidied" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "FileEdit") (TyEffect ("IO") None (TyTuple (TyCon "FileEdit") (TyCon "Bool"))))))
(DFunDef false "tidied" ((PVar "located") (PVar "e")) (EMatch (EApp (EVar "formattedText") (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Some" (PVar "after")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "after") (EFieldAccess (EVar "e") "feAfter")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EFieldAccess (EVar "e") "fePath")) (EVar "located")))))) (EIf (EBinOp "/=" (EApp (EVar "formattedText") (EFieldAccess (EVar "e") "feBefore")) (EApp (EVar "Some") (EFieldAccess (EVar "e") "feBefore"))) (ETuple (EVar "e") (EVar "False")) (EIf (EApp (EVar "isSome") (EApp (EVar "formattedParseFault") (EVar "after"))) (ETuple (EVar "e") (EVar "False")) (EIf (EApp (EVar "isSome") (EApp (EVar "pinnedRefusal") (EFieldAccess (EVar "e") "fePath"))) (ETuple (EVar "e") (EVar "False")) (ETuple (ERecordUpdate (EVar "e") ((fa "feAfter" (EVar "after")))) (EVar "True")))))) (arm PWild () (ETuple (EVar "e") (EVar "False")))))
(DTypeSig false "renamed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyFun (TyCon "ChangeCheck") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "renamed" ((PVar "stdlibDir") (PVar "snap") (PVar "dryRun") (PVar "plan") (PVar "check")) (EBlock (DoLet false false (PVar "edits") (EFieldAccess (EVar "plan") "rnEdits")) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "errors"))) (EBlock (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "newErrors"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "errors"))) (ELit (LString "new error"))))) (ELit (LString " (ranges in the renamed text)")))) (EListLit)) (EListLit (ETuple (ELit (LString "new")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EVar "errors"))))))) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EVar "edits")) (EVar "check")) (EFieldAccess (EVar "plan") "rnExported")) (EVar "dryRun"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "fileEditJson")) (EVar "edits"))) (DoLet false false (PVar "mentioned") (EApp (EVar "length") (EFieldAccess (EVar "plan") "rnMentions"))) (DoLet false false (PVar "stale") (EFieldAccess (EVar "plan") "rnStale")) (DoLet false false (PVar "mentions") (EApp (EApp (EVar "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "plan") "rnMentions")))) (DoLet false false (PVar "located") (EApp (EVar "setOf") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "kept")) (EFieldAccess (EApp (EVar "snd") (EVar "kept")) "fdFile"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlKept")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdFile"))) (EFieldAccess (EVar "u") "ucAfter")))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoLet false false (PVar "tidy") (EApp (EApp (EVar "map") (EApp (EVar "tidied") (EVar "located"))) (EVar "edits"))) (DoLet false false (PVar "formatted") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "e") (PVar "moved"))) (EIf (EVar "moved") (EApp (EVar "Some") (EFieldAccess (EVar "e") "fePath")) (EVar "None")))) (EVar "tidy"))) (DoLet false false (PVar "failures") (EIf (EVar "dryRun") (EListLit) (EApp (EVar "written") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "tidy"))))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "renamed")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNames"))) (EBinOp "::" (ETuple (ELit (LString "newName")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNew"))) (EBinOp "::" (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "dryRun")) (EApp (EVar "isEmpty") (EVar "failures"))))) (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (EBinOp "::" (ETuple (ELit (LString "formatted")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "formatted")))) (EBinOp "::" (ETuple (ELit (LString "keptUses")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "plan") "rnKept")))) (EBinOp "::" (ETuple (ELit (LString "mentionCount")) (EApp (EVar "JInt") (EVar "mentioned"))) (EBinOp "::" (ETuple (ELit (LString "mentions")) (EApp (EVar "jArray") (EVar "mentions"))) (EBinOp "::" (ETuple (ELit (LString "mentionsEdited")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "plan") "rnProse")))) (EBinOp "::" (ETuple (ELit (LString "mentionsStale")) (EApp (EVar "JInt") (EApp (EVar "length") (EVar "stale")))) (EFieldAccess (EVar "report") "drFields"))))))))))))) (DoLet false false (PVar "total") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "length") (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits")))) (DoLet false true (PVar "shownOf") (ELam ((PVar "sites")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "mentionText") (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri")) (EVar "s"))))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "sites"))))) (DoLet false false (PVar "others") (EApp (EVar "otherMentions") (EVar "plan"))) (DoLet false false (PVar "followed") (EMatch (EFieldAccess (EVar "plan") "rnProse") (arm (PList) () (EListLit)) (arm (PVar "prose") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The edits include ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "prose"))) (ELit (LString "comment or test-title place"))))) (ELit (LString " where `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` could only be the renamed name."))))))) (DoLet false false (PVar "whyLeft") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "plan") "rnMarked")) (ELit (LString "It is not written as code there and may be a word of a sentence, so it was left: `mentions: true` edits these with the rename.")) (ELit (LString "They were left, as `mentions: false` asked.")))) (DoLet false false (PVar "left") (EMatch (EVar "stale") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` is still in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "stale"))) (ELit (LString "comment or test-title place"))))) (ELit (LString " of files where every `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` of the code "))) (EApp (EVar "$core.display") (EIf (EVar "dryRun") (ELit (LString "would be")) (ELit (LString "was"))))) (ELit (LString " renamed, so it can only be the renamed name. "))) (EApp (EVar "$core.display") (EVar "whyLeft"))) (ELit (LString ""))) (EApp (EVar "shownOf") (EVar "stale")))))) (DoLet false false (PVar "said") (EMatch (EVar "others") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` stays as it is in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "others"))) (ELit (LString "comment or string place"))))) (ELit (LString ", which no rename edits: strings a program reads, a doctest's expected result, and files where `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` is also another name. The first:"))) (EApp (EVar "shownOf") (EVar "others")))))) (DoLet false false (PVar "kept") (EMatch (EFieldAccess (EVar "plan") "rnKept") (arm (PList) () (EListLit)) (arm (PVar "uses") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "uses"))) (ELit (LString "other use"))))) (ELit (LString " of a field `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` read another record or a `Ref`, as the check of each found, and keep the name."))))))) (DoLet false false (PVar "layout") (EMatch (EVar "formatted") (arm (PList) () (EListLit)) (arm PWild ((GBool (EVar "dryRun"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The new name moves lines past the width in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "formatted"))) (ELit (LString "file"))))) (ELit (LString " formatted now. Format after applying the edits (medaka_check with `fix`): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "formatted"))))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The new name moved lines past the width in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "formatted"))) (ELit (LString "file"))))) (ELit (LString " formatted before the rename. Written formatted: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "formatted"))))) (ELit (LString ""))))))) (DoLet false false (PVar "size") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "edit"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "edits"))) (ELit (LString "file"))))) (ELit (LString "")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNames"))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNew"))) (ELit (LString "`")))) (DoLet false false (PVar "lines") (EMatch (EVar "failures") (arm PWild ((GBool (EVar "dryRun"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Would rename ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ". Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EListLit (ELit (LString "Nothing was written (`dryRun`). To make the change, apply all of:")))) (EApp (EApp (EVar "flatMap") (EVar "fileEditLines")) (EVar "files"))) (EVar "layout")) (EVar "followed")) (EVar "left")) (EVar "said")))) (arm (PList) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Renamed ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ", written. Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EBinOp "::" (ELit (LString "Files written:")) (EApp (EApp (EVar "map") (EVar "editedLine")) (EVar "edits")))) (EVar "layout")) (EVar "kept")) (EVar "followed")) (EVar "left")) (EVar "said")))) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RENAMED IN PART: ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "failures"))) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "edits"))))) (ELit (LString " could not be written and are as they were; the others are renamed, so the project does not check until these are done:"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "failures")) (EListLit (ELit (LString "The edits of every file:")))) (EApp (EApp (EVar "flatMap") (EVar "fileEditLines")) (EVar "files"))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "failures")))) (fa "notices" (EListLit)))))))))))
(DTypeSig false "mostSaid" (TyCon "Int"))
(DFunDef false "mostSaid" () (ELit (LInt 10)))
(DTypeSig false "mentionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "mentionText" ((PVar "place")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "text"))) (EVar "place"))) (EVar "asString")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "locationText") (EVar "place")))))
(DTypeSig false "editedLine" (TyFun (TyCon "FileEdit") (TyCon "String")))
(DFunDef false "editedLine" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "fePath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EFieldAccess (EVar "e") "feEdits"))))) (ELit (LString ")"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "cjFileEntry" false) (mem "diagIsError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "groupBy" false) (mem "lookup" false) (mem "take" false))))
(DUse false (UseGroup ("set") ((mem "Set" false) (mem "fromList" false "setOf") (mem "has" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "Refusal" true) (mem "Rename" true) (mem "otherMentions" false) (mem "planRename" false) (mem "readersOf" false) (mem "withProse" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Site" false) (mem "Snapshot" false) (mem "Target" false) (mem "coverageOf" false) (mem "isCurrent" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "Toolchain" true) (mem "checkAfterFirst" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Unclear" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false) (mem "documentUri" false) (mem "intField" false) (mem "location" false) (mem "placeProperties" false) (mem "targetOfCall" false) (mem "textField" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "objectSchema" false) (mem "property" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "editText" false) (mem "fileLines" false) (mem "items" false) (mem "locationText" false) (mem "severityCounts" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true) (mem "renamedLocs" false))))
(DTypeSig false "defaultLimit" (TyCon "Int"))
(DFunDef false "defaultLimit" () (ELit (LInt 5000)))
(DTypeSig false "limitProperty" (TyTuple (TyCon "String") (TyCon "Json")))
(DFunDef false "limitProperty" () (EApp (EApp (EApp (EVar "property") (ELit (LString "limit"))) (ELit (LString "integer"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Most files the checks of dependents may load, before and after each (default ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "defaultLimit")))) (ELit (LString "). What is left out is listed.")))))
(DTypeSig true "renameDescription" (TyCon "String"))
(DFunDef false "renameDescription" () (ELit (LString "Rename a value, type, constructor, field, interface, method, effect or local in the whole project, by binder, and write the files. Use it instead of sed: it is right under shadowing and equal names, and it is checked first. It refuses, writes nothing and says where, if a use would change its meaning or an error would appear. A comment or a test title that can only be about it follows the rename where it writes the name as code; the other comment and string places stay and are listed.")))
(DTypeSig true "renameSchema" (TyCon "Json"))
(DFunDef false "renameSchema" () (EApp (EApp (EVar "objectSchema") (EBinOp "++" (EVar "placeProperties") (EListLit (EApp (EApp (EApp (EVar "property") (ELit (LString "newName"))) (ELit (LString "string"))) (ELit (LString "The new name."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "dryRun"))) (ELit (LString "boolean"))) (ELit (LString "Write nothing and return the edits instead."))) (EApp (EApp (EApp (EVar "property") (ELit (LString "mentions"))) (ELit (LString "boolean"))) (ELit (LString "Whether comments and test titles follow, in files where the word can only be the renamed name. Left out: those that write it as code do. `true`: all of them. `false`: none."))) (EVar "limitProperty")))) (EListLit (ELit (LString "newName")))))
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
(DTypeSig false "deltaReport" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "DeltaReport"))))))))
(DFunDef false "deltaReport" ((PVar "snap") (PVar "edits") (PVar "check") (PVar "isExported") (PVar "listsKept")) (EBlock (DoLet false true (PVar "textBefore") (ELam ((PVar "path")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))) (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EVar "textBefore") (EVar "path")))))) (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "delta") "dlKept"))) (DoLet false false (PVar "added") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "delta") "dlNew"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "delta") "dlGone"))) (DoLet false false (PVar "keptFiles") (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EApp (EApp (EVar "take") (EVar "mostKept")) (EVar "kept")))) (DoLet false false (PVar "unclear") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (ETuple (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "u") "ucBefore")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EFieldAccess (EVar "u") "ucAfter"))))) (EFieldAccess (EVar "delta") "dlUnclear"))) (DoLet false false (PVar "notLoaded") (EFieldAccess (EVar "check") "ccUnchecked")) (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "incompleteOf") (EVar "snap")) (EVar "check")) (EApp (EApp (EVar "findingFiles") (EVar "textBefore")) (EFieldAccess (EVar "check") "ccUnknown")))) (DoLet false false (PVar "checked") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "ccChecked"))) (DoLet false false (PVar "profile") (EMatch (EFieldAccess (EVar "check") "ccProfile") (arm (PCon "Some" (PVar "name")) () (EApp (EVar "JString") (EVar "name"))) (arm (PCon "None") () (EVar "JNull")))) (DoExpr (ERecordCreate "DeltaReport" ((fa "drFields" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "new")) (EVar "added")) (ETuple (ELit (LString "gone")) (EVar "gone")) (ETuple (ELit (LString "unchangedCount")) (EApp (EVar "JInt") (EApp (EVar "mistakes") (EVar "kept")))) (ETuple (ELit (LString "unchanged")) (EVar "keptFiles"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "unclear")) (EListLit) (EListLit (ETuple (ELit (LString "unclear")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "a"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "before")) (EVar "b")) (ETuple (ELit (LString "after")) (EVar "a")))))) (EVar "unclear"))))))) (EListLit (ETuple (ELit (LString "checked")) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "entryCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "ccEntries")))) (ETuple (ELit (LString "fileCount")) (EApp (EVar "JInt") (EVar "checked"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "check") "ccChecked")))) (ETuple (ELit (LString "profile")) (EVar "profile")) (ETuple (ELit (LString "compiler")) (EApp (EVar "JString") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ETuple (ELit (LString "compared")) (EApp (EVar "JBool") (EFieldAccess (EVar "check") "ccCompared")))) (EIf (EVar "isExported") (EListLit (ETuple (ELit (LString "notSearched")) (EApp (EVar "JString") (EApp (EVar "notSearched") (EVar "snap"))))) (EListLit))) (EIf (EApp (EMethodRef "isEmpty") (EVar "notLoaded")) (EListLit) (EListLit (ETuple (ELit (LString "notLoaded")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "notLoaded")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "notLoaded")))))))))))))) (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "fst") (EVar "missing"))) (EListLit) (EListLit (ETuple (ELit (LString "incomplete")) (EApp (EVar "jObject") (EApp (EVar "fst") (EVar "missing")))))))) (fa "drLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "reason")) (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: ")) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ""))))) (EApp (EVar "snd") (EVar "missing"))) (EListLit (EIf (EFieldAccess (EVar "check") "ccCompared") (EApp (EApp (EVar "deltaHeadline") (EVar "delta")) (EVar "kept")) (EApp (EVar "afterHeadline") (EVar "kept"))) (EIf (EFieldAccess (EVar "check") "ccCompared") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked before and after, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString "."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked after the change, with this compiler")) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "ccProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "checked")) (ELit (LString "file"))))) (ELit (LString " of the project, as loaded by "))) (EApp (EVar "$core.display") (EApp (EVar "loadedBy") (EFieldAccess (EVar "check") "ccEntries")))) (ELit (LString ". With no error after it, the project as it was needed no check.")))))) (EIf (EVar "isExported") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "notSearched") (EVar "snap")))) (ELit (LString ".")))) (EListLit))) (EMatch (EVar "notLoaded") (arm (PList) () (EListLit)) (arm (PVar "paths") () (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "paths"))) (DoLet false false (PVar "verb") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "depends")) (ELit (LString "depend")))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "n") (EVar "mostNotLoaded")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "mostNotLoaded"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "That check did not load ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "other file"))))) (ELit (LString " that "))) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString " on the change. The rename reaches them too, and every name in them means what it meant; `medaka_check` with them as `paths` checks their types: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNotLoaded")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "section") (ELit (LString "New"))) (EVar "added"))) (EApp (EApp (EVar "section") (ELit (LString "Gone (ranges in the text before)"))) (EVar "gone"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "b") (PVar "a"))) (EBinOp "++" (EApp (EApp (EVar "section") (ELit (LString "The edited text had these, and has the like now; whether they are the same is not known. Before"))) (EVar "b")) (EApp (EApp (EVar "section") (ELit (LString "After"))) (EVar "a"))))) (EVar "unclear"))) (EIf (EVar "listsKept") (EApp (EApp (EVar "section") (EApp (EApp (EVar "keptTitle") (EFieldAccess (EVar "check") "ccCompared")) (EBinOp ">" (EApp (EMethodRef "length") (EVar "kept")) (EVar "mostKept")))) (EVar "keptFiles")) (EListLit)))))))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "xs"))))
(DTypeSig true "profileText" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")))
(DFunDef false "profileText" ((PCon "None")) (ELit (LString " and no target profile")))
(DFunDef false "profileText" ((PCon "Some" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString " under the profile ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "afterHeadline" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String")))
(DFunDef false "afterHeadline" ((PList)) (ELit (LString "No diagnostics after the change.")))
(DFunDef false "afterHeadline" ((PVar "kept")) (EBinOp "++" (EBinOp "++" (ELit (LString "No errors after the change, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "kept"))) (ELit (LString "warning"))))) (ELit (LString "."))))
(DTypeSig false "keptTitle" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "keptTitle" ((PCon "True") (PCon "False")) (ELit (LString "Unchanged")))
(DFunDef false "keptTitle" ((PCon "True") (PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "Unchanged, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))))
(DFunDef false "keptTitle" ((PCon "False") (PCon "False")) (ELit (LString "After the change")))
(DFunDef false "keptTitle" ((PCon "False") (PCon "True")) (EBinOp "++" (EBinOp "++" (ELit (LString "After the change, the first ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mostKept")))) (ELit (LString ""))))
(DTypeSig false "deltaHeadline" (TyFun (TyCon "Delta") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "deltaHeadline" ((PVar "delta") (PVar "kept")) (EBlock (DoLet false true (PVar "isError") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (DoLet false false (PVar "errors") (EApp (EVar "mistakes") (EApp (EApp (EMethodRef "filter") (EVar "isError")) (EFieldAccess (EVar "delta") "dlNew")))) (DoLet false false (PVar "warnings") (EApp (EVar "mistakes") (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isError"))) (EFieldAccess (EVar "delta") "dlNew")))) (DoLet false false (PVar "added") (EBinOp "+" (EVar "errors") (EVar "warnings"))) (DoLet false false (PVar "possible") (EApp (EVar "mistakes") (EApp (EApp (EMethodRef "filter") (EVar "isError")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "news") (EMatch (ETuple (EVar "added") (EVar "errors")) (arm (PTuple (PLit (LInt 0)) PWild) ((GBool (EBinOp ">" (EVar "possible") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW, on the edited text")))) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "No new diagnostics"))) (arm (PTuple (PVar "n") (PLit (LInt 0))) () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "new warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) ((GBool (EBinOp "==" (EVar "n") (EVar "e")))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString "")))) (arm (PTuple (PVar "n") (PVar "e")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "NEW ERROR"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EBinOp "-" (EVar "n") (EVar "e"))) (ELit (LString "new warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "unclear") (EMatch (EApp (EMethodRef "length") (EFieldAccess (EVar "delta") "dlUnclear")) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "n") ((GBool (EBinOp "&&" (EBinOp ">" (EVar "possible") (ELit (LInt 0))) (EBinOp ">" (EVar "added") (ELit (LInt 0)))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear with "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "possible")) (ELit (LString "ERROR"))))) (ELit (LString " THAT MAY BE NEW")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (ELit (LString ", ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "group"))))) (ELit (LString " unclear")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "news"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "mistakes") (EFieldAccess (EVar "delta") "dlGone")))) (ELit (LString " gone, "))) (EApp (EVar "$core.display") (EApp (EVar "mistakes") (EVar "kept")))) (ELit (LString " unchanged"))) (EApp (EVar "$core.display") (EVar "unclear"))) (ELit (LString "."))))))
(DTypeSig false "section" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DTypeSig false "loadedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "loadedBy" ((PVar "entries")) (EIf (EBinOp "<=" (EApp (EMethodRef "length") (EVar "entries")) (EVar "mostLoaders")) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "entries")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "entries"))))) (ELit (LString " programs and tests")))))
(DTypeSig false "mostLoaders" (TyCon "Int"))
(DFunDef false "mostLoaders" () (ELit (LInt 4)))
(DFunDef false "section" ((PVar "title") (PVar "files")) (EMatch (EApp (EMethodRef "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "files")))) (arm (PList) () (EListLit)) (arm (PVar "entries") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ":"))) (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EVar "entries"))))))
(DTypeSig false "incompleteOf" (TyFun (TyCon "Snapshot") (TyFun (TyCon "ChangeCheck") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "incompleteOf" ((PVar "snap") (PVar "check") (PVar "unknown")) (EBlock (DoLet false false (PVar "coverage") (EApp (EVar "coverageOf") (EVar "snap"))) (DoLet false false (PVar "unknownFiles") (EApp (EMethodRef "toList") (EApp (EApp (EVar "optionOr") (EArrayLit)) (EApp (EVar "asArray") (EVar "unknown"))))) (DoLet false false (PVar "parts") (EListLit (EApp (EApp (EApp (EVar "listed") (ELit (LString "programsCheckedAsModules"))) (ELit (LString "these programs were checked as modules only, so whether what their `main` gives can be shown was not judged (`medaka_check` with them as `paths` judges it)"))) (EFieldAccess (EVar "check") "ccAsModules")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedAfter"))) (ELit (LString "after the change the types of these files were not checked, since a name or an import in them or below them does not resolve"))) (EFieldAccess (EVar "check") "ccUntypedAfter")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "typesNotCheckedBefore"))) (ELit (LString "before the change the types of these files were not checked, so what is new in them may be old"))) (EFieldAccess (EVar "check") "ccUntypedBefore")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "unparsedFiles"))) (ELit (LString "these files do not parse, so whether they depend on the change is not known"))) (EFieldAccess (EVar "coverage") "cvUnparsed")) (EApp (EApp (EApp (EVar "listed") (ELit (LString "dependentProjects"))) (ELit (LString "these projects depend on this one and were not checked"))) (EFieldAccess (EVar "coverage") "cvDependents")))) (DoLet false false (PVar "whole") (EIf (EFieldAccess (EVar "coverage") "cvWhole") (EListLit) (EListLit (ETuple (ETuple (ELit (LString "fileLimitReached")) (EApp (EVar "JBool") (EVar "True"))) (ELit (LString "the project has more files than one call reads")))))) (DoLet false false (PVar "lost") (EIf (EApp (EMethodRef "isEmpty") (EVar "unknownFiles")) (EListLit) (EListLit (ETuple (ETuple (ELit (LString "notSeenAfter")) (EVar "unknown")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "severityCounts") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "items") (ELit (LString "diagnostics")))) (EVar "unknownFiles"))))) (ELit (LString " from before cannot be said to be gone, since their files' types were not checked after"))))))) (DoLet false false (PVar "reasons") (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "parts")) (EVar "whole")) (EVar "lost"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "reasons")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "reasons"))))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Json")) (TyCon "String")))))))
(DFunDef false "listed" (PWild PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "key") (PVar "why") (PVar "paths")) (EBlock (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EVar "paths"))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (EVar "mostNames")) (EVar "paths"))) (DoLet false false (PVar "more") (EIf (EBinOp ">" (EVar "total") (EVar "mostNames")) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "total") (EVar "mostNames"))))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EListLit (ETuple (ETuple (EVar "key") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "count")) (EApp (EVar "JInt") (EVar "total"))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "shown")))))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString ""))))))))
(DTypeSig false "limitOf" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "limitOf" ((PVar "args")) (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "defaultLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args")))))
(DTypeSig false "movesOf" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "movesOf" ((PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "renamedLocs") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig true "renameReply" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "renameReply" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "textField") (ELit (LString "newName"))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "targetOfCall") (ELit (LString "medaka_rename"))) (EVar "session")) (EVar "stdlibDir")) (EVar "args"))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "argumentError") (ELit (LString "medaka_rename: missing argument — give 'newName'")))) (arm (PTuple PWild (PCon "Err" (PVar "why"))) () (EApp (EVar "argumentError") (EVar "why"))) (arm (PTuple (PCon "Some" (PVar "new")) (PCon "Ok" (PTuple (PVar "snap") (PVar "target")))) () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EApp (EVar "limitOf") (EVar "args"))) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "stdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new")) (arm (PCon "Err" (PVar "r")) () (EApp (EApp (EApp (EApp (EVar "refused") (EFieldAccess (EVar "r") "rfCode")) (EFieldAccess (EVar "r") "rfWhy")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EFieldAccess (EVar "r") "rfPlaces"))) (EListLit))) (arm (PCon "Ok" (PVar "found")) () (EBlock (DoLet false false (PVar "plan") (EMatch (EApp (EApp (EVar "get") (ELit (LString "mentions"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PCon "False"))) () (EVar "found")) (arm (PCon "Some" (PCon "JBool" (PCon "True"))) () (EApp (EApp (EVar "withProse") (EVar "True")) (EVar "found"))) (arm PWild () (EApp (EApp (EVar "withProse") (EVar "False")) (EVar "found"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "renamed") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EVar "snap")) (EApp (EApp (EApp (EVar "boolField") (ELit (LString "dryRun"))) (EVar "False")) (EVar "args"))) (EVar "plan")) (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))))))
(DTypeSig true "fieldReaders" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site"))))))))
(DFunDef false "fieldReaders" ((PVar "toolchain") (PVar "snap") (PVar "target")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "readersOf") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "snap")) (EVar "target")))))
(DTypeSig false "renameCheck" (TyFun (TyCon "Toolchain") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkAfterFirst") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "movesOf") (EVar "edits"))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EVar "delta") "dlNew") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "untyped") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EMethodRef "isEmpty") (EVar "before")) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EVar "mistakes") (EVar "before"))) (ELit (LString "error"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
(DTypeSig false "written" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "written" ((PVar "edits")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "e")) (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EFieldAccess (EVar "e") "fePath")) (EFieldAccess (EVar "e") "feBefore")) (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Ok" PWild) () (EVar "None")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "e") "fePath")) (EVar "why")))))))) (EVar "edits")))
(DTypeSig false "formattedText" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formattedText" ((PVar "text")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "text")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "text")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Some") (EVar "formatted"))) (arm (PCon "Err" PWild) () (EVar "None"))))))
(DTypeSig false "tidied" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "FileEdit") (TyEffect ("IO") None (TyTuple (TyCon "FileEdit") (TyCon "Bool"))))))
(DFunDef false "tidied" ((PVar "located") (PVar "e")) (EMatch (EApp (EVar "formattedText") (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "Some" (PVar "after")) ((GBool (EBinOp "&&" (EBinOp "/=" (EVar "after") (EFieldAccess (EVar "e") "feAfter")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EFieldAccess (EVar "e") "fePath")) (EVar "located")))))) (EIf (EBinOp "/=" (EApp (EVar "formattedText") (EFieldAccess (EVar "e") "feBefore")) (EApp (EVar "Some") (EFieldAccess (EVar "e") "feBefore"))) (ETuple (EVar "e") (EVar "False")) (EIf (EApp (EVar "isSome") (EApp (EVar "formattedParseFault") (EVar "after"))) (ETuple (EVar "e") (EVar "False")) (EIf (EApp (EVar "isSome") (EApp (EVar "pinnedRefusal") (EFieldAccess (EVar "e") "fePath"))) (ETuple (EVar "e") (EVar "False")) (ETuple (ERecordUpdate (EVar "e") ((fa "feAfter" (EVar "after")))) (EVar "True")))))) (arm PWild () (ETuple (EVar "e") (EVar "False")))))
(DTypeSig false "renamed" (TyFun (TyCon "String") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Bool") (TyFun (TyCon "Rename") (TyFun (TyCon "ChangeCheck") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "renamed" ((PVar "stdlibDir") (PVar "snap") (PVar "dryRun") (PVar "plan") (PVar "check")) (EBlock (DoLet false false (PVar "edits") (EFieldAccess (EVar "plan") "rnEdits")) (DoLet false false (PVar "errors") (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap"))) (EVar "filesChanged") (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "errors"))) (EBlock (DoLet false true (PVar "textAfter") (ELam ((PVar "path")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "e")) (EBinOp "==" (EFieldAccess (EVar "e") "fePath") (EVar "path")))) (EVar "edits")) (arm (PCon "Some" (PVar "e")) () (EFieldAccess (EVar "e") "feAfter")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refused") (ELit (LString "newErrors"))) (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "errors"))) (ELit (LString "new error"))))) (ELit (LString " (ranges in the renamed text)")))) (EListLit)) (EListLit (ETuple (ELit (LString "new")) (EApp (EApp (EVar "findingFiles") (EVar "textAfter")) (EVar "errors"))))))) (EBlock (DoLet false false (PVar "report") (EApp (EApp (EApp (EApp (EApp (EVar "deltaReport") (EVar "snap")) (EVar "edits")) (EVar "check")) (EFieldAccess (EVar "plan") "rnExported")) (EVar "dryRun"))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "fileEditJson")) (EVar "edits"))) (DoLet false false (PVar "mentioned") (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "rnMentions"))) (DoLet false false (PVar "stale") (EFieldAccess (EVar "plan") "rnStale")) (DoLet false false (PVar "mentions") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri"))) (EApp (EApp (EVar "take") (EVar "mostNames")) (EFieldAccess (EVar "plan") "rnMentions")))) (DoLet false false (PVar "located") (EApp (EVar "setOf") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "kept")) (EFieldAccess (EApp (EVar "snd") (EVar "kept")) "fdFile"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlKept")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "fdFile"))) (EFieldAccess (EVar "u") "ucAfter")))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear"))))) (DoLet false false (PVar "tidy") (EApp (EApp (EMethodRef "map") (EApp (EVar "tidied") (EVar "located"))) (EVar "edits"))) (DoLet false false (PVar "formatted") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "e") (PVar "moved"))) (EIf (EVar "moved") (EApp (EVar "Some") (EFieldAccess (EVar "e") "fePath")) (EVar "None")))) (EVar "tidy"))) (DoLet false false (PVar "failures") (EIf (EVar "dryRun") (EListLit) (EApp (EVar "written") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "tidy"))))) (DoLet false false (PVar "doc") (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "renamed")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNames"))) (EBinOp "::" (ETuple (ELit (LString "newName")) (EApp (EVar "JString") (EFieldAccess (EVar "plan") "rnNew"))) (EBinOp "::" (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "dryRun")) (EApp (EMethodRef "isEmpty") (EVar "failures"))))) (EBinOp "::" (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (EBinOp "::" (ETuple (ELit (LString "formatted")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "formatted")))) (EBinOp "::" (ETuple (ELit (LString "keptUses")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "rnKept")))) (EBinOp "::" (ETuple (ELit (LString "mentionCount")) (EApp (EVar "JInt") (EVar "mentioned"))) (EBinOp "::" (ETuple (ELit (LString "mentions")) (EApp (EVar "jArray") (EVar "mentions"))) (EBinOp "::" (ETuple (ELit (LString "mentionsEdited")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "rnProse")))) (EBinOp "::" (ETuple (ELit (LString "mentionsStale")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EVar "stale")))) (EFieldAccess (EVar "report") "drFields"))))))))))))) (DoLet false false (PVar "total") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "feEdits")))) (EVar "edits")))) (DoLet false true (PVar "shownOf") (ELam ((PVar "sites")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "mentionText") (EApp (EApp (EApp (EVar "location") (EVar "snap")) (EVar "documentUri")) (EVar "s"))))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "sites"))))) (DoLet false false (PVar "others") (EApp (EVar "otherMentions") (EVar "plan"))) (DoLet false false (PVar "followed") (EMatch (EFieldAccess (EVar "plan") "rnProse") (arm (PList) () (EListLit)) (arm (PVar "prose") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The edits include ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "prose"))) (ELit (LString "comment or test-title place"))))) (ELit (LString " where `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` could only be the renamed name."))))))) (DoLet false false (PVar "whyLeft") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "plan") "rnMarked")) (ELit (LString "It is not written as code there and may be a word of a sentence, so it was left: `mentions: true` edits these with the rename.")) (ELit (LString "They were left, as `mentions: false` asked.")))) (DoLet false false (PVar "left") (EMatch (EVar "stale") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` is still in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "stale"))) (ELit (LString "comment or test-title place"))))) (ELit (LString " of files where every `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` of the code "))) (EApp (EVar "$core.display") (EIf (EVar "dryRun") (ELit (LString "would be")) (ELit (LString "was"))))) (ELit (LString " renamed, so it can only be the renamed name. "))) (EApp (EVar "$core.display") (EVar "whyLeft"))) (ELit (LString ""))) (EApp (EVar "shownOf") (EVar "stale")))))) (DoLet false false (PVar "said") (EMatch (EVar "others") (arm (PList) () (EListLit)) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` stays as it is in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "others"))) (ELit (LString "comment or string place"))))) (ELit (LString ", which no rename edits: strings a program reads, a doctest's expected result, and files where `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` is also another name. The first:"))) (EApp (EVar "shownOf") (EVar "others")))))) (DoLet false false (PVar "kept") (EMatch (EFieldAccess (EVar "plan") "rnKept") (arm (PList) () (EListLit)) (arm (PVar "uses") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "uses"))) (ELit (LString "other use"))))) (ELit (LString " of a field `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnOld"))) (ELit (LString "` read another record or a `Ref`, as the check of each found, and keep the name."))))))) (DoLet false false (PVar "layout") (EMatch (EVar "formatted") (arm (PList) () (EListLit)) (arm PWild ((GBool (EVar "dryRun"))) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The new name moves lines past the width in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "formatted"))) (ELit (LString "file"))))) (ELit (LString " formatted now. Format after applying the edits (medaka_check with `fix`): "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "formatted"))))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The new name moved lines past the width in ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "formatted"))) (ELit (LString "file"))))) (ELit (LString " formatted before the rename. Written formatted: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostSaid")) (EVar "formatted"))))) (ELit (LString ""))))))) (DoLet false false (PVar "size") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "edit"))))) (ELit (LString " in "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "edits"))) (ELit (LString "file"))))) (ELit (LString "")))) (DoLet false false (PVar "subject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNames"))) (ELit (LString " to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "plan") "rnNew"))) (ELit (LString "`")))) (DoLet false false (PVar "lines") (EMatch (EVar "failures") (arm PWild ((GBool (EVar "dryRun"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Would rename ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ". Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EVar "kept")) (EListLit (ELit (LString "Nothing was written (`dryRun`). To make the change, apply all of:")))) (EApp (EApp (EDictApp "flatMap") (EVar "fileEditLines")) (EVar "files"))) (EVar "layout")) (EVar "followed")) (EVar "left")) (EVar "said")))) (arm (PList) () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Renamed ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "size"))) (ELit (LString ", written. Every use still means what it meant."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "report") "drLines") (EBinOp "::" (ELit (LString "Files written:")) (EApp (EApp (EMethodRef "map") (EVar "editedLine")) (EVar "edits")))) (EVar "layout")) (EVar "kept")) (EVar "followed")) (EVar "left")) (EVar "said")))) (arm PWild () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "RENAMED IN PART: ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ". "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "failures"))) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "edits"))))) (ELit (LString " could not be written and are as they were; the others are renamed, so the project does not check until these are done:"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "failures")) (EListLit (ELit (LString "The edits of every file:")))) (EApp (EApp (EDictApp "flatMap") (EVar "fileEditLines")) (EVar "files"))))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "lines"))) (EVar "doc"))) (fa "isError" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "failures")))) (fa "notices" (EListLit)))))))))))
(DTypeSig false "mostSaid" (TyCon "Int"))
(DFunDef false "mostSaid" () (ELit (LInt 10)))
(DTypeSig false "mentionText" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "mentionText" ((PVar "place")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "text"))) (EVar "place"))) (EVar "asString")) (arm (PCon "Some" (PVar "text")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "locationText") (EVar "place")))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (arm (PCon "None") () (EApp (EVar "locationText") (EVar "place")))))
(DTypeSig false "editedLine" (TyFun (TyCon "FileEdit") (TyCon "String")))
(DFunDef false "editedLine" ((PVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "fePath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EFieldAccess (EVar "e") "feEdits"))))) (ELit (LString ")"))))
