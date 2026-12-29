# META
source_lines=2880
stages=DESUGAR,MARK
# SOURCE
import support.path.{canonicalOrSelf, dirOf, hostText, hostTextAt}
import tools.source_snapshot.{
  SourceRevision(..), SourceSnapshot(..), SnapshotId(..)
}
import tools.snapshot_syntax.{
  PreparedSyntax, parseSnapshotSyntax, snapshotSyntaxResult,
  snapshotSyntaxSnapshot, snapshotSyntaxSource, defaultParseOptions
}
import tools.syntax_cache.{
  SyntaxCache, emptySyntaxCache, defaultSyntaxCacheLimits, lookupSyntax,
  insertSyntax
}
import frontend.syntax_source.{syntaxSourceText}
import tools.syntax_queries.{symbolsFromRecovered, jPosition}
import tools.lsp_diagnostics.{diagnosticJsonOr}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
import driver.errors_beside.{errorsBeside}
import driver.judge_text.{judgeText}
import frontend.recovery_result.{
  SourceExtent(..), InvalidReason(..), RecoveryStop(..),
  RecoveryCompleteness(..), invalidExtent, invalidReason, invalidRegions,
  recoveredDiagnostics, recoveredCompleteness
}
-- compiler/tools/mcp.mdk — the `medaka mcp` MCP (Model Context Protocol) server.
--
-- Foundation for the `medaka mcp` workstream (#246 / #247): a JSON-RPC 2.0
-- server over stdio that exposes the compiler to coding agents.  Everything a
-- later tool needs bolts onto the TOOL REGISTRY seam near the bottom of this file.
--
-- Framing (deliberately NOT lsp.mdk's Content-Length):
--   MCP stdio transport is **newline-delimited JSON** — exactly one JSON object
--   per line, no embedded newlines within a message.  We rely on json.render
--   emitting single-line output (it escapes '\n' → \n inside strings and uses
--   only `,`/`{}`/`[]` separators, so a value can never straddle two lines) and
--   read one line at a time with readLineOpt.
--
-- Channels:
--   stdout is the EXCLUSIVE protocol channel — every byte written there must be
--   a framed JSON-RPC message.  All logging goes to stderr via `logMcp`; a stray
--   stdout write corrupts the stream.
--
-- The json layer (parse/render/ctors) IS imported — it is already exported
-- and drags no new type surface.  A few tiny helpers (responseMsg, the
-- fieldOr/fieldStr/methodOf accessors, errorMsg, unit) are IMPORTED from
-- lsp.mdk, which exports them.

import json.{
  Json(..),
  jObject,
  jArray,
  render,
  parse,
  get,
  asString,
  asInt,
  asArray,
  asObject,
}
import hash_map as H
import list.{head, partition, sortOn, unique}
import string.{stripCR, stripPrefix, byteLength, endsWith}
import string as Str
import driver.emitter_stamp.{emitterSources, emittersHeard, listenForEmitters}
import driver.source_stamp.{BuildSources(..)}
import tools.agent_symbols.{Session, flushStores, newSession}
import tools.mcp_dispatch.{
  errorAtLine, explainDescription, explainReply, explainSchema, isTokenOnLine,
  refusedLines, saysWhere
}
import tools.change_check.{Toolchain(..), declaresMain}
import tools.agent_rename.{wordMentions}
import tools.mcp_edits.{
  defaultLimit, renameDescription, renameReply, renameSchema
}
import tools.rename_check.{fieldReaders}
import tools.text_edits.{lineEdits}
import tools.mcp_schema.{argumentFault}
import tools.mcp_summary.{counted, diagnosticsSummary, fileLines, items}
import tools.mcp_changed.{
  Change(..), Changed(..), changeOf, changedSince, checkWithDependents, homeOf,
  inProject, manifestsByPlace, nothingChanged, placeOf
}
import tools.mcp_navigation.{
  asksForSearch, definitionReply, fileUsesReply, findSchema, identifiersOnLine,
  implementationsReply, referencesReply, searchReply
}
import tools.mcp_identity.{identityKey, identityRequested, workerIdentity}
import tools.request_id.{requestIdIn}
import tools.mcp_reply.{
  ReplyBody(..), ReplyStyle(..), ToolReply(..), replyStyle, structuredParts,
  toolResult
}
import tools.mcp_telemetry.{
  TraceContext(..), TraceSettings(..), beginCall, finishCall, recordProtocol
}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToUtf16Position,
  clampSourcePositionToOffset, sourceEndUtf16Position
}
import driver.diagnostics.{
  checkJsonText,
  checkJsonFileParts,
  CheckFiles(..),
  ppCheckJson,
  messageText,
  cjAllToJson,
  cjFileEntry,
  diagIsError,
  Diag(..),
}
import tools.target_gate.{checkTargetJson, entryTargetRefusal}
import tools.lsp.{
  typeAtPoint,
  typeAtPointsWithIndex,
  uriOfPath,
  responseMsg,
  errorMsg,
  fieldOr,
  fieldStr,
  methodOf,
  unit,
}
import tools.lint_cmd.{
  dropInactiveInternalProject,
  internalDisabledFor,
  quadSummaries,
  quadToSrc,
  dropQuadParse,
}
import frontend.ast.{Decl, Loc(..)}
import frontend.desugar.{desugarStamped}
import frontend.parser.{
  Positions,
  parseResult,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
}
import frontend.lexer.{tokenizeWithOffsetPairs}
import tools.fmt.{formatSourceChecked, formattedParseFault}
import support.pinned_paths.{pinnedRefusal}
import support.replace_file.{rewriteSource}
import tools.lint.{
  Finding,
  allProjectRules,
  lintFileDiagTripleParsed,
  mergeProjectIntoTriples,
  runProjectRules,
  applySuppressionsMulti,
  applyFindingDeny,
  splitLintNames,
  StdlibIndexError(..),
  indexForRun,
  StdlibIndex,
}
import driver.loader.{targetSearchRoots}
import tools.target_parse.{TestTarget(..), singleRootId}
import tools.probe_transcript.{emptyInputRef}
import tools.test_cmd.{runTestGradedReport}
import tools.test_gate.{TestReportError(..)}
import tools.test_json.{
  cliDoctestRunEngineNames, cliNotRunField, cliPrimaryEngineName, noneNotRun
}
import tools.test_options.{PhaseScope(..), TestOptions(..)}
import tools.test_report.{
  GradedReport(..), cliCountFailedGradedTests, cliCountPassedGradedTests,
  gradedRows, propLineField
}
import driver.interface_files.{
  lastPreludeStaleLine, seedCheckedNotice, servedHeadsUnlessProfile,
  shippedInputs, stdlibModuleParser
}
import driver.profile_select.{carryManifestProfile}
import types.target_profile.{selectedProfile}
import tools.doctest.{
  Example,
  ExResult(..),
  exResultJsonFields,
  RunResult(..),
  Engine(..),
  engineName,
  exampleInput,
  exampleLine,
  runPassed,
  runFailed,
  runErrors,
  runDetails,
}
import tools.prop_runner.{
  propResultName,
  propResultPassed,
  propResultDetail,
  propResultEngine,
  propResultSeed,
  propResultCases,
  propResultFailureKind,
}
import tools.eval_props.{propFailureKindJson}
import tools.test_pins_report.{
  GradedTest,
  gradedTestIssue,
  gradedTestPinDetail,
  gradedTestRaw,
  gradedTestStatus,
  knownRedCountTests,
  GradedProp,
  gradedPropRaw,
  gradedPropPassed,
  gradedPropStatus,
  gradedPropRawStatus,
  gradedPropIssue,
  gradedPropPinDetail,
  knownRedCountProps,
}
import support.util.{joinWith, envOr}
import list.{zipWith, take, lookup, reverse}

-- ── protocol / server identity ──────────────────────────────────────────────

-- Protocol revisions this server negotiates, oldest first.  The one thing here
-- whose shape depends on the revision is a tool result (`tools.mcp_reply`).
-- Listed explicitly (rather than derived) per the MCP spec's negotiation rule:
-- echo the client's requested version if it's in this set, else fall back to
-- the newest.
mcpSupportedVersions : List String
mcpSupportedVersions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]

-- The newest supported revision — returned when the client's requested
-- version is missing or not in `mcpSupportedVersions`.
mcpLatestVersion : String
mcpLatestVersion = "2025-11-25"

-- Negotiate the protocol version for an `initialize` request: echo the
-- client's `params.protocolVersion` back if the server supports it, else
-- fall back to `mcpLatestVersion` (also covers a missing/non-string field).
negotiateVersion : Json -> String
negotiateVersion msg =
  let params = fieldOr "params" msg
  match fieldStr "protocolVersion" params
    Some v => if elem v mcpSupportedVersions then v else mcpLatestVersion
    None => mcpLatestVersion

-- ── field accessors (fieldOr, fieldStr, methodOf, responseMsg, errorMsg: lsp.mdk)

-- Integer field accessor (for tool args like `line`/`col`).  None when absent or
-- not a JInt — the caller reports the missing/invalid argument as an isError result.
fieldInt : String -> Json -> Option Int
fieldInt key j = do
  v <- get key j
  asInt v

-- ── stdio transport ──────────────────────────────────────────────────────────

-- Write one JSON-RPC message as a single newline-terminated line to stdout, then
-- flush (buffered stdout would otherwise strand the response).  `render` is
-- single-line, so this is exactly one MCP frame.
writeMessage : Json -> <IO> Unit
writeMessage j =
  putStr (render j)
  putStr "\n"
  flushStdout ()

-- All diagnostics go to stderr — stdout is protocol-only.
logMcp : String -> <IO> Unit
logMcp s = ePutStrLn (stringConcat ["[mcp] ", s])

-- ── opt-in call logging ──────────────────────────────────────────────────────
--
-- File logging is OPT-IN (unlike lsp.mdk's always-on debug log): when
-- MEDAKA_MCP_LOG is unset OR set to the empty string (an exported-but-empty
-- env var — treated identically to unset so it can't turn into a per-request
-- `appendFile ""` failure loop on stderr), `logMcpCall` is a no-op — one
-- getEnv check, no file I/O, no wall-clock read.  When set to a nonempty
-- path, each event is appended as one tab-separated line: "<wall-clock epoch
-- seconds>\t<method>\t<name>\t<args JSON>\n". Method-level events (no tool
-- name/args — everything but `tools/call`) call this with `name = ""` and
-- `args = ""`, but the two fields render DIFFERENTLY: `name` goes through
-- the `render (JString …)` wrap below, so the field is the literal
-- 2-character text `""`; `args` is spliced in RAW (it is already a
-- `render`d Json value, never re-wrapped), so an empty String there
-- contributes ZERO characters — the field is empty, not `""`. A
-- method-level line reads `<ts>\tinitialize\t""\t` (trailing tab, nothing
-- after it), not `<ts>\tinitialize\t""\t""`. `method` and `name` are passed
-- through `render (JString …)` (quoted + escaped — the same already-public
-- machinery `render` uses internally for any `JString`) rather than
-- interpolated raw: `name` is client-controlled (the `tools/call` "name"
-- argument), and an unescaped embedded '\n'/'\t' would split one record
-- across lines, breaking the one-record-per-line invariant this log format
-- promises. `args` is already a `render`d Json value, which is
-- single-line-safe on its own (see the file header on json.render's
-- escaping). stdout stays protocol-only (see header) — this writes ONLY to
-- the given file, via `appendFile`; a write failure falls back to stderr via
-- `logMcp` rather than crashing the server.
logMcpCall : String -> String -> String -> <IO> Unit
logMcpCall method name args = match getEnv "MEDAKA_MCP_LOG"
  None => unit
  Some "" => unit
  Some path =>
    let ts = floatToString (wallTimeSec ())
    let line = stringConcat [
      ts,
      "\t",
      render (JString method),
      "\t",
      render (JString name),
      "\t",
      args,
      "\n",
    ]
    match appendFile path line
      Ok _ => unit
      Err e => logMcp (stringConcat ["log write failed: ", hostText e])

-- ── staleness signal (#846) ──────────────────────────────────────────────────
--
-- A subagent never starts its own MCP server — it inherits the orchestrator's,
-- which `exec`'d the orchestrator's `./medaka` binary at session launch (see
-- docs/ops/MCP.md §4).  For an agent editing `compiler/*.mdk`/`stdlib/core.mdk`
-- in its OWN worktree, every tool answer here is silently the WRONG compiler's
-- semantics.  The full fix (a per-worktree server) is a harness feature outside
-- this repo; the repo-controllable minimum is a STALENESS SIGNAL so a caller
-- can detect (not just be told in a doc to assume) that this server's binary
-- has drifted from the compiler source at its own MEDAKA_ROOT — the same
-- fingerprint check `checkSourceStaleness` already uses for the CLI startup
-- warning (medaka_cli.mdk's `buildSources`), reused here rather than
-- reimplemented and threaded down as a closure (mcp.mdk cannot import
-- medaka_cli — it is the top of the graph and already imports tools.mcp).
--
-- Recomputed on every `tools/call` (~15ms: one `perl` pass + a hash tool over
-- `compiler/*.mdk`), not cached at server start, so it also catches the
-- documented "parent rebuilt mid-session, forgot to /mcp reconnect" trap, not
-- just launch-time staleness.  Cheap in TOKENS either way: adds nothing to a
-- fresh-binary response, and one short field on a stale one — never a verbose
-- per-response note.

-- What the caller has to know when the live compiler source has diverged from
-- what this binary was built from. Fresh or unknown sources add nothing.
staleBinaryNotice : BuildSources -> List (String, Json)
staleBinaryNotice (UnknownSources | MatchingSources) = []
staleBinaryNotice (StaleSources compilerDir) = [
  (
    "staleBinary",
    JString
      "this server's binary predates the compiler source at \{compilerDir} — results may reflect the OLD compiler. Rebuild with 'make medaka' and reconnect (/mcp).",
  ),
]

-- The same for a stale `stdlib/core.mdki`, for which the server checks
-- `core.mdk` instead. Its verdict was read once, at server start.
stalePreludeNotice : Unit -> <IO> List (String, Json)
stalePreludeNotice _ =
  option
    []
    (line => [("stalePreludeInterface", JString line)])
    (lastPreludeStaleLine ())

-- The result of [reply] with the notices about this server. A caller that asks
-- for the worker's identity judges its sources from that and words the advice
-- itself, so it gets `staleBinary` as a member only.
noticedResult : ReplyStyle ->
  Bool ->
  BuildSources ->
  List (String, Json) ->
  ToolReply ->
  Json
noticedResult style judgesItself sources prelude reply =
  let binary = staleBinaryNotice sources
  let (told, quiet) = if judgesItself then ([], binary) else (binary, [])
  let result =
    toolResult style { reply | notices = reply.notices ++ told ++ prelude }
  fold (acc (key, value) => jsonObjectAppend key value acc) result quiet

-- The result with this worker's identity in its `_meta`, when [params] asks.
-- What the emitters the call ran said is compared with the sources only then.
attachIdentity : Json -> String -> String -> BuildSources -> Json -> <IO> Json
attachIdentity params version stdlibDir sources result =
  if identityRequested params then
    let emitter = emitterSources (dirOf stdlibDir) (emittersHeard ())
    let identity = workerIdentity version stdlibDir sources emitter
    jsonObjectAppend "_meta" (jObject [(identityKey, identity)]) result
  else
    result

-- Append one (key, value) pair onto a `JObject`'s own Array-backed pairs,
-- preserving insertion order (json.mdk's own invariant).  A total fallback
-- for any non-JObject `j` (never actually hit — every handler's result is a
-- JObject — but this stays a total function rather than assuming it).
jsonObjectAppend : String -> Json -> Json -> Json
jsonObjectAppend key value (JObject pairs) =
  JObject (arrayFromList (toList pairs ++ [(key, value)]))
jsonObjectAppend _ _ other = other

-- ── handshake result values ──────────────────────────────────────────────────

-- `serverVersion` is medaka_cli.mdk's bare `medakaVersion` literal, threaded
-- down as a plain String (mcp.mdk cannot import medaka_cli — it is the top
-- of the dependency graph — so this is threaded the same way as
-- `stalenessCheck`, #846) rather than restating its own literal. Deliberately
-- NOT `medakaVersionString`'s per-build commit+date string — that value
-- changes on every commit and would make this protocol field permanently
-- unpinnable by a golden (issue #74).
initializeResultFor : String -> String -> Json
initializeResultFor protocolVersion serverVersion = jObject [
  ("protocolVersion", JString protocolVersion),
  ("capabilities", jObject [("tools", jObject [])]),
  (
    "serverInfo",
    jObject [("name", JString "medaka"), ("version", JString serverVersion)],
  ),
  ("instructions", JString serverInstructions),
]

{- | What a client tells its model of this server before any tool is called. A
   client may hold the tools back until they are searched for and show only
   this, so it goes from what a caller wants to know to the tool that says it,
   and names what the shell does better. It is short: a client cuts it off
   (Claude Code at 4,096 characters). -}
export
serverInstructions : String
serverInstructions = joinWith "\n" [
  "The Medaka compiler, as tools, for work on `.mdk` files. Which to call, by what you want to know:",
  "- Did an edit break something? medaka_check with no argument, or with the `paths` you edited where there is no git repository: it checks the files that changed and every file that depends on them in one process, and a later call checks only what changed since, which is much faster than a shell loop of `medaka check`; `fix` formats them too.",
  "- Where is a name used, declared or implemented? medaka_find with the `name`: it answers by binder, with the source line of each use, so it is right where grep is not, under shadowing and for names several modules declare. It says when it lacks no use, and lists the comments and strings that write the name.",
  "- Which exports of a file does no other file use? medaka_find with the `file` and `what: \"uses\"`, in one call.",
  "- Does the project or the library already have a function for this? medaka_find with a `query` of several words or of a type, such as `List a -> Int -> Option a`: it searches names, signatures and doc comments. Ask before writing one.",
  "- Rename something everywhere? medaka_rename: the whole project, written and checked: code, doctests, and the comments and test titles that name it.",
  "- Which `impl` does a call use, or what type has an expression? medaka_explain, as the typechecker decided it (`file` alone lists every dispatch of the file): reading the source gets overlapping impls, default methods and derived instances wrong.",
  "- Do a file's tests pass? medaka_test runs its doctests, properties and `test` blocks, as `medaka test <file>` does, and answers with the failures.",
  "- A string, a word of a comment, or a file that is not `.mdk`? grep: these tools read code.",
  "An answer that may lack something says INCOMPLETE in its first lines, before what it found. Answers are text. A place in them is `path:line:col`, as `medaka check` prints it: the line from 1, the column from 0.",
]

-- tools/list response: { tools: [ {name,description,inputSchema}, ... ] } — the
-- descriptor array is DERIVED from `mcpTools`, never hand-maintained.
toolsListResult : Json
toolsListResult = jObject [("tools", jArray (map toolDescriptor mcpTools))]

-- ═══ TOOL REGISTRY ═══════════════════════════════════════════════════════════
-- ONE record per tool — no more two-lists-kept-in-sync-by-a-comment.  Each
-- `McpTool` carries name, description, inputSchema, AND handler, and BOTH the
-- `tools/list` descriptor array (via `toolDescriptor`) and the `tools/call`
-- dispatch (via `callTool`/`lookupTool`) are DERIVED from `mcpTools` — so a
-- descriptor and its handler can never drift.
--
-- To add a tool (#249/#250/#251/#252/#255): write its handler, then add ONE
-- `McpTool` record below.  A handler is
--   runtimeSrc -> coreSrc -> stdlibDir -> args -> <IO> ToolReply
-- (the prelude sources + stdlib dir are threaded from the driver so a handler can
-- run the compiler pipeline), and returns a `ToolReply`, which the session's
-- `ReplyStyle` turns into the tool result.

data McpTool =
  McpTool String String Json (String -> String -> String -> Json -> <IO> ToolReply)
--        name   desc   schema  handler(runtimeSrc coreSrc stdlibDir args)

-- Descriptions are DIRECTIVE (gopls/Serena convention), not just descriptive:
-- each says WHEN this tool beats grep/Bash, not only what it computes — the
-- model's default is to reach for Grep/Bash even with a working tool present
-- (anthropics/claude-code#32599; #847). An agent pays for them, and for the
-- argument texts, with every request: a rule of one argument stands at that
-- argument alone.
mcpTools : List McpTool
mcpTools = [
  McpTool
    "medaka_check"
    "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`."
    medakaCheckSchema
    (proposing runCheckTool),
  McpTool
    "medaka_find"
    "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere."
    findSchema
    runFindTool,
  McpTool "medaka_explain" explainDescription explainSchema runExplainTool,
  McpTool
    "medaka_rename"
    renameDescription
    renameSchema
    (proposing renameReply),
  McpTool "medaka_test" mcpTestDescription medakaTestSchema runTestTool,
]

-- The tools this server had under another name, and the one that answers for each now.
renamedTools : List (String, String)
renamedTools = [
  ("medaka_symbols", "medaka_find, with `query` or `file`"),
  ("medaka_definition", "medaka_find, with `what: \"definition\"`"),
  ("medaka_references", "medaka_find"),
  ("medaka_implementations", "medaka_find, with `what: \"impls\"`"),
  ("medaka_type_at", "medaka_explain"),
  ("medaka_explain_dispatch", "medaka_explain"),
  ("medaka_fmt", "medaka_check, with `fix`"),
  ("medaka_lint", "medaka_check, with `lint`"),
]

-- The `tools/list` descriptor for one tool: { name, description, inputSchema },
-- and the mark of a tool a client is to load with the session.
toolDescriptor : McpTool -> Json
toolDescriptor (McpTool name desc schema _) =
  jObject
    ([
        ("name", JString name),
        ("description", JString desc),
        ("inputSchema", schema),
      ]
      ++ (if elem name loadedUpFront then
        [("_meta", jObject [("anthropic/alwaysLoad", JBool True)])]
      else
        []))

-- The tools a client has from the start of a session, description and schema.
-- Claude Code gives a session only the names of the others, and a call of one
-- takes a search for it first: no session made that search for a tool of this
-- server. Each name here costs every session, and every subagent, the size of
-- its descriptor.
loadedUpFront : List String
loadedUpFront = ["medaka_check", "medaka_find"]

navigated : (Json -> ReplyBody) -> Result String Json -> ToolReply
navigated body (Ok json) = succeeded (body json)
navigated _ (Err message) = toolArgError message

-- A proposing tool as a table handler, over a session of its own.
proposing : (Session -> Toolchain -> Json -> <IO> ToolReply) ->
  String ->
  String ->
  String ->
  Json ->
  <IO> ToolReply
proposing reply runtimeSrc coreSrc stdlibDir args =
  reply
    (newSession ())
    Toolchain {
      tcStdlibDir = stdlibDir,
      tcRuntimeSrc = runtimeSrc,
      tcCoreSrc = coreSrc,
    }
    args

-- Dispatch a tools/call by tool name against `mcpTools`.  `None` ⇒ no such tool
-- (caller emits JSON-RPC -32601).
callTool : Ref McpSyntaxState ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  <IO> Option ToolReply
callTool state runtimeSrc coreSrc stdlibDir name given =
  let toolchain = Toolchain {
    tcStdlibDir = stdlibDir,
    tcRuntimeSrc = runtimeSrc,
    tcCoreSrc = coreSrc,
  }
  let (McpSyntaxState _ _ _ session) = !state
  let args = lineFromZero given
  match lookupTool name mcpTools
    Some (McpTool _ _ schema handler) => Some (match argumentFault schema given
      Some fault => toolArgError "\{name}: \{fault}"
      None =>
        if name == "medaka_find" then
          findReply state toolchain args
        else if name == "medaka_rename" then
          renameReply session toolchain args
        else if name == "medaka_check" then
          runCheckTool session toolchain args
        else
          handler runtimeSrc coreSrc stdlibDir args)
    None =>
      map
        (now => toolArgError "\{name} is \{now} in this server")
        (lookup name renamedTools)

-- A caller counts lines from 1, as a file reader and `medaka check` do; what answers
-- counts them from 0, as the language server does.
lineFromZero : Json -> Json
lineFromZero args = match (asObject args, fieldInt "line" args)
  (Some members, Some line) =>
    jObject
      (map
        ((key, value) =>
          if key == "line" then (key, JInt (line - 1)) else (key, value))
        (toList members))
  _ => args

-- medaka_find: a name's declaration and uses, declarations by a part of their name,
-- or a file's outline.
findReply : Ref McpSyntaxState -> Toolchain -> Json -> <IO> ToolReply
findReply state toolchain args =
  let stdlibDir = toolchain.tcStdlibDir
  let (McpSyntaxState _ _ _ session) = !state
  let isGiven key = match get key args
    None | Some JNull | Some (JString "") => False
    Some _ => True
  if not (any isGiven ["name", "line", "handle"]) then
    if isGiven "file"
      && fieldStr "what" args
        == Some "uses" then match fileUsesReply session stdlibDir args
      Ok (text, doc) => succeeded (Worded text doc)
      Err why => toolArgError why
    else if isGiven "query" || isGiven "file" then
      runSymbolsCached state stdlibDir args
    else
      toolArgError
        "medaka_find: give a `name`, a `query`, or a `file` to outline"
  else match optionOr "uses" (fieldStr "what" args)
    "uses" =>
      navigated
        ReferencesAnswer
        (referencesReply
          (snap => fieldReaders toolchain snap defaultLimit)
          wordMentions
          session
          stdlibDir
          args)
    "definition" =>
      navigated DefinitionAnswer (definitionReply session stdlibDir args)
    "impls" =>
      navigated
        ImplementationsAnswer
        (implementationsReply session stdlibDir args)
    other =>
      toolArgError
        "medaka_find: `what` is \"uses\", \"definition\" or \"impls\", not \"\{other}\""

runFindTool : String -> String -> String -> Json -> <IO> ToolReply
runFindTool runtimeSrc coreSrc stdlibDir args =
  findReply
    (Ref (emptyMcpSyntaxState ()))
    Toolchain {
      tcStdlibDir = stdlibDir,
      tcRuntimeSrc = runtimeSrc,
      tcCoreSrc = coreSrc,
    }
    args

lookupTool : String -> List McpTool -> Option McpTool
lookupTool _ [] = None
lookupTool name (t :: ts) = match t
  McpTool n _ _ _ => if n == name then Some t else lookupTool name ts

-- What outlives one request: the parses kept for the next one, and the style
-- the last `initialize` chose for tool results.
data McpSession = McpSession {
  syntaxState : Ref McpSyntaxState,
  style : Ref ReplyStyle,
}

data McpSyntaxState =
  McpSyntaxState SyntaxCache (List (String, Int)) Int Session

emptyMcpSyntaxState : Unit -> McpSyntaxState
emptyMcpSyntaxState () =
  McpSyntaxState
    (emptySyntaxCache defaultSyntaxCacheLimits)
    []
    0
    (newSession ())

mcpPrepared : Ref McpSyntaxState ->
  String ->
  String ->
  <IO> (SourceRevision, PreparedSyntax)
mcpPrepared state path src =
  let uri = uriOfPath path
  let (McpSyntaxState cache entries next session) = !state
  let found = do
    generation <- lookup uri entries
    prepared <- lookupSyntax
      (SnapshotId uri generation)
      None
      defaultParseOptions
      cache
    syntax <- snapshotSyntaxSource prepared
    if syntaxSourceText syntax == src then Some (generation, prepared) else None
  match found
    Some (generation, prepared) =>
      (SourceRevision uri None generation src, prepared)
    None =>
      let revision = SourceRevision uri None next src
      let prepared = parseSnapshotSyntax revision
      let entries2 =
        take 4 ((uri, next) :: filter ((key, _) => key /= uri) entries)
      state :=
        McpSyntaxState
          (insertSyntax defaultParseOptions prepared cache)
          entries2
          (next + 1)
          session
      (revision, prepared)

-- ── medaka_check tool ─────────────────────────────────────────────────────────

-- inputSchema: exactly one of `file` (path) or `source` (inline text).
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

-- `isError` says that the call could not be done: a bad argument, an unreadable
-- file, a refusal.  A report is a call that was done, whatever it found, so
-- diagnostics and failed tests are in its text and do not set it.  A client
-- shows an error's text cut short, and a model takes one for a broken tool.
succeeded : ReplyBody -> ToolReply
succeeded body = ToolReply { body = body, isError = False, notices = [] }

failed : ReplyBody -> ToolReply
failed body = ToolReply { body = body, isError = True, notices = [] }

-- An argument-validation failure, surfaced as an isError:true tool result (NOT a
-- crash, NOT a JSON-RPC error — the call was well-formed, its arguments weren't).
toolArgError : String -> ToolReply
toolArgError msg = failed (PlainText msg)

-- The isError:true result for a tool whose `file` argument could not be read.
cannotReadFile : String -> String -> String -> ToolReply
cannotReadFile tool path e =
  toolArgError
    (stringConcat [
      tool,
      ": cannot read file '",
      path,
      "': ",
      hostTextAt path e,
    ])

-- medaka_check handler: run the check pipeline over `file` XOR `source` and return
-- the {"files":[...]} document.
-- Inline `source` is checked WITHOUT touching disk
-- (checkJsonText), its diagnostics carrying the stable synthetic filename
-- "<source>" and its imports resolving over the stdlib alone.  `file` is
-- readFile'd FIRST (#333, as medaka_find and
-- medaka_explain do) so a nonexistent/unreadable path returns a
-- clean "cannot read file" toolArgError instead of falling into checkJsonFileParts'
-- import loader, which otherwise misreports it as an unknown-module R-MODULE-LOAD
-- diagnostic (checkJsonFileParts reads the path itself via readFileSafe, which swallows
-- the error as "" — this guard only validates readability; the content it reads is
-- discarded and checkJsonFileParts re-reads `path` for the real run, full import
-- resolution).
runCheckTool : Session -> Toolchain -> Json -> <IO> ToolReply
runCheckTool session toolchain args = match (
  fieldStr "file" args,
  get "paths" args,
  fieldStr "source" args,
)
  (None, None, None) =>
    match changedSince "." (optionOr "HEAD" (fieldStr "since" args))
      Err why =>
        toolArgError
          "medaka_check: no `paths` were given, and \{why}, so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."
      Ok change if nothingChanged change =>
        succeeded
          (PlainText
            "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from \{optionOr "HEAD" (fieldStr "since" args)}, and none is untracked. Pass `paths` to check files all the same.")
      Ok change =>
        let changed =
          change.chFiles
            ++ filter
              (manifest =>
                not (any (reached => fst reached == manifest) change.chReached))
              change.chManifests
            ++ map (path => "\{path} (gone)") change.chGone
            ++ map (path => "\{path} (a link)") change.chLinks
            ++ map (path => "\{path} (a repository of its own)") change.chRepos
        withStyle True toolchain args change.chFiles (() =>
          checkChanged
            session
            toolchain
            args
            (if isEmpty changed then
              []
            else
              [
                "Changed: \{joinWith ", " (take mostChangedNamed changed)}\{andMore (length changed - mostChangedNamed)}",
              ])
            change)
  (Some path, None, None) => checkAsked session toolchain args [path]
  (None, Some _, None) => match pathsArg args
    None | Some [] =>
      toolArgError "medaka_check: 'paths' is a non-empty array of strings"
    Some paths => checkAsked session toolchain args paths
  (None, None, Some _) if any
    (key => fieldBoolOr key False args)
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
    selectedProfile := None
    let (cj, _) =
      checkJsonText
        toolchain.tcStdlibDir
        toolchain.tcRuntimeSrc
        toolchain.tcCoreSrc
        src
    succeeded (DiagnosticFiles (ppCheckJson cj))
  _ =>
    toolArgError
      "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"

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
   files that differ from the commit [since], and whether it holds an error.
   `Err` says why no check was made. -}
export
checkChangedText : String ->
  String ->
  String ->
  String ->
  <IO> Result String (String, Bool)
checkChangedText runtimeSrc coreSrc stdlibDir since =
  let reply =
    runCheckTool
      (newSession ())
      Toolchain {
        tcStdlibDir = stdlibDir,
        tcRuntimeSrc = runtimeSrc,
        tcCoreSrc = coreSrc,
      }
      (jObject [("since", JString since), ("seconds", JInt wholeDay)])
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
checkAsked : Session -> Toolchain -> Json -> List String -> <IO> ToolReply
checkAsked session toolchain args paths = match firstUnreadable paths
  Some (path, e) => cannotReadFile "medaka_check" path e
  None =>
    let files = distinctFiles paths
    -- A session's check of a project serves what its last one recorded, and a check
    -- of a file alone does not, so the project's is the default.
    let dependents = match get "dependents" args
      Some (JBool asked) => asked
      _ => any (inProject toolchain.tcStdlibDir) files
    withStyle False toolchain args files (() =>
      if dependents then
        checkChanged session toolchain args [] (changeOf files [])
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
  Toolchain ->
  Json ->
  List String ->
  (Unit -> <IO> ToolReply) ->
  <IO> ToolReply
withStyle says toolchain args files check =
  let fix = fieldBoolOr "fix" False args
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
    if fieldBoolOr "lint" False args
      && not checked.isError then match filter parses files
      [] => []
      parsed => [
        (
          "lint",
          runLintTool
            toolchain.tcRuntimeSrc
            toolchain.tcCoreSrc
            toolchain.tcStdlibDir
            (jObject [("paths", jArray (map JString parsed))]),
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
  Toolchain ->
  Json ->
  List String ->
  Change ->
  <IO> ToolReply
checkChanged session toolchain args said change =
  let limit = max 1 (optionOr dependentsLimit (fieldInt "limit" args))
  let within = max 0 (optionOr dependentsSeconds (fieldInt "seconds" args))
  let started = monotonicSec ()
  let inTime () = monotonicSec () - started < intToFloat within
  let found =
    checkWithDependents session toolchain limit (Some within) "." change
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
          "INCOMPLETE: these files \{which} and were NOT checked, the \{intToString within} seconds of the call being over (`seconds` gives it more): \{named late}",
        ]
      let (dotLate, bareLate) =
        partition (file => any (== file) found.cdUnread) made.pcLate
      let lateLines =
        lateLine "with no manifest above them read a changed file" bareLate
          ++ lateLine
            "in a dot directory of a project write an import that names what the change reaches"
            dotLate
      let files =
        found.cdFiles ++ option [] toList (andThen (get "files" own) asArray)
      -- The document is all an older client is given, so what the lines say
      -- was not checked, or is not counted, is in it as well.
      let listed key lines =
        if isEmpty lines then [] else [(key, jArray (map JString lines))]
      let incomplete =
        filter
          (Str.startsWith "INCOMPLETE:")
          (said ++ lateLines ++ found.cdLines)
      ToolReply {
        body =
          Worded
            (joinWith "\n" (said ++ lateLines ++ found.cdLines ++ ownLines))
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

-- Each of [paths] checked as a program of its own.
checkedEach : Toolchain -> List String -> <IO> Result ToolReply ProgramChecks
checkedEach toolchain paths =
  checkedPrograms toolchain (_ => True) paths [] (_ => True)

-- What the checks of files with no manifest above them made: [pcBody] is the
-- `{"files": [...]}` document as text and [pcNotices] the notices of the
-- checks.  [pcChecked] are the files checked as programs of their own,
-- [pcInside] those a check started in their own directory read, which no check
-- of their own was made for, and [pcLate] those no check reached.  [pcApart]
-- are the files with an error only as programs of their own: each with the
-- program that read it from another directory, and the first error of its own
-- check that no counted check has, one in the file itself before one in a file
-- it reads.  [pcBody] holds nothing of them.
public export data ProgramChecks = ProgramChecks {
  pcBody : String,
  pcNotices : List (String, Json),
  pcChecked : List String,
  pcInside : List String,
  pcApart : List (String, String, String),
  pcLate : List String,
}

-- Each error of the `{"files": [...]}` document as text [document]: the place
-- of its file (`placeOf`), the file's name there, and the diagnostic.
placedErrors : String -> <IO> List (String, String, Json)
placedErrors document = match parse document
  Err _ => []
  Ok doc =>
    flatMap
      (entry =>
        let name = optionOr "" (andThen (get "file" entry) asString)
        let place = placeOf name
        map
          (d => (place, name, d))
          (filter
            (d => andThen (get "severity" d) asInt == Some 1)
            (option [] toList (andThen (get "diagnostics" entry) asArray))))
      (option [] toList (andThen (get "files" doc) asArray))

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

-- What marks one diagnostic at one place among others.
errorMark : String -> Json -> String
errorMark place d = "\{place}\t\{render d}"

-- The first line of the diagnostic [d] of the file named [name].
firstLine : String -> Json -> String
firstLine name d =
  let entry = jObject [("file", JString name), ("diagnostics", jArray [d])]
  let line = optionOr "" (head (fileLines entry))
  if Str.length line > longestLine then
    "\{Str.take longestLine line}..."
  else
    line

-- The most of a diagnostic's first line that is shown beside the errors.
longestLine : Int
longestLine = 200

-- Whether the file at [path] is where a program starts: it declares `main`, or
-- is a test file.  Any other file is a part of the programs that import it.
startsProgram : String -> <IO> Bool
startsProgram path =
  endsWith "_test.mdk" path
    || option False declaresMain (toOption (readFile path))

-- One check made: the file it started at, that file's directory as the system
-- resolves it, whether the file starts a program, whether the check found no
-- error, and the places it read.
data Load = Load {
  ldFile : String,
  ldHome : String,
  ldStarts : Bool,
  ldClean : Bool,
  ldRead : H.HashMap String Unit,
}

-- The files [needed], and the files [further] while [inTime] says so, checked
-- each under its own project's profile.
--
-- A file with no manifest above it reads its imports from the directory of the
-- program that reached it.  So the files [isProgram] admits are checked first,
-- each as a program of its own.  A check started in a file's own directory
-- reads every import as a check of that file alone does: a file such a check
-- read at the place it is at (`placeOf`) was checked there.  Any other file is
-- checked as a program of its own.  When that finds an error in a file that a
-- program read from another directory with no error, the file has two answers.
-- The program's is the one counted, and the other is told beside it
-- ([pcApart]).
checkedPrograms : Toolchain ->
  (String -> <IO> Bool) ->
  List String ->
  List String ->
  (Unit -> <IO> Bool) ->
  <IO> Result ToolReply ProgramChecks
checkedPrograms toolchain isProgram needed further inTime =
  let stdlibDir = toolchain.tcStdlibDir
  let notices = Ref []
  let note = msg => notices := msg :: !notices
  let must = distinctPlaces needed
  let more =
    filter
      (file => not (any (== file) must))
      (distinctPlaces (needed ++ further))
  let loads = Ref []
  let late = Ref []
  let inside = Ref []
  let apart = Ref []
  let checkOne starts file =
    let (json, hasErr, paths) =
      checkPath toolchain.tcRuntimeSrc toolchain.tcCoreSrc stdlibDir note file
    let read = H.new ()
    each (path => H.insertInPlace (placeOf path) () read) paths
    let load = Load {
      ldFile = file,
      ldHome = homeOf file,
      ldStarts = starts,
      ldClean = not hasErr,
      ldRead = read,
    }
    loads := load :: !loads
    Some (file, json, hasErr)
  let whileInTime starts file =
    if inTime () then
      checkOne starts file
    else
      late := file :: !late
      None
  -- A file that starts no program, after the programs were checked.
  let partOne check file =
    let place = placeOf file
    let home = homeOf file
    let readIt load = isSome (H.get place load.ldRead)
    let before = !loads
    if any (load => load.ldHome == home && readIt load) before then
      inside := file :: !inside
      None
    else
      let made = check False file
      let passes load = load.ldStarts && load.ldClean && readIt load
      match (made, find passes before)
        (Some (_, json, True), Some load) =>
          apart := (file, load.ldFile, json) :: !apart
          -- What this check found is not counted, so it vouches for no
          -- file it read.
          loads := before
          None
        _ => made
  let (programs, parts) = partition isProgram must
  let (morePrograms, moreParts) = partition isProgram more
  let first = filterMap (checkOne True) programs
  let second = filterMap (whileInTime True) morePrograms
  let third = filterMap (partOne checkOne) parts
  let fourth = filterMap (partOne whileInTime) moreParts
  let checked =
    map ((file, json, _) => (file, json)) (first ++ second ++ third ++ fourth)
  let body = match checked
    [] => "{\"files\":[]}"
    [(_, json)] => json
    _ => mergedFiles (map snd checked)
  -- An error a counted check has as well is counted, so it is not told
  -- apart: a file whose check alone failed on nothing else has nothing to tell.
  let counted = H.new ()
  each
    ((_, json) =>
      each
        ((place, _, d) => H.insertInPlace (errorMark place d) () counted)
        (placedErrors json))
    checked
  let told (file, program, json) =
    let own = placeOf file
    let left =
      filter
        ((place, _, d) => isNone (H.get (errorMark place d) counted))
        (placedErrors json)
    let (inFile, elsewhere) = partition ((place, _, _) => place == own) left
    match inFile ++ elsewhere
      [] => None
      (_, name, d) :: _ => Some (file, program, firstLine name d)
  let made stale = ProgramChecks {
    pcBody = body,
    pcNotices = stale,
    pcChecked = map fst checked,
    pcInside = reverse !inside,
    pcApart = filterMap told (reverse !apart),
    pcLate = reverse !late,
  }
  match reverse !notices |> unique
    [] => Ok (made [])
    messages =>
      let reason = joinWith "\n" messages
      if envOr "MEDAKA_STRICT" "" /= "" then
        Err (toolArgError reason)
      else
        Ok (made [("staleStdlibInterfaces", JString reason)])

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

-- [paths] without a second spelling of a place a file is read at (`placeOf`).
distinctPlaces : List String -> <IO> List String
distinctPlaces paths =
  let seen = H.new ()
  filter
    (path =>
      let key = placeOf path
      let isFirst = isNone (H.get key seen)
      H.insertInPlace key () seen
      isFirst)
    paths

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

checkPath : String ->
  String ->
  String ->
  (String -> Unit) ->
  String ->
  <IO> (String, Bool, List String)
checkPath runtimeSrc coreSrc stdlibDir note path =
  bestEffort
    "an unreadable [target] leaves no profile selected, and the load reports the manifest"
    (carryManifestProfile stdlibDir path)
  let prelude = shippedInputs stdlibDir runtimeSrc coreSrc
  let files = CheckFiles {
    cfParse = stdlibModuleParser True note prelude,
    cfRead = _ => None,
    cfSeed =
      owned loaded =>
        let (served, notice) = seedCheckedNotice prelude owned loaded
        option () note notice
        served,
    cfHeads = servedHeadsUnlessProfile,
    cfTrace = None,
  }
  let (json, hasErr, drive) =
    checkJsonFileParts files False runtimeSrc coreSrc path stdlibDir
  let refused =
    if hasErr then
      None
    else
      checkTargetJson
        entryTargetRefusal
        runtimeSrc
        coreSrc
        path
        stdlibDir
        json
        drive
  let paths = option [] (made => map snd made.cdPaths) drive
  match refused
    Some refusal => (ppCheckJson refusal, True, paths)
    None => (ppCheckJson json, hasErr, paths)

-- Several `{"files": [...]}` documents as one, with one entry for each file.  What a
-- check says of a file can depend on the program that loaded it, since an import may read
-- another file there and only a program's own check warns of the shape of its `main`: the
-- entry holds every diagnostic that some document has.  A file is one entry at
-- each place it is read (`placeOf`): a program a link starts in another
-- directory is another program, and its diagnostics are under the link's path.
mergedFiles : List String -> <IO> String
mergedFiles documents =
  let entries =
    flatMap
      (text => match parse text
        Ok doc => option [] toList (andThen (get "files" doc) asArray)
        Err _ => [])
      documents
  let held = H.new ()
  let seen = H.new ()
  let order = Ref []
  each
    (entry =>
      let name = optionOr "" (andThen (get "file" entry) asString)
      let key = placeOf name
      if isNone (H.get key held) then
        order := (key, name) :: !order
        H.insertInPlace key [] held
      each
        (d =>
          let mark = "\{key}\t\{render d}"
          if isNone (H.get mark seen) then
            H.insertInPlace mark () seen
            H.insertInPlace key (d :: optionOr [] (H.get key held)) held)
        (option [] toList (andThen (get "diagnostics" entry) asArray)))
    entries
  let entryOf (key, name) = jObject [
    ("file", JString name),
    ("diagnostics", jArray (reverse (optionOr [] (H.get key held)))),
  ]
  render (jObject [("files", jArray (map entryOf (reverse !order)))])

-- ── symbol-name addressing ──────────────────────────────────────────────────
-- `medaka_explain` accepts an alternative to a numeric `col`: a `symbol` name to
-- locate on `line`, so a caller that cannot reliably count characters names the
-- identifier instead of computing an offset.  A miss names the identifiers that are
-- on the line, so a wrong guess is self-correcting.

-- The `symbol` argument, normalized: an empty string reads as "not
-- provided" (same as absent), never as "search for the empty string" — this
-- codebase has a documented trap where an empty-but-present JSON value
-- silently behaves as "set", so both states must collapse to the same
-- fallback (drop to 'col', or the "missing argument" error if neither was
-- given).
fieldSymbol : Json -> Option String
fieldSymbol args = match fieldStr "symbol" args
  Some "" => None
  other => other

-- The raw text of a zero-based line, excluding its line terminator.
lineTextAt : String -> Int -> Option String
lineTextAt src line = lineTextAtIndexed (indexSource src) src line

lineTextAtIndexed : SourceIndex -> String -> Int -> Option String
lineTextAtIndexed index src line =
  map
    (start =>
      stringSlice
        start
        (lineTextEnd (stringToChars src) (stringLength src) start)
        src)
    (sourcePositionToOffset index (line + 1) 0)

lineTextEnd : Array Char -> Int -> Int -> Int
lineTextEnd arr len i0 = go i0
  where
    go i
      | i >= len = len
      | arrayGetUnsafe i arr == '\n' || arrayGetUnsafe i arr == '\r' = i
      | otherwise = go (i + 1)

-- Columns of the identifier tokens on a line that spell `symbol`; a word in a comment
-- or a string is no token.
symbolColumns : String -> Int -> String -> List Int
symbolColumns src line symbol =
  filterMap
    ((name, col) => if name == symbol then Some col else None)
    (identifiersOnLine src line)

-- "name (col N), name (col N), …" for a miss-hint message; "(none)" for an
-- identifier-free line.
describeIdentifiers : List (String, Int) -> String
describeIdentifiers [] = "(none)"
describeIdentifiers ids = joinWith ", " (map identColDesc ids)

identColDesc : (String, Int) -> String
identColDesc pair =
  stringConcat [fst pair, " (col ", intToString (snd pair), ")"]

-- ── medaka_explain tool ───────────────────────────────────────────────────────

-- medaka_explain handler: read `file` from disk and infer the type at `line`
-- plus either `col` (UTF-16) or `symbol` (#849 — resolved to a column by
-- searching the line's own text, so a caller never has to count characters).
-- `symbol` matching MORE than one identifier on the line reports each match
-- rather than silently picking one.  Any miss — off-identifier `col`, or a
-- `symbol` absent from the line — is a CLEAN, ACTIONABLE result
-- (isError=false, never a crash) naming the identifiers actually on that
-- line, so a wrong guess is self-correcting.  A missing file or bad
-- arguments ⇒ an isError result (the arguments were malformed, not the
-- call).
typeAt : String -> String -> String -> Json -> <IO> TypeAt
typeAt runtimeSrc coreSrc stdlibDir args = match (
  fieldStr "file" args,
  fieldInt "line" args,
)
  (Some path, Some line) => match readFile path
    Err e => TypeRefused (cannotReadFile "medaka_explain" path e)
    Ok src => match (fieldInt "col" args, fieldSymbol args)
      -- The name decides and the column chooses among its places on the line, so
      -- a column counted another way still finds the name.
      (Some col, Some symbol) =>
        let nearest =
          head (sortOn (c => abs (c - col)) (symbolColumns src line symbol))
        -- An operator or a literal of the line is the place asked about, and has
        -- no type of a name: the column is not read as another place.
        if isNone nearest && isTokenOnLine src line symbol then
          NoNameThere
            "`\{symbol}` on line \{intToString (line + 1)} of '\{path}' is not a name, so it has no type here."
        else
          typeAtOneCol
            runtimeSrc
            coreSrc
            stdlibDir
            path
            src
            line
            (optionOr col nearest)
      (None, None) =>
        TypeRefused
          (toolArgError
            "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)")
      (Some col, None) =>
        typeAtOneCol runtimeSrc coreSrc stdlibDir path src line col
      (None, Some symbol) =>
        let index = indexSource src
        match lineTextAtIndexed index src line
          None =>
            NoNameThere
              (stringConcat [
                "medaka_explain: line ",
                intToString (line + 1),
                " does not exist in '",
                path,
                "'",
              ])
          Some _ => match symbolColumns src line symbol
            [] =>
              NoNameThere
                (stringConcat [
                  "no identifier named '",
                  symbol,
                  "' on line ",
                  intToString (line + 1),
                  " of '",
                  path,
                  "' — identifiers on this line: ",
                  describeIdentifiers (identifiersOnLine src line),
                ])
            [col] => typeAtOneCol runtimeSrc coreSrc stdlibDir path src line col
            cols =>
              typeAtManyCols
                index
                runtimeSrc
                coreSrc
                stdlibDir
                path
                src
                line
                symbol
                cols
  _ =>
    TypeRefused
      (toolArgError
        "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")

-- Resolve one (line, col) via the existing stateless hover harness
-- (tools.lsp.typeAtPoint).  A miss is enriched with the identifiers actually
-- on that line (#849) — applies to BOTH addressing modes, since a col-mode
-- miss is exactly the ambiguity #849 reports.
typeAtOneCol : String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  Int ->
  <IO> TypeAt
typeAtOneCol runtimeSrc coreSrc stdlibDir path src line col =
  match typeAtPoint runtimeSrc coreSrc stdlibDir path src line col
    Some ty => TypeIs ty
    None => NoNameThere (typeAtMissNote src line col)

typeAtMissNote : String -> Int -> Int -> String
typeAtMissNote src line col = match lineTextAt src line
  None => stringConcat [
    "no symbol at line ",
    intToString (line + 1),
    " col ",
    intToString col,
  ]
  Some _ =>
    let names = identifiersOnLine src line
    -- A name at the column is a place the analysis gave no type: it did not
    -- reach it, or the name is no value.
    let lead = match find ((_, at) => at == col) names
      Some (name, _) => "no type is recorded for `\{name}` at line "
      None => "no symbol at line "
    stringConcat [
      lead,
      intToString (line + 1),
      " col ",
      intToString col,
      " — identifiers on this line: ",
      describeIdentifiers names,
    ]

-- `symbol` matched more than one identifier on `line` — report EACH
-- resolved type rather than silently picking the first (#849's "or all
-- matches if ambiguous, returning each").
typeAtManyCols : SourceIndex ->
  String ->
  String ->
  String ->
  String ->
  String ->
  Int ->
  String ->
  List Int ->
  <IO> TypeAt
typeAtManyCols index runtimeSrc coreSrc stdlibDir path src line symbol cols =
  let header = stringConcat
    [
      "'",
      symbol,
      "' is ambiguous on line ",
      intToString (line + 1),
      " — ",
      intToString (length cols),
      " matches:",
    ]
  -- Every match is answered from one analysis of the file.
  let answers =
    typeAtPointsWithIndex index runtimeSrc coreSrc stdlibDir path src line cols
  let bodies = zipWith typeAtColLine cols answers
  TypeIs (joinWith "\n" (header :: bodies))

typeAtColLine : Int -> Option String -> String
typeAtColLine col (Some ty) = stringConcat ["  col ", intToString col, ": ", ty]
typeAtColLine col None = stringConcat ["  col ", intToString col, ": no symbol"]

-- ── medaka_explain tool: dispatch ──────────────────────────────────────────────

-- medaka_explain: the type of the name at a place, and the dispatch there when the
-- typechecker recorded one.
runExplainTool : String -> String -> String -> Json -> <IO> ToolReply
runExplainTool runtimeSrc coreSrc stdlibDir args =
  if isSome (fieldStr "file" args)
    && not
      (saysWhere args) then match explainReply runtimeSrc coreSrc stdlibDir args
    -- Every dispatch of a file or of a line: no one name is asked about, so no type.

    Ok (text, doc) => succeeded (Worded text doc)
    Err why => toolArgError why
  else match typeAt runtimeSrc coreSrc stdlibDir args
    TypeRefused reply => reply
    found =>
      let explained = explainReply runtimeSrc coreSrc stdlibDir args
      let dispatch = match explained
        Ok (text, doc) if saysDispatch doc => Some (text, doc)
        _ => None
      let (errors, refusals) = match explained
        Ok (_, doc) => (countIn "errorCount" doc, countIn "targetRefusals" doc)
        Err _ => (0, 0)
      -- What is known of the errors: the declarations asked about that have one
      -- of their own, and the first errors of the file.
      let (ownErrors, firstErrors) = match explained
        Ok (_, doc) =>
          (placeNotes doc, map errorAtLine (itemsIn "firstErrors" doc))
        Err _ => ([], [])
      match (found, dispatch)
        -- The type is read from an analysis that goes on past an error, so it is
        -- given for a file `medaka check` refuses: the answer says so.
        (TypeIs ty, None) if errors > 0 =>
          let note =
            "Note: the program has \{if errors == 1 then "1 error" else "\{intToString errors} errors"}, so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors."
          succeeded (PlainText (joinWith "\n" (ty :: note :: ownErrors)))
        (TypeIs ty, None) if refusals > 0 =>
          let note =
            "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with \{if refusals == 1 then "1 error" else "\{intToString refusals} errors"} that medaka_check lists. The type is as the check decided it."
          succeeded (PlainText "\{ty}\n\{note}")
        (TypeIs ty, Some (text, doc)) =>
          succeeded
            (Worded
              "\{ty}\n\{text}"
              (jObject [("type", JString ty), ("dispatch", doc)]))
        (TypeIs ty, None) => succeeded (PlainText ty)
        (NoNameThere _, Some (text, doc)) =>
          succeeded (Worded text (jObject [("dispatch", doc)]))
        (NoNameThere why, None) if errors > 0 =>
          let count =
            if errors == 1 then "1 error" else "\{intToString errors} errors"
          let note = match firstErrors
            [] => "Note: the program has \{count}, which medaka_check lists."
            _ =>
              "Note: the program has \{count}, which medaka_check lists. A name has no type where an error stopped the analysis. The first:"
          succeeded (PlainText (joinWith "\n" (why :: note :: firstErrors)))
        (NoNameThere why, None) if refusals > 0 =>
          succeeded
            (PlainText
              "\{why}\nNote: the project's target profile refuses this program, as medaka_check says.")
        (NoNameThere why, None) => succeeded (PlainText why)
        (TypeRefused reply, _) => reply

-- The error a dispatch answer reports over the place asked about, as the line
-- its text has for it.
errorHereLine : Json -> String
errorHereLine d = match get "message" d
  Some (JString message) => "error here: \{message}"
  _ => "error here"

-- What a dispatch answer knows of the errors at its one place: the error over
-- it, and the declarations asked about that have an error of their own.
notesOf : Json -> List String
notesOf doc =
  let listed key = option [] toList (andThen (get key doc) asArray)
  map errorHereLine (listed "diagnostics")
    ++ flatMap refusedLines (listed "refusedDeclarations")

-- The same of an answer about a name: its one place, or, of a name that is on
-- the line more than once, each place's own under the columns it holds for.
placeNotes : Json -> List String
placeNotes doc = match option [] toList (andThen (get "matches" doc) asArray)
  [] => notesOf doc
  places =>
    let noted =
      filterMap
        (place => match (andThen (get "col" place) asInt, get "result" place)
          (Some col, Some result) => match notesOf result
            [] => None
            notes => Some (joinWith "\n" notes, col)
          _ => None)
        places
    flatMap
      ((cols, notes) =>
        ["At col \{joinWith ", " (map intToString cols)}:", notes])
      (sortOn fst (sameNotes (sortOn fst noted)))

-- The columns of each run of places with the same notes.
sameNotes : List (String, Int) -> List (List Int, String)
sameNotes [] = []
sameNotes ((notes, col) :: rest) = match sameNotes rest
  (cols, same) :: more if same == notes => (col :: cols, same) :: more
  others => ([col], notes) :: others

-- What the type lookup found at a place.  [NoNameThere] says what names the line
-- has: an operator or a literal is such a place, and may have a dispatch all the same.
data TypeAt = TypeIs String | NoNameThere String | TypeRefused ToolReply

-- The count a dispatch answer gives under [key], of the one place it is about
-- or of the first of several.
countIn : String -> Json -> Int
countIn key doc =
  let counted d = andThen (get key d) asInt
  let places = option [] toList (andThen (get "matches" doc) asArray)
  optionOr
    0
    (orElse
      (counted doc)
      (head (filterMap (place => andThen (get "result" place) counted) places)))

-- The list a dispatch answer gives under [key], of the one place it is about
-- or of the first of several.
itemsIn : String -> Json -> List Json
itemsIn key doc =
  let listed d = andThen (get key d) asArray
  let places = option [] toList (andThen (get "matches" doc) asArray)
  option
    []
    toList
    (orElse
      (listed doc)
      (head (filterMap (place => andThen (get "result" place) listed) places)))

saysDispatch : Json -> Bool
saysDispatch doc =
  let dispatches d = get "answer" d == Some (JString "dispatches")
  dispatches doc
    || any
      (place => option False dispatches (get "result" place))
      (option [] toList (andThen (get "matches" doc) asArray))

-- ── medaka_find tool: outline ───────────────────────────────────────────────────────

reasonName : InvalidReason -> String
reasonName InvalidDeclaration = "invalidDeclaration"
reasonName TerminalLexError = "terminalLexError"
reasonName UnclosedDelimiter = "unclosedDelimiter"
reasonName MismatchedDelimiter = "mismatchedDelimiter"
reasonName UntrustedBoundary = "untrustedBoundary"
reasonName RecoveryBudget = "recoveryBudget"

stopName : RecoveryStop -> String
stopName ReachedEnd = "reachedEnd"
stopName StoppedLexically = "stoppedLexically"
stopName StoppedDelimiter = "stoppedDelimiter"
stopName StoppedBoundary = "stoppedBoundary"
stopName ExhaustedBudget = "exhaustedBudget"

regionPosition : SourceIndex -> Int -> Json
regionPosition index off = match offsetToUtf16Position index off
  Some (line, col) => jPosition line col
  None => JNull

symbolsResult : String ->
  String ->
  SourceRevision ->
  PreparedSyntax ->
  ToolReply
symbolsResult path src revision syntax =
  let result = snapshotSyntaxResult syntax
  let (completeness, stop) = match recoveredCompleteness result
    Complete => ("complete", JNull)
    Partial why => ("partial", JString (stopName why))
  let (regions, diagnostics) = match snapshotSyntaxSnapshot syntax
    None =>
      let (line, col) = sourceEndUtf16Position src
      (
        [
          jObject [
            ("start", jObject [("line", JInt 0), ("character", JInt 0)]),
            ("end", jObject [("line", JInt line), ("character", JInt col)]),
            ("reason", JString "recoveryBudget"),
          ],
        ],
        [],
      )
    Some (SourceSnapshot _ _ _ _ index) => (
      map
        (region => match invalidExtent region
          SourceExtent start end => jObject [
            ("start", regionPosition index start),
            ("end", regionPosition index end),
            ("reason", JString (reasonName (invalidReason region))),
          ])
        (invalidRegions result),
      map
        (d => diagnosticJsonOr index JNull (parseDiagnosticToDiag path d))
        (recoveredDiagnostics result),
    )
  let parse = [
    (
      "origin",
      jObject [
        ("uri", JString (uriOfPath path)),
        ("version", JNull),
        ("generation", JInt 0),
      ],
    ),
    ("completeness", JString completeness),
    ("stop", stop),
    ("invalidRegions", jArray regions),
    ("diagnostics", jArray diagnostics),
  ]
  match symbolsFromRecovered revision syntax
    Err _ => toolArgError "medaka_find: snapshot mismatch"
    Ok symbols => succeeded (Outline symbols parse)

runSymbolsCached : Ref McpSyntaxState -> String -> Json -> <IO> ToolReply
runSymbolsCached state stdlibDir args =
  if asksForSearch args then
    let (McpSyntaxState _ _ _ session) = !state
    navigated SearchAnswer (searchReply session stdlibDir args)
  else
    outlineFile state args

outlineFile : Ref McpSyntaxState -> Json -> <IO> ToolReply
outlineFile state args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project"
  Some path => match readFile path
    Err e => cannotReadFile "medaka_find" path e
    Ok src =>
      let (revision, prepared) = mcpPrepared state path src
      symbolsResult path src revision prepared

-- ── medaka_check tool: `fix` ───────────────────────────────────────────────────────────

-- Boolean field accessor with a default: absent key or a non-boolean JSON
-- value both fall back to `dflt` (an argument-shape error, not a crash — the
-- caller reports it, same policy as fieldStr/fieldInt).
fieldBoolOr : String -> Bool -> Json -> Bool
fieldBoolOr key dflt j = match get key j
  Some (JBool b) => b
  _ => dflt

-- The formatted text, or why there is none: the source does not parse.
fmtOutcome : String -> Result String String
fmtOutcome src = match tokenizeWithOffsetPairs src
  (toks, pairs) => match formatSourceChecked src toks pairs
    Err e =>
      let index = indexSource src
      let offset =
        clampSourcePositionToOffset index (parseErrorLine e) (parseErrorCol e)
      let loc = match offsetToUtf16Position index offset
        Some (line, col) => "line \{intToString line}, col \{intToString col}"
        None => "unknown position"
      Err "does not parse (\{loc}): \{parseErrorMessage e}"
    Ok formatted => Ok formatted

-- What became of one file.  [Reformatted] counts the runs of lines that changed,
-- and is a file that was written, or under `check` one that would be.
data Formatting =
  | Reformatted Int
  | Formatted
  | Unparsed String
  | Unformattable String

-- Formats the file at [path] where it is, as `medaka fmt --write` does: a
-- byte-pinned file and formatted text that does not parse are left as they are.
formatFile : Bool -> String -> <IO> Formatting
formatFile check path = match readFile path
  Err e => Unformattable "cannot be read: \{hostTextAt path e}"
  Ok src => match fmtOutcome src
    Err why => Unparsed why
    Ok formatted if formatted == src => Formatted
    Ok formatted =>
      let runs = length (lineEdits src formatted)
      if check then
        Reformatted runs
      else match (pinnedRefusal path, formattedParseFault formatted)
        (Some refusal, _) =>
          Unformattable (optionOr refusal (stripPrefix "\{path} " refusal))
        (None, Some fault) =>
          Unformattable
            "was not rewritten: the formatted text does not parse (\{fault}). This is a fault in the formatter, and the file is unchanged"
        (None, None) => match rewriteSource path src formatted
          Err e => Unformattable "cannot be written: \{hostTextAt path e}"
          Ok _ => Reformatted runs

formattingJson : (String, Formatting) -> Json
formattingJson (path, outcome) =
  jObject
    (("file", JString path)
      :: (match outcome
        Reformatted runs => [("changed", JBool True), ("runs", JInt runs)]
        Formatted => [("changed", JBool False)]
        Unparsed why => [("failed", JString why)]
        Unformattable why => [("failed", JString why)]))

-- One line for each file that was not formatted already.
formattingLine : Bool -> (String, Formatting) -> List String
formattingLine check (path, outcome) = match outcome
  Reformatted runs =>
    let said =
      if check then
        "not formatted, \{counted runs "place"} would change"
      else
        "formatted, \{counted runs "place"} changed"
    ["\{path}: \{said}"]
  Formatted => []
  Unparsed _ =>
    if check then [] else ["\{path}: not formatted, it does not parse"]
  Unformattable why => ["\{path}: FAILED, it \{why}"]

-- Formats [paths] where they are, or under [check] says which are not formatted.
-- A file that could not be formatted makes the result an error, and the others
-- are formatted all the same.  A file that does not parse is not such a file: the
-- check that follows reports it, with the place.
fmtFiles : Bool -> List String -> <IO> ToolReply
fmtFiles check paths =
  let outcomes = map (path => (path, formatFile check path)) paths
  let isClean (_, outcome) = match outcome
    Formatted => True
    _ => False
  let hasFailed (_, outcome) = match outcome
    Unformattable _ => True
    _ => False
  let isUnparsed (_, outcome) = match outcome
    Unparsed _ => True
    _ => False
  let unparsed = count isUnparsed outcomes
  let total = length outcomes - unparsed
  let clean = count isClean outcomes
  let failures = count hasFailed outcomes
  let changed = total - clean - failures
  let headline =
    if check then
      if changed + failures == 0 then
        "Formatted already: \{counted total "file"}. Nothing was written."
      else
        "\{counted changed "file"} of \{intToString total} not formatted. Nothing was written; call again with `fix` to format."
    else if changed + failures == 0 then
      "Formatted already: \{counted total "file"}. Nothing needed writing."
    else
      "Formatted and wrote \{counted changed "file"} of \{intToString total}; \{intToString clean} formatted already."
  let failed =
    if failures == 0 then [] else ["\{counted failures "file"} FAILED."]
  ToolReply {
    body =
      Worded
        (joinWith
          "\n"
          ((if total == 0 then [] else [headline])
            ++ failed
            ++ flatMap (formattingLine check) outcomes))
        (jObject [
          ("clean", JBool (changed + failures + unparsed == 0)),
          ("written", JBool (not check && changed > 0)),
          ("files", jArray (map formattingJson outcomes)),
        ]),
    isError = failures > 0,
    notices = [],
  }

-- ── medaka_check tool: `lint` ──────────────────────────────────────────────────────────

-- `paths` -> `List String`, or `None` if missing, not a JSON array, or
-- containing any non-string element — a malformed `paths` is reported as an
-- argument error, never silently dropped/skipped element-by-element.
pathsArg : Json -> Option (List String)
pathsArg args = do
  v <- get "paths" args
  do
    arr <- asArray v
    allJsonStrings (toList arr)

allJsonStrings : List Json -> Option (List String)
allJsonStrings [] = Some []
allJsonStrings (j :: rest) = match (asString j, allJsonStrings rest)
  (Some s, Some ss) => Some (s :: ss)
  _ => None

-- Optional comma-separated rule-name-list argument -> `List String`. Absent or
-- empty-string -> `[]` (no filtering); reuses `tools.lint.splitLintNames` (the
-- exact splitter `parseLintFlagList` uses for the CLI's `--deny=`/`--only=`/
-- `--disable=` flags) so the CLI and MCP surfaces can never parse "a,b,c"
-- differently.
lintNameListArg : String -> Json -> List String
lintNameListArg key args = match fieldStr key args
  None => []
  Some "" => []
  Some s => splitLintNames s

-- Sequence `lintFileDiagTripleParsed` over every target path, in order (same
-- explicit-recursion idiom `medaka_cli.mdk`'s `lintFilesToDiagTriples` uses —
-- `map` over an effectful function is not how this codebase sequences an
-- `<IO>` list traversal).  Carries the parse (`Positions`, `List Decl`) along
-- so the cross-file tier can reuse it — the SAME no-second-parse discipline
-- `lint_cmd.mdk`'s `lintFilesToDiagQuads` uses.
--
-- `idx` is the stdlib reference index, built ONCE by the caller and threaded:
-- it is the same value for every path in the request, and rebuilding it per
-- path would re-parse the whole stdlib once per target file.  Exported so
-- `compiler/tools/lint_test.mdk`'s renderer-parity property can call the SAME
-- function `runLintTool` calls, rather than a reimplementation.
export
lintPathsToDiagQuads : StdlibIndex ->
  List String ->
  List String ->
  List String ->
  List String ->
  <IO> List (String, String, List Diag, Positions, List Decl)
lintPathsToDiagQuads idx disable only deny paths =
  map
    (f =>
      lintFileDiagTripleParsed
        idx
        (disable ++ internalDisabledFor False f)
        only
        deny
        f)
    paths

-- Run the project-rule tier (`runProjectRules`) over the summaries of the
-- parses `quads` already carries, honoring `only`/`disable` (inside
-- `runProjectRules`), inline `-- lint-disable-*` directives
-- (`applySuppressionsMulti`, each finding anchored to its own file), then
-- `deny` promotion — mirroring `lint_cmd.mdk`'s `projectJsonFindings` and the
-- human-text `runProjectReport` path.  Never renders; the caller folds the
-- result into the JSON triples via `mergeProjectIntoTriples`.
export
projectMcpFindings : StdlibIndex ->
  List String ->
  List String ->
  List String ->
  List (String, String, List Diag, Positions, List Decl) ->
  <IO> List Finding
projectMcpFindings idx disable only deny quads =
  let summaries = map (quadSummaries only disable) quads
  let raw =
    dropInactiveInternalProject
      allProjectRules
      False
      (runProjectRules only disable idx summaries)
  let suppressed = applySuppressionsMulti (map quadToSrc quads) raw
  applyFindingDeny deny suppressed

-- The handler of `lint`: run the lint pipeline (all rules, inline
-- `-- lint-disable-*` suppression, then the `disable`/`only`/`deny` filters)
-- over every path in `paths` and return the SAME `{"files":[...]}` envelope
-- `medaka_check`/`medaka lint --json` emit (via `cjAllToJson`) — one schema
-- across all three surfaces. Each `Finding` becomes a `Diag` via
-- `findingToDiag` (inside `lintFileDiagTripleParsed`), which stamps the lint
-- RULE NAME into the diagnostic's `code`. Cross-file rules participate too
-- (#2701 leg 3, parity with `medaka lint --json`): `lintPathsToDiagQuads`
-- keeps each path's parse, `projectMcpFindings` runs `runProjectRules`
-- over their summaries, and `mergeProjectIntoTriples` folds each finding into its own
-- file's `diagnostics` array — its synthesized-entry fallback for a
-- duplicate's partner file lying outside `paths` is unreachable here, since
-- `paths` is exactly the set every cross-file rule runs over.
runLintTool : String -> String -> String -> Json -> <IO> ToolReply
runLintTool _runtimeSrc _coreSrc _stdlibDir args = match pathsArg args
  None =>
    toolArgError
      "medaka_check: missing or invalid argument — require 'paths' (array of strings)"
  Some paths => match firstUnreadable paths
    Some (path, e) => cannotReadFile "medaka_check" path e
    None => lintReadable paths args

-- The first of [paths] that is not a readable file. The lint pipeline takes one
-- for an empty source, which has no findings.
firstUnreadable : List String -> <FileRead> Option (String, String)
firstUnreadable [] = None
firstUnreadable (path :: rest) = match readFile path
  Err e => Some (path, e)
  Ok _ => firstUnreadable rest

lintReadable : List String -> Json -> <IO> ToolReply
lintReadable paths args =
  let disable = lintNameListArg "disable" args
  let only = lintNameListArg "only" args
  let deny = lintNameListArg "deny" args
  -- at most once per REQUEST, not per path (see lintPathsToDiagQuads) — and
  -- not at all when no index reader is active for these paths (see
  -- `indexForRun`).
  let indexResult = indexForRun False only disable paths
  match indexResult
    Err faults =>
      failed
        (DiagnosticFiles
          (cjAllToJson
            (map
              ((StdlibIndexError { path, source, diagnostic }) =>
                (path, source, [diagnostic]))
              faults)))
    Ok idx =>
      let quads = lintPathsToDiagQuads idx disable only deny paths
      let triples = map dropQuadParse quads
      let cross = projectMcpFindings idx disable only deny quads
      let merged = mergeProjectIntoTriples cross triples
      succeeded (DiagnosticFiles (cjAllToJson merged))

-- ── medaka_test tool ──────────────────────────────────────────────────────────

-- The engine `medaka_test` runs when the caller names none: native, the same
-- default `medaka test` has (`parseTestEngines`, tools/test_options.mdk), so an
-- agent and a human running the same file get the same verdict.  The optional
-- `engine` argument ("native" | "eval") opts into the interpreter.  The tool
-- description and the payload's `engine`/`note` fields are DERIVED from the
-- engine list that was asked for / actually ran, never a hand-written literal.
mcpTestDefaultEngines : List Engine
mcpTestDefaultEngines = [EngNative]

mcpTestEngineHasNative : List Engine -> Bool
mcpTestEngineHasNative [] = False
mcpTestEngineHasNative (EngNative :: _) = True
mcpTestEngineHasNative (_ :: rest) = mcpTestEngineHasNative rest

-- The `engine` argument: a missing key selects the default; a present value
-- must be the string "native" or "eval".  Anything else, including a non-string
-- value and an explicit null, is an argument error, not a silent fallback to the
-- default.
mcpTestEnginesArg : Json -> Result String (List Engine)
mcpTestEnginesArg args = match get "engine" args
  None => Ok mcpTestDefaultEngines
  Some (JString "native") => Ok [EngNative]
  Some (JString "eval") => Ok [EngInterp]
  Some (JString other) =>
    Err
      "medaka_test: unknown engine '\{other}' — 'engine' must be \"native\" (default) or \"eval\""
  Some _ =>
    Err
      "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""

-- The caveat sentence, derived from `engines`: an interpreter-only run keeps
-- the original #81 warning; a run that includes the native engine says which
-- engine produced both its doctest and property verdicts.
mcpTestCaveat : List Engine -> String
mcpTestCaveat engines
  | mcpTestEngineHasNative engines =
    "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead."
  | otherwise =
    "⚠️ RESULTS ARE UNDER THE INTERPRETER (\{engineName EngInterp}), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."

mcpTestDescription : String
mcpTestDescription =
  "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\"."

-- inputSchema: `file` (path), required.
medakaTestSchema : Json
medakaTestSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "file",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString "The .mdk file.",
          ),
        ],
      ),
      (
        "engine",
        jObject [
          ("type", JString "string"),
          ("enum", jArray [JString "native", JString "eval"]),
          (
            "description",
            JString "\"native\" is the default.",
          ),
        ],
      ),
      (
        "filter",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Run only the doctests, properties and tests whose name holds this text.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file"]),
]

exampleJson : (Example, ExResult) -> Json
-- The CLI's `cliExampleJson` (test_json.mdk) renders the same fields through
-- the shared `exResultJsonFields`; it keeps the unadjusted `line` and adds an
-- `engine` per row, which this one-engine call omits.
exampleJson (ex, res) =
  jObject
    ([("line", JInt (exampleLine ex - 1)), ("input", JString (exampleInput ex))]
      ++ exResultJsonFields res)

doctestsJson : RunResult -> Json
-- test_json.mdk's `cliDoctestsJson` builds the same four counts from the merged
-- per-engine runs; sharing them would add an export to tools/doctest.mdk for
-- two four-line bodies.
doctestsJson run = jObject [
  ("total", JInt (runPassed run + runFailed run + runErrors run)),
  ("passed", JInt (runPassed run)),
  ("failed", JInt (runFailed run)),
  ("errors", JInt (runErrors run)),
  ("examples", jArray (map exampleJson (runDetails run))),
]

propJson : List (String, Int) -> GradedProp -> Json
-- Same fields as test_json.mdk's private `cliGradedPropJson`; each module owns
-- its own `--json` envelope, and exporting the CLI's row builder for one
-- ten-line function is not worth the widened surface.
-- lint-disable-next-line rule-duplicate-body
propJson lines row =
  let p = gradedPropRaw row
  jObject
    ([
        ("engine", JString (propResultEngine p)),
        ("name", JString (propResultName p)),
      ]
      ++ propLineField lines row
      ++ [
        ("status", JString (gradedPropStatus row)),
        ("rawStatus", JString (gradedPropRawStatus row)),
        ("detail", JString (propResultDetail p)),
        ("failureKind", propFailureKindJson (propResultFailureKind p)),
        ("seed", JInt (propResultSeed p)),
        ("cases", JInt (propResultCases p)),
      ]
      ++ issueField (gradedPropIssue row)
      ++ pinField (gradedPropPinDetail row))

issueField : Option Int -> List (String, Json)
issueField None = []
issueField (Some issue) = [("issue", JInt issue)]

pinField : Option String -> List (String, Json)
pinField None = []
pinField (Some detail) = [("pin", JString detail)]

allPropsPass : List GradedProp -> Bool
allPropsPass [] = True
allPropsPass (p :: rest) = gradedPropPassed p && allPropsPass rest

countPassProps : List GradedProp -> Int
countPassProps [] = 0
countPassProps (p :: rest) =
  (if propResultPassed (gradedPropRaw p) && gradedPropPassed p then 1 else 0)
    + countPassProps rest

countFailProps : List GradedProp -> Int
countFailProps [] = 0
countFailProps (p :: rest) =
  (if gradedPropPassed p then 0 else 1) + countFailProps rest

-- The first (a call runs exactly one engine) doctest run, keyed off whichever engine actually
-- ran it — `runTestGradedReport` tags each `RunResult` by the `Engine`
-- that produced it, so this never has to assume which one that was.
primaryDoctestRun : List (Engine, RunResult) -> RunResult
primaryDoctestRun [] = RunResult 0 0 0 0 []
primaryDoctestRun ((_, run) :: _) = run

-- The run OVERALL passed iff the module type-checked
-- AND every engine's doctest run and every property passed.  A refused file ran
-- no phase, so it did not pass.
testReportOk : Result TestReportError GradedReport -> Bool
testReportOk (Err _) = False
testReportOk (Ok graded) =
  allDoctestRunsOk graded.doctests
    && allPropsPass graded.props
    && cliCountFailedGradedTests graded.tests == 0
    && noneNotRun graded.notRun

allDoctestRunsOk : List (Engine, RunResult) -> Bool
allDoctestRunsOk [] = True
allDoctestRunsOk ((_, run) :: rest) =
  runFailed run == 0 && runErrors run == 0 && allDoctestRunsOk rest

-- Setup, parse, and typecheck failures expose `typeError`; on rejection,
-- `doctests`/`properties`/`summary` are then the untouched empty defaults
-- (mirrors the CLI's `runTest`, which never reaches `driveAll` on a gate
-- failure either). Diagnostic messages and structured ranges are separate;
-- setup errors retain their original text.
typeErrorField : Result TestReportError a -> List (String, Json)
typeErrorField (Ok _) = []
typeErrorField (Err (TestSetupError errText)) = [("typeError", JString errText)]
typeErrorField (Err (TestDiagnosticError triples)) = [
  (
    "typeError",
    JString (joinWith "\n" (flatMap testDiagnosticMessages triples)),
  ),
  ("typeDiagnostics", jArray (map testDiagnosticFile triples)),
]

testDiagnosticMessages : (String, String, List Diag) -> List String
testDiagnosticMessages (_, _, diags) =
  map messageText (filter diagIsError diags)

testDiagnosticFile : (String, String, List Diag) -> Json
testDiagnosticFile (path, src, diags) = cjFileEntry path src diags

-- One `test "…"` declaration's row.  A pass gives no operands: a file has many,
-- and what a passing comparison compared is not what a caller reads.
testRowJson : GradedTest -> Json
testRowJson row =
  let (_, name, line, raw) = gradedTestRaw row
  let operands = match raw
    Pass _ _ => []
    Fail detail expected actual =>
      [("expected", JString expected), ("actual", JString actual)]
        ++ (if detail == "" then [] else [("detail", JString detail)])
    Errored detail => [("detail", JString detail)]
  jObject
    ([
        ("name", JString name),
        ("line", JInt line),
        ("status", JString (gradedTestStatus row)),
      ]
      ++ operands
      ++ option [] (n => [("issue", JInt n)]) (gradedTestIssue row)
      ++ option [] (text => [("pin", JString text)]) (gradedTestPinDetail row))

-- The full structured result body.  `note` reaches only a session answered in
-- `JsonText` style; the summary of a `Structured` one names the engine instead.
-- `engine`/`note` carry the engine
-- caveat INTO the payload (not just the tool description) so a consumer that
-- never read the description is still told what these results cover — and,
-- like the description, both are DERIVED from the engines that actually ran
-- (`cliDoctestRunEngineNames`), or for a file refused before any engine touched it
-- from the engines that would have run (`requested`).
testReportJson : String ->
  List Engine ->
  Result TestReportError GradedReport ->
  Json
testReportJson path requested outcome =
  let GradedReport { doctests, props, propLines, tests, notRun } =
    gradedRows outcome
  let engines =
    if isOk outcome then cliDoctestRunEngineNames doctests else requested
  jObject
    ([
        ("file", JString path),
        ("engine", JString (cliPrimaryEngineName engines)),
        ("note", JString (mcpTestCaveat engines)),
      ]
      ++ typeErrorField outcome
      ++ [
        ("doctests", doctestsJson (primaryDoctestRun doctests)),
        ("properties", jArray (map (propJson propLines) props)),
        ("tests", jArray (map testRowJson tests)),
      ]
      ++ cliNotRunField notRun
      ++ [
        (
          "summary",
          jObject [
            (
              "passed",
              JInt
                (runPassed (primaryDoctestRun doctests)
                  + countPassProps props
                  + cliCountPassedGradedTests tests),
            ),
            (
              "failed",
              JInt
                (runFailed (primaryDoctestRun doctests)
                  + runErrors (primaryDoctestRun doctests)
                  + countFailProps props
                  + cliCountFailedGradedTests tests),
            ),
            (
              "knownRed",
              JInt (knownRedCountProps props + knownRedCountTests tests),
            ),
            ("ok", JBool (testReportOk outcome)),
          ],
        ),
      ])

-- medaka_test handler: read `file`, run its doctests + props through the
-- non-printing reporter (`runTestGradedReport`, tools.test_cmd), and return
-- the per-example/per-property JSON.  A module that fails the typecheck gate
-- `medaka test` gates on (#1443), or a failed example or property, is in the
-- report's `summary.ok`, not in `isError`.  A missing or unreadable file is an
-- argument error.  Which engines ran is in `engine` and `note`, derived from the
-- requested `engine` (default native).
--
-- Neither engine evaluates anything here: a compiled probe is a process of its
-- own, and so is the interpreter's child (`tools/test_worker.mdk`).
runTestTool : String -> String -> String -> Json -> <IO> ToolReply
runTestTool runtimeSrc coreSrc stdlibDir args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_test: missing or invalid argument — require 'file' (string)"
  Some path => match mcpTestEnginesArg args
    Err msg => toolArgError msg
    Ok engines => match readFile path
      Err e => cannotReadFile "medaka_test" path e
      Ok tsrc =>
        testReply
          (testFileReport
            runtimeSrc
            coreSrc
            stdlibDir
            engines
            (fieldStr "filter" args)
            path
            tsrc)

-- A report as the tool's reply: its verdict is in the report, not in `isError`.
testReply : Json -> ToolReply
testReply report = succeeded (TestReport report)

-- What `medaka test <file>` runs: doctests, properties and `test "…"` declarations,
-- those whose name holds [only] when it is given.
testFileReport : String ->
  String ->
  String ->
  List Engine ->
  Option String ->
  String ->
  String ->
  <IO> Json
testFileReport runtimeSrc coreSrc stdlibDir engines only path tsrc =
  let outcome = match parseResult tsrc
    Err err =>
      let judge = judgeText stdlibDir path
      Err (TestDiagnosticError [(path, tsrc, errorsBeside judge path tsrc err)])
    Ok decls =>
      let roots = targetSearchRoots stdlibDir path
      let moduleId = singleRootId roots path
      runTestGradedReport
        TestOptions {
          engines = engines,
          cases = 100,
          filter = only,
          phases = PropsAndTests,
        }
        (shippedInputs stdlibDir runtimeSrc coreSrc)
        TestTarget {
          path = path,
          source = tsrc,
          decls = desugarStamped moduleId "" decls,
          roots = roots,
          moduleId = moduleId,
        }
  testReportJson path engines outcome

-- ── tools/call handler ───────────────────────────────────────────────────────

handleToolsCall : TraceContext ->
  String ->
  McpSession ->
  String ->
  String ->
  String ->
  Json ->
  Json ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
handleToolsCall trace requestId session runtimeSrc coreSrc stdlibDir idJson params stalenessCheck serverVersion =
  match fieldStr "name" params
    None =>
      let token = beginCall trace requestId "unknown"
      let response = errorMsg idJson (0 - 32602) "tools/call: missing 'name'"
      writeMessage response
      finishCall token "protocol_error" (responseWireSize response)
    Some name =>
      let safeName = if isKnownTool name then name else "unknown"
      let token = beginCall trace requestId safeName
      let args = fieldOr "arguments" params
      logMcpCall "tools/call" name (render args)
      selectToolProfile stdlibDir args
      if identityRequested params then listenForEmitters ()
      match callTool session.syntaxState runtimeSrc coreSrc stdlibDir name args
        None =>
          let response =
            errorMsg idJson (0 - 32601) (stringConcat ["Unknown tool: ", name])
          writeMessage response
          finishCall token "protocol_error" (responseWireSize response)
        Some reply =>
          let sources = stalenessCheck ()
          let augmented =
            noticedResult
                !session.style
                (identityRequested params)
                sources
                (stalePreludeNotice ())
                reply
              |> attachIdentity params serverVersion stdlibDir sources
          let response = responseMsg idJson augmented
          writeMessage response
          finishCall token (traceOutcome reply) (responseWireSize response)

responseWireSize : Json -> Int
responseWireSize response = byteLength (render response) + 1

isKnownTool : String -> Bool
isKnownTool name = isSome (lookupTool name mcpTools)

traceOutcome : ToolReply -> String
traceOutcome reply = if reply.isError then "tool_error" else "success"

-- The profile of the project holding the call's `file`, chosen afresh per call
-- (this server analyzes many projects).  An unreadable `[target]` leaves no
-- profile selected; `medaka_check` reports it.
selectToolProfile : String -> Json -> <IO> Unit
selectToolProfile stdlibDir args = match fieldStr "file" args
  Some path =>
    bestEffort
      "an unreadable [target] leaves no profile selected, and medaka_check reports it"
      (carryManifestProfile stdlibDir path)
  None => selectedProfile := None

-- ── request dispatch ─────────────────────────────────────────────────────────

-- Handle one decoded JSON-RPC message.  Requests carry an `id` and get a
-- response; notifications have no `id` and get none — detected by whether the
-- `id` KEY IS PRESENT at all (`lookup`), not by `fieldOr`'s JNull default,
-- which can't tell "absent" from "explicitly null".  This id-presence check
-- gates EVERY recognized method uniformly (a no-id `ping`/`tools/call`/
-- `initialize` gets no reply, exactly like a no-id unrecognized method would).
-- An unrecognized *request* returns method-not-found (-32601); an unrecognized
-- *notification* is ignored.  A top-level batch array (`[{...},{...}]`) is not
-- a supported transport shape here — it gets one Invalid Request error rather
-- than being silently dropped.
dispatchMsg : TraceContext ->
  String ->
  McpSession ->
  String ->
  String ->
  String ->
  Json ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
dispatchMsg trace requestId session runtimeSrc coreSrc stdlibDir msg stalenessCheck serverVersion =
  match asArray msg
    Some _ =>
      let token = beginCall trace requestId "protocol"
      let response =
        errorMsg
          JNull
          (0 - 32600)
          "Invalid Request: batch requests are not supported"
      writeMessage response
      finishCall token "protocol_error" (responseWireSize response)
    None => match methodOf msg
      None => logMcp "ignored: message has no string 'method' field"
      Some meth =>
        let params = fieldOr "params" msg
        -- tools/call gets its own richer line (tool name + args) inside
        -- handleToolsCall — don't double-log it here.
        let _ = if meth == "tools/call" then unit else logMcpCall meth "" ""
        if meth == "notifications/cancelled" then
          recordProtocol trace "cancel_requested" requestId
        else if meth == "notifications/initialized" then
          unit
        else match get "id" msg
          None => unit  -- notification: no response for ANY method
          Some idJson =>
            if meth == "initialize" then
              session.style :=
                replyStyle
                  (optionOr "" (getEnv "MEDAKA_MCP_STRUCTURED") /= "")
                  (fieldStr "protocolVersion" params)
              let result =
                initializeResultFor (negotiateVersion msg) serverVersion
              writeMessage
                (responseMsg idJson (if identityRequested params then
                  attachIdentity
                    params
                    serverVersion
                    stdlibDir
                    (stalenessCheck ())
                    result
                else
                  result))
            else if meth == "ping" then
              writeMessage (responseMsg idJson (jObject []))
            else if meth == "shutdown" then
              writeMessage (responseMsg idJson (jObject []))
            else if meth == "tools/list" then
              writeMessage (responseMsg idJson toolsListResult)
            else if meth == "tools/call" then
              handleToolsCall
                trace
                requestId
                session
                runtimeSrc
                coreSrc
                stdlibDir
                idJson
                params
                stalenessCheck
                serverVersion
            else
              let token = beginCall trace requestId "protocol"
              let response =
                errorMsg
                  idJson
                  (0 - 32601)
                  (stringConcat ["Method not found: ", meth])
              writeMessage response
              finishCall token "protocol_error" (responseWireSize response)

-- ── read loop ────────────────────────────────────────────────────────────────

-- Parse and dispatch one input line.  A blank line is skipped.  A line that is
-- not JSON is answered with the parse error, under the id it holds when that
-- can be read: the client that wrote it waits for an answer to that id.
handleLine : TraceContext ->
  String ->
  McpSession ->
  String ->
  String ->
  String ->
  String ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
handleLine trace requestId session runtimeSrc coreSrc stdlibDir raw stalenessCheck serverVersion =
  let line = stripCR raw
  if line == "" then
    unit
  else match parse line
    Err why =>
      logMcp "parse error: \{why}"
      let token = beginCall trace requestId "protocol"
      let response = errorMsg (requestIdIn line) (-32700) why
      writeMessage response
      finishCall token "protocol_error" (responseWireSize response)
    Ok msg =>
      dispatchMsg
        trace
        requestId
        session
        runtimeSrc
        coreSrc
        stdlibDir
        msg
        stalenessCheck
        serverVersion

-- The session loop: one JSON object per line until stdin EOF (clean shutdown).
serveLoop : TraceContext ->
  McpSession ->
  String ->
  String ->
  String ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
serveLoop trace session runtimeSrc coreSrc stdlibDir staleCheck serverVer = go ()
  where
    go () = match readLineOpt ()
      None => unit
      Some raw =>
        let counter = trace.traceCounter
        let requestId = intToString !counter
        counter := !counter + 1
        handleLine
          trace
          requestId
          session
          runtimeSrc
          coreSrc
          stdlibDir
          raw
          staleCheck
          serverVer
        -- after the answer, so that no caller waits for the store
        let (McpSyntaxState _ _ _ symbols) = !session.syntaxState
        flushStores symbols
        go ()

-- Public entry point for the driver (`runMcpCmd` in medaka_cli.mdk).  The prelude
-- sources + stdlib dir are threaded in so tools can run the compiler pipeline
-- (e.g. medaka_check resolves a `file` target's imports against stdlibDir).
-- `stalenessCheck` is medaka_cli.mdk's `buildSources`, threaded down
-- as a closure (#846) — see the "staleness signal" section above.
-- `serverVersion` is medaka_cli.mdk's bare `medakaVersion` literal (issue
-- #74), threaded down the same way rather than restating a literal here.
export
runMcpServer : String ->
  String ->
  String ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
runMcpServer runtimeSrc coreSrc stdlibDir stalenessCheck serverVersion =
  logMcp "medaka mcp server start"
  emptyInputRef := True
  let path = optionOr "" (getEnv "MEDAKA_MCP_TRACE")
  let settings =
    if path == "" then
      None
    else
      Some TraceSettings {
        tracePath = path,
        traceSession = optionOr "session" (getEnv "MEDAKA_MCP_TRACE_SESSION"),
        traceClassification =
          if getEnv "MEDAKA_MCP_TRACE_CLASS" == Some "probe" then
            "probe"
          else
            "organic",
      }
  let trace = TraceContext { traceSettings = settings, traceCounter = Ref 0 }
  serveLoop
    trace
    McpSession {
      syntaxState = Ref (emptyMcpSyntaxState ()),
      style = Ref JsonText,
    }
    runtimeSrc
    coreSrc
    stdlibDir
    stalenessCheck
    serverVersion
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "stripPrefix" false) (mem "byteLength" false) (mem "endsWith" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false) (mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "flushStores" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "errorAtLine" false) (mem "explainDescription" false) (mem "explainReply" false) (mem "explainSchema" false) (mem "isTokenOnLine" false) (mem "refusedLines" false) (mem "saysWhere" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "Toolchain" true) (mem "declaresMain" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "wordMentions" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "defaultLimit" false) (mem "renameDescription" false) (mem "renameReply" false) (mem "renameSchema" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "fieldReaders" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "argumentFault" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "diagnosticsSummary" false) (mem "fileLines" false) (mem "items" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "Change" true) (mem "Changed" true) (mem "changeOf" false) (mem "changedSince" false) (mem "checkWithDependents" false) (mem "homeOf" false) (mem "inProject" false) (mem "manifestsByPlace" false) (mem "nothingChanged" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "asksForSearch" false) (mem "definitionReply" false) (mem "fileUsesReply" false) (mem "findSchema" false) (mem "identifiersOnLine" false) (mem "implementationsReply" false) (mem "referencesReply" false) (mem "searchReply" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ReplyStyle" true) (mem "ToolReply" true) (mem "replyStyle" false) (mem "structuredParts" false) (mem "toolResult" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonText" false) (mem "checkJsonFileParts" false) (mem "CheckFiles" true) (mem "ppCheckJson" false) (mem "messageText" false) (mem "cjAllToJson" false) (mem "cjFileEntry" false) (mem "diagIsError" false) (mem "Diag" true))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "entryTargetRefusal" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false) (mem "uriOfPath" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "unit" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "dropInactiveInternalProject" false) (mem "internalDisabledFor" false) (mem "quadSummaries" false) (mem "quadToSrc" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "allProjectRules" false) (mem "lintFileDiagTripleParsed" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false) (mem "applySuppressionsMulti" false) (mem "applyFindingDeny" false) (mem "splitLintNames" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "StdlibIndex" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "singleRootId" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "emptyInputRef" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliDoctestRunEngineNames" false) (mem "cliNotRunField" false) (mem "cliPrimaryEngineName" false) (mem "noneNotRun" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedTests" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedTest" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false) (mem "gradedTestRaw" false) (mem "gradedTestStatus" false) (mem "knownRedCountTests" false) (mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false) (mem "take" false) (mem "lookup" false) (mem "reverse" false))))
(DTypeSig false "mcpSupportedVersions" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mcpSupportedVersions" () (EListLit (ELit (LString "2024-11-05")) (ELit (LString "2025-03-26")) (ELit (LString "2025-06-18")) (ELit (LString "2025-11-25"))))
(DTypeSig false "mcpLatestVersion" (TyCon "String"))
(DFunDef false "mcpLatestVersion" () (ELit (LString "2025-11-25")))
(DTypeSig false "negotiateVersion" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "negotiateVersion" ((PVar "msg")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params")) (arm (PCon "Some" (PVar "v")) () (EIf (EApp (EApp (EVar "elem") (EVar "v")) (EVar "mcpSupportedVersions")) (EVar "v") (EVar "mcpLatestVersion"))) (arm (PCon "None") () (EVar "mcpLatestVersion"))))))
(DTypeSig false "fieldInt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "fieldInt" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asInt") (EVar "v")))))
(DTypeSig false "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "render") (EVar "j")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig false "logMcp" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logMcp" ((PVar "s")) (EApp (EVar "ePutStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[mcp] ")) (EVar "s")))))
(DTypeSig false "logMcpCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "logMcpCall" ((PVar "method") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_LOG"))) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "unit")) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "ts") (EApp (EVar "floatToString") (EApp (EVar "wallTimeSec") (ELit LUnit)))) (DoLet false false (PVar "line") (EApp (EVar "stringConcat") (EListLit (EVar "ts") (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "method"))) (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (ELit (LString "\t")) (EVar "args") (ELit (LString "\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "line")) (arm (PCon "Ok" PWild) () (EVar "unit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "log write failed: ")) (EApp (EVar "hostText") (EVar "e"))))))))))))
(DTypeSig false "staleBinaryNotice" (TyFun (TyCon "BuildSources") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "staleBinaryNotice" ((POr (PCon "UnknownSources") (PCon "MatchingSources"))) (EListLit))
(DFunDef false "staleBinaryNotice" ((PCon "StaleSources" (PVar "compilerDir"))) (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "this server's binary predates the compiler source at ")) (EApp (EVar "$core.display") (EVar "compilerDir"))) (ELit (LString " — results may reflect the OLD compiler. Rebuild with 'make medaka' and reconnect (/mcp).")))))))
(DTypeSig false "stalePreludeNotice" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "stalePreludeNotice" (PWild) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "line")) (EListLit (ETuple (ELit (LString "stalePreludeInterface")) (EApp (EVar "JString") (EVar "line")))))) (EApp (EVar "lastPreludeStaleLine") (ELit LUnit))))
(DTypeSig false "noticedResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "ToolReply") (TyCon "Json")))))))
(DFunDef false "noticedResult" ((PVar "style") (PVar "judgesItself") (PVar "sources") (PVar "prelude") (PVar "reply")) (EBlock (DoLet false false (PVar "binary") (EApp (EVar "staleBinaryNotice") (EVar "sources"))) (DoLet false false (PTuple (PVar "told") (PVar "quiet")) (EIf (EVar "judgesItself") (ETuple (EListLit) (EVar "binary")) (ETuple (EVar "binary") (EListLit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "toolResult") (EVar "style")) (ERecordUpdate (EVar "reply") ((fa "notices" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "reply") "notices") (EVar "told")) (EVar "prelude"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EApp (EVar "jsonObjectAppend") (EVar "key")) (EVar "value")) (EVar "acc")))) (EVar "result")) (EVar "quiet")))))
(DTypeSig false "attachIdentity" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))) (ETuple (ELit (LString "instructions")) (EApp (EVar "JString") (EVar "serverInstructions"))))))
(DTypeSig true "serverInstructions" (TyCon "String"))
(DFunDef false "serverInstructions" () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EListLit (ELit (LString "The Medaka compiler, as tools, for work on `.mdk` files. Which to call, by what you want to know:")) (ELit (LString "- Did an edit break something? medaka_check with no argument, or with the `paths` you edited where there is no git repository: it checks the files that changed and every file that depends on them in one process, and a later call checks only what changed since, which is much faster than a shell loop of `medaka check`; `fix` formats them too.")) (ELit (LString "- Where is a name used, declared or implemented? medaka_find with the `name`: it answers by binder, with the source line of each use, so it is right where grep is not, under shadowing and for names several modules declare. It says when it lacks no use, and lists the comments and strings that write the name.")) (ELit (LString "- Which exports of a file does no other file use? medaka_find with the `file` and `what: \"uses\"`, in one call.")) (ELit (LString "- Does the project or the library already have a function for this? medaka_find with a `query` of several words or of a type, such as `List a -> Int -> Option a`: it searches names, signatures and doc comments. Ask before writing one.")) (ELit (LString "- Rename something everywhere? medaka_rename: the whole project, written and checked: code, doctests, and the comments and test titles that name it.")) (ELit (LString "- Which `impl` does a call use, or what type has an expression? medaka_explain, as the typechecker decided it (`file` alone lists every dispatch of the file): reading the source gets overlapping impls, default methods and derived instances wrong.")) (ELit (LString "- Do a file's tests pass? medaka_test runs its doctests, properties and `test` blocks, as `medaka test <file>` does, and answers with the failures.")) (ELit (LString "- A string, a word of a comment, or a file that is not `.mdk`? grep: these tools read code.")) (ELit (LString "An answer that may lack something says INCOMPLETE in its first lines, before what it found. Answers are text. A place in them is `path:line:col`, as `medaka check` prints it: the line from 1, the column from 0.")))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConPos (TyCon "String") (TyCon "String") (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_check"))) (ELit (LString "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`."))) (EVar "medakaCheckSchema")) (EApp (EVar "proposing") (EVar "runCheckTool"))) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_find"))) (ELit (LString "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere."))) (EVar "findSchema")) (EVar "runFindTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_explain"))) (EVar "explainDescription")) (EVar "explainSchema")) (EVar "runExplainTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_rename"))) (EVar "renameDescription")) (EVar "renameSchema")) (EApp (EVar "proposing") (EVar "renameReply"))) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_test"))) (EVar "mcpTestDescription")) (EVar "medakaTestSchema")) (EVar "runTestTool"))))
(DTypeSig false "renamedTools" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedTools" () (EListLit (ETuple (ELit (LString "medaka_symbols")) (ELit (LString "medaka_find, with `query` or `file`"))) (ETuple (ELit (LString "medaka_definition")) (ELit (LString "medaka_find, with `what: \"definition\"`"))) (ETuple (ELit (LString "medaka_references")) (ELit (LString "medaka_find"))) (ETuple (ELit (LString "medaka_implementations")) (ELit (LString "medaka_find, with `what: \"impls\"`"))) (ETuple (ELit (LString "medaka_type_at")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_explain_dispatch")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_fmt")) (ELit (LString "medaka_check, with `fix`"))) (ETuple (ELit (LString "medaka_lint")) (ELit (LString "medaka_check, with `lint`")))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PCon "McpTool" (PVar "name") (PVar "desc") (PVar "schema") PWild)) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "desc"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema"))) (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "loadedUpFront")) (EListLit (ETuple (ELit (LString "_meta")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "anthropic/alwaysLoad")) (EApp (EVar "JBool") (EVar "True"))))))) (EListLit)))))
(DTypeSig false "loadedUpFront" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loadedUpFront" () (EListLit (ELit (LString "medaka_check")) (ELit (LString "medaka_find"))))
(DTypeSig false "navigated" (TyFun (TyFun (TyCon "Json") (TyCon "ReplyBody")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "ToolReply"))))
(DFunDef false "navigated" ((PVar "body") (PCon "Ok" (PVar "json"))) (EApp (EVar "succeeded") (EApp (EVar "body") (EVar "json"))))
(DFunDef false "navigated" (PWild (PCon "Err" (PVar "message"))) (EApp (EVar "toolArgError") (EVar "message")))
(DTypeSig false "proposing" (TyFun (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "proposing" ((PVar "reply") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EApp (EVar "reply") (EApp (EVar "newSession") (ELit LUnit))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EVar "args")))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "name") (PVar "given")) (EBlock (DoLet false false (PVar "toolchain") (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "args") (EApp (EVar "lineFromZero") (EVar "given"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools")) (arm (PCon "Some" (PCon "McpTool" PWild PWild (PVar "schema") (PVar "handler"))) () (EApp (EVar "Some") (EMatch (EApp (EApp (EVar "argumentFault") (EVar "schema")) (EVar "given")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_find"))) (EApp (EApp (EApp (EVar "findReply") (EVar "state")) (EVar "toolchain")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_rename"))) (EApp (EApp (EApp (EVar "renameReply") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_check"))) (EApp (EApp (EApp (EVar "runCheckTool") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "handler") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args"))))))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "now")) (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "now"))) (ELit (LString " in this server")))))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "renamedTools"))))))))
(DTypeSig false "lineFromZero" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "lineFromZero" ((PVar "args")) (EMatch (ETuple (EApp (EVar "asObject") (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "members")) (PCon "Some" (PVar "line"))) () (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EIf (EBinOp "==" (EVar "key") (ELit (LString "line"))) (ETuple (EVar "key") (EApp (EVar "JInt") (EBinOp "-" (EVar "line") (ELit (LInt 1))))) (ETuple (EVar "key") (EVar "value"))))) (EApp (EVar "toList") (EVar "members"))))) (arm PWild () (EVar "args"))))
(DTypeSig false "findReply" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "findReply" ((PVar "state") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false true (PVar "isGiven") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull")) (PCon "Some" (PCon "JString" (PLit (LString ""))))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isGiven")) (EListLit (ELit (LString "name")) (ELit (LString "line")) (ELit (LString "handle"))))) (EIf (EBinOp "&&" (EApp (EVar "isGiven") (ELit (LString "file"))) (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args")) (EApp (EVar "Some") (ELit (LString "uses"))))) (EMatch (EApp (EApp (EApp (EVar "fileUsesReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EIf (EBinOp "||" (EApp (EVar "isGiven") (ELit (LString "query"))) (EApp (EVar "isGiven") (ELit (LString "file")))) (EApp (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "stdlibDir")) (EVar "args")) (EApp (EVar "toolArgError") (ELit (LString "medaka_find: give a `name`, a `query`, or a `file` to outline"))))) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString "uses"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args"))) (arm (PLit (LString "uses")) () (EApp (EApp (EVar "navigated") (EVar "ReferencesAnswer")) (EApp (EApp (EApp (EApp (EApp (EVar "referencesReply") (ELam ((PVar "snap")) (EApp (EApp (EApp (EVar "fieldReaders") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")))) (EVar "wordMentions")) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "definition")) () (EApp (EApp (EVar "navigated") (EVar "DefinitionAnswer")) (EApp (EApp (EApp (EVar "definitionReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "impls")) () (EApp (EApp (EVar "navigated") (EVar "ImplementationsAnswer")) (EApp (EApp (EApp (EVar "implementationsReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PVar "other") () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: `what` is \"uses\", \"definition\" or \"impls\", not \"")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "\""))))))))))
(DTypeSig false "runFindTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runFindTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EApp (EVar "findReply") (EApp (EVar "Ref") (EApp (EVar "emptyMcpSyntaxState") (ELit LUnit)))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EVar "args")))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "McpTool")) (TyApp (TyCon "Option") (TyCon "McpTool")))))
(DFunDef false "lookupTool" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTool" ((PVar "name") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "McpTool" (PVar "n") PWild PWild PWild) () (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "t")) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "ts"))))))
(DData Private "McpSession" () ((variant "McpSession" (ConNamed (field "syntaxState" (TyApp (TyCon "Ref") (TyCon "McpSyntaxState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DData Private "McpSyntaxState" () ((variant "McpSyntaxState" (ConPos (TyCon "SyntaxCache") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "Session")))) ())
(DTypeSig false "emptyMcpSyntaxState" (TyFun (TyCon "Unit") (TyCon "McpSyntaxState")))
(DFunDef false "emptyMcpSyntaxState" ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (EListLit)) (ELit (LInt 0))) (EApp (EVar "newSession") (ELit LUnit))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PCon "McpSyntaxState" (PVar "cache") (PVar "entries") (PVar "next") (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "entries"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EVar "cache"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "next")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "entries2") (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EVar "cache"))) (EVar "entries2")) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EVar "session")))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
(DTypeSig false "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "One .mdk file."))))))) (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Several .mdk files."))))))) (ETuple (ELit (LString "dependents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With `file` or `paths`: also check the files of the project that depend on them, as the default is where they are in a project. The answer says which it did not reach. `false` checks each file alone, with what it imports."))))))) (ETuple (ELit (LString "since")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With no file: the commit to compare with. Default HEAD; `origin/main` checks a branch's whole change."))))))) (ETuple (ELit (LString "fix")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Format the files in place first, as `medaka fmt --write` does."))))))) (ETuple (ELit (LString "lint")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Add the style findings of `medaka lint` for the files."))))))) (ETuple (ELit (LString "limit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The most files the checks of dependents may load. Default 5000."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Source text instead of a file.")))))))))))))
(DTypeSig false "succeeded" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "succeeded" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "False")) (fa "notices" (EListLit)))))
(DTypeSig false "failed" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "failed" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "toolArgError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "toolArgError" ((PVar "msg")) (EApp (EVar "failed") (EApp (EVar "PlainText") (EVar "msg"))))
(DTypeSig false "cannotReadFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ToolReply")))))
(DFunDef false "cannotReadFile" ((PVar "tool") (PVar "path") (PVar "e")) (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (EVar "tool") (ELit (LString ": cannot read file '")) (EVar "path") (ELit (LString "': ")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))
(DTypeSig false "runCheckTool" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runCheckTool" ((PVar "session") (PVar "toolchain") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EVar "changedSince") (ELit (LString "."))) (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_check: no `paths` were given, and ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."))))) (arm (PCon "Ok" (PVar "change")) ((GBool (EApp (EVar "nothingChanged") (EVar "change")))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args"))))) (ELit (LString ", and none is untracked. Pass `paths` to check files all the same.")))))) (arm (PCon "Ok" (PVar "change")) () (EBlock (DoLet false false (PVar "changed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chFiles") (EApp (EApp (EVar "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "reached")) (EBinOp "==" (EApp (EVar "fst") (EVar "reached")) (EVar "manifest")))) (EFieldAccess (EVar "change") "chReached"))))) (EFieldAccess (EVar "change") "chManifests"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (gone)"))))) (EFieldAccess (EVar "change") "chGone"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a link)"))))) (EFieldAccess (EVar "change") "chLinks"))) (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a repository of its own)"))))) (EFieldAccess (EVar "change") "chRepos")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "True")) (EVar "toolchain")) (EVar "args")) (EFieldAccess (EVar "change") "chFiles")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EIf (EApp (EVar "isEmpty") (EVar "changed")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Changed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostChangedNamed")) (EVar "changed"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "andMore") (EBinOp "-" (EApp (EVar "length") (EVar "changed")) (EVar "mostChangedNamed"))))) (ELit (LString "")))))) (EVar "change"))))))))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None") (PCon "None")) () (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EListLit (EVar "path")))) (arm (PTuple (PCon "None") (PCon "Some" PWild) (PCon "None")) () (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: 'paths' is a non-empty array of strings")))) (arm (PCon "Some" (PVar "paths")) () (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EVar "paths"))))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "any") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "fieldBoolOr") (EVar "key")) (EVar "False")) (EVar "args")))) (EListLit (ELit (LString "fix")) (ELit (LString "lint")) (ELit (LString "dependents")))))) (EApp (EVar "toolArgError") (ELit (LString "medaka_check: `fix`, `lint` and `dependents` are for files; `source` is text, checked alone")))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EApp (EApp (EVar "checkJsonText") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "src"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj"))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"))))))
(DTypeSig false "mostChangedNamed" (TyCon "Int"))
(DFunDef false "mostChangedNamed" () (ELit (LInt 20)))
(DTypeSig false "dependentsLimit" (TyCon "Int"))
(DFunDef false "dependentsLimit" () (ELit (LInt 5000)))
(DTypeSig false "dependentsSeconds" (TyCon "Int"))
(DFunDef false "dependentsSeconds" () (ELit (LInt 60)))
(DTypeSig true "checkChangedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool")))))))))
(DFunDef false "checkChangedText" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "since")) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EApp (EVar "runCheckTool") (EApp (EVar "newSession") (ELit LUnit))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "since")) (EApp (EVar "JString") (EVar "since"))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JInt") (EVar "wholeDay"))))))) (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))) (DoLet false false (PVar "hasError") (EApp (EApp (EVar "any") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EVar "doc")) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray"))))) (DoExpr (EIf (EFieldAccess (EVar "reply") "isError") (EApp (EVar "Err") (EVar "text")) (EApp (EVar "Ok") (ETuple (EVar "text") (EVar "hasError")))))))
(DTypeSig false "wholeDay" (TyCon "Int"))
(DFunDef false "wholeDay" () (ELit (LInt 86400)))
(DTypeSig false "andMore" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "andMore" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more"))) (ELit (LString ""))))
(DTypeSig false "checkAsked" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "checkAsked" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "paths")) (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "paths"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EApp (EVar "get") (ELit (LString "dependents"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "asked"))) () (EVar "asked")) (arm PWild () (EApp (EApp (EVar "any") (EApp (EVar "inProject") (EFieldAccess (EVar "toolchain") "tcStdlibDir"))) (EVar "files"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "False")) (EVar "toolchain")) (EVar "args")) (EVar "files")) (ELam ((PLit LUnit)) (EIf (EVar "dependents") (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EListLit)) (EApp (EApp (EVar "changeOf") (EVar "files")) (EListLit))) (EMatch (EApp (EApp (EVar "checkedEach") (EVar "toolchain")) (EVar "paths")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EFieldAccess (EVar "made") "pcBody"))) (fa "isError" (EApp (EVar "hasManifestFault") (EFieldAccess (EVar "made") "pcBody"))) (fa "notices" (EFieldAccess (EVar "made") "pcNotices"))))))))))))))
(DTypeSig false "withStyle" (TyFun (TyCon "Bool") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "withStyle" ((PVar "says") (PVar "toolchain") (PVar "args") (PVar "files") (PVar "check")) (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "fix"))) (EVar "False")) (EVar "args"))) (DoLet false false (PVar "formatting") (EIf (EBinOp "&&" (EBinOp "||" (EVar "fix") (EVar "says")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "files")))) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EVar "fmtFiles") (EApp (EVar "not") (EVar "fix"))) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "fix") (EFieldAccess (EVar "reply") "isError")) (EApp (EVar "wouldChange") (EVar "reply"))) (EListLit (ETuple (ELit (LString "format")) (EVar "reply"))) (EListLit)))) (EListLit))) (DoLet false false (PVar "checked") (EApp (EVar "check") (ELit LUnit))) (DoLet false false (PVar "style") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "lint"))) (EVar "False")) (EVar "args")) (EApp (EVar "not") (EFieldAccess (EVar "checked") "isError"))) (EMatch (EApp (EApp (EVar "filter") (EVar "parses")) (EVar "files")) (arm (PList) () (EListLit)) (arm (PVar "parsed") () (EListLit (ETuple (ELit (LString "lint")) (EApp (EApp (EApp (EApp (EVar "runLintTool") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "parsed"))))))))))) (EListLit))) (DoExpr (EIf (EFieldAccess (EVar "checked") "isError") (EVar "checked") (EApp (EApp (EApp (EVar "joined") (EVar "formatting")) (EVar "checked")) (EVar "style"))))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "parses" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "isNone") (EApp (EVar "formattedParseFault") (EVar "src"))))))
(DTypeSig false "wouldChange" (TyFun (TyCon "ToolReply") (TyCon "Bool")))
(DFunDef false "wouldChange" ((PVar "reply")) (EApp (EApp (EVar "any") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "changed"))) (EVar "file")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyFun (TyCon "ToolReply") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyCon "ToolReply")))))
(DFunDef false "joined" ((PVar "before") (PVar "checked") (PVar "after")) (EBlock (DoLet false false (PVar "parts") (EBinOp "++" (EVar "before") (EVar "after"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "parts")) (EVar "checked") (EBlock (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "checked") "body"))) (DoLet false true (PVar "titled") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EBlock (DoLet false false (PVar "said") (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "lint"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Style: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said")))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EVar "doc")) (EVar "asObject")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))))) (EVar "parts"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "titled")) (EVar "before")) (EListLit (EVar "text"))) (EApp (EApp (EVar "map") (EVar "titled")) (EVar "after"))))) (EApp (EVar "jObject") (EBinOp "++" (EVar "own") (EVar "others"))))) (fa "isError" (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "isError"))) (EVar "parts"))) (fa "notices" (EBinOp "++" (EFieldAccess (EVar "checked") "notices") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "notices"))) (EVar "parts"))))))))))))
(DTypeSig false "checkChanged" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "checkChanged" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "said") (PVar "change")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "dependentsLimit")) (EApp (EApp (EVar "fieldInt") (ELit (LString "limit"))) (EVar "args"))))) (DoLet false false (PVar "within") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "optionOr") (EVar "dependentsSeconds")) (EApp (EApp (EVar "fieldInt") (ELit (LString "seconds"))) (EVar "args"))))) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "inTime") (ELam ((PLit LUnit)) (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "within"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkWithDependents") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EApp (EVar "Some") (EVar "within"))) (ELit (LString "."))) (EVar "change"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (EVar "startsProgram")) (EFieldAccess (EVar "found") "cdAlone"))) (DoExpr (EMatch (EApp (EApp (EVar "alone") (EFieldAccess (EVar "found") "cdReaders")) (EVar "inTime")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (EBlock (DoLet false false (PVar "notices") (EFieldAccess (EVar "made") "pcNotices")) (DoLet false false (PVar "aloneDoc") (EMatch (EApp (EVar "parse") (EFieldAccess (EVar "made") "pcBody")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" PWild) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit)))))))) (DoLet false false (PVar "told") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "told")))) (EApp (EVar "errorsIn") (EVar "entry"))))))) (EFieldAccess (EVar "found") "cdFiles"))) (DoLet false false (PTuple (PVar "own") (PVar "repeated")) (EApp (EApp (EVar "withoutTold") (EVar "told")) (EVar "aloneDoc"))) (DoLet false true (PVar "named") (ELam ((PVar "files")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "files")) (ELit (LInt 20))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "files")) (ELit (LInt 20)))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "insideLines") (EMatch (EFieldAccess (EVar "made") "pcInside") (arm (PList) () (EListLit)) (arm (PVar "inside") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Checked by a check that started in their own directory: ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "inside")))) (ELit (LString ""))))))) (DoLet false true (PVar "apartLine") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ", read by "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (DoLet false false (PVar "apartLines") (EMatch (EFieldAccess (EVar "made") "pcApart") (arm (PList) () (EListLit)) (arm (PVar "apart") () (EBinOp "::" (ELit (LString "Not counted as errors. Each file below has no error in the program that reads it, which starts in another directory and reads its imports from there. It has one only when checked as a program of its own:")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "apartLine") (EVar "entry")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "apart"))) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "apart")) (ELit (LInt 20))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EVar "length") (EVar "apart")) (ELit (LInt 20)))))) (ELit (LString " more")))) (EListLit))))))) (DoLet false false (PVar "ownLines") (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "made") "pcChecked")) (EListLit) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "aloneLines") (EFieldAccess (EVar "found") "cdUnread")) (EFieldAccess (EVar "made") "pcChecked")) (EVar "insideLines")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "repeated") (ELit (LInt 0))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (EListLit) (EListLit (EApp (EVar "diagnosticsSummary") (EVar "own"))))) (EMatch (EVar "repeated") (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 error of these checks is told above, and not repeated.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " errors of these checks are told above, and not repeated."))))))) (EVar "apartLines")))) (DoLet false true (PVar "lateLine") (ELam ((PVar "which")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PVar "late") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " and were NOT checked, the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "within")))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "late")))) (ELit (LString ""))))))))) (DoLet false false (PTuple (PVar "dotLate") (PVar "bareLate")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EFieldAccess (EVar "found") "cdUnread")))) (EFieldAccess (EVar "made") "pcLate"))) (DoLet false false (PVar "lateLines") (EBinOp "++" (EApp (EApp (EVar "lateLine") (ELit (LString "with no manifest above them read a changed file"))) (EVar "bareLate")) (EApp (EApp (EVar "lateLine") (ELit (LString "in a dot directory of a project write an import that names what the change reaches"))) (EVar "dotLate")))) (DoLet false false (PVar "files") (EBinOp "++" (EFieldAccess (EVar "found") "cdFiles") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "own"))) (EVar "asArray"))))) (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "lines")) (EIf (EApp (EVar "isEmpty") (EVar "lines")) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "lines"))))))))) (DoLet false false (PVar "incomplete") (EApp (EApp (EVar "filter") (EApp (EVar "Str.startsWith") (ELit (LString "INCOMPLETE:")))) (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EFieldAccess (EVar "found") "cdLines")))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EFieldAccess (EVar "found") "cdLines")) (EVar "ownLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EFieldAccess (EVar "found") "cdProjects")))) (EApp (EApp (EVar "listed") (ELit (LString "incomplete"))) (EVar "incomplete"))) (EApp (EApp (EVar "listed") (ELit (LString "notCounted"))) (EApp (EApp (EVar "map") (EVar "apartLine")) (EFieldAccess (EVar "made") "pcApart"))))))) (fa "isError" (EApp (EVar "manifestFaultAmong") (EVar "files"))) (fa "notices" (EVar "notices")))))))))))
(DTypeSig false "aloneLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aloneLines" ((PVar "unread") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "unread")))) (EVar "checked"))) (DoLet false true (PVar "line") (ELam ((PVar "why")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PList (PVar "file")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "it"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "them"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "files")))) (ELit (LString ""))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (ELit (LString "with no project manifest above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))) (EVar "bare")) (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "as the project above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " did not read "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ", its walk having left "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " out or stopped first"))))) (EVar "left"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "Toolchain") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks"))))))
(DFunDef false "checkedEach" ((PVar "toolchain") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (ELam (PWild) (EVar "True"))) (EVar "paths")) (EListLit)) (ELam (PWild) (EVar "True"))))
(DData Public "ProgramChecks" () ((variant "ProgramChecks" (ConNamed (field "pcBody" (TyCon "String")) (field "pcNotices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "pcChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "pcInside" (TyApp (TyCon "List") (TyCon "String"))) (field "pcApart" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "pcLate" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "placedErrors" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Json"))))))
(DFunDef false "placedErrors" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "place") (EVar "name") (EVar "d")))) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray"))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "errorsIn" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "errorsIn" ((PVar "entry")) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))
(DTypeSig false "rangeMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rangeMark" ((PVar "place") (PVar "d")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asString"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "render")) (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "code"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EApp (EVar "text") (ELit (LString "message")))))) (ELit (LString ""))))))
(DTypeSig false "withoutTold" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "withoutTold" ((PVar "told") (PVar "doc")) (EBlock (DoLet false false (PVar "dropped") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "kept") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoLet false true (PVar "isTold") (ELam ((PVar "d")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (EVar "told")))))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isTold") (EVar "d"))))) (EVar "all"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "dropped")) (EBinOp "+" (EUnOp "!" (EVar "dropped")) (EBinOp "-" (EApp (EVar "length") (EVar "all")) (EApp (EVar "length") (EVar "left")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "left")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "all")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withMember") (ELit (LString "diagnostics"))) (EApp (EVar "jArray") (EVar "left"))) (EVar "entry")))))))) (DoLet false false (PVar "files") (EApp (EApp (EVar "filterMap") (EVar "kept")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "withMember") (ELit (LString "files"))) (EApp (EVar "jArray") (EVar "files"))) (EVar "doc")) (EUnOp "!" (EVar "dropped"))))))
(DTypeSig false "withMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "withMember" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (ETuple (EVar "k") (EVar "value")) (ETuple (EVar "k") (EVar "v"))))) (EApp (EVar "toList") (EVar "members")))))
(DFunDef false "withMember" (PWild PWild (PVar "j")) (EVar "j"))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "place") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString ""))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "firstLine" ((PVar "name") (PVar "d")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EVar "d"))))))) (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "fileLines") (EVar "entry"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "Str.length") (EVar "line")) (EVar "longestLine")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.take") (EVar "longestLine")) (EVar "line")))) (ELit (LString "..."))) (EVar "line")))))
(DTypeSig false "longestLine" (TyCon "Int"))
(DFunDef false "longestLine" () (ELit (LInt 200)))
(DTypeSig false "startsProgram" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "startsProgram" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DData Private "Load" () ((variant "Load" (ConNamed (field "ldFile" (TyCon "String")) (field "ldHome" (TyCon "String")) (field "ldStarts" (TyCon "Bool")) (field "ldClean" (TyCon "Bool")) (field "ldRead" (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "checkedPrograms" (TyFun (TyCon "Toolchain") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks")))))))))
(DFunDef false "checkedPrograms" ((PVar "toolchain") (PVar "isProgram") (PVar "needed") (PVar "further") (PVar "inTime")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "must") (EApp (EVar "distinctPlaces") (EVar "needed"))) (DoLet false false (PVar "more") (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "must"))))) (EApp (EVar "distinctPlaces") (EBinOp "++" (EVar "needed") (EVar "further"))))) (DoLet false false (PVar "loads") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inside") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "apart") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "checkOne") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EBlock (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkPath") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "stdlibDir")) (EVar "note")) (EVar "file"))) (DoLet false false (PVar "read") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "read")))) (EVar "paths"))) (DoLet false false (PVar "load") (ERecordCreate "Load" ((fa "ldFile" (EVar "file")) (fa "ldHome" (EApp (EVar "homeOf") (EVar "file"))) (fa "ldStarts" (EVar "starts")) (fa "ldClean" (EApp (EVar "not") (EVar "hasErr"))) (fa "ldRead" (EVar "read"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EBinOp "::" (EVar "load") (EUnOp "!" (EVar "loads"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "file") (EVar "json") (EVar "hasErr")))))))) (DoLet false true (PVar "whileInTime") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EIf (EApp (EVar "inTime") (ELit LUnit)) (EApp (EApp (EVar "checkOne") (EVar "starts")) (EVar "file")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "late"))))) (DoExpr (EVar "None"))))))) (DoLet false true (PVar "partOne") (ELam ((PVar "check")) (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "home") (EApp (EVar "homeOf") (EVar "file"))) (DoLet false true (PVar "readIt") (ELam ((PVar "load")) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "place")) (EFieldAccess (EVar "load") "ldRead"))))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "loads"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "load") "ldHome") (EVar "home")) (EApp (EVar "readIt") (EVar "load"))))) (EVar "before")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "inside"))))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "check") (EVar "False")) (EVar "file"))) (DoLet false true (PVar "passes") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "load") "ldStarts") (EFieldAccess (EVar "load") "ldClean")) (EApp (EVar "readIt") (EVar "load"))))) (DoExpr (EMatch (ETuple (EVar "made") (EApp (EApp (EVar "find") (EVar "passes")) (EVar "before"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "json") (PCon "True"))) (PCon "Some" (PVar "load"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "apart")) (EBinOp "::" (ETuple (EVar "file") (EFieldAccess (EVar "load") "ldFile") (EVar "json")) (EUnOp "!" (EVar "apart"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EVar "before"))) (DoExpr (EVar "None")))) (arm PWild () (EVar "made"))))))))))) (DoLet false false (PTuple (PVar "programs") (PVar "parts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "must"))) (DoLet false false (PTuple (PVar "morePrograms") (PVar "moreParts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "more"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "filterMap") (EApp (EVar "checkOne") (EVar "True"))) (EVar "programs"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "filterMap") (EApp (EVar "whileInTime") (EVar "True"))) (EVar "morePrograms"))) (DoLet false false (PVar "third") (EApp (EApp (EVar "filterMap") (EApp (EVar "partOne") (EVar "checkOne"))) (EVar "parts"))) (DoLet false false (PVar "fourth") (EApp (EApp (EVar "filterMap") (EApp (EVar "partOne") (EVar "whileInTime"))) (EVar "moreParts"))) (DoLet false false (PVar "checked") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "json") PWild)) (ETuple (EVar "file") (EVar "json")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EVar "third")) (EVar "fourth")))) (DoLet false false (PVar "body") (EMatch (EVar "checked") (arm (PList) () (ELit (LString "{\"files\":[]}"))) (arm (PList (PTuple PWild (PVar "json"))) () (EVar "json")) (arm PWild () (EApp (EVar "mergedFiles") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "checked")))))) (DoLet false false (PVar "counted") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "json"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "counted")))) (EApp (EVar "placedErrors") (EVar "json"))))) (EVar "checked"))) (DoLet false true (PVar "told") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "json"))) (EBlock (DoLet false false (PVar "own") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (EVar "counted"))))) (EApp (EVar "placedErrors") (EVar "json")))) (DoLet false false (PTuple (PVar "inFile") (PVar "elsewhere")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "place") PWild PWild)) (EBinOp "==" (EVar "place") (EVar "own")))) (EVar "left"))) (DoExpr (EMatch (EBinOp "++" (EVar "inFile") (EVar "elsewhere")) (arm (PList) () (EVar "None")) (arm (PCons (PTuple PWild (PVar "name") (PVar "d")) PWild) () (EApp (EVar "Some") (ETuple (EVar "file") (EVar "program") (EApp (EApp (EVar "firstLine") (EVar "name")) (EVar "d")))))))))) (DoLet false true (PVar "made") (ELam ((PVar "stale")) (ERecordCreate "ProgramChecks" ((fa "pcBody" (EVar "body")) (fa "pcNotices" (EVar "stale")) (fa "pcChecked" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "checked"))) (fa "pcInside" (EApp (EVar "reverse") (EUnOp "!" (EVar "inside")))) (fa "pcApart" (EApp (EApp (EVar "filterMap") (EVar "told")) (EApp (EVar "reverse") (EUnOp "!" (EVar "apart"))))) (fa "pcLate" (EApp (EVar "reverse") (EUnOp "!" (EVar "late")))))))) (DoExpr (EMatch (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "notices"))) (EVar "unique")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "made") (EListLit)))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "messages"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "toolArgError") (EVar "reason"))) (EApp (EVar "Ok") (EApp (EVar "made") (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))
(DTypeSig false "hasManifestFault" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasManifestFault" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EVar "manifestFaultAmong") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "manifestFaultAmong" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Bool")))
(DFunDef false "manifestFaultAmong" () (EApp (EVar "any") (ELam ((PVar "file")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "code"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "R-PACKAGE-MANIFEST"))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))))
(DTypeSig false "distinctPlaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctPlaces" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctFiles" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "checkPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "checkPath" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "note") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "entryTargetRefusal")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir")) (EVar "json")) (EVar "drive")))) (DoLet false false (PVar "paths") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "made")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "made") "cdPaths")))) (EVar "drive"))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusal")) () (ETuple (EApp (EVar "ppCheckJson") (EVar "refusal")) (EVar "True") (EVar "paths"))) (arm (PCon "None") () (ETuple (EApp (EVar "ppCheckJson") (EVar "json")) (EVar "hasErr") (EVar "paths")))))))
(DTypeSig false "mergedFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mergedFiles" ((PVar "documents")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "flatMap") (ELam ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))) (arm (PCon "Err" PWild) () (EListLit))))) (EVar "documents"))) (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (ETuple (EVar "key") (EVar "name")) (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EListLit)) (EVar "held")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "mark")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "mark")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))))) (EVar "entries"))) (DoLet false true (PVar "entryOf") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held")))))))))) (DoExpr (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "entryOf")) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "symbolColumns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "symbolColumns" ((PVar "src") (PVar "line") (PVar "symbol")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "name") (PVar "col"))) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EApp (EVar "Some") (EVar "col")) (EVar "None")))) (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "typeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "TypeAt")))))))
(DFunDef false "typeAt" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "TypeRefused") (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_explain"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "nearest") (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EVar "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "nearest")) (EApp (EApp (EApp (EVar "isTokenOnLine") (EVar "src")) (EVar "line")) (EVar "symbol"))) (EApp (EVar "NoNameThere") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is not a name, so it has no type here.")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "col")) (EVar "nearest"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EVar "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_explain: line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'")))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol")) (arm (PList) () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EVar "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "TypeAt"))))))))))
(DFunDef false "typeAtOneCol" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "TypeIs") (EVar "ty"))) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col"))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EVar "find") (ELam ((PTuple PWild (PVar "at"))) (EBinOp "==" (EVar "at") (EVar "col")))) (EVar "names")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "no type is recorded for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at line ")))) (arm (PCon "None") () (ELit (LString "no symbol at line "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EVar "lead") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EVar "names")))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "TypeAt"))))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EVar "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EVar "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "TypeIs") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies")))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig false "runExplainTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runExplainTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args")))) (EMatch (EApp (EApp (EApp (EApp (EVar "explainReply") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EMatch (EApp (EApp (EApp (EApp (EVar "typeAt") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "TypeRefused" (PVar "reply")) () (EVar "reply")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EApp (EApp (EVar "explainReply") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args"))) (DoLet false false (PVar "dispatch") (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) ((GBool (EApp (EVar "saysDispatch") (EVar "doc")))) (EApp (EVar "Some") (ETuple (EVar "text") (EVar "doc")))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "errors") (PVar "refusals")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EApp (EVar "countIn") (ELit (LString "errorCount"))) (EVar "doc")) (EApp (EApp (EVar "countIn") (ELit (LString "targetRefusals"))) (EVar "doc")))) (arm (PCon "Err" PWild) () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoLet false false (PTuple (PVar "ownErrors") (PVar "firstErrors")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EVar "placeNotes") (EVar "doc")) (EApp (EApp (EVar "map") (EVar "errorAtLine")) (EApp (EApp (EVar "itemsIn") (ELit (LString "firstErrors"))) (EVar "doc"))))) (arm (PCon "Err" PWild) () (ETuple (EListLit) (EListLit))))) (DoExpr (EMatch (ETuple (EVar "found") (EVar "dispatch")) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors")))))) (ELit (LString ", so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "ty") (EBinOp "::" (EVar "note") (EVar "ownErrors"))))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "refusals") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "refusals")))) (ELit (LString " errors")))))) (ELit (LString " that medaka_check lists. The type is as the check decided it.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "ty"))) (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PTuple (PCon "NoNameThere" PWild) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "count") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors"))))) (DoLet false false (PVar "note") (EMatch (EVar "firstErrors") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ", which medaka_check lists.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ", which medaka_check lists. A name has no type where an error stopped the analysis. The first:")))))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "why") (EBinOp "::" (EVar "note") (EVar "firstErrors"))))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\nNote: the project's target profile refuses this program, as medaka_check says.")))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "why")))) (arm (PTuple (PCon "TypeRefused" (PVar "reply")) PWild) () (EVar "reply")))))))))
(DTypeSig false "errorHereLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorHereLine" ((PVar "d")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d")) (arm (PCon "Some" (PCon "JString" (PVar "message"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (ELit (LString "error here")))))
(DTypeSig false "notesOf" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notesOf" ((PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "errorHereLine")) (EApp (EVar "listed") (ELit (LString "diagnostics")))) (EApp (EApp (EVar "flatMap") (EVar "refusedLines")) (EApp (EVar "listed") (ELit (LString "refusedDeclarations"))))))))
(DTypeSig false "placeNotes" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "placeNotes" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))) (arm (PList) () (EApp (EVar "notesOf") (EVar "doc"))) (arm (PVar "places") () (EBlock (DoLet false false (PVar "noted") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EMatch (ETuple (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "col"))) (EVar "place"))) (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "result"))) () (EMatch (EApp (EVar "notesOf") (EVar "result")) (arm (PList) () (EVar "None")) (arm (PVar "notes") () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "notes")) (EVar "col")))))) (arm PWild () (EVar "None"))))) (EVar "places"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "cols") (PVar "notes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "cols"))))) (ELit (LString ":"))) (EVar "notes")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "sameNotes") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "noted"))))))))))
(DTypeSig false "sameNotes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "sameNotes" ((PList)) (EListLit))
(DFunDef false "sameNotes" ((PCons (PTuple (PVar "notes") (PVar "col")) (PVar "rest"))) (EMatch (EApp (EVar "sameNotes") (EVar "rest")) (arm (PCons (PTuple (PVar "cols") (PVar "same")) (PVar "more")) ((GBool (EBinOp "==" (EVar "same") (EVar "notes")))) (EBinOp "::" (ETuple (EBinOp "::" (EVar "col") (EVar "cols")) (EVar "same")) (EVar "more"))) (arm (PVar "others") () (EBinOp "::" (ETuple (EListLit (EVar "col")) (EVar "notes")) (EVar "others")))))
(DData Private "TypeAt" () ((variant "TypeIs" (ConPos (TyCon "String"))) (variant "NoNameThere" (ConPos (TyCon "String"))) (variant "TypeRefused" (ConPos (TyCon "ToolReply")))) ())
(DTypeSig false "countIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "counted") (ELam ((PVar "d")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asInt")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "orElse") (EApp (EVar "counted") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "counted")))) (EVar "places"))))))))
(DTypeSig false "itemsIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "itemsIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "d")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asArray")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "orElse") (EApp (EVar "listed") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "place")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "listed")))) (EVar "places"))))))))
(DTypeSig false "saysDispatch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysDispatch" ((PVar "doc")) (EBlock (DoLet false true (PVar "dispatches") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "answer"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "dispatches"))))))) (DoExpr (EBinOp "||" (EApp (EVar "dispatches") (EVar "doc")) (EApp (EApp (EVar "any") (ELam ((PVar "place")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "dispatches")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))))))))
(DTypeSig false "reasonName" (TyFun (TyCon "InvalidReason") (TyCon "String")))
(DFunDef false "reasonName" ((PCon "InvalidDeclaration")) (ELit (LString "invalidDeclaration")))
(DFunDef false "reasonName" ((PCon "TerminalLexError")) (ELit (LString "terminalLexError")))
(DFunDef false "reasonName" ((PCon "UnclosedDelimiter")) (ELit (LString "unclosedDelimiter")))
(DFunDef false "reasonName" ((PCon "MismatchedDelimiter")) (ELit (LString "mismatchedDelimiter")))
(DFunDef false "reasonName" ((PCon "UntrustedBoundary")) (ELit (LString "untrustedBoundary")))
(DFunDef false "reasonName" ((PCon "RecoveryBudget")) (ELit (LString "recoveryBudget")))
(DTypeSig false "stopName" (TyFun (TyCon "RecoveryStop") (TyCon "String")))
(DFunDef false "stopName" ((PCon "ReachedEnd")) (ELit (LString "reachedEnd")))
(DFunDef false "stopName" ((PCon "StoppedLexically")) (ELit (LString "stoppedLexically")))
(DFunDef false "stopName" ((PCon "StoppedDelimiter")) (ELit (LString "stoppedDelimiter")))
(DFunDef false "stopName" ((PCon "StoppedBoundary")) (ELit (LString "stoppedBoundary")))
(DFunDef false "stopName" ((PCon "ExhaustedBudget")) (ELit (LString "exhaustedBudget")))
(DTypeSig false "regionPosition" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "regionPosition" ((PVar "index") (PVar "off")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "off")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "symbolsResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SourceRevision") (TyFun (TyCon "PreparedSyntax") (TyCon "ToolReply"))))))
(DFunDef false "symbolsResult" ((PVar "path") (PVar "src") (PVar "revision") (PVar "syntax")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "snapshotSyntaxResult") (EVar "syntax"))) (DoLet false false (PTuple (PVar "completeness") (PVar "stop")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "result")) (arm (PCon "Complete") () (ETuple (ELit (LString "complete")) (EVar "JNull"))) (arm (PCon "Partial" (PVar "why")) () (ETuple (ELit (LString "partial")) (EApp (EVar "JString") (EApp (EVar "stopName") (EVar "why"))))))) (DoLet false false (PTuple (PVar "regions") (PVar "diagnostics")) (EMatch (EApp (EVar "snapshotSyntaxSnapshot") (EVar "syntax")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EVar "sourceEndUtf16Position") (EVar "src"))) (DoExpr (ETuple (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "end")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (ELit (LString "recoveryBudget"))))))) (EListLit))))) (arm (PCon "Some" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) () (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "region")) (EMatch (EApp (EVar "invalidExtent") (EVar "region")) (arm (PCon "SourceExtent" (PVar "start") (PVar "end")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EApp (EVar "regionPosition") (EVar "index")) (EVar "start"))) (ETuple (ELit (LString "end")) (EApp (EApp (EVar "regionPosition") (EVar "index")) (EVar "end"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EVar "reasonName") (EApp (EVar "invalidReason") (EVar "region"))))))))))) (EApp (EVar "invalidRegions") (EVar "result"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EVar "JNull")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EVar "d"))))) (EApp (EVar "recoveredDiagnostics") (EVar "result"))))))) (DoLet false false (PVar "parse") (EListLit (ETuple (ELit (LString "origin")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uriOfPath") (EVar "path")))) (ETuple (ELit (LString "version")) (EVar "JNull")) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "completeness")) (EApp (EVar "JString") (EVar "completeness"))) (ETuple (ELit (LString "stop")) (EVar "stop")) (ETuple (ELit (LString "invalidRegions")) (EApp (EVar "jArray") (EVar "regions"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics"))))) (DoExpr (EMatch (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "syntax")) (arm (PCon "Err" PWild) () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: snapshot mismatch")))) (arm (PCon "Ok" (PVar "symbols")) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Outline") (EVar "symbols")) (EVar "parse"))))))))
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "stdlibDir") (PVar "args")) (EIf (EApp (EVar "asksForSearch") (EVar "args")) (EBlock (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "navigated") (EVar "SearchAnswer")) (EApp (EApp (EApp (EVar "searchReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args"))))) (EApp (EApp (EVar "outlineFile") (EVar "state")) (EVar "args"))))
(DTypeSig false "outlineFile" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "outlineFile" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_find"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
(DTypeSig false "fieldBoolOr" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "fieldBoolOr" ((PVar "key") (PVar "dflt") (PVar "j")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "dflt"))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EVar "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ", col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "does not parse (")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DData Private "Formatting" () ((variant "Reformatted" (ConPos (TyCon "Int"))) (variant "Formatted" (ConPos)) (variant "Unparsed" (ConPos (TyCon "String"))) (variant "Unformattable" (ConPos (TyCon "String")))) ())
(DTypeSig false "formatFile" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Formatting")))))
(DFunDef false "formatFile" ((PVar "check") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Unparsed") (EVar "why"))) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "==" (EVar "formatted") (EVar "src")))) (EVar "Formatted")) (arm (PCon "Ok" (PVar "formatted")) () (EBlock (DoLet false false (PVar "runs") (EApp (EVar "length") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "formatted")))) (DoExpr (EIf (EVar "check") (EApp (EVar "Reformatted") (EVar "runs")) (EMatch (ETuple (EApp (EVar "pinnedRefusal") (EVar "path")) (EApp (EVar "formattedParseFault") (EVar "formatted"))) (arm (PTuple (PCon "Some" (PVar "refusal")) PWild) () (EApp (EVar "Unformattable") (EApp (EApp (EVar "optionOr") (EVar "refusal")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "refusal"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "fault"))) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "was not rewritten: the formatted text does not parse (")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in the formatter, and the file is unchanged"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "path")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be written: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Reformatted") (EVar "runs"))))))))))))))
(DTypeSig false "formattingJson" (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyCon "Json")))
(DFunDef false "formattingJson" ((PTuple (PVar "path") (PVar "outcome"))) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EVar "runs"))))) (arm (PCon "Formatted") () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "False"))))) (arm (PCon "Unparsed" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why"))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why")))))))))
(DTypeSig false "formattingLine" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "formattingLine" ((PVar "check") (PTuple (PVar "path") (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EBlock (DoLet false false (PVar "said") (EIf (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "not formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " would change"))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " changed"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))))) (arm (PCon "Formatted") () (EListLit)) (arm (PCon "Unparsed" PWild) () (EIf (EVar "check") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not formatted, it does not parse")))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": FAILED, it "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "fmtFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "fmtFiles" ((PVar "check") (PVar "paths")) (EBlock (DoLet false false (PVar "outcomes") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "formatFile") (EVar "check")) (EVar "path"))))) (EVar "paths"))) (DoLet false true (PVar "isClean") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Formatted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "hasFailed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unformattable" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "isUnparsed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unparsed" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "unparsed") (EApp (EApp (EVar "count") (EVar "isUnparsed")) (EVar "outcomes"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EVar "length") (EVar "outcomes")) (EVar "unparsed"))) (DoLet false false (PVar "clean") (EApp (EApp (EVar "count") (EVar "isClean")) (EVar "outcomes"))) (DoLet false false (PVar "failures") (EApp (EApp (EVar "count") (EVar "hasFailed")) (EVar "outcomes"))) (DoLet false false (PVar "changed") (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "clean")) (EVar "failures"))) (DoLet false false (PVar "headline") (EIf (EVar "check") (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing was written."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " not formatted. Nothing was written; call again with `fix` to format.")))) (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing needed writing."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted and wrote ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "clean")))) (ELit (LString " formatted already.")))))) (DoLet false false (PVar "failed") (EIf (EBinOp "==" (EVar "failures") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "failures")) (ELit (LString "file"))))) (ELit (LString " FAILED.")))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EListLit) (EListLit (EVar "headline"))) (EVar "failed")) (EApp (EApp (EVar "flatMap") (EApp (EVar "formattingLine") (EVar "check"))) (EVar "outcomes"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EVar "changed") (EVar "failures")) (EVar "unparsed")) (ELit (LInt 0))))) (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "check")) (EBinOp ">" (EVar "changed") (ELit (LInt 0)))))) (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "formattingJson")) (EVar "outcomes")))))))) (fa "isError" (EBinOp ">" (EVar "failures") (ELit (LInt 0)))) (fa "notices" (EListLit)))))))
(DTypeSig false "pathsArg" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsArg" ((PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args"))) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asArray") (EVar "v"))) (ELam ((PVar "arr")) (EApp (EVar "allJsonStrings") (EApp (EVar "toList") (EVar "arr"))))))))
(DTypeSig false "allJsonStrings" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allJsonStrings" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allJsonStrings" ((PCons (PVar "j") (PVar "rest"))) (EMatch (ETuple (EApp (EVar "asString") (EVar "j")) (EApp (EVar "allJsonStrings") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "s")) (PCon "Some" (PVar "ss"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "s") (EVar "ss")))) (arm PWild () (EVar "None"))))
(DTypeSig false "lintNameListArg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNameListArg" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PLit (LString ""))) () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "splitLintNames") (EVar "s")))))
(DTypeSig true "lintPathsToDiagQuads" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Positions") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "lintPathsToDiagQuads" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "paths")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "lintFileDiagTripleParsed") (EVar "idx")) (EBinOp "++" (EVar "disable") (EApp (EApp (EVar "internalDisabledFor") (EVar "False")) (EVar "f")))) (EVar "only")) (EVar "deny")) (EVar "f")))) (EVar "paths")))
(DTypeSig true "projectMcpFindings" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Positions") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "projectMcpFindings" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "quads")) (EBlock (DoLet false false (PVar "summaries") (EApp (EApp (EVar "map") (EApp (EApp (EVar "quadSummaries") (EVar "only")) (EVar "disable"))) (EVar "quads"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EVar "dropInactiveInternalProject") (EVar "allProjectRules")) (EVar "False")) (EApp (EApp (EApp (EApp (EVar "runProjectRules") (EVar "only")) (EVar "disable")) (EVar "idx")) (EVar "summaries")))) (DoLet false false (PVar "suppressed") (EApp (EApp (EVar "applySuppressionsMulti") (EApp (EApp (EVar "map") (EVar "quadToSrc")) (EVar "quads"))) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "applyFindingDeny") (EVar "deny")) (EVar "suppressed")))))
(DTypeSig false "runLintTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runLintTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "firstUnreadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "firstUnreadable" ((PList)) (EVar "None"))
(DFunDef false "firstUnreadable" ((PCons (PVar "path") (PVar "rest"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstUnreadable") (EVar "rest")))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "paths"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EApp (EApp (EVar "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "paths"))) (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "triples"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EVar "merged")))))))))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\".")))
(DTypeSig false "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The .mdk file."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "\"native\" is the default."))))))) (ETuple (ELit (LString "filter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Run only the doctests, properties and tests whose name holds this text.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "propJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p")))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "issueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "issueField" ((PCon "None")) (EListLit))
(DFunDef false "issueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "pinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pinField" ((PCon "None")) (EListLit))
(DFunDef false "pinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "allPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allPropsPass" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "p")) (EApp (EVar "allPropsPass") (EVar "rest"))))
(DTypeSig false "countPassProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "countPassProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "countPassProps" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "p"))) (EApp (EVar "gradedPropPassed") (EVar "p"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "countPassProps") (EVar "rest"))))
(DTypeSig false "countFailProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "countFailProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "countFailProps" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedPropPassed") (EVar "p")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "countFailProps") (EVar "rest"))))
(DTypeSig false "primaryDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "primaryDoctestRun" ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DFunDef false "primaryDoctestRun" ((PCons (PTuple PWild (PVar "run")) PWild)) (EVar "run"))
(DTypeSig false "testReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "testReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "testReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "allDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allPropsPass") (EFieldAccess (EVar "graded") "props"))) (EBinOp "==" (EApp (EVar "cliCountFailedGradedTests") (EFieldAccess (EVar "graded") "tests")) (ELit (LInt 0)))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig false "allDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "allDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "allDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "allDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestDiagnosticError" (PVar "triples")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "flatMap") (EVar "testDiagnosticMessages")) (EVar "triples"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "testDiagnosticFile")) (EVar "triples"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EVar "map") (EVar "messageText")) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "testDiagnosticFile" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "testDiagnosticFile" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig false "testRowJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "testRowJson" ((PVar "row")) (EBlock (DoLet false false (PTuple PWild (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "operands") (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EListLit)) (arm (PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual")) () (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (arm (PCon "Errored" (PVar "detail")) () (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row"))))) (EVar "operands")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "n")))))) (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "text")))))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "engines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EApp (EVar "propJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "testRowJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "countPassProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (EApp (EVar "countFailProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests"))))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "testReportOk") (EVar "outcome")))))))))))))
(DTypeSig false "runTestTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTestTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EVar "testReply") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testFileReport") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "engines")) (EApp (EApp (EVar "fieldStr") (ELit (LString "filter"))) (EVar "args"))) (EVar "path")) (EVar "tsrc"))))))))))
(DTypeSig false "testReply" (TyFun (TyCon "Json") (TyCon "ToolReply")))
(DFunDef false "testReply" ((PVar "report")) (EApp (EVar "succeeded") (EApp (EVar "TestReport") (EVar "report"))))
(DTypeSig false "testFileReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "testFileReport" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "engines") (PVar "only") (PVar "path") (PVar "tsrc")) (EBlock (DoLet false false (PVar "outcome") (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EVar "judgeText") (EVar "stdlibDir")) (EVar "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "path") (EVar "tsrc") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (EVar "path")) (EVar "tsrc")) (EVar "err"))))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "runTestGradedReport") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (ELit (LInt 100))) (fa "filter" (EVar "only")) (fa "phases" (EVar "PropsAndTests"))))) (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "decls" (EApp (EApp (EApp (EVar "desugarStamped") (EVar "moduleId")) (ELit (LString ""))) (EVar "decls"))) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))))) (DoExpr (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "outcome")))))
(DTypeSig false "handleToolsCall" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))
(DFunDef false "handleToolsCall" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "unknown")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isKnownTool") (EVar "name")) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EVar "listenForEmitters") (ELit LUnit)) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "session") "syntaxState")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Unknown tool: ")) (EVar "name"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EVar "stalenessCheck") (ELit LUnit))) (DoLet false false (PVar "augmented") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "session") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "augmented"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EVar "traceOutcome") (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
(DTypeSig false "isKnownTool" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKnownTool" ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "ToolReply") (TyCon "String")))
(DFunDef false "traceOutcome" ((PVar "reply")) (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "dispatchMsg" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EVar "asArray") (EVar "msg")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "None") () (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "None") () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EVar "unit") (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/cancelled"))) (EApp (EApp (EApp (EVar "recordProtocol") (EVar "trace")) (ELit (LString "cancel_requested"))) (EVar "requestId")) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/initialized"))) (EVar "unit") (EMatch (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "idJson")) () (EIf (EBinOp "==" (EVar "meth") (ELit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "session") "style")) (EApp (EApp (EVar "replyStyle") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_STRUCTURED")))) (ELit (LString "")))) (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "msg"))) (EVar "serverVersion"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EApp (EVar "stalenessCheck") (ELit LUnit))) (EVar "result")) (EVar "result")))))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "ping"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "shutdown"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "stalenessCheck")) (EVar "serverVersion")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Method not found: ")) (EVar "meth"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))))))))))))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "handleLine" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "raw") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EVar "unit") (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logMcp") (EBinOp "++" (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "line"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "stalenessCheck")) (EVar "serverVersion"))))))))
(DTypeSig false "serveLoop" (TyFun (TyCon "TraceContext") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "serveLoop" ((PVar "trace") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "staleCheck") (PVar "serverVer")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EVar "trace") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleLine") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "raw")) (EVar "staleCheck")) (EVar "serverVer"))) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "symbols")) (EUnOp "!" (EFieldAccess (EVar "session") "syntaxState"))) (DoExpr (EApp (EVar "flushStores") (EVar "symbols"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runMcpServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "emptyInputRef")) (EVar "True"))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))))) (DoLet false false (PVar "settings") (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))) (DoLet false false (PVar "trace") (ERecordCreate "TraceContext" ((fa "traceSettings" (EVar "settings")) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "serveLoop") (EVar "trace")) (ERecordCreate "McpSession" ((fa "syntaxState" (EApp (EVar "Ref") (EApp (EVar "emptyMcpSyntaxState") (ELit LUnit)))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "stalenessCheck")) (EVar "serverVersion")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("driver" "errors_beside") ((mem "errorsBeside" false))))
(DUse false (UseGroup ("driver" "judge_text") ((mem "judgeText" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "sortOn" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "stripPrefix" false) (mem "byteLength" false) (mem "endsWith" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false) (mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "flushStores" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "errorAtLine" false) (mem "explainDescription" false) (mem "explainReply" false) (mem "explainSchema" false) (mem "isTokenOnLine" false) (mem "refusedLines" false) (mem "saysWhere" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "Toolchain" true) (mem "declaresMain" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "wordMentions" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "defaultLimit" false) (mem "renameDescription" false) (mem "renameReply" false) (mem "renameSchema" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "fieldReaders" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "argumentFault" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "diagnosticsSummary" false) (mem "fileLines" false) (mem "items" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "Change" true) (mem "Changed" true) (mem "changeOf" false) (mem "changedSince" false) (mem "checkWithDependents" false) (mem "homeOf" false) (mem "inProject" false) (mem "manifestsByPlace" false) (mem "nothingChanged" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "asksForSearch" false) (mem "definitionReply" false) (mem "fileUsesReply" false) (mem "findSchema" false) (mem "identifiersOnLine" false) (mem "implementationsReply" false) (mem "referencesReply" false) (mem "searchReply" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ReplyStyle" true) (mem "ToolReply" true) (mem "replyStyle" false) (mem "structuredParts" false) (mem "toolResult" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonText" false) (mem "checkJsonFileParts" false) (mem "CheckFiles" true) (mem "ppCheckJson" false) (mem "messageText" false) (mem "cjAllToJson" false) (mem "cjFileEntry" false) (mem "diagIsError" false) (mem "Diag" true))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "entryTargetRefusal" false))))
(DUse false (UseGroup ("tools" "lsp") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false) (mem "uriOfPath" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "unit" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "dropInactiveInternalProject" false) (mem "internalDisabledFor" false) (mem "quadSummaries" false) (mem "quadToSrc" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false) (mem "formattedParseFault" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "replace_file") ((mem "rewriteSource" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "allProjectRules" false) (mem "lintFileDiagTripleParsed" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false) (mem "applySuppressionsMulti" false) (mem "applyFindingDeny" false) (mem "splitLintNames" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "StdlibIndex" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" true) (mem "singleRootId" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "emptyInputRef" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReport" false))))
(DUse false (UseGroup ("tools" "test_gate") ((mem "TestReportError" true))))
(DUse false (UseGroup ("tools" "test_json") ((mem "cliDoctestRunEngineNames" false) (mem "cliNotRunField" false) (mem "cliPrimaryEngineName" false) (mem "noneNotRun" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "PhaseScope" true) (mem "TestOptions" true))))
(DUse false (UseGroup ("tools" "test_report") ((mem "GradedReport" true) (mem "cliCountFailedGradedTests" false) (mem "cliCountPassedGradedTests" false) (mem "gradedRows" false) (mem "propLineField" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedTest" false) (mem "gradedTestIssue" false) (mem "gradedTestPinDetail" false) (mem "gradedTestRaw" false) (mem "gradedTestStatus" false) (mem "knownRedCountTests" false) (mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false) (mem "take" false) (mem "lookup" false) (mem "reverse" false))))
(DTypeSig false "mcpSupportedVersions" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mcpSupportedVersions" () (EListLit (ELit (LString "2024-11-05")) (ELit (LString "2025-03-26")) (ELit (LString "2025-06-18")) (ELit (LString "2025-11-25"))))
(DTypeSig false "mcpLatestVersion" (TyCon "String"))
(DFunDef false "mcpLatestVersion" () (ELit (LString "2025-11-25")))
(DTypeSig false "negotiateVersion" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "negotiateVersion" ((PVar "msg")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoExpr (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params")) (arm (PCon "Some" (PVar "v")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "v")) (EVar "mcpSupportedVersions")) (EVar "v") (EVar "mcpLatestVersion"))) (arm (PCon "None") () (EVar "mcpLatestVersion"))))))
(DTypeSig false "fieldInt" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "fieldInt" ((PVar "key") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "j"))) (ELam ((PVar "v")) (EApp (EVar "asInt") (EVar "v")))))
(DTypeSig false "writeMessage" (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "writeMessage" ((PVar "j")) (EBlock (DoExpr (EApp (EVar "putStr") (EApp (EVar "render") (EVar "j")))) (DoExpr (EApp (EVar "putStr") (ELit (LString "\n")))) (DoExpr (EApp (EVar "flushStdout") (ELit LUnit)))))
(DTypeSig false "logMcp" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "logMcp" ((PVar "s")) (EApp (EVar "ePutStrLn") (EApp (EVar "stringConcat") (EListLit (ELit (LString "[mcp] ")) (EVar "s")))))
(DTypeSig false "logMcpCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "logMcpCall" ((PVar "method") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_LOG"))) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "unit")) (arm (PCon "Some" (PVar "path")) () (EBlock (DoLet false false (PVar "ts") (EApp (EVar "floatToString") (EApp (EVar "wallTimeSec") (ELit LUnit)))) (DoLet false false (PVar "line") (EApp (EVar "stringConcat") (EListLit (EVar "ts") (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "method"))) (ELit (LString "\t")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name"))) (ELit (LString "\t")) (EVar "args") (ELit (LString "\n"))))) (DoExpr (EMatch (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "line")) (arm (PCon "Ok" PWild) () (EVar "unit")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "log write failed: ")) (EApp (EVar "hostText") (EVar "e"))))))))))))
(DTypeSig false "staleBinaryNotice" (TyFun (TyCon "BuildSources") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "staleBinaryNotice" ((POr (PCon "UnknownSources") (PCon "MatchingSources"))) (EListLit))
(DFunDef false "staleBinaryNotice" ((PCon "StaleSources" (PVar "compilerDir"))) (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "this server's binary predates the compiler source at ")) (EApp (EVar "$core.display") (EVar "compilerDir"))) (ELit (LString " — results may reflect the OLD compiler. Rebuild with 'make medaka' and reconnect (/mcp).")))))))
(DTypeSig false "stalePreludeNotice" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "stalePreludeNotice" (PWild) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "line")) (EListLit (ETuple (ELit (LString "stalePreludeInterface")) (EApp (EVar "JString") (EVar "line")))))) (EApp (EVar "lastPreludeStaleLine") (ELit LUnit))))
(DTypeSig false "noticedResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "ToolReply") (TyCon "Json")))))))
(DFunDef false "noticedResult" ((PVar "style") (PVar "judgesItself") (PVar "sources") (PVar "prelude") (PVar "reply")) (EBlock (DoLet false false (PVar "binary") (EApp (EVar "staleBinaryNotice") (EVar "sources"))) (DoLet false false (PTuple (PVar "told") (PVar "quiet")) (EIf (EVar "judgesItself") (ETuple (EListLit) (EVar "binary")) (ETuple (EVar "binary") (EListLit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "toolResult") (EVar "style")) (ERecordUpdate (EVar "reply") ((fa "notices" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "reply") "notices") (EVar "told")) (EVar "prelude"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EApp (EVar "jsonObjectAppend") (EVar "key")) (EVar "value")) (EVar "acc")))) (EVar "result")) (EVar "quiet")))))
(DTypeSig false "attachIdentity" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))) (ETuple (ELit (LString "instructions")) (EApp (EVar "JString") (EVar "serverInstructions"))))))
(DTypeSig true "serverInstructions" (TyCon "String"))
(DFunDef false "serverInstructions" () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EListLit (ELit (LString "The Medaka compiler, as tools, for work on `.mdk` files. Which to call, by what you want to know:")) (ELit (LString "- Did an edit break something? medaka_check with no argument, or with the `paths` you edited where there is no git repository: it checks the files that changed and every file that depends on them in one process, and a later call checks only what changed since, which is much faster than a shell loop of `medaka check`; `fix` formats them too.")) (ELit (LString "- Where is a name used, declared or implemented? medaka_find with the `name`: it answers by binder, with the source line of each use, so it is right where grep is not, under shadowing and for names several modules declare. It says when it lacks no use, and lists the comments and strings that write the name.")) (ELit (LString "- Which exports of a file does no other file use? medaka_find with the `file` and `what: \"uses\"`, in one call.")) (ELit (LString "- Does the project or the library already have a function for this? medaka_find with a `query` of several words or of a type, such as `List a -> Int -> Option a`: it searches names, signatures and doc comments. Ask before writing one.")) (ELit (LString "- Rename something everywhere? medaka_rename: the whole project, written and checked: code, doctests, and the comments and test titles that name it.")) (ELit (LString "- Which `impl` does a call use, or what type has an expression? medaka_explain, as the typechecker decided it (`file` alone lists every dispatch of the file): reading the source gets overlapping impls, default methods and derived instances wrong.")) (ELit (LString "- Do a file's tests pass? medaka_test runs its doctests, properties and `test` blocks, as `medaka test <file>` does, and answers with the failures.")) (ELit (LString "- A string, a word of a comment, or a file that is not `.mdk`? grep: these tools read code.")) (ELit (LString "An answer that may lack something says INCOMPLETE in its first lines, before what it found. Answers are text. A place in them is `path:line:col`, as `medaka check` prints it: the line from 1, the column from 0.")))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConPos (TyCon "String") (TyCon "String") (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_check"))) (ELit (LString "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`."))) (EVar "medakaCheckSchema")) (EApp (EVar "proposing") (EVar "runCheckTool"))) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_find"))) (ELit (LString "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere."))) (EVar "findSchema")) (EVar "runFindTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_explain"))) (EVar "explainDescription")) (EVar "explainSchema")) (EVar "runExplainTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_rename"))) (EVar "renameDescription")) (EVar "renameSchema")) (EApp (EVar "proposing") (EVar "renameReply"))) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_test"))) (EVar "mcpTestDescription")) (EVar "medakaTestSchema")) (EVar "runTestTool"))))
(DTypeSig false "renamedTools" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedTools" () (EListLit (ETuple (ELit (LString "medaka_symbols")) (ELit (LString "medaka_find, with `query` or `file`"))) (ETuple (ELit (LString "medaka_definition")) (ELit (LString "medaka_find, with `what: \"definition\"`"))) (ETuple (ELit (LString "medaka_references")) (ELit (LString "medaka_find"))) (ETuple (ELit (LString "medaka_implementations")) (ELit (LString "medaka_find, with `what: \"impls\"`"))) (ETuple (ELit (LString "medaka_type_at")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_explain_dispatch")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_fmt")) (ELit (LString "medaka_check, with `fix`"))) (ETuple (ELit (LString "medaka_lint")) (ELit (LString "medaka_check, with `lint`")))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PCon "McpTool" (PVar "name") (PVar "desc") (PVar "schema") PWild)) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "desc"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "loadedUpFront")) (EListLit (ETuple (ELit (LString "_meta")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "anthropic/alwaysLoad")) (EApp (EVar "JBool") (EVar "True"))))))) (EListLit)))))
(DTypeSig false "loadedUpFront" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loadedUpFront" () (EListLit (ELit (LString "medaka_check")) (ELit (LString "medaka_find"))))
(DTypeSig false "navigated" (TyFun (TyFun (TyCon "Json") (TyCon "ReplyBody")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "ToolReply"))))
(DFunDef false "navigated" ((PVar "body") (PCon "Ok" (PVar "json"))) (EApp (EVar "succeeded") (EApp (EVar "body") (EVar "json"))))
(DFunDef false "navigated" (PWild (PCon "Err" (PVar "message"))) (EApp (EVar "toolArgError") (EVar "message")))
(DTypeSig false "proposing" (TyFun (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "proposing" ((PVar "reply") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EApp (EVar "reply") (EApp (EVar "newSession") (ELit LUnit))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EVar "args")))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "name") (PVar "given")) (EBlock (DoLet false false (PVar "toolchain") (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "args") (EApp (EVar "lineFromZero") (EVar "given"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools")) (arm (PCon "Some" (PCon "McpTool" PWild PWild (PVar "schema") (PVar "handler"))) () (EApp (EVar "Some") (EMatch (EApp (EApp (EVar "argumentFault") (EVar "schema")) (EVar "given")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_find"))) (EApp (EApp (EApp (EVar "findReply") (EVar "state")) (EVar "toolchain")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_rename"))) (EApp (EApp (EApp (EVar "renameReply") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_check"))) (EApp (EApp (EApp (EVar "runCheckTool") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "handler") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args"))))))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "now")) (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "now"))) (ELit (LString " in this server")))))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "renamedTools"))))))))
(DTypeSig false "lineFromZero" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "lineFromZero" ((PVar "args")) (EMatch (ETuple (EApp (EVar "asObject") (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "members")) (PCon "Some" (PVar "line"))) () (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EIf (EBinOp "==" (EVar "key") (ELit (LString "line"))) (ETuple (EVar "key") (EApp (EVar "JInt") (EBinOp "-" (EVar "line") (ELit (LInt 1))))) (ETuple (EVar "key") (EVar "value"))))) (EApp (EMethodRef "toList") (EVar "members"))))) (arm PWild () (EVar "args"))))
(DTypeSig false "findReply" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "findReply" ((PVar "state") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false true (PVar "isGiven") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull")) (PCon "Some" (PCon "JString" (PLit (LString ""))))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isGiven")) (EListLit (ELit (LString "name")) (ELit (LString "line")) (ELit (LString "handle"))))) (EIf (EBinOp "&&" (EApp (EVar "isGiven") (ELit (LString "file"))) (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args")) (EApp (EVar "Some") (ELit (LString "uses"))))) (EMatch (EApp (EApp (EApp (EVar "fileUsesReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EIf (EBinOp "||" (EApp (EVar "isGiven") (ELit (LString "query"))) (EApp (EVar "isGiven") (ELit (LString "file")))) (EApp (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "stdlibDir")) (EVar "args")) (EApp (EVar "toolArgError") (ELit (LString "medaka_find: give a `name`, a `query`, or a `file` to outline"))))) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString "uses"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args"))) (arm (PLit (LString "uses")) () (EApp (EApp (EVar "navigated") (EVar "ReferencesAnswer")) (EApp (EApp (EApp (EApp (EApp (EVar "referencesReply") (ELam ((PVar "snap")) (EApp (EApp (EApp (EVar "fieldReaders") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")))) (EVar "wordMentions")) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "definition")) () (EApp (EApp (EVar "navigated") (EVar "DefinitionAnswer")) (EApp (EApp (EApp (EVar "definitionReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "impls")) () (EApp (EApp (EVar "navigated") (EVar "ImplementationsAnswer")) (EApp (EApp (EApp (EVar "implementationsReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PVar "other") () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: `what` is \"uses\", \"definition\" or \"impls\", not \"")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "\""))))))))))
(DTypeSig false "runFindTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runFindTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EApp (EApp (EApp (EVar "findReply") (EApp (EVar "Ref") (EApp (EVar "emptyMcpSyntaxState") (ELit LUnit)))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EVar "args")))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "McpTool")) (TyApp (TyCon "Option") (TyCon "McpTool")))))
(DFunDef false "lookupTool" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTool" ((PVar "name") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "McpTool" (PVar "n") PWild PWild PWild) () (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "t")) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "ts"))))))
(DData Private "McpSession" () ((variant "McpSession" (ConNamed (field "syntaxState" (TyApp (TyCon "Ref") (TyCon "McpSyntaxState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DData Private "McpSyntaxState" () ((variant "McpSyntaxState" (ConPos (TyCon "SyntaxCache") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int") (TyCon "Session")))) ())
(DTypeSig false "emptyMcpSyntaxState" (TyFun (TyCon "Unit") (TyCon "McpSyntaxState")))
(DFunDef false "emptyMcpSyntaxState" ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (EListLit)) (ELit (LInt 0))) (EApp (EVar "newSession") (ELit LUnit))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PCon "McpSyntaxState" (PVar "cache") (PVar "entries") (PVar "next") (PVar "session")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "entries"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EVar "cache"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "next")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "entries2") (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (EApp (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EVar "cache"))) (EVar "entries2")) (EBinOp "+" (EVar "next") (ELit (LInt 1)))) (EVar "session")))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
(DTypeSig false "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "One .mdk file."))))))) (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Several .mdk files."))))))) (ETuple (ELit (LString "dependents")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With `file` or `paths`: also check the files of the project that depend on them, as the default is where they are in a project. The answer says which it did not reach. `false` checks each file alone, with what it imports."))))))) (ETuple (ELit (LString "since")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "With no file: the commit to compare with. Default HEAD; `origin/main` checks a branch's whole change."))))))) (ETuple (ELit (LString "fix")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Format the files in place first, as `medaka fmt --write` does."))))))) (ETuple (ELit (LString "lint")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Add the style findings of `medaka lint` for the files."))))))) (ETuple (ELit (LString "limit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The most files the checks of dependents may load. Default 5000."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Source text instead of a file.")))))))))))))
(DTypeSig false "succeeded" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "succeeded" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "False")) (fa "notices" (EListLit)))))
(DTypeSig false "failed" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "failed" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "toolArgError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "toolArgError" ((PVar "msg")) (EApp (EVar "failed") (EApp (EVar "PlainText") (EVar "msg"))))
(DTypeSig false "cannotReadFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ToolReply")))))
(DFunDef false "cannotReadFile" ((PVar "tool") (PVar "path") (PVar "e")) (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (EVar "tool") (ELit (LString ": cannot read file '")) (EVar "path") (ELit (LString "': ")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))
(DTypeSig false "runCheckTool" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runCheckTool" ((PVar "session") (PVar "toolchain") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "None") (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EVar "changedSince") (ELit (LString "."))) (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_check: no `paths` were given, and ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. Pass `paths`: the files you edited, and `dependents: true` to check every file that depends on them too."))))) (arm (PCon "Ok" (PVar "change")) ((GBool (EApp (EVar "nothingChanged") (EVar "change")))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "Nothing to check: no .mdk file under the working directory and no medaka.toml of its projects differs from ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "since"))) (EVar "args"))))) (ELit (LString ", and none is untracked. Pass `paths` to check files all the same.")))))) (arm (PCon "Ok" (PVar "change")) () (EBlock (DoLet false false (PVar "changed") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "change") "chFiles") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "manifest")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "reached")) (EBinOp "==" (EApp (EVar "fst") (EVar "reached")) (EVar "manifest")))) (EFieldAccess (EVar "change") "chReached"))))) (EFieldAccess (EVar "change") "chManifests"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (gone)"))))) (EFieldAccess (EVar "change") "chGone"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a link)"))))) (EFieldAccess (EVar "change") "chLinks"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " (a repository of its own)"))))) (EFieldAccess (EVar "change") "chRepos")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "True")) (EVar "toolchain")) (EVar "args")) (EFieldAccess (EVar "change") "chFiles")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EIf (EApp (EMethodRef "isEmpty") (EVar "changed")) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Changed: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostChangedNamed")) (EVar "changed"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "andMore") (EBinOp "-" (EApp (EMethodRef "length") (EVar "changed")) (EVar "mostChangedNamed"))))) (ELit (LString "")))))) (EVar "change"))))))))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None") (PCon "None")) () (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EListLit (EVar "path")))) (arm (PTuple (PCon "None") (PCon "Some" PWild) (PCon "None")) () (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PList))) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: 'paths' is a non-empty array of strings")))) (arm (PCon "Some" (PVar "paths")) () (EApp (EApp (EApp (EApp (EVar "checkAsked") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EVar "paths"))))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" PWild)) ((GBool (EApp (EApp (EDictApp "any") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "fieldBoolOr") (EVar "key")) (EVar "False")) (EVar "args")))) (EListLit (ELit (LString "fix")) (ELit (LString "lint")) (ELit (LString "dependents")))))) (EApp (EVar "toolArgError") (ELit (LString "medaka_check: `fix`, `lint` and `dependents` are for files; `source` is text, checked alone")))) (arm (PTuple (PCon "None") (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") PWild) (EApp (EApp (EApp (EApp (EVar "checkJsonText") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "src"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj"))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide one of 'file', 'paths' or 'source', or none of them to check the files that changed"))))))
(DTypeSig false "mostChangedNamed" (TyCon "Int"))
(DFunDef false "mostChangedNamed" () (ELit (LInt 20)))
(DTypeSig false "dependentsLimit" (TyCon "Int"))
(DFunDef false "dependentsLimit" () (ELit (LInt 5000)))
(DTypeSig false "dependentsSeconds" (TyCon "Int"))
(DFunDef false "dependentsSeconds" () (ELit (LInt 60)))
(DTypeSig true "checkChangedText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Bool")))))))))
(DFunDef false "checkChangedText" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "since")) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EApp (EVar "runCheckTool") (EApp (EVar "newSession") (ELit LUnit))) (ERecordCreate "Toolchain" ((fa "tcStdlibDir" (EVar "stdlibDir")) (fa "tcRuntimeSrc" (EVar "runtimeSrc")) (fa "tcCoreSrc" (EVar "coreSrc"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "since")) (EApp (EVar "JString") (EVar "since"))) (ETuple (ELit (LString "seconds")) (EApp (EVar "JInt") (EVar "wholeDay"))))))) (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))) (DoLet false false (PVar "hasError") (EApp (EApp (EDictApp "any") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EVar "doc")) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray"))))) (DoExpr (EIf (EFieldAccess (EVar "reply") "isError") (EApp (EVar "Err") (EVar "text")) (EApp (EVar "Ok") (ETuple (EVar "text") (EVar "hasError")))))))
(DTypeSig false "wholeDay" (TyCon "Int"))
(DFunDef false "wholeDay" () (ELit (LInt 86400)))
(DTypeSig false "andMore" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "andMore" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more"))) (ELit (LString ""))))
(DTypeSig false "checkAsked" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "checkAsked" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "paths")) (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "files") (EApp (EVar "distinctFiles") (EVar "paths"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EApp (EVar "get") (ELit (LString "dependents"))) (EVar "args")) (arm (PCon "Some" (PCon "JBool" (PVar "asked"))) () (EVar "asked")) (arm PWild () (EApp (EApp (EDictApp "any") (EApp (EVar "inProject") (EFieldAccess (EVar "toolchain") "tcStdlibDir"))) (EVar "files"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "withStyle") (EVar "False")) (EVar "toolchain")) (EVar "args")) (EVar "files")) (ELam ((PLit LUnit)) (EIf (EVar "dependents") (EApp (EApp (EApp (EApp (EApp (EVar "checkChanged") (EVar "session")) (EVar "toolchain")) (EVar "args")) (EListLit)) (EApp (EApp (EVar "changeOf") (EVar "files")) (EListLit))) (EMatch (EApp (EApp (EVar "checkedEach") (EVar "toolchain")) (EVar "paths")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EFieldAccess (EVar "made") "pcBody"))) (fa "isError" (EApp (EVar "hasManifestFault") (EFieldAccess (EVar "made") "pcBody"))) (fa "notices" (EFieldAccess (EVar "made") "pcNotices"))))))))))))))
(DTypeSig false "withStyle" (TyFun (TyCon "Bool") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ToolReply"))) (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "withStyle" ((PVar "says") (PVar "toolchain") (PVar "args") (PVar "files") (PVar "check")) (EBlock (DoLet false false (PVar "fix") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "fix"))) (EVar "False")) (EVar "args"))) (DoLet false false (PVar "formatting") (EIf (EBinOp "&&" (EBinOp "||" (EVar "fix") (EVar "says")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "files")))) (EBlock (DoLet false false (PVar "reply") (EApp (EApp (EVar "fmtFiles") (EApp (EVar "not") (EVar "fix"))) (EVar "files"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EVar "fix") (EFieldAccess (EVar "reply") "isError")) (EApp (EVar "wouldChange") (EVar "reply"))) (EListLit (ETuple (ELit (LString "format")) (EVar "reply"))) (EListLit)))) (EListLit))) (DoLet false false (PVar "checked") (EApp (EVar "check") (ELit LUnit))) (DoLet false false (PVar "style") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "lint"))) (EVar "False")) (EVar "args")) (EApp (EVar "not") (EFieldAccess (EVar "checked") "isError"))) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "parses")) (EVar "files")) (arm (PList) () (EListLit)) (arm (PVar "parsed") () (EListLit (ETuple (ELit (LString "lint")) (EApp (EApp (EApp (EApp (EVar "runLintTool") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "parsed"))))))))))) (EListLit))) (DoExpr (EIf (EFieldAccess (EVar "checked") "isError") (EVar "checked") (EApp (EApp (EApp (EVar "joined") (EVar "formatting")) (EVar "checked")) (EVar "style"))))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "parses" ((PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "isNone") (EApp (EVar "formattedParseFault") (EVar "src"))))))
(DTypeSig false "wouldChange" (TyFun (TyCon "ToolReply") (TyCon "Bool")))
(DFunDef false "wouldChange" ((PVar "reply")) (EApp (EApp (EDictApp "any") (ELam ((PVar "file")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "changed"))) (EVar "file")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (EApp (EVar "get") (ELit (LString "files"))))) (EVar "asArray")))))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyFun (TyCon "ToolReply") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ToolReply"))) (TyCon "ToolReply")))))
(DFunDef false "joined" ((PVar "before") (PVar "checked") (PVar "after")) (EBlock (DoLet false false (PVar "parts") (EBinOp "++" (EVar "before") (EVar "after"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "parts")) (EVar "checked") (EBlock (DoLet false false (PTuple (PVar "text") (PVar "doc")) (EApp (EVar "structuredParts") (EFieldAccess (EVar "checked") "body"))) (DoLet false true (PVar "titled") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EBlock (DoLet false false (PVar "said") (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))) (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "lint"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Style: ")) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))) (EVar "said")))))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EVar "doc")) (EVar "asObject")))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "reply"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "name") (EVar "d")))) (EApp (EVar "snd") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body")))))) (EVar "parts"))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "titled")) (EVar "before")) (EListLit (EVar "text"))) (EApp (EApp (EMethodRef "map") (EVar "titled")) (EVar "after"))))) (EApp (EVar "jObject") (EBinOp "++" (EVar "own") (EVar "others"))))) (fa "isError" (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "isError"))) (EVar "parts"))) (fa "notices" (EBinOp "++" (EFieldAccess (EVar "checked") "notices") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "reply"))) (EFieldAccess (EVar "reply") "notices"))) (EVar "parts"))))))))))))
(DTypeSig false "checkChanged" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "ToolReply"))))))))
(DFunDef false "checkChanged" ((PVar "session") (PVar "toolchain") (PVar "args") (PVar "said") (PVar "change")) (EBlock (DoLet false false (PVar "limit") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (EVar "dependentsLimit")) (EApp (EApp (EVar "fieldInt") (ELit (LString "limit"))) (EVar "args"))))) (DoLet false false (PVar "within") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EVar "optionOr") (EVar "dependentsSeconds")) (EApp (EApp (EVar "fieldInt") (ELit (LString "seconds"))) (EVar "args"))))) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "inTime") (ELam ((PLit LUnit)) (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "within"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkWithDependents") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (EApp (EVar "Some") (EVar "within"))) (ELit (LString "."))) (EVar "change"))) (DoLet false false (PVar "alone") (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (EVar "startsProgram")) (EFieldAccess (EVar "found") "cdAlone"))) (DoExpr (EMatch (EApp (EApp (EVar "alone") (EFieldAccess (EVar "found") "cdReaders")) (EVar "inTime")) (arm (PCon "Err" (PVar "reply")) () (EVar "reply")) (arm (PCon "Ok" (PVar "made")) () (EBlock (DoLet false false (PVar "notices") (EFieldAccess (EVar "made") "pcNotices")) (DoLet false false (PVar "aloneDoc") (EMatch (EApp (EVar "parse") (EFieldAccess (EVar "made") "pcBody")) (arm (PCon "Ok" (PVar "doc")) () (EVar "doc")) (arm (PCon "Err" PWild) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EListLit)))))))) (DoLet false false (PVar "told") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "told")))) (EApp (EVar "errorsIn") (EVar "entry"))))))) (EFieldAccess (EVar "found") "cdFiles"))) (DoLet false false (PTuple (PVar "own") (PVar "repeated")) (EApp (EApp (EVar "withoutTold") (EVar "told")) (EVar "aloneDoc"))) (DoLet false true (PVar "named") (ELam ((PVar "files")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "files"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 20))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "files")) (ELit (LInt 20)))))) (ELit (LString " more"))) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "insideLines") (EMatch (EFieldAccess (EVar "made") "pcInside") (arm (PList) () (EListLit)) (arm (PVar "inside") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "Checked by a check that started in their own directory: ")) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "inside")))) (ELit (LString ""))))))) (DoLet false true (PVar "apartLine") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "line"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ", read by "))) (EApp (EVar "$core.display") (EVar "program"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ""))))) (DoLet false false (PVar "apartLines") (EMatch (EFieldAccess (EVar "made") "pcApart") (arm (PList) () (EListLit)) (arm (PVar "apart") () (EBinOp "::" (ELit (LString "Not counted as errors. Each file below has no error in the program that reads it, which starts in another directory and reads its imports from there. It has one only when checked as a program of its own:")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "apartLine") (EVar "entry")))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (ELit (LInt 20))) (EVar "apart"))) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "apart")) (ELit (LInt 20))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "  and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EApp (EMethodRef "length") (EVar "apart")) (ELit (LInt 20)))))) (ELit (LString " more")))) (EListLit))))))) (DoLet false false (PVar "ownLines") (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "made") "pcChecked")) (EListLit) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "aloneLines") (EFieldAccess (EVar "found") "cdUnread")) (EFieldAccess (EVar "made") "pcChecked")) (EVar "insideLines")) (EIf (EBinOp "&&" (EBinOp ">" (EVar "repeated") (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "items") (ELit (LString "files"))) (EVar "own")))) (EListLit) (EListLit (EApp (EVar "diagnosticsSummary") (EVar "own"))))) (EMatch (EVar "repeated") (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "1 error of these checks is told above, and not repeated.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " errors of these checks are told above, and not repeated."))))))) (EVar "apartLines")))) (DoLet false true (PVar "lateLine") (ELam ((PVar "which")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PVar "late") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " and were NOT checked, the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "within")))) (ELit (LString " seconds of the call being over (`seconds` gives it more): "))) (EApp (EVar "$core.display") (EApp (EVar "named") (EVar "late")))) (ELit (LString ""))))))))) (DoLet false false (PTuple (PVar "dotLate") (PVar "bareLate")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EFieldAccess (EVar "found") "cdUnread")))) (EFieldAccess (EVar "made") "pcLate"))) (DoLet false false (PVar "lateLines") (EBinOp "++" (EApp (EApp (EVar "lateLine") (ELit (LString "with no manifest above them read a changed file"))) (EVar "bareLate")) (EApp (EApp (EVar "lateLine") (ELit (LString "in a dot directory of a project write an import that names what the change reaches"))) (EVar "dotLate")))) (DoLet false false (PVar "files") (EBinOp "++" (EFieldAccess (EVar "found") "cdFiles") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "own"))) (EVar "asArray"))))) (DoLet false true (PVar "listed") (ELam ((PVar "key")) (ELam ((PVar "lines")) (EIf (EApp (EMethodRef "isEmpty") (EVar "lines")) (EListLit) (EListLit (ETuple (EVar "key") (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "lines"))))))))) (DoLet false false (PVar "incomplete") (EApp (EApp (EMethodRef "filter") (EApp (EVar "Str.startsWith") (ELit (LString "INCOMPLETE:")))) (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EFieldAccess (EVar "found") "cdLines")))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "said") (EVar "lateLines")) (EFieldAccess (EVar "found") "cdLines")) (EVar "ownLines")))) (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EVar "files"))) (ETuple (ELit (LString "projects")) (EApp (EVar "jArray") (EFieldAccess (EVar "found") "cdProjects")))) (EApp (EApp (EVar "listed") (ELit (LString "incomplete"))) (EVar "incomplete"))) (EApp (EApp (EVar "listed") (ELit (LString "notCounted"))) (EApp (EApp (EMethodRef "map") (EVar "apartLine")) (EFieldAccess (EVar "made") "pcApart"))))))) (fa "isError" (EApp (EVar "manifestFaultAmong") (EVar "files"))) (fa "notices" (EVar "notices")))))))))))
(DTypeSig false "aloneLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aloneLines" ((PVar "unread") (PVar "checked")) (EBlock (DoLet false false (PTuple (PVar "left") (PVar "bare")) (EApp (EApp (EVar "partition") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "unread")))) (EVar "checked"))) (DoLet false true (PVar "line") (ELam ((PVar "why")) (ELam ((PVar "files")) (EMatch (EVar "files") (arm (PList) () (EListLit)) (arm (PList (PVar "file")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "it"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ""))))) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked alone, ")) (EApp (EVar "$core.display") (EApp (EVar "why") (ELit (LString "them"))))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "files")))) (ELit (LString ""))))))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (ELit (LString "with no project manifest above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ""))))) (EVar "bare")) (EApp (EApp (EVar "line") (ELam ((PVar "which")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "as the project above ")) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " did not read "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString ", its walk having left "))) (EApp (EVar "$core.display") (EVar "which"))) (ELit (LString " out or stopped first"))))) (EVar "left"))))))
(DTypeSig false "checkedEach" (TyFun (TyCon "Toolchain") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks"))))))
(DFunDef false "checkedEach" ((PVar "toolchain") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (ELam (PWild) (EVar "True"))) (EVar "paths")) (EListLit)) (ELam (PWild) (EVar "True"))))
(DData Public "ProgramChecks" () ((variant "ProgramChecks" (ConNamed (field "pcBody" (TyCon "String")) (field "pcNotices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "pcChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "pcInside" (TyApp (TyCon "List") (TyCon "String"))) (field "pcApart" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "pcLate" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "placedErrors" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Json"))))))
(DFunDef false "placedErrors" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "place") (EVar "name") (EVar "d")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray"))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "errorsIn" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "errorsIn" ((PVar "entry")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))
(DTypeSig false "rangeMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "rangeMark" ((PVar "place") (PVar "d")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asString"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "render")) (EApp (EApp (EVar "get") (ELit (LString "range"))) (EVar "d"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "text") (ELit (LString "code"))))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "manifestsByPlace") (EApp (EVar "text") (ELit (LString "message")))))) (ELit (LString ""))))))
(DTypeSig false "withoutTold" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "withoutTold" ((PVar "told") (PVar "doc")) (EBlock (DoLet false false (PVar "dropped") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "kept") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString"))))) (DoLet false true (PVar "isTold") (ELam ((PVar "d")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "rangeMark") (EVar "place")) (EVar "d"))) (EVar "told")))))) (DoLet false false (PVar "all") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isTold") (EVar "d"))))) (EDictApp "all"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "dropped")) (EBinOp "+" (EUnOp "!" (EVar "dropped")) (EBinOp "-" (EApp (EMethodRef "length") (EDictApp "all")) (EApp (EMethodRef "length") (EVar "left")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "left")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EDictApp "all")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "withMember") (ELit (LString "diagnostics"))) (EApp (EVar "jArray") (EVar "left"))) (EVar "entry")))))))) (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "filterMap") (EVar "kept")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "withMember") (ELit (LString "files"))) (EApp (EVar "jArray") (EVar "files"))) (EVar "doc")) (EUnOp "!" (EVar "dropped"))))))
(DTypeSig false "withMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "withMember" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EIf (EBinOp "==" (EVar "k") (EVar "key")) (ETuple (EVar "k") (EVar "value")) (ETuple (EVar "k") (EVar "v"))))) (EApp (EMethodRef "toList") (EVar "members")))))
(DFunDef false "withMember" (PWild PWild (PVar "j")) (EVar "j"))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "place") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString ""))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "firstLine" ((PVar "name") (PVar "d")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EVar "d"))))))) (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "fileLines") (EVar "entry"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "Str.length") (EVar "line")) (EVar "longestLine")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.take") (EVar "longestLine")) (EVar "line")))) (ELit (LString "..."))) (EVar "line")))))
(DTypeSig false "longestLine" (TyCon "Int"))
(DFunDef false "longestLine" () (ELit (LInt 200)))
(DTypeSig false "startsProgram" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "startsProgram" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DData Private "Load" () ((variant "Load" (ConNamed (field "ldFile" (TyCon "String")) (field "ldHome" (TyCon "String")) (field "ldStarts" (TyCon "Bool")) (field "ldClean" (TyCon "Bool")) (field "ldRead" (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig false "checkedPrograms" (TyFun (TyCon "Toolchain") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks")))))))))
(DFunDef false "checkedPrograms" ((PVar "toolchain") (PVar "isProgram") (PVar "needed") (PVar "further") (PVar "inTime")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "must") (EApp (EVar "distinctPlaces") (EVar "needed"))) (DoLet false false (PVar "more") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "must"))))) (EApp (EVar "distinctPlaces") (EBinOp "++" (EVar "needed") (EVar "further"))))) (DoLet false false (PVar "loads") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inside") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "apart") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "checkOne") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EBlock (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkPath") (EFieldAccess (EVar "toolchain") "tcRuntimeSrc")) (EFieldAccess (EVar "toolchain") "tcCoreSrc")) (EVar "stdlibDir")) (EVar "note")) (EVar "file"))) (DoLet false false (PVar "read") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "read")))) (EVar "paths"))) (DoLet false false (PVar "load") (ERecordCreate "Load" ((fa "ldFile" (EVar "file")) (fa "ldHome" (EApp (EVar "homeOf") (EVar "file"))) (fa "ldStarts" (EVar "starts")) (fa "ldClean" (EApp (EVar "not") (EVar "hasErr"))) (fa "ldRead" (EVar "read"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EBinOp "::" (EVar "load") (EUnOp "!" (EVar "loads"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "file") (EVar "json") (EVar "hasErr")))))))) (DoLet false true (PVar "whileInTime") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EIf (EApp (EVar "inTime") (ELit LUnit)) (EApp (EApp (EVar "checkOne") (EVar "starts")) (EVar "file")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "late"))))) (DoExpr (EVar "None"))))))) (DoLet false true (PVar "partOne") (ELam ((PVar "check")) (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "home") (EApp (EVar "homeOf") (EVar "file"))) (DoLet false true (PVar "readIt") (ELam ((PVar "load")) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "place")) (EFieldAccess (EVar "load") "ldRead"))))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "loads"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "load") "ldHome") (EVar "home")) (EApp (EVar "readIt") (EVar "load"))))) (EVar "before")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "inside"))))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "check") (EVar "False")) (EVar "file"))) (DoLet false true (PVar "passes") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "load") "ldStarts") (EFieldAccess (EVar "load") "ldClean")) (EApp (EVar "readIt") (EVar "load"))))) (DoExpr (EMatch (ETuple (EVar "made") (EApp (EApp (EDictApp "find") (EVar "passes")) (EVar "before"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "json") (PCon "True"))) (PCon "Some" (PVar "load"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "apart")) (EBinOp "::" (ETuple (EVar "file") (EFieldAccess (EVar "load") "ldFile") (EVar "json")) (EUnOp "!" (EVar "apart"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EVar "before"))) (DoExpr (EVar "None")))) (arm PWild () (EVar "made"))))))))))) (DoLet false false (PTuple (PVar "programs") (PVar "parts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "must"))) (DoLet false false (PTuple (PVar "morePrograms") (PVar "moreParts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "more"))) (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "checkOne") (EVar "True"))) (EVar "programs"))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "whileInTime") (EVar "True"))) (EVar "morePrograms"))) (DoLet false false (PVar "third") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "partOne") (EVar "checkOne"))) (EVar "parts"))) (DoLet false false (PVar "fourth") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "partOne") (EVar "whileInTime"))) (EVar "moreParts"))) (DoLet false false (PVar "checked") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "json") PWild)) (ETuple (EVar "file") (EVar "json")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EVar "third")) (EVar "fourth")))) (DoLet false false (PVar "body") (EMatch (EVar "checked") (arm (PList) () (ELit (LString "{\"files\":[]}"))) (arm (PList (PTuple PWild (PVar "json"))) () (EVar "json")) (arm PWild () (EApp (EVar "mergedFiles") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "checked")))))) (DoLet false false (PVar "counted") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "json"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "counted")))) (EApp (EVar "placedErrors") (EVar "json"))))) (EVar "checked"))) (DoLet false true (PVar "told") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "json"))) (EBlock (DoLet false false (PVar "own") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (EVar "counted"))))) (EApp (EVar "placedErrors") (EVar "json")))) (DoLet false false (PTuple (PVar "inFile") (PVar "elsewhere")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "place") PWild PWild)) (EBinOp "==" (EVar "place") (EVar "own")))) (EVar "left"))) (DoExpr (EMatch (EBinOp "++" (EVar "inFile") (EVar "elsewhere")) (arm (PList) () (EVar "None")) (arm (PCons (PTuple PWild (PVar "name") (PVar "d")) PWild) () (EApp (EVar "Some") (ETuple (EVar "file") (EVar "program") (EApp (EApp (EVar "firstLine") (EVar "name")) (EVar "d")))))))))) (DoLet false true (PVar "made") (ELam ((PVar "stale")) (ERecordCreate "ProgramChecks" ((fa "pcBody" (EVar "body")) (fa "pcNotices" (EVar "stale")) (fa "pcChecked" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "checked"))) (fa "pcInside" (EApp (EVar "reverse") (EUnOp "!" (EVar "inside")))) (fa "pcApart" (EApp (EApp (EMethodRef "filterMap") (EVar "told")) (EApp (EVar "reverse") (EUnOp "!" (EVar "apart"))))) (fa "pcLate" (EApp (EVar "reverse") (EUnOp "!" (EVar "late")))))))) (DoExpr (EMatch (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "notices"))) (EVar "unique")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "made") (EListLit)))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "messages"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "toolArgError") (EVar "reason"))) (EApp (EVar "Ok") (EApp (EVar "made") (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))
(DTypeSig false "hasManifestFault" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "hasManifestFault" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EVar "manifestFaultAmong") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "manifestFaultAmong" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Bool")))
(DFunDef false "manifestFaultAmong" () (EApp (EDictApp "any") (ELam ((PVar "file")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "code"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "R-PACKAGE-MANIFEST"))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "file"))) (EVar "asArray")))))))
(DTypeSig false "distinctPlaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctPlaces" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "distinctFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctFiles" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "canonicalOrSelf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "checkPath" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "checkPath" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "note") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "entryTargetRefusal")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir")) (EVar "json")) (EVar "drive")))) (DoLet false false (PVar "paths") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "made")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "made") "cdPaths")))) (EVar "drive"))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusal")) () (ETuple (EApp (EVar "ppCheckJson") (EVar "refusal")) (EVar "True") (EVar "paths"))) (arm (PCon "None") () (ETuple (EApp (EVar "ppCheckJson") (EVar "json")) (EVar "hasErr") (EVar "paths")))))))
(DTypeSig false "mergedFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mergedFiles" ((PVar "documents")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))) (arm (PCon "Err" PWild) () (EListLit))))) (EVar "documents"))) (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (ETuple (EVar "key") (EVar "name")) (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EListLit)) (EVar "held")))) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "mark")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "mark")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))))) (EVar "entries"))) (DoLet false true (PVar "entryOf") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held")))))))))) (DoExpr (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "entryOf")) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "symbolColumns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "symbolColumns" ((PVar "src") (PVar "line") (PVar "symbol")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "name") (PVar "col"))) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EApp (EVar "Some") (EVar "col")) (EVar "None")))) (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "typeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "TypeAt")))))))
(DFunDef false "typeAt" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "TypeRefused") (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_explain"))) (EVar "path")) (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "nearest") (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (ELam ((PVar "c")) (EApp (EMethodRef "abs") (EBinOp "-" (EVar "c") (EVar "col"))))) (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "nearest")) (EApp (EApp (EApp (EVar "isTokenOnLine") (EVar "src")) (EVar "line")) (EVar "symbol"))) (EApp (EVar "NoNameThere") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "symbol"))) (ELit (LString "` on line "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))))) (ELit (LString " of '"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "' is not a name, so it has no type here.")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "col")) (EVar "nearest"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing argument — provide 'col' (integer) or 'symbol' (string)"))))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EMethodRef "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_explain: line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'")))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EApp (EApp (EVar "symbolColumns") (EVar "src")) (EVar "line")) (EVar "symbol")) (arm (PList) () (EApp (EVar "NoNameThere") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EMethodRef "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "TypeRefused") (EApp (EVar "toolArgError") (ELit (LString "medaka_explain: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)")))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "TypeAt"))))))))))
(DFunDef false "typeAtOneCol" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "TypeIs") (EVar "ty"))) (arm (PCon "None") () (EApp (EVar "NoNameThere") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col"))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "identifiersOnLine") (EVar "src")) (EVar "line"))) (DoLet false false (PVar "lead") (EMatch (EApp (EApp (EDictApp "find") (ELam ((PTuple PWild (PVar "at"))) (EBinOp "==" (EVar "at") (EVar "col")))) (EVar "names")) (arm (PCon "Some" (PTuple (PVar "name") PWild)) () (EBinOp "++" (EBinOp "++" (ELit (LString "no type is recorded for `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` at line ")))) (arm (PCon "None") () (ELit (LString "no symbol at line "))))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EVar "lead") (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EVar "names")))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "TypeAt"))))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EMethodRef "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "TypeIs") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies")))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig false "runExplainTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runExplainTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args"))) (EApp (EVar "not") (EApp (EVar "saysWhere") (EVar "args")))) (EMatch (EApp (EApp (EApp (EApp (EVar "explainReply") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EMatch (EApp (EApp (EApp (EApp (EVar "typeAt") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "TypeRefused" (PVar "reply")) () (EVar "reply")) (arm (PVar "found") () (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EApp (EApp (EVar "explainReply") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args"))) (DoLet false false (PVar "dispatch") (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) ((GBool (EApp (EVar "saysDispatch") (EVar "doc")))) (EApp (EVar "Some") (ETuple (EVar "text") (EVar "doc")))) (arm PWild () (EVar "None")))) (DoLet false false (PTuple (PVar "errors") (PVar "refusals")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EApp (EVar "countIn") (ELit (LString "errorCount"))) (EVar "doc")) (EApp (EApp (EVar "countIn") (ELit (LString "targetRefusals"))) (EVar "doc")))) (arm (PCon "Err" PWild) () (ETuple (ELit (LInt 0)) (ELit (LInt 0)))))) (DoLet false false (PTuple (PVar "ownErrors") (PVar "firstErrors")) (EMatch (EVar "explained") (arm (PCon "Ok" (PTuple PWild (PVar "doc"))) () (ETuple (EApp (EVar "placeNotes") (EVar "doc")) (EApp (EApp (EMethodRef "map") (EVar "errorAtLine")) (EApp (EApp (EVar "itemsIn") (ELit (LString "firstErrors"))) (EVar "doc"))))) (arm (PCon "Err" PWild) () (ETuple (EListLit) (EListLit))))) (DoExpr (EMatch (ETuple (EVar "found") (EVar "dispatch")) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors")))))) (ELit (LString ", so `medaka check` refuses it, and a type given here is not one of a program that checks: an error can change a type anywhere. medaka_check lists the errors.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "ty") (EBinOp "::" (EVar "note") (EVar "ownErrors"))))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "note") (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the project's target profile refuses this program, so `medaka check` exits 1 on it with ")) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "refusals") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "refusals")))) (ELit (LString " errors")))))) (ELit (LString " that medaka_check lists. The type is as the check decided it.")))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "note"))) (ELit (LString "")))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "ty"))) (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "TypeIs" (PVar "ty")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PTuple (PCon "NoNameThere" PWild) (PCon "Some" (PTuple (PVar "text") (PVar "doc")))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "dispatch")) (EVar "doc"))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "errors") (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "count") (EIf (EBinOp "==" (EVar "errors") (ELit (LInt 1))) (ELit (LString "1 error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "errors")))) (ELit (LString " errors"))))) (DoLet false false (PVar "note") (EMatch (EVar "firstErrors") (arm (PList) () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ", which medaka_check lists.")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "Note: the program has ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ", which medaka_check lists. A name has no type where an error stopped the analysis. The first:")))))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "why") (EBinOp "::" (EVar "note") (EVar "firstErrors"))))))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) ((GBool (EBinOp ">" (EVar "refusals") (ELit (LInt 0))))) (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "\nNote: the project's target profile refuses this program, as medaka_check says.")))))) (arm (PTuple (PCon "NoNameThere" (PVar "why")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "why")))) (arm (PTuple (PCon "TypeRefused" (PVar "reply")) PWild) () (EVar "reply")))))))))
(DTypeSig false "errorHereLine" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "errorHereLine" ((PVar "d")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "message"))) (EVar "d")) (arm (PCon "Some" (PCon "JString" (PVar "message"))) () (EBinOp "++" (EBinOp "++" (ELit (LString "error here: ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (arm PWild () (ELit (LString "error here")))))
(DTypeSig false "notesOf" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "notesOf" ((PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "key")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "doc"))) (EVar "asArray"))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "errorHereLine")) (EApp (EVar "listed") (ELit (LString "diagnostics")))) (EApp (EApp (EDictApp "flatMap") (EVar "refusedLines")) (EApp (EVar "listed") (ELit (LString "refusedDeclarations"))))))))
(DTypeSig false "placeNotes" (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "placeNotes" ((PVar "doc")) (EMatch (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))) (arm (PList) () (EApp (EVar "notesOf") (EVar "doc"))) (arm (PVar "places") () (EBlock (DoLet false false (PVar "noted") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EMatch (ETuple (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "col"))) (EVar "place"))) (EVar "asInt")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "Some" (PVar "result"))) () (EMatch (EApp (EVar "notesOf") (EVar "result")) (arm (PList) () (EVar "None")) (arm (PVar "notes") () (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "notes")) (EVar "col")))))) (arm PWild () (EVar "None"))))) (EVar "places"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "cols") (PVar "notes"))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "At col ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "cols"))))) (ELit (LString ":"))) (EVar "notes")))) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "sameNotes") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "noted"))))))))))
(DTypeSig false "sameNotes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "sameNotes" ((PList)) (EListLit))
(DFunDef false "sameNotes" ((PCons (PTuple (PVar "notes") (PVar "col")) (PVar "rest"))) (EMatch (EApp (EVar "sameNotes") (EVar "rest")) (arm (PCons (PTuple (PVar "cols") (PVar "same")) (PVar "more")) ((GBool (EBinOp "==" (EVar "same") (EVar "notes")))) (EBinOp "::" (ETuple (EBinOp "::" (EVar "col") (EVar "cols")) (EVar "same")) (EVar "more"))) (arm (PVar "others") () (EBinOp "::" (ETuple (EListLit (EVar "col")) (EVar "notes")) (EVar "others")))))
(DData Private "TypeAt" () ((variant "TypeIs" (ConPos (TyCon "String"))) (variant "NoNameThere" (ConPos (TyCon "String"))) (variant "TypeRefused" (ConPos (TyCon "ToolReply")))) ())
(DTypeSig false "countIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Int"))))
(DFunDef false "countIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "counted") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asInt")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "counted") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "counted")))) (EVar "places"))))))))
(DTypeSig false "itemsIn" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "itemsIn" ((PVar "key") (PVar "doc")) (EBlock (DoLet false true (PVar "listed") (ELam ((PVar "d")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (EVar "key")) (EVar "d"))) (EVar "asArray")))) (DoLet false false (PVar "places") (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray")))) (DoExpr (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "listed") (EVar "doc"))) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "place")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))) (EVar "listed")))) (EVar "places"))))))))
(DTypeSig false "saysDispatch" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "saysDispatch" ((PVar "doc")) (EBlock (DoLet false true (PVar "dispatches") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "get") (ELit (LString "answer"))) (EVar "d")) (EApp (EVar "Some") (EApp (EVar "JString") (ELit (LString "dispatches"))))))) (DoExpr (EBinOp "||" (EApp (EVar "dispatches") (EVar "doc")) (EApp (EApp (EDictApp "any") (ELam ((PVar "place")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "dispatches")) (EApp (EApp (EVar "get") (ELit (LString "result"))) (EVar "place"))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "matches"))) (EVar "doc"))) (EVar "asArray"))))))))
(DTypeSig false "reasonName" (TyFun (TyCon "InvalidReason") (TyCon "String")))
(DFunDef false "reasonName" ((PCon "InvalidDeclaration")) (ELit (LString "invalidDeclaration")))
(DFunDef false "reasonName" ((PCon "TerminalLexError")) (ELit (LString "terminalLexError")))
(DFunDef false "reasonName" ((PCon "UnclosedDelimiter")) (ELit (LString "unclosedDelimiter")))
(DFunDef false "reasonName" ((PCon "MismatchedDelimiter")) (ELit (LString "mismatchedDelimiter")))
(DFunDef false "reasonName" ((PCon "UntrustedBoundary")) (ELit (LString "untrustedBoundary")))
(DFunDef false "reasonName" ((PCon "RecoveryBudget")) (ELit (LString "recoveryBudget")))
(DTypeSig false "stopName" (TyFun (TyCon "RecoveryStop") (TyCon "String")))
(DFunDef false "stopName" ((PCon "ReachedEnd")) (ELit (LString "reachedEnd")))
(DFunDef false "stopName" ((PCon "StoppedLexically")) (ELit (LString "stoppedLexically")))
(DFunDef false "stopName" ((PCon "StoppedDelimiter")) (ELit (LString "stoppedDelimiter")))
(DFunDef false "stopName" ((PCon "StoppedBoundary")) (ELit (LString "stoppedBoundary")))
(DFunDef false "stopName" ((PCon "ExhaustedBudget")) (ELit (LString "exhaustedBudget")))
(DTypeSig false "regionPosition" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "regionPosition" ((PVar "index") (PVar "off")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "off")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EApp (EVar "jPosition") (EVar "line")) (EVar "col"))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig false "symbolsResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SourceRevision") (TyFun (TyCon "PreparedSyntax") (TyCon "ToolReply"))))))
(DFunDef false "symbolsResult" ((PVar "path") (PVar "src") (PVar "revision") (PVar "syntax")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "snapshotSyntaxResult") (EVar "syntax"))) (DoLet false false (PTuple (PVar "completeness") (PVar "stop")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "result")) (arm (PCon "Complete") () (ETuple (ELit (LString "complete")) (EVar "JNull"))) (arm (PCon "Partial" (PVar "why")) () (ETuple (ELit (LString "partial")) (EApp (EVar "JString") (EApp (EVar "stopName") (EVar "why"))))))) (DoLet false false (PTuple (PVar "regions") (PVar "diagnostics")) (EMatch (EApp (EVar "snapshotSyntaxSnapshot") (EVar "syntax")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EVar "sourceEndUtf16Position") (EVar "src"))) (DoExpr (ETuple (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "end")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (ELit (LString "recoveryBudget"))))))) (EListLit))))) (arm (PCon "Some" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) () (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "region")) (EMatch (EApp (EVar "invalidExtent") (EVar "region")) (arm (PCon "SourceExtent" (PVar "start") (PVar "end")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EApp (EVar "regionPosition") (EMethodRef "index")) (EVar "start"))) (ETuple (ELit (LString "end")) (EApp (EApp (EVar "regionPosition") (EMethodRef "index")) (EVar "end"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EVar "reasonName") (EApp (EVar "invalidReason") (EVar "region"))))))))))) (EApp (EVar "invalidRegions") (EVar "result"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EVar "JNull")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EVar "d"))))) (EApp (EVar "recoveredDiagnostics") (EVar "result"))))))) (DoLet false false (PVar "parse") (EListLit (ETuple (ELit (LString "origin")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uriOfPath") (EVar "path")))) (ETuple (ELit (LString "version")) (EVar "JNull")) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "completeness")) (EApp (EVar "JString") (EVar "completeness"))) (ETuple (ELit (LString "stop")) (EVar "stop")) (ETuple (ELit (LString "invalidRegions")) (EApp (EVar "jArray") (EVar "regions"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics"))))) (DoExpr (EMatch (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "syntax")) (arm (PCon "Err" PWild) () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: snapshot mismatch")))) (arm (PCon "Ok" (PVar "symbols")) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Outline") (EVar "symbols")) (EVar "parse"))))))))
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "stdlibDir") (PVar "args")) (EIf (EApp (EVar "asksForSearch") (EVar "args")) (EBlock (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "session")) (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "navigated") (EVar "SearchAnswer")) (EApp (EApp (EApp (EVar "searchReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args"))))) (EApp (EApp (EVar "outlineFile") (EVar "state")) (EVar "args"))))
(DTypeSig false "outlineFile" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "outlineFile" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_find"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
(DTypeSig false "fieldBoolOr" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "fieldBoolOr" ((PVar "key") (PVar "dflt") (PVar "j")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "dflt"))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EMethodRef "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ", col "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "does not parse (")) (EApp (EVar "$core.display") (EVar "loc"))) (ELit (LString "): "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DData Private "Formatting" () ((variant "Reformatted" (ConPos (TyCon "Int"))) (variant "Formatted" (ConPos)) (variant "Unparsed" (ConPos (TyCon "String"))) (variant "Unformattable" (ConPos (TyCon "String")))) ())
(DTypeSig false "formatFile" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Formatting")))))
(DFunDef false "formatFile" ((PVar "check") (PVar "path")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be read: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "src")) () (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Unparsed") (EVar "why"))) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "==" (EVar "formatted") (EVar "src")))) (EVar "Formatted")) (arm (PCon "Ok" (PVar "formatted")) () (EBlock (DoLet false false (PVar "runs") (EApp (EMethodRef "length") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "formatted")))) (DoExpr (EIf (EVar "check") (EApp (EVar "Reformatted") (EVar "runs")) (EMatch (ETuple (EApp (EVar "pinnedRefusal") (EVar "path")) (EApp (EVar "formattedParseFault") (EVar "formatted"))) (arm (PTuple (PCon "Some" (PVar "refusal")) PWild) () (EApp (EVar "Unformattable") (EApp (EApp (EVar "optionOr") (EVar "refusal")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " ")))) (EVar "refusal"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "fault"))) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "was not rewritten: the formatted text does not parse (")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString "). This is a fault in the formatter, and the file is unchanged"))))) (arm (PTuple (PCon "None") (PCon "None")) () (EMatch (EApp (EApp (EApp (EVar "rewriteSource") (EVar "path")) (EVar "src")) (EVar "formatted")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Unformattable") (EBinOp "++" (EBinOp "++" (ELit (LString "cannot be written: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Reformatted") (EVar "runs"))))))))))))))
(DTypeSig false "formattingJson" (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyCon "Json")))
(DFunDef false "formattingJson" ((PTuple (PVar "path") (PVar "outcome"))) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EVar "runs"))))) (arm (PCon "Formatted") () (EListLit (ETuple (ELit (LString "changed")) (EApp (EVar "JBool") (EVar "False"))))) (arm (PCon "Unparsed" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why"))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (ETuple (ELit (LString "failed")) (EApp (EVar "JString") (EVar "why")))))))))
(DTypeSig false "formattingLine" (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Formatting")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "formattingLine" ((PVar "check") (PTuple (PVar "path") (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Reformatted" (PVar "runs")) () (EBlock (DoLet false false (PVar "said") (EIf (EVar "check") (EBinOp "++" (EBinOp "++" (ELit (LString "not formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " would change"))) (EBinOp "++" (EBinOp "++" (ELit (LString "formatted, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "runs")) (ELit (LString "place"))))) (ELit (LString " changed"))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "said"))) (ELit (LString ""))))))) (arm (PCon "Formatted") () (EListLit)) (arm (PCon "Unparsed" PWild) () (EIf (EVar "check") (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not formatted, it does not parse")))))) (arm (PCon "Unformattable" (PVar "why")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": FAILED, it "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "fmtFiles" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "fmtFiles" ((PVar "check") (PVar "paths")) (EBlock (DoLet false false (PVar "outcomes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "path") (EApp (EApp (EVar "formatFile") (EVar "check")) (EVar "path"))))) (EVar "paths"))) (DoLet false true (PVar "isClean") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Formatted") () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "hasFailed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unformattable" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "isUnparsed") (ELam ((PTuple PWild (PVar "outcome"))) (EMatch (EVar "outcome") (arm (PCon "Unparsed" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "unparsed") (EApp (EApp (EDictApp "count") (EVar "isUnparsed")) (EVar "outcomes"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EMethodRef "length") (EVar "outcomes")) (EVar "unparsed"))) (DoLet false false (PVar "clean") (EApp (EApp (EDictApp "count") (EVar "isClean")) (EVar "outcomes"))) (DoLet false false (PVar "failures") (EApp (EApp (EDictApp "count") (EVar "hasFailed")) (EVar "outcomes"))) (DoLet false false (PVar "changed") (EBinOp "-" (EBinOp "-" (EVar "total") (EVar "clean")) (EVar "failures"))) (DoLet false false (PVar "headline") (EIf (EVar "check") (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing was written."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " not formatted. Nothing was written; call again with `fix` to format.")))) (EIf (EBinOp "==" (EBinOp "+" (EVar "changed") (EVar "failures")) (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted already: ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "total")) (ELit (LString "file"))))) (ELit (LString ". Nothing needed writing."))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Formatted and wrote ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "changed")) (ELit (LString "file"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "clean")))) (ELit (LString " formatted already.")))))) (DoLet false false (PVar "failed") (EIf (EBinOp "==" (EVar "failures") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "failures")) (ELit (LString "file"))))) (ELit (LString " FAILED.")))))) (DoExpr (ERecordCreate "ToolReply" ((fa "body" (EApp (EApp (EVar "Worded") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EListLit) (EListLit (EVar "headline"))) (EVar "failed")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "formattingLine") (EVar "check"))) (EVar "outcomes"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EVar "changed") (EVar "failures")) (EVar "unparsed")) (ELit (LInt 0))))) (ETuple (ELit (LString "written")) (EApp (EVar "JBool") (EBinOp "&&" (EApp (EVar "not") (EVar "check")) (EBinOp ">" (EVar "changed") (ELit (LInt 0)))))) (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "formattingJson")) (EVar "outcomes")))))))) (fa "isError" (EBinOp ">" (EVar "failures") (ELit (LInt 0)))) (fa "notices" (EListLit)))))))
(DTypeSig false "pathsArg" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsArg" ((PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args"))) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asArray") (EVar "v"))) (ELam ((PVar "arr")) (EApp (EVar "allJsonStrings") (EApp (EMethodRef "toList") (EVar "arr"))))))))
(DTypeSig false "allJsonStrings" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allJsonStrings" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allJsonStrings" ((PCons (PVar "j") (PVar "rest"))) (EMatch (ETuple (EApp (EVar "asString") (EVar "j")) (EApp (EVar "allJsonStrings") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "s")) (PCon "Some" (PVar "ss"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "s") (EVar "ss")))) (arm PWild () (EVar "None"))))
(DTypeSig false "lintNameListArg" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "lintNameListArg" ((PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (EVar "key")) (EVar "args")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PLit (LString ""))) () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EApp (EVar "splitLintNames") (EVar "s")))))
(DTypeSig true "lintPathsToDiagQuads" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Positions") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "lintPathsToDiagQuads" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "paths")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "lintFileDiagTripleParsed") (EVar "idx")) (EBinOp "++" (EVar "disable") (EApp (EApp (EVar "internalDisabledFor") (EVar "False")) (EVar "f")))) (EVar "only")) (EVar "deny")) (EVar "f")))) (EVar "paths")))
(DTypeSig true "projectMcpFindings" (TyFun (TyCon "StdlibIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Positions") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Finding")))))))))
(DFunDef false "projectMcpFindings" ((PVar "idx") (PVar "disable") (PVar "only") (PVar "deny") (PVar "quads")) (EBlock (DoLet false false (PVar "summaries") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "quadSummaries") (EVar "only")) (EVar "disable"))) (EVar "quads"))) (DoLet false false (PVar "raw") (EApp (EApp (EApp (EVar "dropInactiveInternalProject") (EVar "allProjectRules")) (EVar "False")) (EApp (EApp (EApp (EApp (EVar "runProjectRules") (EVar "only")) (EVar "disable")) (EVar "idx")) (EVar "summaries")))) (DoLet false false (PVar "suppressed") (EApp (EApp (EVar "applySuppressionsMulti") (EApp (EApp (EMethodRef "map") (EVar "quadToSrc")) (EVar "quads"))) (EVar "raw"))) (DoExpr (EApp (EApp (EVar "applyFindingDeny") (EVar "deny")) (EVar "suppressed")))))
(DTypeSig false "runLintTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runLintTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "firstUnreadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "firstUnreadable" ((PList)) (EVar "None"))
(DFunDef false "firstUnreadable" ((PCons (PVar "path") (PVar "rest"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstUnreadable") (EVar "rest")))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "paths"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EApp (EApp (EMethodRef "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "paths"))) (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "triples"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EVar "merged")))))))))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for doctests, property tests and `test` blocks. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "Run one file's doctests, property tests and `test` blocks, as `medaka test <file>` does; `filter` runs those whose name contains it. Each call is a native build unless `engine` is \"eval\".")))
(DTypeSig false "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "The .mdk file."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "\"native\" is the default."))))))) (ETuple (ELit (LString "filter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Run only the doctests, properties and tests whose name holds this text.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "GradedProp") (TyCon "Json"))))
(DFunDef false "propJson" ((PVar "lines") (PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p"))))) (EApp (EApp (EVar "propLineField") (EVar "lines")) (EVar "row"))) (EListLit (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p")))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
(DTypeSig false "issueField" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "issueField" ((PCon "None")) (EListLit))
(DFunDef false "issueField" ((PCon "Some" (PVar "issue"))) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "issue")))))
(DTypeSig false "pinField" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "pinField" ((PCon "None")) (EListLit))
(DFunDef false "pinField" ((PCon "Some" (PVar "detail"))) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "detail")))))
(DTypeSig false "allPropsPass" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))
(DFunDef false "allPropsPass" ((PList)) (EVar "True"))
(DFunDef false "allPropsPass" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "gradedPropPassed") (EVar "p")) (EApp (EVar "allPropsPass") (EVar "rest"))))
(DTypeSig false "countPassProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "countPassProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "countPassProps" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "+" (EIf (EBinOp "&&" (EApp (EVar "propResultPassed") (EApp (EVar "gradedPropRaw") (EVar "p"))) (EApp (EVar "gradedPropPassed") (EVar "p"))) (ELit (LInt 1)) (ELit (LInt 0))) (EApp (EVar "countPassProps") (EVar "rest"))))
(DTypeSig false "countFailProps" (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Int")))
(DFunDef false "countFailProps" ((PList)) (ELit (LInt 0)))
(DFunDef false "countFailProps" ((PCons (PVar "p") (PVar "rest"))) (EBinOp "+" (EIf (EApp (EVar "gradedPropPassed") (EVar "p")) (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "countFailProps") (EVar "rest"))))
(DTypeSig false "primaryDoctestRun" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "RunResult")))
(DFunDef false "primaryDoctestRun" ((PList)) (EApp (EApp (EApp (EApp (EApp (EVar "RunResult") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))
(DFunDef false "primaryDoctestRun" ((PCons (PTuple PWild (PVar "run")) PWild)) (EVar "run"))
(DTypeSig false "testReportOk" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Bool")))
(DFunDef false "testReportOk" ((PCon "Err" PWild)) (EVar "False"))
(DFunDef false "testReportOk" ((PCon "Ok" (PVar "graded"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "allDoctestRunsOk") (EFieldAccess (EVar "graded") "doctests")) (EApp (EVar "allPropsPass") (EFieldAccess (EVar "graded") "props"))) (EBinOp "==" (EApp (EVar "cliCountFailedGradedTests") (EFieldAccess (EVar "graded") "tests")) (ELit (LInt 0)))) (EApp (EVar "noneNotRun") (EFieldAccess (EVar "graded") "notRun"))))
(DTypeSig false "allDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "allDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "allDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "allDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "Ok" PWild)) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Err" (PCon "TestDiagnosticError" (PVar "triples")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EDictApp "flatMap") (EVar "testDiagnosticMessages")) (EVar "triples"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "testDiagnosticFile")) (EVar "triples"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EMethodRef "map") (EVar "messageText")) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "testDiagnosticFile" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "testDiagnosticFile" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig false "testRowJson" (TyFun (TyCon "GradedTest") (TyCon "Json")))
(DFunDef false "testRowJson" ((PVar "row")) (EBlock (DoLet false false (PTuple PWild (PVar "name") (PVar "line") (PVar "raw")) (EApp (EVar "gradedTestRaw") (EVar "row"))) (DoLet false false (PVar "operands") (EMatch (EVar "raw") (arm (PCon "Pass" PWild PWild) () (EListLit)) (arm (PCon "Fail" (PVar "detail") (PVar "expected") (PVar "actual")) () (EBinOp "++" (EListLit (ETuple (ELit (LString "expected")) (EApp (EVar "JString") (EVar "expected"))) (ETuple (ELit (LString "actual")) (EApp (EVar "JString") (EVar "actual")))) (EIf (EBinOp "==" (EVar "detail") (ELit (LString ""))) (EListLit) (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (arm (PCon "Errored" (PVar "detail")) () (EListLit (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EVar "detail"))))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedTestStatus") (EVar "row"))))) (EVar "operands")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "n")) (EListLit (ETuple (ELit (LString "issue")) (EApp (EVar "JInt") (EVar "n")))))) (EApp (EVar "gradedTestIssue") (EVar "row")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "text")) (EListLit (ETuple (ELit (LString "pin")) (EApp (EVar "JString") (EVar "text")))))) (EApp (EVar "gradedTestPinDetail") (EVar "row"))))))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "TestReportError")) (TyCon "GradedReport")) (TyCon "Json")))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "outcome")) (EBlock (DoLet false false (PRec "GradedReport" ((rf "doctests" None) (rf "props" None) (rf "propLines" None) (rf "tests" None) (rf "notRun" None)) false) (EApp (EVar "gradedRows") (EVar "outcome"))) (DoLet false false (PVar "engines") (EIf (EApp (EVar "isOk") (EVar "outcome")) (EApp (EVar "cliDoctestRunEngineNames") (EVar "doctests")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "cliPrimaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "outcome"))) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "propJson") (EVar "propLines"))) (EVar "props")))) (ETuple (ELit (LString "tests")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "testRowJson")) (EVar "tests")))))) (EApp (EVar "cliNotRunField") (EVar "notRun"))) (EListLit (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "countPassProps") (EVar "props"))) (EApp (EVar "cliCountPassedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "doctests"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "doctests")))) (EApp (EVar "countFailProps") (EVar "props"))) (EApp (EVar "cliCountFailedGradedTests") (EVar "tests"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "knownRedCountProps") (EVar "props")) (EApp (EVar "knownRedCountTests") (EVar "tests"))))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EVar "testReportOk") (EVar "outcome")))))))))))))
(DTypeSig false "runTestTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTestTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EApp (EVar "testReply") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testFileReport") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "engines")) (EApp (EApp (EVar "fieldStr") (ELit (LString "filter"))) (EVar "args"))) (EVar "path")) (EVar "tsrc"))))))))))
(DTypeSig false "testReply" (TyFun (TyCon "Json") (TyCon "ToolReply")))
(DFunDef false "testReply" ((PVar "report")) (EApp (EVar "succeeded") (EApp (EVar "TestReport") (EVar "report"))))
(DTypeSig false "testFileReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Json"))))))))))
(DFunDef false "testFileReport" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "engines") (PVar "only") (PVar "path") (PVar "tsrc")) (EBlock (DoLet false false (PVar "outcome") (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "judge") (EApp (EApp (EVar "judgeText") (EVar "stdlibDir")) (EVar "path"))) (DoExpr (EApp (EVar "Err") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "path") (EVar "tsrc") (EApp (EApp (EApp (EApp (EVar "errorsBeside") (EVar "judge")) (EVar "path")) (EVar "tsrc")) (EVar "err"))))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "path"))) (DoLet false false (PVar "moduleId") (EApp (EApp (EVar "singleRootId") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EApp (EApp (EVar "runTestGradedReport") (ERecordCreate "TestOptions" ((fa "engines" (EVar "engines")) (fa "cases" (ELit (LInt 100))) (fa "filter" (EVar "only")) (fa "phases" (EVar "PropsAndTests"))))) (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (ERecordCreate "TestTarget" ((fa "path" (EVar "path")) (fa "source" (EVar "tsrc")) (fa "decls" (EApp (EApp (EApp (EVar "desugarStamped") (EVar "moduleId")) (ELit (LString ""))) (EVar "decls"))) (fa "roots" (EVar "roots")) (fa "moduleId" (EVar "moduleId")))))))))) (DoExpr (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "outcome")))))
(DTypeSig false "handleToolsCall" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))
(DFunDef false "handleToolsCall" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "unknown")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isKnownTool") (EVar "name")) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EVar "listenForEmitters") (ELit LUnit)) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "session") "syntaxState")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Unknown tool: ")) (EVar "name"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EVar "stalenessCheck") (ELit LUnit))) (DoLet false false (PVar "augmented") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "session") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "augmented"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EVar "traceOutcome") (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
(DTypeSig false "isKnownTool" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKnownTool" ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "ToolReply") (TyCon "String")))
(DFunDef false "traceOutcome" ((PVar "reply")) (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "dispatchMsg" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EVar "asArray") (EVar "msg")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "None") () (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "None") () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EVar "unit") (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/cancelled"))) (EApp (EApp (EApp (EVar "recordProtocol") (EVar "trace")) (ELit (LString "cancel_requested"))) (EVar "requestId")) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/initialized"))) (EVar "unit") (EMatch (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "idJson")) () (EIf (EBinOp "==" (EVar "meth") (ELit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "session") "style")) (EApp (EApp (EVar "replyStyle") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_STRUCTURED")))) (ELit (LString "")))) (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "msg"))) (EVar "serverVersion"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EApp (EVar "stalenessCheck") (ELit LUnit))) (EVar "result")) (EVar "result")))))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "ping"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "shutdown"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "stalenessCheck")) (EVar "serverVersion")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Method not found: ")) (EVar "meth"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))))))))))))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "handleLine" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "raw") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EVar "unit") (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logMcp") (EBinOp "++" (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "line"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "stalenessCheck")) (EVar "serverVersion"))))))))
(DTypeSig false "serveLoop" (TyFun (TyCon "TraceContext") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "serveLoop" ((PVar "trace") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "staleCheck") (PVar "serverVer")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EVar "trace") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleLine") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "raw")) (EVar "staleCheck")) (EVar "serverVer"))) (DoLet false false (PCon "McpSyntaxState" PWild PWild PWild (PVar "symbols")) (EUnOp "!" (EFieldAccess (EVar "session") "syntaxState"))) (DoExpr (EApp (EVar "flushStores") (EVar "symbols"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runMcpServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "emptyInputRef")) (EVar "True"))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))))) (DoLet false false (PVar "settings") (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))) (DoLet false false (PVar "trace") (ERecordCreate "TraceContext" ((fa "traceSettings" (EVar "settings")) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "serveLoop") (EVar "trace")) (ERecordCreate "McpSession" ((fa "syntaxState" (EApp (EVar "Ref") (EApp (EVar "emptyMcpSyntaxState") (ELit LUnit)))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "stalenessCheck")) (EVar "serverVersion")))))
