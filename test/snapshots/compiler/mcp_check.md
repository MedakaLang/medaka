# META
source_lines=601
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_check.mdk — the MCP tool `medaka_check`: its schema, what its arguments
-- ask to be checked, and one answer of the check with the formatting before it and the
-- style findings after it.

import driver.check_json.{checkJsonText, ppCheckJson}
import driver.interface_files.{PreludeInputs(..)}
import driver.profile_select.{carryManifestProfile}
import hash_map as H
import json.{
  Json(..), jObject, jArray, render, parse, get, asString, asInt, asArray,
  asObject
}
import list.{partition, take}
import string as Str
import support.path.{canonicalOrSelf}
import support.util.{joinWith}
import tools.agent_symbols.{Session, newSession}
import tools.fmt.{formattedParseFault}
import tools.lsp_message.{fieldStr}
import tools.mcp_changed.{
  Budget, Change, budgetOf, changeOf, changedSince, checkWithDependents,
  unlookedLines, hasTime, inProject, manifestsByPlace, nothingChanged, placeOf
}
import tools.mcp_format.{fmtFiles}
import tools.mcp_lint.{runLintTool}
import tools.mcp_navigation.{boolField}
import tools.mcp_programs.{checkedEach, startsProgram, checkedPrograms}
import tools.repo_listing.{Base(..), changeUnknown}
import tools.mcp_reply.{
  ReplyBody(..), ToolReply(..), structuredParts, succeeded, toolArgError,
  cannotReadFile, firstUnreadable
}
import tools.mcp_schema.{pathsArg}
import tools.mcp_summary.{diagnosticsSummary, intField, items}
import types.target_profile.{profileName, selectedProfile}

-- inputSchema: exactly one of `file` (path) or `source` (inline text).
export
medakaCheckSchema : Json
medakaCheckSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "file",
        jObject [
          ("type", JString "string"),
          ("description", JString "One .mdk file."),
        ],
      ),
      (
        "paths",
        jObject [
          ("type", JString "array"),
          ("items", jObject [("type", JString "string")]),
          (
            "description",
            JString "Several .mdk files.",
          ),
        ],
      ),
      (
        "dependents",
        jObject [
          ("type", JString "boolean"),
          (
            "description",
            JString
              "With `file` or `paths`: also check the files of the project that depend on them, as the default is where they are in a project. The answer says which it did not reach. `false` checks each file alone, with what it imports.",
          ),
        ],
      ),
      (
        "since",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "With no file: the commit to compare with. Default HEAD; `origin/main` checks a branch's whole change.",
          ),
        ],
      ),
      (
        "fix",
        jObject [
          ("type", JString "boolean"),
          (
            "description",
            JString
              "Format the files in place first, as `medaka fmt --write` does.",
          ),
        ],
      ),
      (
        "lint",
        jObject [
          ("type", JString "boolean"),
          (
            "description",
            JString "Add the style findings of `medaka lint` for the files.",
          ),
        ],
      ),
      (
        "limit",
        jObject [
          ("type", JString "integer"),
          (
            "description",
            JString
              "The most files the checks of dependents may load. Default 5000.",
          ),
        ],
      ),
      (
        "source",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString "Source text instead of a file.",
          ),
        ],
      ),
    ],
  ),
]

-- The answer to a check of `source`, of `file` or `paths`, or of what changed.  A file is
-- read before it is checked, since the import loader reports one it cannot read as an
-- unknown module.
export
runCheckTool : Session -> PreludeInputs -> Json -> <IO> ToolReply
runCheckTool session toolchain args =
  let within = max 0 (optionOr dependentsSeconds (intField "seconds" args))
  runWithin session toolchain args (budgetOf (Some within))

-- `runCheckTool` in what is left of [budget], which the search for what changed
-- draws on as the checks do.
runWithin : Session -> PreludeInputs -> Json -> Budget -> <IO> ToolReply
runWithin session toolchain args budget = match (
  fieldStr "file" args,
  get "paths" args,
  fieldStr "source" args,
)
  (None, None, None) =>
    match changedSince toolchain.pnStdlibDir "." (fieldStr "since" args)
      Err why =>
        toolArgError
          "medaka_check: no `paths` were given, and \{why}, so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."
      Ok change => checkWhatChanged
        args
        " Pass `paths` to check files all the same."
        change
        (said => checkChanged session toolchain budget args said change)
  (Some path, None, None) => checkAsked session toolchain budget args [path]
  (None, Some _, None) => match pathsArg args
    None | Some [] =>
      toolArgError "medaka_check: 'paths' is a non-empty array of strings"
    Some paths => checkAsked session toolchain budget args paths
  (None, None, Some _) if any
    (key => boolField key False args)
    [
      "fix",
      "lint",
      "dependents",
    ] =>
    toolArgError
      "medaka_check: `fix`, `lint` and `dependents` are for files; `source` is text, checked alone"
  (None, None, Some src) =>
    -- Inline source belongs to no project, and this server has analyzed other
    -- projects' files before it.
    bestEffort
      "a check of a file reports an unreadable [target]"
      (carryManifestProfile toolchain.pnStdlibDir "./main.mdk")
    let leftOut = map profileName !selectedProfile
    selectedProfile := None
    let (cj, _) = checkJsonText toolchain src
    let body = DiagnosticFiles (ppCheckJson cj)
    match (leftOut, structuredParts body)
      (Some name, (text, Some doc)) =>
        succeeded
          (Worded
            "\{text}\nThe project's target profile \{name} was not applied: `source` is checked as text of no project."
            (jObject
              (option [] toList (asObject doc)
                ++ [("profileNotApplied", JString name)])))
      _ => succeeded body
  _ =>
    toolArgError
      "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"

-- The answer to a check of [change], what was found to differ from a commit, which
-- [check] makes after the lines it is given.  [otherwise] follows the word that nothing
-- differs, and says how to check files all the same.
checkWhatChanged : Json ->
  String ->
  Change ->
  (List String -> <IO> ToolReply) ->
  <IO> ToolReply
checkWhatChanged args otherwise change check =
  let base = option "HEAD" (b => b.bsName) change.chBase
  let unborn =
    if any (b => b.bsUnborn) change.chBase then
      [
        "The repository has no commit yet, so this compares with the empty tree: every file git does not ignore is in the change.",
      ]
    else
      []
  let nothing =
    "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from \{base}, and none is untracked.\{otherwise}"
  let untouched =
    H.fromList
      (map (link => (link, ())) change.chUnseen
        ++ map (reached => (fst reached, ())) change.chReached)
  let differs path = isNone (H.get path untouched)
  let changed =
    filter differs change.chFiles
      ++ filter differs change.chManifests
      ++ map (path => "\{path} (gone)") change.chGone
      ++ map (path => "\{path} (a link)") (filter differs change.chLinks)
      ++ map (path => "\{path} (a repository of its own)") change.chRepos
  let said =
    if isEmpty changed then
      []
    else
      [
        "Changed: \{joinWith ", " (take mostChangedNamed changed)}\{andMore (length changed - mostChangedNamed)}",
      ]
  if nothingChanged change then
    succeeded (match unlookedLines change
      [] => PlainText (joinWith "\n" (unborn ++ [nothing]))
      lines =>
        Worded
          (joinWith "\n" (unborn ++ [nothing] ++ lines))
          (jObject [
            ("files", jArray []),
            ("incomplete", jArray (map JString lines)),
          ]))
  else
    withStyle True args change.chFiles (() =>
      check (unborn ++ said ++ unlookedLines change))

mostChangedNamed : Int
mostChangedNamed = 20

-- The files the checks of a change may load, a file counted once for each program that
-- reads it.  A test file is a program, so the bound is several of them and what they
-- import.
dependentsLimit : Int
dependentsLimit = 5000

-- How long a call goes on starting checks of dependents, unless it says.  A project's
-- largest programs take most of a minute each to check.
dependentsSeconds : Int
dependentsSeconds = 60

{- | `medaka check --changed`: the answer of a `medaka_check` with no file, for the
   files that differ from the commit [since], the last one when it is None, and
   whether it holds an error.  `Err` says why no check was made. -}
export
checkChangedText : PreludeInputs ->
  Option String ->
  <IO> Result String (String, Bool)
checkChangedText prelude since = do
  let budget = budgetOf (Some wholeDay)
  let args = jObject []
  change <- mapErr
    (changeUnknown since "medaka check <file.mdk>...")
    (changedSince prelude.pnStdlibDir "." since)
  let reply = checkWhatChanged args "" change (said =>
    checkChanged (newSession ()) prelude budget args said change)
  let (text, doc) = structuredParts reply.body
  let hasError =
    any
      (file =>
        any
          (d => andThen (get "severity" d) asInt == Some 1)
          (option [] toList (andThen (get "diagnostics" file) asArray)))
      (option [] toList (andThen (andThen doc (get "files")) asArray))
  if reply.isError then Err text else Ok (text, hasError)

-- A process answers once, so no later call could go on from where a bound of time
-- stopped this one.
wholeDay : Int
wholeDay = 86400

andMore : Int -> String
andMore n = if n > 0 then " and \{intToString n} more" else ""

-- The files the caller named: each as a program of its own, or under `dependents`
-- with the files of its project that depend on it.
checkAsked : Session ->
  PreludeInputs ->
  Budget ->
  Json ->
  List String ->
  <IO> ToolReply
checkAsked session toolchain budget args paths = match firstUnreadable paths
  Some (path, e) => cannotReadFile "medaka_check" path e
  None =>
    let files = distinctFiles paths
    -- A session's check of a project serves what its last one recorded, and a check
    -- of a file alone does not, so the project's is the default.
    let dependents = match get "dependents" args
      Some (JBool asked) => asked
      _ => any (inProject toolchain.pnStdlibDir) files
    withStyle False args files (() =>
      if dependents then
        checkChanged session toolchain budget args [] (changeOf files [])
      else match checkedEach toolchain paths
        Err reply => reply
        Ok made => ToolReply {
          body = DiagnosticFiles made.pcBody,
          isError = hasManifestFault made.pcBody,
          notices = made.pcNotices,
        })

-- A check of [files] with what `fix` and `lint` ask for: the files are formatted
-- before they are checked, and their style findings follow the check's.  Under
-- [says] a check that formats nothing still says which files are not formatted.
withStyle : Bool ->
  Json ->
  List String ->
  (Unit -> <IO> ToolReply) ->
  <IO> ToolReply
withStyle says args files check =
  let fix = boolField "fix" False args
  let formatting =
    if (fix || says) && not (isEmpty files) then
      let reply = fmtFiles (not fix) files
      if fix || reply.isError || wouldChange reply then
        [("format", reply)]
      else
        []
    else
      []
  let checked = check ()
  let style =
    if boolField "lint" False args
      && not checked.isError then match filter parses files
      [] => []
      parsed => [
        (
          "lint",
          runLintTool (jObject [("paths", jArray (map JString parsed))]),
        ),
      ]
    else
      []
  if checked.isError then checked else joined formatting checked style

parses : String -> <IO> Bool
parses path = match readFile path
  Err _ => False
  Ok src => isNone (formattedParseFault src)

wouldChange : ToolReply -> Bool
wouldChange reply =
  any
    (file => get "changed" file == Some (JBool True))
    (option
      []
      toList
      (andThen
        (andThen (snd (structuredParts reply.body)) (get "files"))
        asArray))

-- One answer of a check and of what was done before and after it: the texts in
-- order, each part's document under its name beside the check's own members.
joined : List (String, ToolReply) ->
  ToolReply ->
  List (String, ToolReply) ->
  ToolReply
joined before checked after =
  let parts = before ++ after
  if isEmpty parts then
    checked
  else
    let (text, doc) = structuredParts checked.body
    let titled (name, reply) =
      let said = fst (structuredParts reply.body)
      if name == "lint" then "Style: \{said}" else said
    let own = option [] toList (andThen doc asObject)
    let others =
      filterMap
        ((name, reply) =>
          map (d => (name, d)) (snd (structuredParts reply.body)))
        parts
    ToolReply {
      body =
        Worded
          (joinWith "\n" (map titled before ++ [text] ++ map titled after))
          (jObject (own ++ others)),
      isError = any ((_, reply) => reply.isError) parts,
      notices = checked.notices ++ flatMap ((_, reply) => reply.notices) parts,
    }

-- The check of [change], with the files that depend on its files, after the
-- lines [said] first.
checkChanged : Session ->
  PreludeInputs ->
  Budget ->
  Json ->
  List String ->
  Change ->
  <IO> ToolReply
checkChanged session toolchain budget args said change =
  let limit = max 1 (optionOr dependentsLimit (intField "limit" args))
  let inTime () = hasTime budget
  let found = checkWithDependents session toolchain limit budget "." change
  let alone = checkedPrograms toolchain startsProgram found.cdAlone
  match alone found.cdReaders inTime
    Err reply => reply
    Ok made =>
      let notices = made.pcNotices
      let aloneDoc = match parse made.pcBody
        Ok doc => doc
        Err _ => jObject [("files", jArray [])]
      -- A file checked alone is checked under the manifest of the project
      -- above it, and reads that project's files: an error a part of the
      -- project tells is not told again.
      let told = H.new ()
      each
        (entry =>
          let place =
            placeOf (optionOr "" (andThen (get "file" entry) asString))
          each
            (d => H.insertInPlace (rangeMark place d) () told)
            (errorsIn entry))
        found.cdFiles
      let (own, repeated) = withoutTold told aloneDoc
      let named files =
        "\{joinWith ", " (take 20 files)}\{if length files > 20 then " and \{intToString (length files - 20)} more" else ""}"
      let insideLines = match made.pcInside
        [] => []
        inside => [
          "Checked by a check that started in their own directory: \{named inside}",
        ]
      let apartLine (file, program, line) =
        "\{file}, read by \{program}: \{line}"
      let apartLines = match made.pcApart
        [] => []
        apart =>
          "Not counted as errors. Each file below has no error in the program that reads it, which starts in another directory and reads its imports from there. It has one only when checked as a program of its own:"
            :: map (entry => "  \{apartLine entry}") (take 20 apart)
              ++ (if length apart > 20 then
                ["  and \{intToString (length apart - 20)} more"]
              else
                [])
      let ownLines =
        if isEmpty made.pcChecked then
          []
        else
          aloneLines found.cdUnread made.pcChecked
            ++ insideLines
            ++ (if repeated > 0 && isEmpty (items "files" own) then
              []
            else
              [diagnosticsSummary own])
            ++ (match repeated
              0 => []
              1 => ["1 error of these checks is told above, and not repeated."]
              n => [
                "\{intToString n} errors of these checks are told above, and not repeated.",
              ])
            ++ apartLines
      -- A reader is a check of its own unless another check reads it: those
      -- the call's seconds did not reach are named, before what was found.
      let lateLine which files = match files
        [] => []
        late => [
          "INCOMPLETE: these files \{which} and were NOT checked, the \{intToString (optionOr 0 budget.bgSeconds)} seconds of the call being over (`seconds` gives it more): \{named late}",
        ]
      let (dotLate, bareLate) =
        partition (file => any (== file) found.cdUnread) made.pcLate
      let lateLines =
        lateLine "with no manifest above them read a changed file" bareLate
          ++ lateLine
            "in a dot directory of a project write an import that names what the change reaches"
            dotLate
      -- The checks that found an error are told last.
      let isOwnRed =
        any (entry => not (isEmpty (errorsIn entry))) (items "files" own)
      let checkLines =
        if found.cdErrors > 0 && not isOwnRed then
          ownLines ++ found.cdLines
        else
          found.cdLines ++ ownLines
      let files =
        found.cdFiles ++ option [] toList (andThen (get "files" own) asArray)
      -- The document is all an older client is given, so what the lines say
      -- was not checked, or is not counted, is in it as well.
      let listed key lines =
        if isEmpty lines then [] else [(key, jArray (map JString lines))]
      let incomplete =
        filter (Str.startsWith "INCOMPLETE:") (said ++ lateLines)
          ++ found.cdIncomplete
      ToolReply {
        body =
          Worded
            (joinWith "\n" (said ++ lateLines ++ checkLines))
            (jObject
              ([
                  ("files", jArray files),
                  ("projects", jArray found.cdProjects),
                ]
                ++ listed "incomplete" incomplete
                ++ listed "notCounted" (map apartLine made.pcApart))),
        isError = manifestFaultAmong files,
        notices = notices,
      }

-- Why each of [checked] was checked alone: no manifest is above it, or the
-- project above it did not read it, being one of [unread].
aloneLines : List String -> List String -> List String
aloneLines unread checked =
  let (left, bare) = partition (file => any (== file) unread) checked
  let line why files = match files
    [] => []
    [file] => ["Checked alone, \{why "it"}: \{file}"]
    _ => ["Checked alone, \{why "them"}: \{joinWith ", " files}"]
  line (which => "with no project manifest above \{which}") bare
    ++ line
      (which =>
        "as the project above \{which} did not read \{which}, its walk having left \{which} out or stopped first")
      left

-- The errors of one file's member of a `{"files": [...]}` document.
errorsIn : Json -> List Json
errorsIn entry =
  filter
    (d => andThen (get "severity" d) asInt == Some 1)
    (option [] toList (andThen (get "diagnostics" entry) asArray))

-- What marks one error among those of several checks, whatever path each
-- names its file by: the file's place, the error's range, its code and what
-- it says (`manifestsByPlace`).
rangeMark : String -> Json -> <IO> String
rangeMark place d =
  let text key = optionOr "" (andThen (get key d) asString)
  "\{place}\t\{option "" render (get "range" d)}\t\{text "code"}\t\{manifestsByPlace (text "message")}"

-- The `{"files": [...]}` document [doc] without the errors [told] holds, and
-- how many they were.  A file left with no diagnostic by that is left out: it
-- is not one the check found nothing in.
withoutTold : H.HashMap String Unit -> Json -> <IO> (Json, Int)
withoutTold told doc =
  let dropped = Ref 0
  let kept entry =
    let place = placeOf (optionOr "" (andThen (get "file" entry) asString))
    let isTold d =
      andThen (get "severity" d) asInt == Some 1
        && isSome (H.get (rangeMark place d) told)
    let all = option [] toList (andThen (get "diagnostics" entry) asArray)
    let left = filter (d => not (isTold d)) all
    dropped := !dropped + (length all - length left)
    if isEmpty left && not (isEmpty all) then
      None
    else
      Some (withMember "diagnostics" (jArray left) entry)
  let files =
    filterMap kept (option [] toList (andThen (get "files" doc) asArray))
  (withMember "files" (jArray files) doc, !dropped)

-- The object [j] with its member [key] set to [value].
withMember : String -> Json -> Json -> Json
withMember key value (JObject members) =
  jObject
    (map ((k, v) => if k == key then (k, value) else (k, v)) (toList members))
withMember _ _ j = j

-- Whether a `{"files": [...]}` document holds a fault of a project's manifest.  No
-- file of such a project was checked, so the call was not done: its diagnostic says
-- why, and is no report on the sources.
hasManifestFault : String -> Bool
hasManifestFault document = match parse document
  Err _ => False
  Ok doc =>
    manifestFaultAmong (option [] toList (andThen (get "files" doc) asArray))

-- Whether one of the `{"file", "diagnostics"}` entries [files] holds such a fault.
manifestFaultAmong : List Json -> Bool
manifestFaultAmong = any (file =>
  any
    (d => get "code" d == Some (JString "R-PACKAGE-MANIFEST"))
    (option [] toList (andThen (get "diagnostics" file) asArray)))

-- [paths] without a second spelling of a file.
distinctFiles : List String -> <IO> List String
distinctFiles paths =
  let seen = H.new ()
  filter
    (path =>
      let key = canonicalOrSelf path
      let isFirst = isNone (H.get key seen)
      H.insertInPlace key () seen
      isFirst)
    paths
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "checkJsonText" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "take" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "Budget" false) (mem "Change" false) (mem "budgetOf" false) (mem "changeOf" false) (mem "changedSince" false) (mem "checkWithDependents" false) (mem "unlookedLines" false) (mem "hasTime" false) (mem "inProject" false) (mem "manifestsByPlace" false) (mem "nothingChanged" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_format") ((mem "fmtFiles" false))))
(DUse false (UseGroup ("tools" "mcp_lint") ((mem "runLintTool" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false))))
(DUse false (UseGroup ("tools" "mcp_programs") ((mem "checkedEach" false) (mem "startsProgram" false) (mem "checkedPrograms" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Base" true) (mem "changeUnknown" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true) (mem "structuredParts" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false) (mem "firstUnreadable" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "pathsArg" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "diagnosticsSummary" false) (mem "intField" false) (mem "items" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DTypeSig true "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "One .mdk file."))))))) (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Several .mdk files."))))))) (ETuple (ELit (LString "dependents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With `file` or `paths`: also check the files of the project that depend on them, as the default is where they are in a project. The answer says which it did not reach. `false` checks each file alone, with what it imports."))))))) (ETuple (ELit (LString "since")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With no file: the commit to compare with. Default HEAD; `origin/main` checks a branch's whole change."))))))) (ETuple (ELit (LString "fix")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Format the files in place first, as `medaka fmt --write` does."))))))) (ETuple (ELit (LString "lint")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Add the style findings of `medaka lint` for the files."))))))) (ETuple (ELit (LString "limit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The most files the checks of dependents may load. Default 5000."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Source text instead of a file.")))))))))))))
(DTypeSig true "runCheckTool" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runCheckTool" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "within") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "optionOr") (EVar "dependentsSeconds")) (EApp (EApp (EVar "intField") (ELit (LString "seconds"))) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runWithin") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EApp (EVar "budgetOf") (EApp (EVar "Some") (EVar "within")))))))
(DTypeSig false "runWithin" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Budget") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runWithin" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "budget")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "changedSince") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (ELit (LString "."))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_check: no `paths` were given, and ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."))))) (arm (PCon "Ok" (PVar "change")) () (EApp (EApp (EApp (EApp (EVar "checkWhatChanged") (EVar "args")) (ELit (LString " Pass `paths` to check files all the same."))) (EVar "change")) (ELam ((PVar "said")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EVar "said")) (EVar "change"))))))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None") (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EListLit (EVar "path")))) (arm (PTuple (PCon "None") (PCon "Some" PWild) (PCon "None")) () (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: 'paths' is a non-empty array of strings")))) (arm (PCon "Some" (PVar "paths")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EVar "paths"))))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "boolField") (EVar "key")) (EVar "False")) (EVar "args")))) (EListLit (ELit (LString "fix")) (ELit (LString "lint")) (ELit (LString "dependents")))))) (EApp (EVar "toolArgError") (ELit (LString "medaka_check: `fix`, `lint` and `dependents` are for files; `source` is text, checked alone")))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a check of a file reports an unreadable [target]"))) (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (ELit (LString "./main.mdk"))))) (DoLet false false (PVar "leftOut") (EApp (EApp (EVar "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EVar "checkJsonText") (EVar "toolchain")) (EVar "src"))) (DoLet false false (PVar "body") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EMatch (ETuple (EVar "leftOut") (EApp (EVar "structuredParts") (EVar "body"))) (arm (PTuple (PCon "Some" (PVar "name")) (PTuple (PVar "text") (PCon "Some" (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\nThe project's target profile "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " was not applied: `source` is checked as text of no project.")))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EVar "asObject") (EVar "doc"))) (EListLit (ETuple (ELit (LString "profileNotApplied")) (EApp (EVar "JString") (EVar "name"))))))))) (arm PWild () (EApp (EVar "succeeded") (EVar "body"))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"))))))
(DTypeSig false "checkWhatChanged" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "checkWhatChanged" ((PVar "args") (PVar "otherwise") (PVar "change") (PVar "check")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "option") (ELit (LString "HEAD"))) (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bsName"))) (EFieldAccess (EVar "change") "chBase"))) (DoLet false false (PVar "unborn") (EIf (EApp (EApp (EVar "any") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bsUnborn"))) (EFieldAccess (EVar "change") "chBase")) (EListLit (ELit (LString "The repository has no commit yet, so this compares with the empty tree: every file git does not ignore is in the change."))) (EListLit))) (DoLet false false (PVar "nothing") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ", and none is untracked."))) (EApp (EVar "$core.display") (EVar "otherwise"))) (ELit (LString "")))) (DoLet false false (PVar "untouched") (EApp (EVar "H.fromList") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "link")) (ETuple (EVar "link") (ELit LUnit)))) (EFieldAccess (EVar "change") "chUnseen")) (EApp (EApp (EVar "map") (ELam ((PVar "reached")) (ETuple (EApp (EVar "fst") (EVar "reached")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chReached"))))) (DoLet false true (PVar "differs") (ELam ((PVar "path")) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "path")) (EVar "untouched"))))) (DoLet false false (PVar "changed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chFiles")) (EApp (EApp (EVar "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chManifests"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (gone)"))))) (EFieldAccess (EVar "change") "chGone"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a link)"))))) (EApp (EApp (EVar "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a repository of its own)"))))) (EFieldAccess (EVar "change") "chRepos")))) (DoLet false false (PVar "said") (EIf (EApp (EVar "isEmpty") (EVar "changed")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Changed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostChangedNamed")) (EVar "changed"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "andMore") (EBinOp "-" (EApp (EVar "length") (EVar "changed")) (EVar "mostChangedNamed"))))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EVar "nothingChanged") (EVar "change")) (EApp (EVar "succeeded") (EMatch (EApp (EVar "unlookedLines") (EVar "change")) (arm (PList) () (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EVar "unborn") (EListLit (EVar "nothing")))))) (arm (PVar "lines") () (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EVar "unborn") (EListLit (EVar "nothing"))) (EVar "lines")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "incomplete")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "lines")))))))))) (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "True")) (EVar "args")) (EFieldAccess (EVar "change") "chFiles")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EBinOp "++" (EBinOp "++" (EVar "unborn") (EVar "said")) (EApp (EVar "unlookedLines") (EVar "change"))))))))))
(DTypeSig false "mostChangedNamed" (TyCon "Int"))
(DFunDef false "mostChangedNamed" () (ELit (LInt 20)))
(DTypeSig false "dependentsLimit" (TyCon "Int"))
(DFunDef false "dependentsLimit" () (ELit (LInt 5000)))
(DTypeSig false "dependentsSeconds" (TyCon "Int"))
(DFunDef false "dependentsSeconds" () (ELit (LInt 60)))
(DTypeSig true "checkChangedText" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool")))))))
(DFunDef false "checkChangedText" ((PVar "prelude") (PVar "since")) (ELet false (PVar "budget") (EApp (EVar "budgetOf") (EApp (EVar "Some") (EVar "wholeDay"))) (ELet false (PVar "args") (EApp (EVar "jObject") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "changeUnknown") (EVar "since")) (ELit (LString "medaka check <file.mdk>...")))) (EApp (EApp (EApp (EVar "changedSince") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (ELit (LString "."))) (EVar "since")))) (ELam ((PVar "change")) (ELet false (PVar "reply") (EApp (EApp (EApp (EApp (EVar "checkWhatChanged") (EVar "args")) (ELit (LString ""))) (EVar "change")) (ELam ((PVar "said")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EApp (EVar "newSession") (ELit LUnit))) (EVar "prelude")) (EVar "budget")) (EVar "args")) (EVar "said")) (EVar "change")))) (ELet false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")) (ELet false (PVar "hasError") (EApp (EApp (EVar "any") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EVar "doc")) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))) (EIf (EFieldAccess (EVar "reply") "isError") (EApp (EVar "Err") (EVar "text")) (EApp (EVar "Ok") (ETuple (EVar "text") (EVar "hasError"))))))))))))
(DTypeSig false "wholeDay" (TyCon "Int"))
(DFunDef false "wholeDay" () (ELit (LInt 86400)))
(DTypeSig false "andMore" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "andMore" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more"))) (ELit (LString ""))))
(DTypeSig false "checkAsked" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Budget") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "checkAsked" ((PVar "session") (PVar "toolchain") (PVar "budget") (PVar "args") (PVar "paths")) (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "paths"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EApp (EVar "get") (ELit (LString "dependents"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "asked"))) () (EVar "asked")) (arm PWild () (EApp (EApp (EVar "any") (EApp (EVar "inProject") (EFieldAccess (EVar "toolchain") "pnStdlibDir"))) (EVar "files"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "False")) (EVar "args")) (EVar "files")) (ELam ((PLit LUnit)) (EIf (EVar "dependents") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EListLit)) (EApp (EApp (EVar "changeOf") (EVar "files")) (EListLit))) (EMatch (EApp (EApp (EVar "checkedEach") (EVar "toolchain")) (EVar "paths")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EFieldAccess (EVar "made") "pcBody"))) (fa "isError" (EApp (EVar "hasManifestFault") (EFieldAccess (EVar "made") "pcBody"))) (fa "notices" (EFieldAccess (EVar "made") "pcNotices"))))))))))))))
(DTypeSig false "withStyle" (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "withStyle" ((PVar "says") (PVar "args") (PVar "files") (PVar "check")) (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "fix"))) (EVar "False")) (EVar "args"))) (DoLet false false (PVar "formatting") (EIf (EBinOp "&&" (EBinOp "||" (EVar "fix") (EVar "says")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "files")))) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EVar "fmtFiles") (EApp (EVar "not") (EVar "fix"))) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "fix") (EFieldAccess (EVar "reply") "isError")) (EApp (EVar "wouldChange") (EVar "reply"))) (EListLit (ETuple (ELit (LString "format")) (EVar "reply"))) (EListLit)))) (EListLit))) (DoLet false false (PVar "checked") (EApp (EVar "check") (ELit LUnit))) (DoLet false false (PVar "style") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "boolField") (ELit (LString "lint"))) (EVar "False")) (EVar "args")) (EApp (EVar "not") (EFieldAccess (EVar "checked") "isError"))) (EMatch (EApp (EApp (EVar "filter") (EVar "parses")) (EVar "files")) (arm (PList) () (EListLit)) (arm (PVar "parsed") () (EListLit (ETuple (ELit (LString "lint")) (EApp (EVar "runLintTool") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "parsed"))))))))))) (EListLit))) (DoExpr (EIf (EFieldAccess (EVar "checked") "isError") (EVar "checked") (EApp (EApp (EApp (EVar "joined") (EVar "formatting")) (EVar "checked")) (EVar "style"))))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "parses" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "isNone") (EApp (EVar "formattedParseFault") (EVar "src"))))))
(DTypeSig false "wouldChange" (TyFun (TyCon "ToolReply") (TyCon "Bool")))
(DFunDef false "wouldChange" ((PVar "reply")) (EApp (EApp (EVar "any") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "changed"))) (EVar "file")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyFun (TyCon "ToolReply") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyCon "ToolReply")))))
(DFunDef false "joined" ((PVar "before") (PVar "checked") (PVar "after")) (EBlock (DoLet false false (PVar "parts") (EBinOp "++" (EVar "before") (EVar "after"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "parts")) (EVar "checked") (EBlock (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "checked") "body"))) (DoLet false true (PVar "titled") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EBlock (DoLet false false (PVar "said") (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "lint"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Style: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said")))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EVar "doc")) (EVar "asObject")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))))) (EVar "parts"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "titled")) (EVar "before")) (EListLit (EVar "text"))) (EApp (EApp (EVar "map") (EVar "titled")) (EVar "after"))))) (EApp (EVar "jObject") (EBinOp "++" (EVar "own") (EVar "others"))))) (fa "isError" (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "isError"))) (EVar "parts"))) (fa "notices" (EBinOp "++" (EFieldAccess (EVar "checked") "notices") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "notices"))) (EVar "parts"))))))))))))
(DTypeSig false "checkChanged" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Budget") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "ToolReply")))))))))
(DFunDef false "checkChanged" ((PVar "session") (PVar "toolchain") (PVar "budget") (PVar "args") (PVar "said") (PVar "change")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "dependentsLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args"))))) (DoLet false true (PVar "inTime") (ELam ((PLit LUnit)) (EApp (EVar "hasTime") (EVar "budget")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkWithDependents") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "budget")) (ELit (LString "."))) (EVar "change"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (EVar "startsProgram")) (EFieldAccess (EVar "found") "cdAlone"))) (DoExpr (EMatch (EApp (EApp (EVar "alone") (EFieldAccess (EVar "found") "cdReaders")) (EVar "inTime")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (EBlock (DoLet false false (PVar "notices") (EFieldAccess (EVar "made") "pcNotices")) (DoLet false false (PVar "aloneDoc") (EMatch (EApp (EVar "parse") (EFieldAccess (EVar "made") "pcBody")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" PWild) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit)))))))) (DoLet false false (PVar "told") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "told")))) (EApp (EVar "errorsIn") (EVar "entry"))))))) (EFieldAccess (EVar "found") "cdFiles"))) (DoLet false false (PTuple (PVar "own") (PVar "repeated")) (EApp (EApp (EVar "withoutTold") (EVar "told")) (EVar "aloneDoc"))) (DoLet false true (PVar "named") (ELam ((PVar "files")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "files")) (ELit (LInt 20))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (ELit (LInt 20)))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "insideLines") (EMatch (EFieldAccess (EVar "made") "pcInside") (arm (PList) () (EListLit)) (arm (PVar "inside") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Checked by a check that started in their own directory: ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "inside")))) (ELit (LString ""))))))) (DoLet false true (PVar "apartLine") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ", read by "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (DoLet false false (PVar "apartLines") (EMatch (EFieldAccess (EVar "made") "pcApart") (arm (PList) () (EListLit)) (arm (PVar "apart") () (EBinOp "::" (ELit (LString "Not counted as errors. Each file below has no error in the program that reads it, which starts in another directory and reads its imports from there. It has one only when checked as a program of its own:")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "apartLine") (EVar "entry")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "apart"))) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "apart")) (ELit (LInt 20))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "apart")) (ELit (LInt 20)))))) (ELit (LString " more")))) (EListLit))))))) (DoLet false false (PVar "ownLines") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "made") "pcChecked")) (EListLit) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "aloneLines") (EFieldAccess (EVar "found") "cdUnread")) (EFieldAccess (EVar "made") "pcChecked")) (EVar "insideLines")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "repeated") (ELit (LInt 0))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (EListLit) (EListLit (EApp (EVar "diagnosticsSummary") (EVar "own"))))) (EMatch (EVar "repeated") (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 error of these checks is told above, and not repeated.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " errors of these checks are told above, and not repeated."))))))) (EVar "apartLines")))) (DoLet false true (PVar "lateLine") (ELam ((PVar "which")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PVar "late") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " and were NOT checked, the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "budget") "bgSeconds"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "late")))) (ELit (LString ""))))))))) (DoLet false false (PTuple (PVar "dotLate") (PVar "bareLate")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EFieldAccess (EVar "found") "cdUnread")))) (EFieldAccess (EVar "made") "pcLate"))) (DoLet false false (PVar "lateLines") (EBinOp "++" (EApp (EApp (EVar "lateLine") (ELit (LString "with no manifest above them read a changed file"))) (EVar "bareLate")) (EApp (EApp (EVar "lateLine") (ELit (LString "in a dot directory of a project write an import that names what the change reaches"))) (EVar "dotLate")))) (DoLet false false (PVar "isOwnRed") (EApp (EApp (EVar "any") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EVar "errorsIn") (EVar "entry")))))) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (DoLet false false (PVar "checkLines") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "found") "cdErrors") (ELit (LInt 0))) (EApp (EVar "not") (EVar "isOwnRed"))) (EBinOp "++" (EVar "ownLines") (EFieldAccess (EVar "found") "cdLines")) (EBinOp "++" (EFieldAccess (EVar "found") "cdLines") (EVar "ownLines")))) (DoLet false false (PVar "files") (EBinOp "++" (EFieldAccess (EVar "found") "cdFiles") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "own"))) (EVar "asArray"))))) (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "lines")) (EIf (EApp (EVar "isEmpty") (EVar "lines")) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "lines"))))))))) (DoLet false false (PVar "incomplete") (EBinOp "++" (EApp (EApp (EVar "filter") (EApp (EVar "Str.startsWith") (ELit (LString "INCOMPLETE:")))) (EBinOp "++" (EVar "said") (EVar "lateLines"))) (EFieldAccess (EVar "found") "cdIncomplete"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EVar "checkLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EFieldAccess (EVar "found") "cdProjects")))) (EApp (EApp (EVar "listed") (ELit (LString "incomplete"))) (EVar "incomplete"))) (EApp (EApp (EVar "listed") (ELit (LString "notCounted"))) (EApp (EApp (EVar "map") (EVar "apartLine")) (EFieldAccess (EVar "made") "pcApart"))))))) (fa "isError" (EApp (EVar "manifestFaultAmong") (EVar "files"))) (fa "notices" (EVar "notices")))))))))))
(DTypeSig false "aloneLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aloneLines" ((PVar "unread") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "unread")))) (EVar "checked"))) (DoLet false true (PVar "line") (ELam ((PVar "why")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PList (PVar "file")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "it"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "them"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "files")))) (ELit (LString ""))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (ELit (LString "with no project manifest above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))) (EVar "bare")) (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "as the project above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " did not read "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ", its walk having left "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " out or stopped first"))))) (EVar "left"))))))
(DTypeSig false "errorsIn" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "errorsIn" ((PVar "entry")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))
(DTypeSig false "rangeMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rangeMark" ((PVar "place") (PVar "d")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asString"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "render")) (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "code"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EApp (EVar "text") (ELit (LString "message")))))) (ELit (LString ""))))))
(DTypeSig false "withoutTold" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "withoutTold" ((PVar "told") (PVar "doc")) (EBlock (DoLet false false (PVar "dropped") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "kept") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoLet false true (PVar "isTold") (ELam ((PVar "d")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (EVar "told")))))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isTold") (EVar "d"))))) (EVar "all"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "dropped")) (EBinOp "+" (EUnOp "!" (EVar "dropped")) (EBinOp "-" (EApp (EVar "length") (EVar "all")) (EApp (EVar "length") (EVar "left")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "left")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "all")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withMember") (ELit (LString "diagnostics"))) (EApp (EVar "jArray") (EVar "left"))) (EVar "entry")))))))) (DoLet false false (PVar "files") (EApp (EApp (EVar "filterMap") (EVar "kept")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "withMember") (ELit (LString "files"))) (EApp (EVar "jArray") (EVar "files"))) (EVar "doc")) (EUnOp "!" (EVar "dropped"))))))
(DTypeSig false "withMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "withMember" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (ETuple (EVar "k") (EVar "value")) (ETuple (EVar "k") (EVar "v"))))) (EApp (EVar "toList") (EVar "members")))))
(DFunDef false "withMember" (PWild PWild (PVar "j")) (EVar "j"))
(DTypeSig false "hasManifestFault" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasManifestFault" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EVar "manifestFaultAmong") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "manifestFaultAmong" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Bool")))
(DFunDef false "manifestFaultAmong" () (EApp (EVar "any") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "code"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "R-PACKAGE-MANIFEST"))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctFiles" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "checkJsonText" false) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "take" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formattedParseFault" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "Budget" false) (mem "Change" false) (mem "budgetOf" false) (mem "changeOf" false) (mem "changedSince" false) (mem "checkWithDependents" false) (mem "unlookedLines" false) (mem "hasTime" false) (mem "inProject" false) (mem "manifestsByPlace" false) (mem "nothingChanged" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_format") ((mem "fmtFiles" false))))
(DUse false (UseGroup ("tools" "mcp_lint") ((mem "runLintTool" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "boolField" false))))
(DUse false (UseGroup ("tools" "mcp_programs") ((mem "checkedEach" false) (mem "startsProgram" false) (mem "checkedPrograms" false))))
(DUse false (UseGroup ("tools" "repo_listing") ((mem "Base" true) (mem "changeUnknown" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" true) (mem "structuredParts" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false) (mem "firstUnreadable" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "pathsArg" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "diagnosticsSummary" false) (mem "intField" false) (mem "items" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "profileName" false) (mem "selectedProfile" false))))
(DTypeSig true "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "One .mdk file."))))))) (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Several .mdk files."))))))) (ETuple (ELit (LString "dependents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With `file` or `paths`: also check the files of the project that depend on them, as the default is where they are in a project. The answer says which it did not reach. `false` checks each file alone, with what it imports."))))))) (ETuple (ELit (LString "since")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With no file: the commit to compare with. Default HEAD; `origin/main` checks a branch's whole change."))))))) (ETuple (ELit (LString "fix")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Format the files in place first, as `medaka fmt --write` does."))))))) (ETuple (ELit (LString "lint")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Add the style findings of `medaka lint` for the files."))))))) (ETuple (ELit (LString "limit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The most files the checks of dependents may load. Default 5000."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Source text instead of a file.")))))))))))))
(DTypeSig true "runCheckTool" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runCheckTool" ((PVar "session") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "within") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EVar "optionOr") (EVar "dependentsSeconds")) (EApp (EApp (EVar "intField") (ELit (LString "seconds"))) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runWithin") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EApp (EVar "budgetOf") (EApp (EVar "Some") (EVar "within")))))))
(DTypeSig false "runWithin" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyFun (TyCon "Budget") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runWithin" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "budget")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "changedSince") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (ELit (LString "."))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_check: no `paths` were given, and ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."))))) (arm (PCon "Ok" (PVar "change")) () (EApp (EApp (EApp (EApp (EVar "checkWhatChanged") (EVar "args")) (ELit (LString " Pass `paths` to check files all the same."))) (EVar "change")) (ELam ((PVar "said")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EVar "said")) (EVar "change"))))))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None") (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EListLit (EVar "path")))) (arm (PTuple (PCon "None") (PCon "Some" PWild) (PCon "None")) () (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: 'paths' is a non-empty array of strings")))) (arm (PCon "Some" (PVar "paths")) () (EApp (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EVar "paths"))))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "boolField") (EVar "key")) (EVar "False")) (EVar "args")))) (EListLit (ELit (LString "fix")) (ELit (LString "lint")) (ELit (LString "dependents")))))) (EApp (EVar "toolArgError") (ELit (LString "medaka_check: `fix`, `lint` and `dependents` are for files; `source` is text, checked alone")))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a check of a file reports an unreadable [target]"))) (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (ELit (LString "./main.mdk"))))) (DoLet false false (PVar "leftOut") (EApp (EApp (EMethodRef "map") (EVar "profileName")) (EUnOp "!" (EVar "selectedProfile")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EVar "checkJsonText") (EVar "toolchain")) (EVar "src"))) (DoLet false false (PVar "body") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj")))) (DoExpr (EMatch (ETuple (EVar "leftOut") (EApp (EVar "structuredParts") (EVar "body"))) (arm (PTuple (PCon "Some" (PVar "name")) (PTuple (PVar "text") (PCon "Some" (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "\nThe project's target profile "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " was not applied: `source` is checked as text of no project.")))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EVar "asObject") (EVar "doc"))) (EListLit (ETuple (ELit (LString "profileNotApplied")) (EApp (EVar "JString") (EVar "name"))))))))) (arm PWild () (EApp (EVar "succeeded") (EVar "body"))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"))))))
(DTypeSig false "checkWhatChanged" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "checkWhatChanged" ((PVar "args") (PVar "otherwise") (PVar "change") (PVar "check")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "option") (ELit (LString "HEAD"))) (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bsName"))) (EFieldAccess (EVar "change") "chBase"))) (DoLet false false (PVar "unborn") (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bsUnborn"))) (EFieldAccess (EVar "change") "chBase")) (EListLit (ELit (LString "The repository has no commit yet, so this compares with the empty tree: every file git does not ignore is in the change."))) (EListLit))) (DoLet false false (PVar "nothing") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from ")) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ", and none is untracked."))) (EApp (EVar "$core.display") (EVar "otherwise"))) (ELit (LString "")))) (DoLet false false (PVar "untouched") (EApp (EVar "H.fromList") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "link")) (ETuple (EVar "link") (ELit LUnit)))) (EFieldAccess (EVar "change") "chUnseen")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "reached")) (ETuple (EApp (EVar "fst") (EVar "reached")) (ELit LUnit)))) (EFieldAccess (EVar "change") "chReached"))))) (DoLet false true (PVar "differs") (ELam ((PVar "path")) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "path")) (EVar "untouched"))))) (DoLet false false (PVar "changed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chFiles")) (EApp (EApp (EMethodRef "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chManifests"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (gone)"))))) (EFieldAccess (EVar "change") "chGone"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a link)"))))) (EApp (EApp (EMethodRef "filter") (EVar "differs")) (EFieldAccess (EVar "change") "chLinks")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a repository of its own)"))))) (EFieldAccess (EVar "change") "chRepos")))) (DoLet false false (PVar "said") (EIf (EApp (EMethodRef "isEmpty") (EVar "changed")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Changed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostChangedNamed")) (EVar "changed"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "andMore") (EBinOp "-" (EApp (EMethodRef "length") (EVar "changed")) (EVar "mostChangedNamed"))))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EVar "nothingChanged") (EVar "change")) (EApp (EVar "succeeded") (EMatch (EApp (EVar "unlookedLines") (EVar "change")) (arm (PList) () (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EVar "unborn") (EListLit (EVar "nothing")))))) (arm (PVar "lines") () (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EVar "unborn") (EListLit (EVar "nothing"))) (EVar "lines")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "incomplete")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "lines")))))))))) (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "True")) (EVar "args")) (EFieldAccess (EVar "change") "chFiles")) (ELam ((PLit LUnit)) (EApp (EVar "check") (EBinOp "++" (EBinOp "++" (EVar "unborn") (EVar "said")) (EApp (EVar "unlookedLines") (EVar "change"))))))))))
(DTypeSig false "mostChangedNamed" (TyCon "Int"))
(DFunDef false "mostChangedNamed" () (ELit (LInt 20)))
(DTypeSig false "dependentsLimit" (TyCon "Int"))
(DFunDef false "dependentsLimit" () (ELit (LInt 5000)))
(DTypeSig false "dependentsSeconds" (TyCon "Int"))
(DFunDef false "dependentsSeconds" () (ELit (LInt 60)))
(DTypeSig true "checkChangedText" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool")))))))
(DFunDef false "checkChangedText" ((PVar "prelude") (PVar "since")) (ELet false (PVar "budget") (EApp (EVar "budgetOf") (EApp (EVar "Some") (EVar "wholeDay"))) (ELet false (PVar "args") (EApp (EVar "jObject") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "changeUnknown") (EVar "since")) (ELit (LString "medaka check <file.mdk>...")))) (EApp (EApp (EApp (EVar "changedSince") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (ELit (LString "."))) (EVar "since")))) (ELam ((PVar "change")) (ELet false (PVar "reply") (EApp (EApp (EApp (EApp (EVar "checkWhatChanged") (EVar "args")) (ELit (LString ""))) (EVar "change")) (ELam ((PVar "said")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EApp (EVar "newSession") (ELit LUnit))) (EVar "prelude")) (EVar "budget")) (EVar "args")) (EVar "said")) (EVar "change")))) (ELet false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")) (ELet false (PVar "hasError") (EApp (EApp (EDictApp "any") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EVar "doc")) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))) (EIf (EFieldAccess (EVar "reply") "isError") (EApp (EVar "Err") (EVar "text")) (EApp (EVar "Ok") (ETuple (EVar "text") (EVar "hasError"))))))))))))
(DTypeSig false "wholeDay" (TyCon "Int"))
(DFunDef false "wholeDay" () (ELit (LInt 86400)))
(DTypeSig false "andMore" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "andMore" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more"))) (ELit (LString ""))))
(DTypeSig false "checkAsked" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Budget") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "checkAsked" ((PVar "session") (PVar "toolchain") (PVar "budget") (PVar "args") (PVar "paths")) (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "paths"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EApp (EVar "get") (ELit (LString "dependents"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "asked"))) () (EVar "asked")) (arm PWild () (EApp (EApp (EDictApp "any") (EApp (EVar "inProject") (EFieldAccess (EVar "toolchain") "pnStdlibDir"))) (EVar "files"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "False")) (EVar "args")) (EVar "files")) (ELam ((PLit LUnit)) (EIf (EVar "dependents") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "budget")) (EVar "args")) (EListLit)) (EApp (EApp (EVar "changeOf") (EVar "files")) (EListLit))) (EMatch (EApp (EApp (EVar "checkedEach") (EVar "toolchain")) (EVar "paths")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EFieldAccess (EVar "made") "pcBody"))) (fa "isError" (EApp (EVar "hasManifestFault") (EFieldAccess (EVar "made") "pcBody"))) (fa "notices" (EFieldAccess (EVar "made") "pcNotices"))))))))))))))
(DTypeSig false "withStyle" (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "withStyle" ((PVar "says") (PVar "args") (PVar "files") (PVar "check")) (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EApp (EVar "boolField") (ELit (LString "fix"))) (EVar "False")) (EVar "args"))) (DoLet false false (PVar "formatting") (EIf (EBinOp "&&" (EBinOp "||" (EVar "fix") (EVar "says")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "files")))) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EVar "fmtFiles") (EApp (EVar "not") (EVar "fix"))) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "fix") (EFieldAccess (EVar "reply") "isError")) (EApp (EVar "wouldChange") (EVar "reply"))) (EListLit (ETuple (ELit (LString "format")) (EVar "reply"))) (EListLit)))) (EListLit))) (DoLet false false (PVar "checked") (EApp (EVar "check") (ELit LUnit))) (DoLet false false (PVar "style") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "boolField") (ELit (LString "lint"))) (EVar "False")) (EVar "args")) (EApp (EVar "not") (EFieldAccess (EVar "checked") "isError"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "parses")) (EVar "files")) (arm (PList) () (EListLit)) (arm (PVar "parsed") () (EListLit (ETuple (ELit (LString "lint")) (EApp (EVar "runLintTool") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "parsed"))))))))))) (EListLit))) (DoExpr (EIf (EFieldAccess (EVar "checked") "isError") (EVar "checked") (EApp (EApp (EApp (EVar "joined") (EVar "formatting")) (EVar "checked")) (EVar "style"))))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "parses" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "isNone") (EApp (EVar "formattedParseFault") (EVar "src"))))))
(DTypeSig false "wouldChange" (TyFun (TyCon "ToolReply") (TyCon "Bool")))
(DFunDef false "wouldChange" ((PVar "reply")) (EApp (EApp (EDictApp "any") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "changed"))) (EVar "file")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyFun (TyCon "ToolReply") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyCon "ToolReply")))))
(DFunDef false "joined" ((PVar "before") (PVar "checked") (PVar "after")) (EBlock (DoLet false false (PVar "parts") (EBinOp "++" (EVar "before") (EVar "after"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "parts")) (EVar "checked") (EBlock (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "checked") "body"))) (DoLet false true (PVar "titled") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EBlock (DoLet false false (PVar "said") (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "lint"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Style: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said")))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EVar "doc")) (EVar "asObject")))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))))) (EVar "parts"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "titled")) (EVar "before")) (EListLit (EVar "text"))) (EApp (EApp (EMethodRef "map") (EVar "titled")) (EVar "after"))))) (EApp (EVar "jObject") (EBinOp "++" (EVar "own") (EVar "others"))))) (fa "isError" (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "isError"))) (EVar "parts"))) (fa "notices" (EBinOp "++" (EFieldAccess (EVar "checked") "notices") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "notices"))) (EVar "parts"))))))))))))
(DTypeSig false "checkChanged" (TyFun (TyCon "Session") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Budget") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "ToolReply")))))))))
(DFunDef false "checkChanged" ((PVar "session") (PVar "toolchain") (PVar "budget") (PVar "args") (PVar "said") (PVar "change")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "dependentsLimit")) (EApp (EApp (EVar "intField") (ELit (LString "limit"))) (EVar "args"))))) (DoLet false true (PVar "inTime") (ELam ((PLit LUnit)) (EApp (EVar "hasTime") (EVar "budget")))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkWithDependents") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EVar "budget")) (ELit (LString "."))) (EVar "change"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (EVar "startsProgram")) (EFieldAccess (EVar "found") "cdAlone"))) (DoExpr (EMatch (EApp (EApp (EVar "alone") (EFieldAccess (EVar "found") "cdReaders")) (EVar "inTime")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (EBlock (DoLet false false (PVar "notices") (EFieldAccess (EVar "made") "pcNotices")) (DoLet false false (PVar "aloneDoc") (EMatch (EApp (EVar "parse") (EFieldAccess (EVar "made") "pcBody")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" PWild) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit)))))))) (DoLet false false (PVar "told") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "told")))) (EApp (EVar "errorsIn") (EVar "entry"))))))) (EFieldAccess (EVar "found") "cdFiles"))) (DoLet false false (PTuple (PVar "own") (PVar "repeated")) (EApp (EApp (EVar "withoutTold") (EVar "told")) (EVar "aloneDoc"))) (DoLet false true (PVar "named") (ELam ((PVar "files")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 20))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 20)))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "insideLines") (EMatch (EFieldAccess (EVar "made") "pcInside") (arm (PList) () (EListLit)) (arm (PVar "inside") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Checked by a check that started in their own directory: ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "inside")))) (ELit (LString ""))))))) (DoLet false true (PVar "apartLine") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ", read by "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (DoLet false false (PVar "apartLines") (EMatch (EFieldAccess (EVar "made") "pcApart") (arm (PList) () (EListLit)) (arm (PVar "apart") () (EBinOp "::" (ELit (LString "Not counted as errors. Each file below has no error in the program that reads it, which starts in another directory and reads its imports from there. It has one only when checked as a program of its own:")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "apartLine") (EVar "entry")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "apart"))) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "apart")) (ELit (LInt 20))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "apart")) (ELit (LInt 20)))))) (ELit (LString " more")))) (EListLit))))))) (DoLet false false (PVar "ownLines") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "made") "pcChecked")) (EListLit) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "aloneLines") (EFieldAccess (EVar "found") "cdUnread")) (EFieldAccess (EVar "made") "pcChecked")) (EVar "insideLines")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "repeated") (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (EListLit) (EListLit (EApp (EVar "diagnosticsSummary") (EVar "own"))))) (EMatch (EVar "repeated") (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 error of these checks is told above, and not repeated.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " errors of these checks are told above, and not repeated."))))))) (EVar "apartLines")))) (DoLet false true (PVar "lateLine") (ELam ((PVar "which")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PVar "late") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " and were NOT checked, the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EFieldAccess (EVar "budget") "bgSeconds"))))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "late")))) (ELit (LString ""))))))))) (DoLet false false (PTuple (PVar "dotLate") (PVar "bareLate")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EFieldAccess (EVar "found") "cdUnread")))) (EFieldAccess (EVar "made") "pcLate"))) (DoLet false false (PVar "lateLines") (EBinOp "++" (EApp (EApp (EVar "lateLine") (ELit (LString "with no manifest above them read a changed file"))) (EVar "bareLate")) (EApp (EApp (EVar "lateLine") (ELit (LString "in a dot directory of a project write an import that names what the change reaches"))) (EVar "dotLate")))) (DoLet false false (PVar "isOwnRed") (EApp (EApp (EDictApp "any") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EVar "errorsIn") (EVar "entry")))))) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (DoLet false false (PVar "checkLines") (EIf (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "found") "cdErrors") (ELit (LInt 0))) (EApp (EVar "not") (EVar "isOwnRed"))) (EBinOp "++" (EVar "ownLines") (EFieldAccess (EVar "found") "cdLines")) (EBinOp "++" (EFieldAccess (EVar "found") "cdLines") (EVar "ownLines")))) (DoLet false false (PVar "files") (EBinOp "++" (EFieldAccess (EVar "found") "cdFiles") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "own"))) (EVar "asArray"))))) (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "lines")) (EIf (EApp (EMethodRef "isEmpty") (EVar "lines")) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "lines"))))))))) (DoLet false false (PVar "incomplete") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EApp (EVar "Str.startsWith") (ELit (LString "INCOMPLETE:")))) (EBinOp "++" (EVar "said") (EVar "lateLines"))) (EFieldAccess (EVar "found") "cdIncomplete"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EVar "checkLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EFieldAccess (EVar "found") "cdProjects")))) (EApp (EApp (EVar "listed") (ELit (LString "incomplete"))) (EVar "incomplete"))) (EApp (EApp (EVar "listed") (ELit (LString "notCounted"))) (EApp (EApp (EMethodRef "map") (EVar "apartLine")) (EFieldAccess (EVar "made") "pcApart"))))))) (fa "isError" (EApp (EVar "manifestFaultAmong") (EVar "files"))) (fa "notices" (EVar "notices")))))))))))
(DTypeSig false "aloneLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aloneLines" ((PVar "unread") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "unread")))) (EVar "checked"))) (DoLet false true (PVar "line") (ELam ((PVar "why")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PList (PVar "file")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "it"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "them"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "files")))) (ELit (LString ""))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (ELit (LString "with no project manifest above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))) (EVar "bare")) (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "as the project above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " did not read "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ", its walk having left "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " out or stopped first"))))) (EVar "left"))))))
(DTypeSig false "errorsIn" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "errorsIn" ((PVar "entry")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))
(DTypeSig false "rangeMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rangeMark" ((PVar "place") (PVar "d")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asString"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "render")) (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "code"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EApp (EVar "text") (ELit (LString "message")))))) (ELit (LString ""))))))
(DTypeSig false "withoutTold" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "withoutTold" ((PVar "told") (PVar "doc")) (EBlock (DoLet false false (PVar "dropped") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "kept") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoLet false true (PVar "isTold") (ELam ((PVar "d")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (EVar "told")))))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isTold") (EVar "d"))))) (EDictApp "all"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "dropped")) (EBinOp "+" (EUnOp "!" (EVar "dropped")) (EBinOp "-" (EApp (EMethodRef "length") (EDictApp "all")) (EApp (EMethodRef "length") (EVar "left")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "left")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EDictApp "all")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withMember") (ELit (LString "diagnostics"))) (EApp (EVar "jArray") (EVar "left"))) (EVar "entry")))))))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "filterMap") (EVar "kept")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "withMember") (ELit (LString "files"))) (EApp (EVar "jArray") (EVar "files"))) (EVar "doc")) (EUnOp "!" (EVar "dropped"))))))
(DTypeSig false "withMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "withMember" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (ETuple (EVar "k") (EVar "value")) (ETuple (EVar "k") (EVar "v"))))) (EApp (EMethodRef "toList") (EVar "members")))))
(DFunDef false "withMember" (PWild PWild (PVar "j")) (EVar "j"))
(DTypeSig false "hasManifestFault" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasManifestFault" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EVar "manifestFaultAmong") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "manifestFaultAmong" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Bool")))
(DFunDef false "manifestFaultAmong" () (EApp (EDictApp "any") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "code"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "R-PACKAGE-MANIFEST"))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctFiles" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
