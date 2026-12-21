# META
source_lines=2251
stages=DESUGAR,MARK
# SOURCE
import support.path.{hostText, hostTextAt}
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
}
import string.{stripCR, byteLength}
import driver.source_stamp.{BuildSources(..)}
import tools.mcp_identity.{identityKey, identityRequested, workerIdentity}
import tools.mcp_reply.{
  ReplyBody(..), ReplyStyle(..), ToolReply(..), replyStyle, toolResult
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
  checkJsonFile,
  CheckFiles(..),
  ppCheckJson,
  cjAllToJson,
  cjFileEntry,
  parseErrDiag,
  diagIsError,
  Diag(..),
}
import tools.lsp.{
  typeAtPoint,
  typeAtPointsWithIndex,
  structuralParsed,
  definitionResultParsed,
  definitionResultsParsed,
  referencesResult,
  emptyDocs,
  docsPut,
  mcpDocumentKey,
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
import frontend.desugar.{desugar}
import frontend.parser.{
  Positions,
  parseResult,
  parseWithPositionsOpt,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
}
import frontend.lexer.{tokenizeWithOffsetPairs}
import tools.fmt.{formatSourceChecked}
import support.pinned_paths.{pinnedRefusal}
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
import tools.test_cmd.{runTestGradedReportParts, TestReportError(..)}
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
import regex.{Regex, Match, compileOrPanic, findAll}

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
attachIdentity : Json -> String -> String -> BuildSources -> Json -> <IO> Json
attachIdentity params version stdlibDir sources result =
  if identityRequested params then
    let identity = workerIdentity version stdlibDir sources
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
-- (anthropics/claude-code#32599; #847). Kept short on purpose — paid for in
-- every agent's context window on every session.
mcpTools : List McpTool
mcpTools = [
  McpTool
    "medaka_check"
    "FIRST CHOICE over shelling out to `medaka check` for any type-check/diagnostic query: returns structured JSON using zero-based UTF-16 positions (stable `code`, `range`, `severity`, `help`, and a machine-applicable `fix` where available) — act on it directly instead of parsing CLI text. Provide exactly one of `file` or `source`."
    medakaCheckSchema
    runCheckTool,
  McpTool
    "medaka_type_at"
    "FIRST CHOICE for \"what type is this\" instead of re-deriving it by hand — infer the type/scheme at a position (stateless hover). Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting); returns `<name> : <type>`. A miss names the identifiers actually on that line instead of a bare empty result."
    medakaTypeAtSchema
    runTypeAtTool,
  McpTool
    "medaka_symbols"
    "FIRST CHOICE for a file's outline instead of grepping for `data`/`impl`/`fn` headers — lists top-level declarations with source ranges. Give `file`; parse-only, so it works even on a file with type errors. One entry per multi-clause function, not one-per-clause. Incomplete source returns recoverable declarations; structuredContent reports completeness, invalid regions and diagnostics."
    medakaSymbolsSchema
    runSymbolsTool,
  McpTool
    "medaka_definition"
    "FIRST CHOICE for \"where is X defined\" WITHIN THIS FILE instead of grepping — go-to-definition. Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting). INTRA-FILE ONLY: a name defined elsewhere returns empty — reach for `medaka_references` on a cross-file lookup instead. A miss names the identifiers actually on that line instead of a bare empty result."
    medakaDefinitionSchema
    runDefinitionTool,
  McpTool
    "medaka_references"
    "FIRST CHOICE for \"find every use of X\" instead of grep — resolves by BINDER IDENTITY, not spelling, so it is correct under shadowing, import aliasing, and same-name-in-different-modules, where grep is not. Give `file` plus 0-based `line` and UTF-16 `col`; optional `includeDeclaration` (default true). Project-wide, read-only; never descends into stdlib bodies."
    medakaReferencesSchema
    runReferencesTool,
  McpTool
    "medaka_fmt"
    "FIRST CHOICE for formatting Medaka source instead of shelling out to `medaka fmt`. Provide exactly one of `file` or `source`. NEVER writes to disk — apply the returned text yourself. Pass `check: true` for a clean/dirty verdict only (no full text)."
    medakaFmtSchema
    runFmtTool,
  McpTool
    "medaka_lint"
    "FIRST CHOICE for style-linting Medaka source instead of shelling out to `medaka lint`. Give `paths` (array of file paths); narrow with comma-separated `deny`/`only`/`disable`. Report-only (no autofix) — same diagnostic schema as `medaka_check`."
    medakaLintSchema
    runLintTool,
  McpTool "medaka_test" mcpTestDescription medakaTestSchema runTestTool,
]

-- The `tools/list` descriptor for one tool: { name, description, inputSchema }.
toolDescriptor : McpTool -> Json
toolDescriptor (McpTool name desc schema _) = jObject [
  ("name", JString name),
  ("description", JString desc),
  ("inputSchema", schema),
]

-- Dispatch a tools/call by tool name against `mcpTools`.  `None` ⇒ no such tool
-- (caller emits JSON-RPC -32601).
callTool : Ref McpSyntaxState ->
  String ->
  String ->
  String ->
  String ->
  Json ->
  <IO> Option ToolReply
callTool state runtimeSrc coreSrc stdlibDir name args =
  map
    ((McpTool _ _ _ handler) =>
      if name == "medaka_symbols" then
        runSymbolsCached state args
      else if name == "medaka_definition" then
        runDefinitionCached state args
      else
        handler runtimeSrc coreSrc stdlibDir args)
    (lookupTool name mcpTools)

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

data McpSyntaxState = McpSyntaxState SyntaxCache (List (String, Int)) Int

emptyMcpSyntaxState : McpSyntaxState
emptyMcpSyntaxState =
  McpSyntaxState (emptySyntaxCache defaultSyntaxCacheLimits) [] 0

mcpPrepared : Ref McpSyntaxState ->
  String ->
  String ->
  <IO> (SourceRevision, PreparedSyntax)
mcpPrepared state path src =
  let uri = uriOfPath path
  let (McpSyntaxState cache entries next) = !state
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
          ("description", JString "Path to a .mdk file to check."),
        ],
      ),
      (
        "source",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString "Inline Medaka source to check (no file on disk).",
          ),
        ],
      ),
    ],
  ),
]

succeeded : ReplyBody -> ToolReply
succeeded body = ToolReply { body = body, isError = False, notices = [] }

failed : ReplyBody -> ToolReply
failed body = ToolReply { body = body, isError = True, notices = [] }

-- A finished report whose own verdict sets `isError`.
judged : ReplyBody -> Bool -> ToolReply
judged body isError = ToolReply { body = body, isError = isError, notices = [] }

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
-- the {"files":[...]} document.  isError=true iff any diagnostic is a hard error.
-- Inline `source` is checked WITHOUT touching disk
-- (checkJsonText), its diagnostics carrying the stable synthetic filename
-- "<source>" and its imports resolving over the stdlib alone.  `file` is
-- readFile'd FIRST (#333 — mirrors medaka_symbols/
-- medaka_type_at/medaka_definition) so a nonexistent/unreadable path returns a
-- clean "cannot read file" toolArgError instead of falling into checkJsonFile's
-- import loader, which otherwise misreports it as an unknown-module R-MODULE-LOAD
-- diagnostic (checkJsonFile reads the path itself via readFileSafe, which swallows
-- the error as "" — this guard only validates readability; the content it reads is
-- discarded and checkJsonFile re-reads `path` for the real run, full import
-- resolution).
runCheckTool : String -> String -> String -> Json -> <IO> ToolReply
runCheckTool runtimeSrc coreSrc stdlibDir args = match (
  fieldStr "file" args,
  fieldStr "source" args,
)
  (Some _, Some _) =>
    toolArgError
      "medaka_check: provide exactly one of 'file' or 'source', not both"
  (None, None) =>
    toolArgError
      "medaka_check: missing argument — provide exactly one of 'file' or 'source'"
  (Some path, None) => match readFile path
    Err e => cannotReadFile "medaka_check" path e
    Ok _ =>
      bestEffort
        "an unreadable [target] leaves no profile selected, and the load reports the manifest"
        (carryManifestProfile stdlibDir path)
      let notices = Ref []
      let note = msg => notices := msg :: !notices
      let prelude = shippedInputs stdlibDir runtimeSrc coreSrc
      let files = CheckFiles {
        cfParse = stdlibModuleParser True note prelude,
        cfSeed =
          owned loaded =>
            let (served, notice) = seedCheckedNotice prelude owned loaded
            option () note notice
            served,
        cfHeads = servedHeadsUnlessProfile,
      }
      let (json, hasErr) =
        checkJsonFile files False runtimeSrc coreSrc path stdlibDir
      match !notices
        [] => judged (DiagnosticFiles json) hasErr
        messages =>
          let reason = joinWith "\n" (reverse messages)
          if envOr "MEDAKA_STRICT" "" /= "" then
            toolArgError reason
          else
            ToolReply {
              body = DiagnosticFiles json,
              isError = hasErr,
              notices = [("staleStdlibInterfaces", JString reason)],
            }
  (None, Some src) =>
    -- Inline source belongs to no project, and this server has analyzed other
    -- projects' files before it.
    selectedProfile := None
    let (cj, hasErr) = checkJsonText stdlibDir runtimeSrc coreSrc src
    judged (DiagnosticFiles (ppCheckJson cj)) hasErr

-- ── symbol-name addressing (#849) ───────────────────────────────────────────
-- `medaka_type_at`/`medaka_definition` accept an alternative to a numeric
-- `col`: a `symbol` name to locate on `line`, so a caller that cannot
-- reliably count characters names the identifier instead of computing an
-- offset.  Resolution is a plain scan over the QUERIED LINE'S OWN TEXT,
-- entirely self-contained here — deliberately NOT routed through
-- tools.refindex/tools.lsp (both under an active lock for the #254 rename
-- arc; see #849's own instructions).  The same line scan also powers the
-- miss hint below: on ANY empty result — an off-identifier `col`, or a
-- `symbol` absent from the line — the response names the identifiers that
-- ARE on that line, so a wrong guess is self-correcting instead of the bare
-- empty result #849 reports as indistinguishable from "there's nothing
-- here".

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

-- Every identifier token on `text` (the WIDE class `support.char.isIdentChar`
-- runs — alnum, `_`, `'`), as (name, 0-based column) pairs in left-to-right
-- order.
identTokenRe : Regex
identTokenRe = compileOrPanic "[A-Za-z0-9_']+"

identifiersInLine : String -> List (String, Int)
identifiersInLine text =
  map (identPair (indexSource text)) (findAll identTokenRe text)

identPair : SourceIndex -> Match -> (String, Int)
-- Identifier matches contain no newline; both regex and index use this exact text.
identPair index m = match offsetToUtf16Position index m.start
  Some (_, col) => (m.text, col)
  None => panic "identifier regex returned a non-source boundary"

-- Columns where `symbol` appears as a WHOLE identifier token on `text`
-- (exact match, not substring — "x" does not match "xs").
symbolColsInSource : SourceIndex -> Int -> String -> String -> List Int
symbolColsInSource index line text symbol =
  match sourcePositionToOffset index (line + 1) 0
    None => []
    Some start =>
      symbolColsGo
        (map (identPairAt index start) (findAll identTokenRe text))
        symbol

identPairAt : SourceIndex -> Int -> Match -> (String, Int)
identPairAt index start m = match offsetToUtf16Position index (start + m.start)
  Some (_, col) => (m.text, col)
  None => panic "identifier regex returned a non-source boundary"

symbolColsGo : List (String, Int) -> String -> List Int
symbolColsGo [] _ = []
symbolColsGo ((name, col) :: rest) symbol
  | name == symbol = col :: symbolColsGo rest symbol
  | otherwise = symbolColsGo rest symbol

-- "name (col N), name (col N), …" for a miss-hint message; "(none)" for an
-- identifier-free line.
describeIdentifiers : List (String, Int) -> String
describeIdentifiers [] = "(none)"
describeIdentifiers ids = joinWith ", " (map identColDesc ids)

identColDesc : (String, Int) -> String
identColDesc pair =
  stringConcat [fst pair, " (col ", intToString (snd pair), ")"]

-- ── medaka_type_at tool ───────────────────────────────────────────────────────

-- inputSchema: `file` (path) plus `line`, the 0-based LSP-style line, plus
-- EXACTLY ONE of `col` (0-based column) or `symbol` (a name to locate on
-- that line — #849).  `file`/`line` are required; `col`/`symbol` are each
-- optional in the schema (JSON Schema can't express "exactly one of"), so
-- the handler enforces that.
medakaTypeAtSchema : Json
medakaTypeAtSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "file",
        jObject [
          ("type", JString "string"),
          ("description", JString "Path to the .mdk file to query."),
        ],
      ),
      (
        "line",
        jObject [
          ("type", JString "integer"),
          (
            "description",
            JString "0-based line of the position (LSP-style, first line is 0).",
          ),
        ],
      ),
      (
        "col",
        jObject [
          ("type", JString "integer"),
          (
            "description",
            JString
              "0-based UTF-16 column. Alternative to 'symbol' — provide exactly one.",
          ),
        ],
      ),
      (
        "symbol",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Name to locate on 'line' instead of counting columns — resolved server-side against the line's own text. Alternative to 'col' — provide exactly one.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file", JString "line"]),
]

-- medaka_type_at handler: read `file` from disk and infer the type at `line`
-- plus either `col` (UTF-16) or `symbol` (#849 — resolved to a column by
-- searching the line's own text, so a caller never has to count characters).
-- `symbol` matching MORE than one identifier on the line reports each match
-- rather than silently picking one.  Any miss — off-identifier `col`, or a
-- `symbol` absent from the line — is a CLEAN, ACTIONABLE result
-- (isError=false, never a crash) naming the identifiers actually on that
-- line, so a wrong guess is self-correcting instead of the bare "no symbol"
-- text this used to return with no further recourse.  A missing file or bad
-- arguments ⇒ an isError result (the arguments were malformed, not the
-- call).
runTypeAtTool : String -> String -> String -> Json -> <IO> ToolReply
runTypeAtTool runtimeSrc coreSrc stdlibDir args = match (
  fieldStr "file" args,
  fieldInt "line" args,
)
  (Some path, Some line) => match readFile path
    Err e => cannotReadFile "medaka_type_at" path e
    Ok src => match (fieldInt "col" args, fieldSymbol args)
      (Some _, Some _) =>
        toolArgError
          "medaka_type_at: provide exactly one of 'col' (integer) or 'symbol' (string), not both"
      (None, None) =>
        toolArgError
          "medaka_type_at: missing argument — provide 'col' (integer) or 'symbol' (string)"
      (Some col, None) =>
        typeAtOneCol runtimeSrc coreSrc stdlibDir path src line col
      (None, Some symbol) =>
        let index = indexSource src
        match lineTextAtIndexed index src line
          None =>
            succeeded
              (PlainText
                (stringConcat [
                  "medaka_type_at: line ",
                  intToString line,
                  " does not exist in '",
                  path,
                  "'",
                ]))
          Some lineText => match symbolColsInSource index line lineText symbol
            [] =>
              succeeded
                (PlainText
                  (stringConcat [
                    "no identifier named '",
                    symbol,
                    "' on line ",
                    intToString line,
                    " of '",
                    path,
                    "' — identifiers on this line: ",
                    describeIdentifiers (identifiersInLine lineText),
                  ]))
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
    toolArgError
      "medaka_type_at: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"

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
  <IO> ToolReply
typeAtOneCol runtimeSrc coreSrc stdlibDir path src line col =
  match typeAtPoint runtimeSrc coreSrc stdlibDir path src line col
    Some ty => succeeded (PlainText ty)
    None => succeeded (PlainText (typeAtMissNote src line col))

typeAtMissNote : String -> Int -> Int -> String
typeAtMissNote src line col = match lineTextAt src line
  None => stringConcat [
    "no symbol at line ",
    intToString line,
    " col ",
    intToString col,
  ]
  Some lineText => stringConcat [
    "no symbol at line ",
    intToString line,
    " col ",
    intToString col,
    " — identifiers on this line: ",
    describeIdentifiers (identifiersInLine lineText),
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
  <IO> ToolReply
typeAtManyCols index runtimeSrc coreSrc stdlibDir path src line symbol cols =
  let header = stringConcat
    [
      "'",
      symbol,
      "' is ambiguous on line ",
      intToString line,
      " — ",
      intToString (length cols),
      " matches:",
    ]
  -- Every match is answered from one analysis of the file.
  let answers =
    typeAtPointsWithIndex index runtimeSrc coreSrc stdlibDir path src line cols
  let bodies = zipWith typeAtColLine cols answers
  succeeded (PlainText (joinWith "\n" (header :: bodies)))

typeAtColLine : Int -> Option String -> String
typeAtColLine col (Some ty) = stringConcat ["  col ", intToString col, ": ", ty]
typeAtColLine col None = stringConcat ["  col ", intToString col, ": no symbol"]

-- ── medaka_symbols tool ───────────────────────────────────────────────────────

-- inputSchema: `file` (path), required.
medakaSymbolsSchema : Json
medakaSymbolsSchema = jObject [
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
            JString "Path to the .mdk file to list symbols for.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file"]),
]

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
    Err _ => toolArgError "medaka_symbols: snapshot mismatch"
    Ok symbols => succeeded (Outline symbols parse)

runSymbolsTool : String -> String -> String -> Json -> <IO> ToolReply
runSymbolsTool _runtimeSrc _coreSrc _stdlibDir args =
  runSymbolsCached (Ref emptyMcpSyntaxState) args

runSymbolsCached : Ref McpSyntaxState -> Json -> <IO> ToolReply
runSymbolsCached state args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_symbols: missing or invalid argument — require 'file' (string)"
  Some path => match readFile path
    Err e => cannotReadFile "medaka_symbols" path e
    Ok src =>
      let (revision, prepared) = mcpPrepared state path src
      symbolsResult path src revision prepared

-- ── medaka_definition tool ───────────────────────────────────────────────────

-- inputSchema: `file` (path) plus `line`, the 0-based LSP-style line, plus
-- EXACTLY ONE of `col` (0-based column) or `symbol` (a name to locate on
-- that line — #849).  `file`/`line` are required; `col`/`symbol` are each
-- optional in the schema (JSON Schema can't express "exactly one of"), so
-- the handler enforces that.
-- Same schema as `medakaTypeAtSchema` (#602: an in-file structural duplicate —
-- both tools take the identical file/line + col-or-symbol input contract).
medakaDefinitionSchema : Json
medakaDefinitionSchema = medakaTypeAtSchema

-- Synthesize a `{ position: { line, character } }` params Json — the shape
-- `tools.lsp.definitionResult` expects (it reads position.line/character via
-- positionLine/positionChar, the same accessors the real LSP request handler
-- uses).
positionParams : Int -> Int -> Json
positionParams line col =
  jObject [("position", jObject [("line", JInt line), ("character", JInt col)])]

-- One (line, col) resolved via the existing stateless, INTRA-FILE-ONLY
-- harness (tools.lsp.definitionResult) — a HIT is returned EXACTLY as
-- before, the raw `[{uri,range}]` array, unchanged.  A miss (`definitionResult`
-- answers `JNull` — off any identifier, or a name not defined in THIS file,
-- e.g. an imported name; definition is intra-file only, see #254 for
-- cross-file) is enriched with the identifiers actually on that line (#849)
-- rather than left as a bare `null`, indistinguishable from "there's nothing
-- here".  Applies to BOTH addressing modes — a col-mode miss is exactly the
-- ambiguity #849 reports.
definitionAtCol : String ->
  String ->
  Int ->
  Int ->
  Option (List Decl, Positions) ->
  Json
definitionAtCol path src line col parsed =
  match definitionResultParsed path src (positionParams line col) parsed
    JNull => definitionMissNote line (Some col) src
    hit => hit

-- Shared miss-note shape for medaka_definition: an empty `matches`, a short
-- `note`, and (when the line exists) the identifiers actually on it.
definitionMissNote : Int -> Option Int -> String -> Json
definitionMissNote line maybeCol src =
  let posDesc = match maybeCol
    Some col =>
      stringConcat ["line ", intToString line, " col ", intToString col]
    None => stringConcat ["line ", intToString line]
  match lineTextAt src line
    None => jObject [
      ("matches", jArray []),
      ("note", JString (stringConcat ["no symbol at ", posDesc])),
    ]
    Some lineText => jObject [
      ("matches", jArray []),
      ("note", JString (stringConcat ["no symbol at ", posDesc])),
      (
        "identifiersOnLine",
        jArray (map identPairJson (identifiersInLine lineText)),
      ),
    ]

identPairJson : (String, Int) -> Json
identPairJson pair =
  jObject [("name", JString (fst pair)), ("col", JInt (snd pair))]

-- `symbol` matched more than one identifier on `line` — resolve EACH
-- (#849's "or all matches if ambiguous, returning each") rather than
-- silently picking the first.
definitionManyCols : SourceIndex ->
  String ->
  String ->
  Int ->
  String ->
  List Int ->
  Option (List Decl, Positions) ->
  Json
definitionManyCols index path src line symbol cols parsed = jObject [
  ("ambiguous", JBool True),
  ("symbol", JString symbol),
  (
    "matches",
    jArray
      (zipWith
        definitionOneMatch
        cols
        (definitionResultsParsed index path src line cols parsed)),
  ),
]

definitionOneMatch : Int -> Json -> Json
definitionOneMatch col result = jObject [
  ("col", JInt col),
  ("result", result),
]

-- medaka_definition handler: read `file` from disk and resolve the
-- identifier at `line` plus either `col` (UTF-16) or `symbol` (#849 —
-- resolved to a column by searching the line's own text).  `uri` is passed
-- as the caller's own `file` string, UNCHANGED (no `uriOfPath`/`file://`
-- wrapping) — a relative request path stays relative in the echoed result,
-- so a transcript golden over it is path-stable.  A missing file or bad
-- arguments ⇒ an isError result (the arguments were malformed, not the
-- call); every other outcome (hit, miss, ambiguous, out-of-range line) is a
-- CLEAN, ACTIONABLE result, never a crash.
runDefinitionTool : String -> String -> String -> Json -> <IO> ToolReply
runDefinitionTool _runtimeSrc _coreSrc _stdlibDir args =
  runDefinitionCached (Ref emptyMcpSyntaxState) args

runDefinitionCached : Ref McpSyntaxState -> Json -> <IO> ToolReply
runDefinitionCached state args = match (
  fieldStr "file" args,
  fieldInt "line" args,
)
  (Some path, Some line) => match readFile path
    Err e => cannotReadFile "medaka_definition" path e
    Ok src =>
      let (_, prepared) = mcpPrepared state path src
      let parsed = match snapshotSyntaxSource prepared
        None => parseWithPositionsOpt src
        Some _ => structuralParsed prepared
      match (fieldInt "col" args, fieldSymbol args)
        (Some _, Some _) =>
          toolArgError
            "medaka_definition: provide exactly one of 'col' (integer) or 'symbol' (string), not both"
        (None, None) =>
          toolArgError
            "medaka_definition: missing argument — provide 'col' (integer) or 'symbol' (string)"
        (Some col, None) =>
          succeeded
            (DefinitionAnswer (definitionAtCol path src line col parsed))
        (None, Some symbol) =>
          let index = indexSource src
          match lineTextAtIndexed index src line
            None =>
              succeeded
                (DefinitionAnswer
                  (jObject [
                    ("matches", jArray []),
                    (
                      "note",
                      JString
                        (stringConcat [
                          "line ",
                          intToString line,
                          " does not exist in '",
                          path,
                          "'",
                        ]),
                    ),
                  ]))
            Some lineText => match symbolColsInSource index line lineText symbol
              [] =>
                succeeded
                  (DefinitionAnswer
                    (jObject [
                      ("matches", jArray []),
                      (
                        "note",
                        JString
                          (stringConcat [
                            "no identifier named '",
                            symbol,
                            "' on line ",
                            intToString line,
                            " of '",
                            path,
                            "'",
                          ]),
                      ),
                      (
                        "identifiersOnLine",
                        jArray (map identPairJson (identifiersInLine lineText)),
                      ),
                    ]))
              [col] =>
                succeeded
                  (DefinitionAnswer (definitionAtCol path src line col parsed))
              cols =>
                succeeded
                  (DefinitionAnswer
                    (definitionManyCols index path src line symbol cols parsed))
  _ =>
    toolArgError
      "medaka_definition: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"

-- ── medaka_references tool ───────────────────────────────────────────────────

-- inputSchema: `file` (path) plus `line`/`col`, the 0-based LSP-style
-- position; optional `includeDeclaration` (boolean, default true, F6).
medakaReferencesSchema : Json
medakaReferencesSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "file",
        jObject [
          ("type", JString "string"),
          ("description", JString "Path to the .mdk file to query."),
        ],
      ),
      (
        "line",
        jObject [
          ("type", JString "integer"),
          (
            "description",
            JString "0-based line of the position (LSP-style, first line is 0).",
          ),
        ],
      ),
      (
        "col",
        jObject [
          ("type", JString "integer"),
          (
            "description",
            JString "0-based UTF-16 column of the position (first column is 0).",
          ),
        ],
      ),
      (
        "includeDeclaration",
        jObject [
          ("type", JString "boolean"),
          (
            "description",
            JString
              "Include the symbol's own declaration site in the result. Default true.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file", JString "line", JString "col"]),
]

-- Synthesize a `{ position, context: { includeDeclaration } }` params Json —
-- the shape `tools.lsp.referencesResult` expects (the position line/
-- character plus `includeDeclarationOf`'s `context.includeDeclaration`).
referencesParams : Int -> Int -> Bool -> Json
referencesParams line col includeDecl = jObject [
  ("position", jObject [("line", JInt line), ("character", JInt col)]),
  ("context", jObject [("includeDeclaration", JBool includeDecl)]),
]

-- medaka_references handler: read `file` from disk and resolve the identifier
-- at (line, col) to every use across the WHOLE PROJECT (cross-file, unlike
-- medaka_definition — see #254), via the stateless harness
-- `tools.lsp.referencesResult`. The buffer is seeded into a single-entry
-- `Docs` table under `mcpDocumentKey path` (the key `typeAtPoint` gives the
-- same path), which is also the uri the results are named by, so the exact
-- requested content is used for THIS file; every other project file is read
-- from disk through the loader's own read-then-disk fallback.
-- Read-only, intra-project (F1): a stdlib/prelude symbol's uses within the
-- project are returned, but the index never walks into stdlib bodies, and it
-- never writes anything. Off any identifier, or a click that resolves to
-- nothing indexed, returns an empty `[]` result — never a crash, never a
-- wrong hit.
runReferencesTool : String -> String -> String -> Json -> <IO> ToolReply
runReferencesTool runtimeSrc coreSrc stdlibDir args = match (
  fieldStr "file" args,
  fieldInt "line" args,
  fieldInt "col" args,
)
  (Some path, Some line, Some col) => match readFile path
    Err e => cannotReadFile "medaka_references" path e
    Ok src =>
      let includeDecl = fieldBoolOr "includeDeclaration" True args
      let key = mcpDocumentKey path
      let docs = docsPut key src emptyDocs
      let result =
        referencesResult
          runtimeSrc
          coreSrc
          stdlibDir
          key
          src
          (referencesParams line col includeDecl)
          docs
      succeeded (ReferenceLocations result)
  _ =>
    toolArgError
      "medaka_references: missing or invalid argument — require 'file' (string), 'line' (integer), and 'col' (integer)"

-- ── medaka_fmt tool ───────────────────────────────────────────────────────────

-- inputSchema: exactly one of `file` (path) or `source` (inline text); optional
-- `check` (boolean, default false — see medakaFmtSchema's own "check" doc).
medakaFmtSchema : Json
medakaFmtSchema = jObject [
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
            JString
              "Path to a .mdk file to format. READ ONLY — the file is never written; the formatted text is returned for the caller to apply.",
          ),
        ],
      ),
      (
        "source",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString "Inline Medaka source to format (no file on disk).",
          ),
        ],
      ),
      (
        "check",
        jObject [
          ("type", JString "boolean"),
          (
            "description",
            JString
              "If true, report clean/dirty instead of returning the formatted text (default false).",
          ),
        ],
      ),
    ],
  ),
]

-- Boolean field accessor with a default: absent key or a non-boolean JSON
-- value both fall back to `dflt` (an argument-shape error, not a crash — the
-- caller reports it, same policy as fieldStr/fieldInt).
fieldBoolOr : String -> Bool -> Json -> Bool
fieldBoolOr key dflt j = match get key j
  Some (JBool b) => b
  _ => dflt

-- Format (or format-check) already-resolved source text.  The source is lexed
-- once and `formatSourceChecked` both checks it and formats it, so an
-- unparseable source returns the located parse diagnostic as an explicit isError
-- result (never a silent no-op, and never the panicking `formatSource` path).
fmtResult : Bool -> String -> ToolReply
fmtResult check src = match fmtOutcome src
  Err failure => failure
  Ok formatted => succeeded (if check then
    FormatVerdict (formatted == src)
  else
    PlainText formatted)

-- The formatted text, or the tool error for a source that does not parse.
fmtOutcome : String -> Result ToolReply String
fmtOutcome src = match tokenizeWithOffsetPairs src
  (toks, pairs) => match formatSourceChecked src toks pairs
    Err e =>
      let index = indexSource src
      let offset =
        clampSourcePositionToOffset index (parseErrorLine e) (parseErrorCol e)
      let loc = match offsetToUtf16Position index offset
        Some (line, col) =>
          stringConcat ["line ", intToString line, ", col ", intToString col]
        None => "unknown position"
      Err
        (toolArgError
          (stringConcat [
            "medaka_fmt: source does not parse (",
            loc,
            "): ",
            parseErrorMessage e,
          ]))
    Ok formatted => Ok formatted

-- A byte-pinned file's formatted text is not handed back for the caller to
-- apply: the refusal comes back instead, but only when formatting would change
-- the text.  `check` only reports a verdict, so it is never refused.
fmtFileResult : Bool -> String -> String -> <IO> ToolReply
fmtFileResult check path src = match pinnedRefusal path
  Some refusal if not check => match fmtOutcome src
    Ok formatted if formatted /= src => toolArgError refusal
    _ => fmtResult check src
  _ => fmtResult check src

-- medaka_fmt handler: format `file` XOR `source` and return either the
-- formatted text (default) or a `{"clean": bool}` verdict (`check: true`).
-- NEVER writes to disk: `file` is only ever passed to `readFile`, never opened
-- for writing, and no branch here shells out to `fmt --write` — the tree's
-- worst known source-destroyer (#51: a float literal ≥1e15 round-trips to a
-- form the lexer can't read back). The formatted text is returned for the
-- CALLER to apply, exactly as the issue's guardrail requires.
runFmtTool : String -> String -> String -> Json -> <IO> ToolReply
runFmtTool _runtimeSrc _coreSrc _stdlibDir args =
  let check = fieldBoolOr "check" False args
  match (fieldStr "file" args, fieldStr "source" args)
    (Some _, Some _) =>
      toolArgError
        "medaka_fmt: provide exactly one of 'file' or 'source', not both"
    (None, None) =>
      toolArgError
        "medaka_fmt: missing argument — provide exactly one of 'file' or 'source'"
    (Some path, None) => match readFile path
      Err e => cannotReadFile "medaka_fmt" path e
      Ok src => fmtFileResult check path src
    (None, Some src) => fmtResult check src

-- ── medaka_lint tool ──────────────────────────────────────────────────────────

-- inputSchema: `paths` (array of file path strings, required) plus the
-- lint CLI's rule-name-list flags as comma-separated strings — `deny`/`only`/
-- `disable` (mirrors --deny/--only/--disable). Report-only (#249): no `--fix`
-- equivalent — a suggesting rule must prove its fix compiles (TOOLING.md /
-- #56) and report-only sidesteps that for v1.
medakaLintSchema : Json
medakaLintSchema = jObject [
  ("type", JString "object"),
  (
    "properties",
    jObject [
      (
        "paths",
        jObject [
          ("type", JString "array"),
          ("items", jObject [("type", JString "string")]),
          ("description", JString "Paths to .mdk files to lint."),
        ],
      ),
      (
        "deny",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Comma-separated rule names to promote to error severity (mirrors --deny).",
          ),
        ],
      ),
      (
        "only",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Comma-separated rule names to keep, dropping findings from every other rule (mirrors --only).",
          ),
        ],
      ),
      (
        "disable",
        jObject [
          ("type", JString "string"),
          (
            "description",
            JString
              "Comma-separated rule names to suppress (mirrors --disable).",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "paths"]),
]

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

anyTripleHasErr : List (String, String, List Diag) -> Bool
anyTripleHasErr [] = False
anyTripleHasErr ((_, _, diags) :: rest) =
  anyDiagErr diags || anyTripleHasErr rest

anyDiagErr : List Diag -> Bool
anyDiagErr [] = False
anyDiagErr (d :: rest) = diagIsError d || anyDiagErr rest

-- medaka_lint handler: run the lint pipeline (all rules, inline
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
-- `paths` is exactly the set every cross-file rule runs over. `isError` is
-- true iff any diagnostic is a hard error (severity 1), including parse
-- errors and findings promoted by `deny`.
runLintTool : String -> String -> String -> Json -> <IO> ToolReply
runLintTool _runtimeSrc _coreSrc _stdlibDir args = match pathsArg args
  None =>
    toolArgError
      "medaka_lint: missing or invalid argument — require 'paths' (array of strings)"
  Some paths => match firstUnreadable paths
    Some (path, e) => cannotReadFile "medaka_lint" path e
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
      judged (DiagnosticFiles (cjAllToJson merged)) (anyTripleHasErr merged)

-- ── medaka_test tool ──────────────────────────────────────────────────────────

-- The engine `medaka_test` runs when the caller names none: native, the same
-- default `medaka test` has (`parseTestEngines`, tools/test_cmd.mdk), so an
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
    "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for both doctests and property tests. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead."
  | otherwise =
    "⚠️ RESULTS ARE UNDER THE INTERPRETER (\{engineName EngInterp}), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."

mcpTestDescription : String
mcpTestDescription =
  "FIRST CHOICE for running a file's doctests/property tests instead of `medaka test` via Bash. Give `file`. Runs under the native backend by default, like `medaka test` (one clang build per call); optional `engine` \"eval\" runs the interpreter instead. Bare `test \"…\"` decls are NOT run here."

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
            JString
              "Path to the .mdk file whose doctests (and property tests, if any) to run.",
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
            JString
              "Execution engine for doctests and property tests. Default \"native\" (what `medaka test` defaults to); \"eval\" runs the interpreter.",
          ),
        ],
      ),
    ],
  ),
  ("required", jArray [JString "file"]),
]

exampleJson : (Example, ExResult) -> Json
-- The CLI's `cliExampleJson` (test_cmd.mdk) renders the same fields through
-- the shared `exResultJsonFields`; it keeps the unadjusted `line` and adds an
-- `engine` per row, which this one-engine call omits.
exampleJson (ex, res) =
  jObject
    ([("line", JInt (exampleLine ex - 1)), ("input", JString (exampleInput ex))]
      ++ exResultJsonFields res)

doctestsJson : RunResult -> Json
-- test_cmd.mdk's `cliDoctestsJson` builds the same four counts from the merged
-- per-engine runs; sharing them would add an export to tools/doctest.mdk for
-- two four-line bodies.
doctestsJson run = jObject [
  ("total", JInt (runPassed run + runFailed run + runErrors run)),
  ("passed", JInt (runPassed run)),
  ("failed", JInt (runFailed run)),
  ("errors", JInt (runErrors run)),
  ("examples", jArray (map exampleJson (runDetails run))),
]

propJson : GradedProp -> Json
-- Same fields as test_cmd.mdk's private `cliGradedPropJson`; each module owns
-- its own `--json` envelope, and exporting the CLI's row builder for one
-- ten-line function is not worth the widened surface.
-- lint-disable-next-line rule-duplicate-body
propJson row =
  let p = gradedPropRaw row
  jObject
    ([
        ("engine", JString (propResultEngine p)),
        ("name", JString (propResultName p)),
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
-- ran it — `runTestReport` positionally tags each `RunResult` by the `Engine`
-- that produced it, so this never has to assume which one that was.
primaryDoctestRun : List (Engine, RunResult) -> RunResult
primaryDoctestRun [] = RunResult 0 0 0 0 []
primaryDoctestRun ((_, run) :: _) = run

-- The run OVERALL passed iff the module type-checked (or was exempted, #1443)
-- AND every engine's doctest run and every property passed.  Drives both the
-- `summary.ok` field and the result's `isError` flag.  A `Some` type error
-- means doctests/props never ran (mirrors `runTestReport`'s gate short-
-- circuit), so it alone forces `False` regardless of `runs`/`props` (both are
-- empty in that case anyway).
testReportOk : Option TestReportError ->
  List (Engine, RunResult) ->
  List GradedProp ->
  Bool
testReportOk typeError runs props =
  isNone typeError && allDoctestRunsOk runs && allPropsPass props

allDoctestRunsOk : List (Engine, RunResult) -> Bool
allDoctestRunsOk [] = True
allDoctestRunsOk ((_, run) :: rest) =
  runFailed run == 0 && runErrors run == 0 && allDoctestRunsOk rest

-- The engine name(s) that actually produced `runs` — DERIVED, never a literal
-- "eval": a hardcoded string would lie as soon as the engine is not the
-- interpreter.
doctestRunEngineNames : List (Engine, RunResult) -> List Engine
doctestRunEngineNames [] = []
doctestRunEngineNames ((e, _) :: rest) = e :: doctestRunEngineNames rest

-- `runs` is always a singleton (one `engine` per call), so the
-- top-level "engine" field is that one engine's name — derived from the list
-- that actually ran, never a bare literal.
primaryEngineName : List Engine -> String
primaryEngineName [] = "unknown"
primaryEngineName (e :: _) = engineName e

-- Setup, parse, and typecheck failures expose `typeError`; on rejection,
-- `doctests`/`properties`/`summary` are then the untouched empty defaults
-- (mirrors the CLI's `runTest`, which never reaches `driveAll` on a gate
-- failure either). Diagnostic messages and structured ranges are separate;
-- setup errors retain their original text.
typeErrorField : Option TestReportError -> List (String, Json)
typeErrorField None = []
typeErrorField (Some (TestSetupError errText)) =
  [("typeError", JString errText)]
typeErrorField (Some (TestDiagnosticError triples)) = [
  (
    "typeError",
    JString (joinWith "\n" (flatMap testDiagnosticMessages triples)),
  ),
  ("typeDiagnostics", jArray (map testDiagnosticFile triples)),
]

testDiagnosticMessages : (String, String, List Diag) -> List String
testDiagnosticMessages (_, _, diags) =
  map ((Diag _ _ message _ _ _) => message) (filter diagIsError diags)

testDiagnosticFile : (String, String, List Diag) -> Json
testDiagnosticFile (path, src, diags) = cjFileEntry path src diags

-- F7 (#1680/#1443): a distinct boolean field, present only when True — the
-- human `medaka test` arm announces this on stderr (`typecheckSkipNotice`,
-- tools.test_cmd.mdk); this is the machine-readable equivalent for a caller
-- of medaka_test, which has no stderr channel of its own to read that
-- announcement from.  Kept SEPARATE from the existing `note` field above
-- (the interpreter-engine caveat) rather than folded into it — `note` is a
-- fixed single-purpose string already described in the tool's own
-- description; overloading it with a second, unrelated fact would make both
-- harder for a machine consumer to parse reliably.
typecheckSkippedField : Bool -> List (String, Json)
typecheckSkippedField False = []
typecheckSkippedField True = [("typecheckSkipped", JBool True)]

-- #2339: `runTestTool` always calls `runTestReport` with `includeTestDecls =
-- False` (F3 — a panicking `test "…"` body must not crash the MCP server),
-- so the `test "…"` phase never runs here at all, and unlike
-- `typecheckSkippedField` above there is no live/absent case to distinguish
-- — the field is unconditional, always `true`, for exactly the one call site
-- that ever builds this envelope. It says in the JSON itself what previously
-- only the tool's prose description said, so a caller reading the envelope
-- alone (not the description) is not misled by `ok:true`/`summary` counts
-- that silently cover doctests+props only.
testDeclsSkippedField : List (String, Json)
testDeclsSkippedField = [("testDeclsSkipped", JBool True)]

-- The full structured result body.  `note` reaches only a session answered in
-- `JsonText` style; the summary of a `Structured` one names the engine instead.
-- `engine`/`note` carry the engine
-- caveat INTO the payload (not just the tool description) so a consumer that
-- never read the description is still told what these results cover — and,
-- like the description, both are DERIVED from the engines that actually ran
-- (`doctestRunEngineNames runs`) when the module type-checked, or from the
-- engines that WOULD have run (`requested`) when a type error short-
-- circuited the run before any engine touched it (`runs` is `[]` there, so
-- `doctestRunEngineNames runs` would wrongly read "unknown").
testReportJson : String ->
  List Engine ->
  Option TestReportError ->
  List (Engine, RunResult) ->
  List GradedProp ->
  Bool ->
  Json
testReportJson path requested typeError runs props typecheckSkipped =
  let engines =
    if isNone typeError then doctestRunEngineNames runs else requested
  jObject
    ([
        ("file", JString path),
        ("engine", JString (primaryEngineName engines)),
        ("note", JString (mcpTestCaveat engines)),
      ]
      ++ typeErrorField typeError
      ++ typecheckSkippedField typecheckSkipped
      ++ testDeclsSkippedField
      ++ [
        ("doctests", doctestsJson (primaryDoctestRun runs)),
        ("properties", jArray (map propJson props)),
        (
          "summary",
          jObject [
            (
              "passed",
              JInt (runPassed (primaryDoctestRun runs) + countPassProps props),
            ),
            (
              "failed",
              JInt
                (runFailed (primaryDoctestRun runs)
                  + runErrors (primaryDoctestRun runs)
                  + countFailProps props),
            ),
            ("knownRed", JInt (knownRedCountProps props)),
            ("ok", JBool (testReportOk typeError runs props)),
          ],
        ),
      ])

-- medaka_test handler: read `file`, run its doctests + props through the
-- non-printing structured reporter (tools.test_cmd.runTestReport), and return
-- the per-example/per-property JSON.  isError=true iff the module failed the
-- SAME typecheck gate `medaka test` gates on (#1443) or any example/property
-- failed (mirrors medaka_check's convention: isError flags a bad OUTCOME, with
-- the detail in the structured content).  A missing/unreadable file is an
-- argument error, not a crash.  Which engine(s) ran is reported per `engine`/
-- `note`, DERIVED from the requested `engine` (default native) — see the tool
-- description too.
runTestTool : String -> String -> String -> Json -> <IO> ToolReply
runTestTool runtimeSrc coreSrc stdlibDir args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_test: missing or invalid argument — require 'file' (string)"
  Some path => match mcpTestEnginesArg args
    Err msg => toolArgError msg
    Ok engines => match readFile path
      Err e => cannotReadFile "medaka_test" path e
      Ok tsrc => match parseResult tsrc
        -- #2295 (d): `runTestReport` also returns the `test "…"` phase's
        -- structured results (a 4th tuple element, for `medaka test --json`'s
        -- benefit) and (F7) whether the module was typecheck-exempt (a 5th) —
        -- this tool deliberately ignores the former (medaka_test covers
        -- doctests + props only, per #252/#1443) by passing `includeTestDecls =
        -- False`, which (F3) also means the test-decl phase is never EVALUATED
        -- here, not merely unreported — a panicking `test "…"` decl in the
        -- target file can no longer crash the MCP server on this path.

        Err err =>
          let failure =
            Some (TestDiagnosticError [(path, tsrc, [parseErrDiag path err])])
          failed (TestReport (testReportJson path engines failure [] [] False))
        Ok decls =>
          let (typeError, runs, props, _testResults, typecheckSkipped) =
            runTestGradedReportParts
              engines
              runtimeSrc
              coreSrc
              path
              tsrc
              (desugar decls)
              stdlibDir
              100
              None
              False
          judged
            (TestReport
              (testReportJson
                path
                engines
                typeError
                runs
                props
                typecheckSkipped))
            (not (testReportOk typeError runs props))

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
          finishCall token (traceOutcome name reply) (responseWireSize response)

responseWireSize : Json -> Int
responseWireSize response = byteLength (render response) + 1

isKnownTool : String -> Bool
isKnownTool name = isSome (lookupTool name mcpTools)

-- A program with errors is a check that did its job.
traceOutcome : String -> ToolReply -> String
traceOutcome name reply = match reply.body
  DiagnosticFiles _ if name == "medaka_check" => "success"
  _ => if reply.isError then "tool_error" else "success"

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
              session.style := replyStyle (fieldStr "protocolVersion" params)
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

-- Parse and dispatch one input line.  Blank lines and malformed JSON are logged
-- to stderr and skipped, never crashing the stream.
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
    Err e => logMcp (stringConcat ["parse error (skipped): ", e])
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
      syntaxState = Ref emptyMcpSyntaxState,
      style = Ref JsonText,
    }
    runtimeSrc
    coreSrc
    stdlibDir
    stalenessCheck
    serverVersion
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "byteLength" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ReplyStyle" true) (mem "ToolReply" true) (mem "replyStyle" false) (mem "toolResult" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonText" false) (mem "checkJsonFile" false) (mem "CheckFiles" true) (mem "ppCheckJson" false) (mem "cjAllToJson" false) (mem "cjFileEntry" false) (mem "parseErrDiag" false) (mem "diagIsError" false) (mem "Diag" true))))
(DUse false (UseGroup ("tools" "lsp") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false) (mem "structuralParsed" false) (mem "definitionResultParsed" false) (mem "definitionResultsParsed" false) (mem "referencesResult" false) (mem "emptyDocs" false) (mem "docsPut" false) (mem "mcpDocumentKey" false) (mem "uriOfPath" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "unit" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "dropInactiveInternalProject" false) (mem "internalDisabledFor" false) (mem "quadSummaries" false) (mem "quadToSrc" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false) (mem "parseWithPositionsOpt" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "allProjectRules" false) (mem "lintFileDiagTripleParsed" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false) (mem "applySuppressionsMulti" false) (mem "applyFindingDeny" false) (mem "splitLintNames" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "StdlibIndex" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReportParts" false) (mem "TestReportError" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false) (mem "take" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "Match" false) (mem "compileOrPanic" false) (mem "findAll" false))))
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
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "identity") (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConPos (TyCon "String") (TyCon "String") (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_check"))) (ELit (LString "FIRST CHOICE over shelling out to `medaka check` for any type-check/diagnostic query: returns structured JSON using zero-based UTF-16 positions (stable `code`, `range`, `severity`, `help`, and a machine-applicable `fix` where available) — act on it directly instead of parsing CLI text. Provide exactly one of `file` or `source`."))) (EVar "medakaCheckSchema")) (EVar "runCheckTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_type_at"))) (ELit (LString "FIRST CHOICE for \"what type is this\" instead of re-deriving it by hand — infer the type/scheme at a position (stateless hover). Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting); returns `<name> : <type>`. A miss names the identifiers actually on that line instead of a bare empty result."))) (EVar "medakaTypeAtSchema")) (EVar "runTypeAtTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_symbols"))) (ELit (LString "FIRST CHOICE for a file's outline instead of grepping for `data`/`impl`/`fn` headers — lists top-level declarations with source ranges. Give `file`; parse-only, so it works even on a file with type errors. One entry per multi-clause function, not one-per-clause. Incomplete source returns recoverable declarations; structuredContent reports completeness, invalid regions and diagnostics."))) (EVar "medakaSymbolsSchema")) (EVar "runSymbolsTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_definition"))) (ELit (LString "FIRST CHOICE for \"where is X defined\" WITHIN THIS FILE instead of grepping — go-to-definition. Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting). INTRA-FILE ONLY: a name defined elsewhere returns empty — reach for `medaka_references` on a cross-file lookup instead. A miss names the identifiers actually on that line instead of a bare empty result."))) (EVar "medakaDefinitionSchema")) (EVar "runDefinitionTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_references"))) (ELit (LString "FIRST CHOICE for \"find every use of X\" instead of grep — resolves by BINDER IDENTITY, not spelling, so it is correct under shadowing, import aliasing, and same-name-in-different-modules, where grep is not. Give `file` plus 0-based `line` and UTF-16 `col`; optional `includeDeclaration` (default true). Project-wide, read-only; never descends into stdlib bodies."))) (EVar "medakaReferencesSchema")) (EVar "runReferencesTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_fmt"))) (ELit (LString "FIRST CHOICE for formatting Medaka source instead of shelling out to `medaka fmt`. Provide exactly one of `file` or `source`. NEVER writes to disk — apply the returned text yourself. Pass `check: true` for a clean/dirty verdict only (no full text)."))) (EVar "medakaFmtSchema")) (EVar "runFmtTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_lint"))) (ELit (LString "FIRST CHOICE for style-linting Medaka source instead of shelling out to `medaka lint`. Give `paths` (array of file paths); narrow with comma-separated `deny`/`only`/`disable`. Report-only (no autofix) — same diagnostic schema as `medaka_check`."))) (EVar "medakaLintSchema")) (EVar "runLintTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_test"))) (EVar "mcpTestDescription")) (EVar "medakaTestSchema")) (EVar "runTestTool"))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PCon "McpTool" (PVar "name") (PVar "desc") (PVar "schema") PWild)) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "desc"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema")))))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "name") (PVar "args")) (EApp (EApp (EVar "map") (ELam ((PCon "McpTool" PWild PWild PWild (PVar "handler"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_symbols"))) (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_definition"))) (EApp (EApp (EVar "runDefinitionCached") (EVar "state")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "handler") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")))))) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "McpTool")) (TyApp (TyCon "Option") (TyCon "McpTool")))))
(DFunDef false "lookupTool" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTool" ((PVar "name") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "McpTool" (PVar "n") PWild PWild PWild) () (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "t")) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "ts"))))))
(DData Private "McpSession" () ((variant "McpSession" (ConNamed (field "syntaxState" (TyApp (TyCon "Ref") (TyCon "McpSyntaxState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DData Private "McpSyntaxState" () ((variant "McpSyntaxState" (ConPos (TyCon "SyntaxCache") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int")))) ())
(DTypeSig false "emptyMcpSyntaxState" (TyCon "McpSyntaxState"))
(DFunDef false "emptyMcpSyntaxState" () (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (EListLit)) (ELit (LInt 0))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PCon "McpSyntaxState" (PVar "cache") (PVar "entries") (PVar "next")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "entries"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EVar "cache"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "next")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "entries2") (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EVar "cache"))) (EVar "entries2")) (EBinOp "+" (EVar "next") (ELit (LInt 1)))))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
(DTypeSig false "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to a .mdk file to check."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Inline Medaka source to check (no file on disk).")))))))))))))
(DTypeSig false "succeeded" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "succeeded" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "False")) (fa "notices" (EListLit)))))
(DTypeSig false "failed" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "failed" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "judged" (TyFun (TyCon "ReplyBody") (TyFun (TyCon "Bool") (TyCon "ToolReply"))))
(DFunDef false "judged" ((PVar "body") (PVar "isError")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "isError")) (fa "notices" (EListLit)))))
(DTypeSig false "toolArgError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "toolArgError" ((PVar "msg")) (EApp (EVar "failed") (EApp (EVar "PlainText") (EVar "msg"))))
(DTypeSig false "cannotReadFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ToolReply")))))
(DFunDef false "cannotReadFile" ((PVar "tool") (PVar "path") (PVar "e")) (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (EVar "tool") (ELit (LString ": cannot read file '")) (EVar "path") (ELit (LString "': ")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))
(DTypeSig false "runCheckTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runCheckTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide exactly one of 'file' or 'source', not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing argument — provide exactly one of 'file' or 'source'")))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFile") (EVar "files")) (EVar "False")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir"))) (DoExpr (EMatch (EUnOp "!" (EVar "notices")) (arm (PList) () (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EVar "json"))) (EVar "hasErr"))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "reverse") (EVar "messages")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "toolArgError") (EVar "reason")) (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EVar "json"))) (fa "isError" (EVar "hasErr")) (fa "notices" (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "checkJsonText") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj")))) (EVar "hasErr")))))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EVar "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "identTokenRe" (TyCon "Regex"))
(DFunDef false "identTokenRe" () (EApp (EVar "compileOrPanic") (ELit (LString "[A-Za-z0-9_']+"))))
(DTypeSig false "identifiersInLine" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "identifiersInLine" ((PVar "text")) (EApp (EApp (EVar "map") (EApp (EVar "identPair") (EApp (EVar "indexSource") (EVar "text")))) (EApp (EApp (EVar "findAll") (EVar "identTokenRe")) (EVar "text"))))
(DTypeSig false "identPair" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Match") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "identPair" ((PVar "index") (PVar "m")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EFieldAccess (EVar "m") "start")) (arm (PCon "Some" (PTuple PWild (PVar "col"))) () (ETuple (EFieldAccess (EVar "m") "text") (EVar "col"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "identifier regex returned a non-source boundary"))))))
(DTypeSig false "symbolColsInSource" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "symbolColsInSource" ((PVar "index") (PVar "line") (PVar "text") (PVar "symbol")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "start")) () (EApp (EApp (EVar "symbolColsGo") (EApp (EApp (EVar "map") (EApp (EApp (EVar "identPairAt") (EVar "index")) (EVar "start"))) (EApp (EApp (EVar "findAll") (EVar "identTokenRe")) (EVar "text")))) (EVar "symbol")))))
(DTypeSig false "identPairAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Match") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "identPairAt" ((PVar "index") (PVar "start") (PVar "m")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EBinOp "+" (EVar "start") (EFieldAccess (EVar "m") "start"))) (arm (PCon "Some" (PTuple PWild (PVar "col"))) () (ETuple (EFieldAccess (EVar "m") "text") (EVar "col"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "identifier regex returned a non-source boundary"))))))
(DTypeSig false "symbolColsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "symbolColsGo" ((PList) PWild) (EListLit))
(DFunDef false "symbolColsGo" ((PCons (PTuple (PVar "name") (PVar "col")) (PVar "rest")) (PVar "symbol")) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EBinOp "::" (EVar "col") (EApp (EApp (EVar "symbolColsGo") (EVar "rest")) (EVar "symbol"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "symbolColsGo") (EVar "rest")) (EVar "symbol")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "medakaTypeAtSchema" (TyCon "Json"))
(DFunDef false "medakaTypeAtSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to query."))))))) (ETuple (ELit (LString "line")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based line of the position (LSP-style, first line is 0)."))))))) (ETuple (ELit (LString "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based UTF-16 column. Alternative to 'symbol' — provide exactly one."))))))) (ETuple (ELit (LString "symbol")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Name to locate on 'line' instead of counting columns — resolved server-side against the line's own text. Alternative to 'col' — provide exactly one.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file"))) (EApp (EVar "JString") (ELit (LString "line")))))))))
(DTypeSig false "runTypeAtTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTypeAtTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_type_at"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: provide exactly one of 'col' (integer) or 'symbol' (string), not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: missing argument — provide 'col' (integer) or 'symbol' (string)")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EVar "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_type_at: line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'"))))))) (arm (PCon "Some" (PVar "lineText")) () (EMatch (EApp (EApp (EApp (EApp (EVar "symbolColsInSource") (EVar "index")) (EVar "line")) (EVar "lineText")) (EVar "symbol")) (arm (PList) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EVar "identifiersInLine") (EVar "lineText")))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EVar "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "ToolReply"))))))))))
(DFunDef false "typeAtOneCol" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col")))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" (PVar "lineText")) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EVar "identifiersInLine") (EVar "lineText"))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "ToolReply"))))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EVar "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EVar "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies"))))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig false "medakaSymbolsSchema" (TyCon "Json"))
(DFunDef false "medakaSymbolsSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to list symbols for.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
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
(DFunDef false "symbolsResult" ((PVar "path") (PVar "src") (PVar "revision") (PVar "syntax")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "snapshotSyntaxResult") (EVar "syntax"))) (DoLet false false (PTuple (PVar "completeness") (PVar "stop")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "result")) (arm (PCon "Complete") () (ETuple (ELit (LString "complete")) (EVar "JNull"))) (arm (PCon "Partial" (PVar "why")) () (ETuple (ELit (LString "partial")) (EApp (EVar "JString") (EApp (EVar "stopName") (EVar "why"))))))) (DoLet false false (PTuple (PVar "regions") (PVar "diagnostics")) (EMatch (EApp (EVar "snapshotSyntaxSnapshot") (EVar "syntax")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EVar "sourceEndUtf16Position") (EVar "src"))) (DoExpr (ETuple (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "end")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (ELit (LString "recoveryBudget"))))))) (EListLit))))) (arm (PCon "Some" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) () (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "region")) (EMatch (EApp (EVar "invalidExtent") (EVar "region")) (arm (PCon "SourceExtent" (PVar "start") (PVar "end")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EApp (EVar "regionPosition") (EVar "index")) (EVar "start"))) (ETuple (ELit (LString "end")) (EApp (EApp (EVar "regionPosition") (EVar "index")) (EVar "end"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EVar "reasonName") (EApp (EVar "invalidReason") (EVar "region"))))))))))) (EApp (EVar "invalidRegions") (EVar "result"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EVar "JNull")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EVar "d"))))) (EApp (EVar "recoveredDiagnostics") (EVar "result"))))))) (DoLet false false (PVar "parse") (EListLit (ETuple (ELit (LString "origin")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uriOfPath") (EVar "path")))) (ETuple (ELit (LString "version")) (EVar "JNull")) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "completeness")) (EApp (EVar "JString") (EVar "completeness"))) (ETuple (ELit (LString "stop")) (EVar "stop")) (ETuple (ELit (LString "invalidRegions")) (EApp (EVar "jArray") (EVar "regions"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics"))))) (DoExpr (EMatch (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "syntax")) (arm (PCon "Err" PWild) () (EApp (EVar "toolArgError") (ELit (LString "medaka_symbols: snapshot mismatch")))) (arm (PCon "Ok" (PVar "symbols")) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Outline") (EVar "symbols")) (EVar "parse"))))))))
(DTypeSig false "runSymbolsTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runSymbolsTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EApp (EApp (EVar "runSymbolsCached") (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (EVar "args")))
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_symbols: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_symbols"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
(DTypeSig false "medakaDefinitionSchema" (TyCon "Json"))
(DFunDef false "medakaDefinitionSchema" () (EVar "medakaTypeAtSchema"))
(DTypeSig false "positionParams" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "positionParams" ((PVar "line") (PVar "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))))))
(DTypeSig false "definitionAtCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json")))))))
(DFunDef false "definitionAtCol" ((PVar "path") (PVar "src") (PVar "line") (PVar "col") (PVar "parsed")) (EMatch (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "path")) (EVar "src")) (EApp (EApp (EVar "positionParams") (EVar "line")) (EVar "col"))) (EVar "parsed")) (arm (PCon "JNull") () (EApp (EApp (EApp (EVar "definitionMissNote") (EVar "line")) (EApp (EVar "Some") (EVar "col"))) (EVar "src"))) (arm (PVar "hit") () (EVar "hit"))))
(DTypeSig false "definitionMissNote" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "definitionMissNote" ((PVar "line") (PVar "maybeCol") (PVar "src")) (EBlock (DoLet false false (PVar "posDesc") (EMatch (EVar "maybeCol") (arm (PCon "Some" (PVar "col")) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line"))))))) (DoExpr (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at ")) (EVar "posDesc")))))))) (arm (PCon "Some" (PVar "lineText")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at ")) (EVar "posDesc"))))) (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "identPairJson")) (EApp (EVar "identifiersInLine") (EVar "lineText"))))))))))))
(DTypeSig false "identPairJson" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "identPairJson" ((PVar "pair")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "fst") (EVar "pair")))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EApp (EVar "snd") (EVar "pair")))))))
(DTypeSig false "definitionManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json")))))))))
(DFunDef false "definitionManyCols" ((PVar "index") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols") (PVar "parsed")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "symbol"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "zipWith") (EVar "definitionOneMatch")) (EVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "definitionResultsParsed") (EVar "index")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols")) (EVar "parsed"))))))))
(DTypeSig false "definitionOneMatch" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "definitionOneMatch" ((PVar "col") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig false "runDefinitionTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runDefinitionTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EApp (EApp (EVar "runDefinitionCached") (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (EVar "args")))
(DTypeSig false "runDefinitionCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runDefinitionCached" ((PVar "state") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_definition"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple PWild (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoLet false false (PVar "parsed") (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: provide exactly one of 'col' (integer) or 'symbol' (string), not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: missing argument — provide 'col' (integer) or 'symbol' (string)")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EVar "definitionAtCol") (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "parsed"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EVar "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'"))))))))))) (arm (PCon "Some" (PVar "lineText")) () (EMatch (EApp (EApp (EApp (EApp (EVar "symbolColsInSource") (EVar "index")) (EVar "line")) (EVar "lineText")) (EVar "symbol")) (arm (PList) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " of '")) (EVar "path") (ELit (LString "'")))))) (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "identPairJson")) (EApp (EVar "identifiersInLine") (EVar "lineText")))))))))) (arm (PList (PVar "col")) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EVar "definitionAtCol") (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "parsed"))))) (arm (PVar "cols") () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "definitionManyCols") (EVar "index")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols")) (EVar "parsed"))))))))))))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig false "medakaReferencesSchema" (TyCon "Json"))
(DFunDef false "medakaReferencesSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to query."))))))) (ETuple (ELit (LString "line")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based line of the position (LSP-style, first line is 0)."))))))) (ETuple (ELit (LString "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based UTF-16 column of the position (first column is 0)."))))))) (ETuple (ELit (LString "includeDeclaration")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Include the symbol's own declaration site in the result. Default true.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file"))) (EApp (EVar "JString") (ELit (LString "line"))) (EApp (EVar "JString") (ELit (LString "col")))))))))
(DTypeSig false "referencesParams" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Json")))))
(DFunDef false "referencesParams" ((PVar "line") (PVar "col") (PVar "includeDecl")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "context")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "includeDeclaration")) (EApp (EVar "JBool") (EVar "includeDecl")))))))))
(DTypeSig false "runReferencesTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runReferencesTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_references"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "includeDecl") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "includeDeclaration"))) (EVar "True")) (EVar "args"))) (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "path"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesResult") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EApp (EApp (EApp (EVar "referencesParams") (EVar "line")) (EVar "col")) (EVar "includeDecl"))) (EVar "docs"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "ReferenceLocations") (EVar "result")))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_references: missing or invalid argument — require 'file' (string), 'line' (integer), and 'col' (integer)"))))))
(DTypeSig false "medakaFmtSchema" (TyCon "Json"))
(DFunDef false "medakaFmtSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to a .mdk file to format. READ ONLY — the file is never written; the formatted text is returned for the caller to apply."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Inline Medaka source to format (no file on disk)."))))))) (ETuple (ELit (LString "check")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "If true, report clean/dirty instead of returning the formatted text (default false).")))))))))))))
(DTypeSig false "fieldBoolOr" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "fieldBoolOr" ((PVar "key") (PVar "dflt") (PVar "j")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "dflt"))))
(DTypeSig false "fmtResult" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "ToolReply"))))
(DFunDef false "fmtResult" ((PVar "check") (PVar "src")) (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "failure")) () (EVar "failure")) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "succeeded") (EIf (EVar "check") (EApp (EVar "FormatVerdict") (EBinOp "==" (EVar "formatted") (EVar "src"))) (EApp (EVar "PlainText") (EVar "formatted")))))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EVar "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_fmt: source does not parse (")) (EVar "loc") (ELit (LString "): ")) (EApp (EVar "parseErrorMessage") (EVar "e"))))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DTypeSig false "fmtFileResult" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "fmtFileResult" ((PVar "check") (PVar "path") (PVar "src")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "path")) (arm (PCon "Some" (PVar "refusal")) ((GBool (EApp (EVar "not") (EVar "check")))) (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "/=" (EVar "formatted") (EVar "src")))) (EApp (EVar "toolArgError") (EVar "refusal"))) (arm PWild () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src"))))) (arm PWild () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src")))))
(DTypeSig false "runFmtTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runFmtTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "check"))) (EVar "False")) (EVar "args"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_fmt: provide exactly one of 'file' or 'source', not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_fmt: missing argument — provide exactly one of 'file' or 'source'")))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_fmt"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "fmtFileResult") (EVar "check")) (EVar "path")) (EVar "src"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "src"))) () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src")))))))
(DTypeSig false "medakaLintSchema" (TyCon "Json"))
(DFunDef false "medakaLintSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Paths to .mdk files to lint."))))))) (ETuple (ELit (LString "deny")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to promote to error severity (mirrors --deny)."))))))) (ETuple (ELit (LString "only")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to keep, dropping findings from every other rule (mirrors --only)."))))))) (ETuple (ELit (LString "disable")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to suppress (mirrors --disable).")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "paths")))))))))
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
(DTypeSig false "anyTripleHasErr" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "anyTripleHasErr" ((PList)) (EVar "False"))
(DFunDef false "anyTripleHasErr" ((PCons (PTuple PWild PWild (PVar "diags")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "anyDiagErr") (EVar "diags")) (EApp (EVar "anyTripleHasErr") (EVar "rest"))))
(DTypeSig false "anyDiagErr" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool")))
(DFunDef false "anyDiagErr" ((PList)) (EVar "False"))
(DFunDef false "anyDiagErr" ((PCons (PVar "d") (PVar "rest"))) (EBinOp "||" (EApp (EVar "diagIsError") (EVar "d")) (EApp (EVar "anyDiagErr") (EVar "rest"))))
(DTypeSig false "runLintTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runLintTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_lint: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_lint"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "firstUnreadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "firstUnreadable" ((PList)) (EVar "None"))
(DFunDef false "firstUnreadable" ((PCons (PVar "path") (PVar "rest"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstUnreadable") (EVar "rest")))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "paths"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EApp (EApp (EVar "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "paths"))) (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "triples"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EVar "merged")))) (EApp (EVar "anyTripleHasErr") (EVar "merged"))))))))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for both doctests and property tests. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "FIRST CHOICE for running a file's doctests/property tests instead of `medaka test` via Bash. Give `file`. Runs under the native backend by default, like `medaka test` (one clang build per call); optional `engine` \"eval\" runs the interpreter instead. Bare `test \"…\"` decls are NOT run here.")))
(DTypeSig false "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file whose doctests (and property tests, if any) to run."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Execution engine for doctests and property tests. Default \"native\" (what `medaka test` defaults to); \"eval\" runs the interpreter.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyCon "GradedProp") (TyCon "Json")))
(DFunDef false "propJson" ((PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p")))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p"))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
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
(DTypeSig false "testReportOk" (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))))
(DFunDef false "testReportOk" ((PVar "typeError") (PVar "runs") (PVar "props")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "typeError")) (EApp (EVar "allDoctestRunsOk") (EVar "runs"))) (EApp (EVar "allPropsPass") (EVar "props"))))
(DTypeSig false "allDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "allDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "allDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "allDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "doctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "doctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "doctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "doctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "primaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "primaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "primaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "None")) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Some" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Some" (PCon "TestDiagnosticError" (PVar "triples")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "flatMap") (EVar "testDiagnosticMessages")) (EVar "triples"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "testDiagnosticFile")) (EVar "triples"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EVar "map") (ELam ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild)) (EVar "message"))) (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "testDiagnosticFile" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "testDiagnosticFile" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig false "typecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "typecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "testDeclsSkippedField" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "testDeclsSkippedField" () (EListLit (ETuple (ELit (LString "testDeclsSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyCon "Bool") (TyCon "Json"))))))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "typeError") (PVar "runs") (PVar "props") (PVar "typecheckSkipped")) (EBlock (DoLet false false (PVar "engines") (EIf (EApp (EVar "isNone") (EVar "typeError")) (EApp (EVar "doctestRunEngineNames") (EVar "runs")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "primaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "typeError"))) (EApp (EVar "typecheckSkippedField") (EVar "typecheckSkipped"))) (EVar "testDeclsSkippedField")) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "runs")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "propJson")) (EVar "props")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "runs"))) (EApp (EVar "countPassProps") (EVar "props"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "runs"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "runs")))) (EApp (EVar "countFailProps") (EVar "props"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EApp (EVar "knownRedCountProps") (EVar "props")))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EApp (EApp (EVar "testReportOk") (EVar "typeError")) (EVar "runs")) (EVar "props")))))))))))))
(DTypeSig false "runTestTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTestTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "failure") (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "path") (EVar "tsrc") (EListLit (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "err")))))))) (DoExpr (EApp (EVar "failed") (EApp (EVar "TestReport") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "failure")) (EListLit)) (EListLit)) (EVar "False"))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PTuple (PVar "typeError") (PVar "runs") (PVar "props") (PVar "_testResults") (PVar "typecheckSkipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestGradedReportParts") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "tsrc")) (EApp (EVar "desugar") (EVar "decls"))) (EVar "stdlibDir")) (ELit (LInt 100))) (EVar "None")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "TestReport") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "typeError")) (EVar "runs")) (EVar "props")) (EVar "typecheckSkipped")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "testReportOk") (EVar "typeError")) (EVar "runs")) (EVar "props")))))))))))))))
(DTypeSig false "handleToolsCall" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))
(DFunDef false "handleToolsCall" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "unknown")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isKnownTool") (EVar "name")) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "session") "syntaxState")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Unknown tool: ")) (EVar "name"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EVar "stalenessCheck") (ELit LUnit))) (DoLet false false (PVar "augmented") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "session") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "augmented"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EApp (EVar "traceOutcome") (EVar "name")) (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
(DTypeSig false "isKnownTool" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKnownTool" ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "String") (TyFun (TyCon "ToolReply") (TyCon "String"))))
(DFunDef false "traceOutcome" ((PVar "name") (PVar "reply")) (EMatch (EFieldAccess (EVar "reply") "body") (arm (PCon "DiagnosticFiles" PWild) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "medaka_check"))))) (ELit (LString "success"))) (arm PWild () (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "dispatchMsg" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EVar "asArray") (EVar "msg")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "None") () (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "None") () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EVar "unit") (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/cancelled"))) (EApp (EApp (EApp (EVar "recordProtocol") (EVar "trace")) (ELit (LString "cancel_requested"))) (EVar "requestId")) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/initialized"))) (EVar "unit") (EMatch (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "idJson")) () (EIf (EBinOp "==" (EVar "meth") (ELit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "session") "style")) (EApp (EVar "replyStyle") (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "msg"))) (EVar "serverVersion"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EApp (EVar "stalenessCheck") (ELit LUnit))) (EVar "result")) (EVar "result")))))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "ping"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "shutdown"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "stalenessCheck")) (EVar "serverVersion")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Method not found: ")) (EVar "meth"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))))))))))))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "handleLine" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "raw") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EVar "unit") (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "parse error (skipped): ")) (EVar "e"))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "stalenessCheck")) (EVar "serverVersion"))))))))
(DTypeSig false "serveLoop" (TyFun (TyCon "TraceContext") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "serveLoop" ((PVar "trace") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "staleCheck") (PVar "serverVer")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EVar "trace") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleLine") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "raw")) (EVar "staleCheck")) (EVar "serverVer"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runMcpServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))))) (DoLet false false (PVar "settings") (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))) (DoLet false false (PVar "trace") (ERecordCreate "TraceContext" ((fa "traceSettings" (EVar "settings")) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "serveLoop") (EVar "trace")) (ERecordCreate "McpSession" ((fa "syntaxState" (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "stalenessCheck")) (EVar "serverVersion")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false) (mem "byteLength" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ReplyStyle" true) (mem "ToolReply" true) (mem "replyStyle" false) (mem "toolResult" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false) (mem "clampSourcePositionToOffset" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "checkJsonText" false) (mem "checkJsonFile" false) (mem "CheckFiles" true) (mem "ppCheckJson" false) (mem "cjAllToJson" false) (mem "cjFileEntry" false) (mem "parseErrDiag" false) (mem "diagIsError" false) (mem "Diag" true))))
(DUse false (UseGroup ("tools" "lsp") ((mem "typeAtPoint" false) (mem "typeAtPointsWithIndex" false) (mem "structuralParsed" false) (mem "definitionResultParsed" false) (mem "definitionResultsParsed" false) (mem "referencesResult" false) (mem "emptyDocs" false) (mem "docsPut" false) (mem "mcpDocumentKey" false) (mem "uriOfPath" false) (mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false) (mem "unit" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "dropInactiveInternalProject" false) (mem "internalDisabledFor" false) (mem "quadSummaries" false) (mem "quadToSrc" false) (mem "dropQuadParse" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false) (mem "parseWithPositionsOpt" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Finding" false) (mem "allProjectRules" false) (mem "lintFileDiagTripleParsed" false) (mem "mergeProjectIntoTriples" false) (mem "runProjectRules" false) (mem "applySuppressionsMulti" false) (mem "applyFindingDeny" false) (mem "splitLintNames" false) (mem "StdlibIndexError" true) (mem "indexForRun" false) (mem "StdlibIndex" false))))
(DUse false (UseGroup ("tools" "test_cmd") ((mem "runTestGradedReportParts" false) (mem "TestReportError" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false) (mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "shippedInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "ExResult" true) (mem "exResultJsonFields" false) (mem "RunResult" true) (mem "Engine" true) (mem "engineName" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "runPassed" false) (mem "runFailed" false) (mem "runErrors" false) (mem "runDetails" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "propResultName" false) (mem "propResultPassed" false) (mem "propResultDetail" false) (mem "propResultEngine" false) (mem "propResultSeed" false) (mem "propResultCases" false) (mem "propResultFailureKind" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "propFailureKindJson" false))))
(DUse false (UseGroup ("tools" "test_pins_report") ((mem "GradedProp" false) (mem "gradedPropRaw" false) (mem "gradedPropPassed" false) (mem "gradedPropStatus" false) (mem "gradedPropRawStatus" false) (mem "gradedPropIssue" false) (mem "gradedPropPinDetail" false) (mem "knownRedCountProps" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("list") ((mem "zipWith" false) (mem "take" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "Match" false) (mem "compileOrPanic" false) (mem "findAll" false))))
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
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "identity") (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConPos (TyCon "String") (TyCon "String") (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_check"))) (ELit (LString "FIRST CHOICE over shelling out to `medaka check` for any type-check/diagnostic query: returns structured JSON using zero-based UTF-16 positions (stable `code`, `range`, `severity`, `help`, and a machine-applicable `fix` where available) — act on it directly instead of parsing CLI text. Provide exactly one of `file` or `source`."))) (EVar "medakaCheckSchema")) (EVar "runCheckTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_type_at"))) (ELit (LString "FIRST CHOICE for \"what type is this\" instead of re-deriving it by hand — infer the type/scheme at a position (stateless hover). Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting); returns `<name> : <type>`. A miss names the identifiers actually on that line instead of a bare empty result."))) (EVar "medakaTypeAtSchema")) (EVar "runTypeAtTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_symbols"))) (ELit (LString "FIRST CHOICE for a file's outline instead of grepping for `data`/`impl`/`fn` headers — lists top-level declarations with source ranges. Give `file`; parse-only, so it works even on a file with type errors. One entry per multi-clause function, not one-per-clause. Incomplete source returns recoverable declarations; structuredContent reports completeness, invalid regions and diagnostics."))) (EVar "medakaSymbolsSchema")) (EVar "runSymbolsTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_definition"))) (ELit (LString "FIRST CHOICE for \"where is X defined\" WITHIN THIS FILE instead of grepping — go-to-definition. Give `file` plus `line` and either `col` (0-based UTF-16 code units) or `symbol` (a name to locate on that line — no column counting). INTRA-FILE ONLY: a name defined elsewhere returns empty — reach for `medaka_references` on a cross-file lookup instead. A miss names the identifiers actually on that line instead of a bare empty result."))) (EVar "medakaDefinitionSchema")) (EVar "runDefinitionTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_references"))) (ELit (LString "FIRST CHOICE for \"find every use of X\" instead of grep — resolves by BINDER IDENTITY, not spelling, so it is correct under shadowing, import aliasing, and same-name-in-different-modules, where grep is not. Give `file` plus 0-based `line` and UTF-16 `col`; optional `includeDeclaration` (default true). Project-wide, read-only; never descends into stdlib bodies."))) (EVar "medakaReferencesSchema")) (EVar "runReferencesTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_fmt"))) (ELit (LString "FIRST CHOICE for formatting Medaka source instead of shelling out to `medaka fmt`. Provide exactly one of `file` or `source`. NEVER writes to disk — apply the returned text yourself. Pass `check: true` for a clean/dirty verdict only (no full text)."))) (EVar "medakaFmtSchema")) (EVar "runFmtTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_lint"))) (ELit (LString "FIRST CHOICE for style-linting Medaka source instead of shelling out to `medaka lint`. Give `paths` (array of file paths); narrow with comma-separated `deny`/`only`/`disable`. Report-only (no autofix) — same diagnostic schema as `medaka_check`."))) (EVar "medakaLintSchema")) (EVar "runLintTool")) (EApp (EApp (EApp (EApp (EVar "McpTool") (ELit (LString "medaka_test"))) (EVar "mcpTestDescription")) (EVar "medakaTestSchema")) (EVar "runTestTool"))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PCon "McpTool" (PVar "name") (PVar "desc") (PVar "schema") PWild)) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "desc"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema")))))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "name") (PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "McpTool" PWild PWild PWild (PVar "handler"))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_symbols"))) (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "args")) (EIf (EBinOp "==" (EVar "name") (ELit (LString "medaka_definition"))) (EApp (EApp (EVar "runDefinitionCached") (EVar "state")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "handler") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "args")))))) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "McpTool")) (TyApp (TyCon "Option") (TyCon "McpTool")))))
(DFunDef false "lookupTool" (PWild (PList)) (EVar "None"))
(DFunDef false "lookupTool" ((PVar "name") (PCons (PVar "t") (PVar "ts"))) (EMatch (EVar "t") (arm (PCon "McpTool" (PVar "n") PWild PWild PWild) () (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EVar "Some") (EVar "t")) (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "ts"))))))
(DData Private "McpSession" () ((variant "McpSession" (ConNamed (field "syntaxState" (TyApp (TyCon "Ref") (TyCon "McpSyntaxState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DData Private "McpSyntaxState" () ((variant "McpSyntaxState" (ConPos (TyCon "SyntaxCache") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int")))) ())
(DTypeSig false "emptyMcpSyntaxState" (TyCon "McpSyntaxState"))
(DFunDef false "emptyMcpSyntaxState" () (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (EListLit)) (ELit (LInt 0))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PCon "McpSyntaxState" (PVar "cache") (PVar "entries") (PVar "next")) (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EVar "entries"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EVar "cache"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "next")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "entries2") (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EVar "next")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EVar "entries"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (EApp (EApp (EApp (EVar "McpSyntaxState") (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EVar "cache"))) (EVar "entries2")) (EBinOp "+" (EVar "next") (ELit (LInt 1)))))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
(DTypeSig false "medakaCheckSchema" (TyCon "Json"))
(DFunDef false "medakaCheckSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to a .mdk file to check."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Inline Medaka source to check (no file on disk).")))))))))))))
(DTypeSig false "succeeded" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "succeeded" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "False")) (fa "notices" (EListLit)))))
(DTypeSig false "failed" (TyFun (TyCon "ReplyBody") (TyCon "ToolReply")))
(DFunDef false "failed" ((PVar "body")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "True")) (fa "notices" (EListLit)))))
(DTypeSig false "judged" (TyFun (TyCon "ReplyBody") (TyFun (TyCon "Bool") (TyCon "ToolReply"))))
(DFunDef false "judged" ((PVar "body") (PVar "isError")) (ERecordCreate "ToolReply" ((fa "body" (EVar "body")) (fa "isError" (EVar "isError")) (fa "notices" (EListLit)))))
(DTypeSig false "toolArgError" (TyFun (TyCon "String") (TyCon "ToolReply")))
(DFunDef false "toolArgError" ((PVar "msg")) (EApp (EVar "failed") (EApp (EVar "PlainText") (EVar "msg"))))
(DTypeSig false "cannotReadFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ToolReply")))))
(DFunDef false "cannotReadFile" ((PVar "tool") (PVar "path") (PVar "e")) (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (EVar "tool") (ELit (LString ": cannot read file '")) (EVar "path") (ELit (LString "': ")) (EApp (EApp (EVar "hostTextAt") (EVar "path")) (EVar "e"))))))
(DTypeSig false "runCheckTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runCheckTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: provide exactly one of 'file' or 'source', not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_check: missing argument — provide exactly one of 'file' or 'source'")))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_check"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "shippedInputs") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc"))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkJsonFile") (EVar "files")) (EVar "False")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "stdlibDir"))) (DoExpr (EMatch (EUnOp "!" (EVar "notices")) (arm (PList) () (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EVar "json"))) (EVar "hasErr"))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EVar "reverse") (EVar "messages")))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "toolArgError") (EVar "reason")) (ERecordCreate "ToolReply" ((fa "body" (EApp (EVar "DiagnosticFiles") (EVar "json"))) (fa "isError" (EVar "hasErr")) (fa "notices" (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "src"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PTuple (PVar "cj") (PVar "hasErr")) (EApp (EApp (EApp (EApp (EVar "checkJsonText") (EVar "stdlibDir")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EApp (EVar "ppCheckJson") (EVar "cj")))) (EVar "hasErr")))))))
(DTypeSig false "fieldSymbol" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "fieldSymbol" ((PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "symbol"))) (EVar "args")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "None")) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "lineTextAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "lineTextAt" ((PVar "src") (PVar "line")) (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EApp (EVar "indexSource") (EVar "src"))) (EVar "src")) (EVar "line")))
(DTypeSig false "lineTextAtIndexed" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "lineTextAtIndexed" ((PVar "index") (PVar "src") (PVar "line")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "start")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EApp (EApp (EApp (EVar "lineTextEnd") (EApp (EVar "stringToChars") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (EVar "start"))) (EVar "src")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "lineTextEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineTextEnd" ((PVar "arr") (PVar "len") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "len")) (EVar "len") (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\r")))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "identTokenRe" (TyCon "Regex"))
(DFunDef false "identTokenRe" () (EApp (EVar "compileOrPanic") (ELit (LString "[A-Za-z0-9_']+"))))
(DTypeSig false "identifiersInLine" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "identifiersInLine" ((PVar "text")) (EApp (EApp (EMethodRef "map") (EApp (EVar "identPair") (EApp (EVar "indexSource") (EVar "text")))) (EApp (EApp (EVar "findAll") (EVar "identTokenRe")) (EVar "text"))))
(DTypeSig false "identPair" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Match") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "identPair" ((PVar "index") (PVar "m")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EFieldAccess (EVar "m") "start")) (arm (PCon "Some" (PTuple PWild (PVar "col"))) () (ETuple (EFieldAccess (EVar "m") "text") (EVar "col"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "identifier regex returned a non-source boundary"))))))
(DTypeSig false "symbolColsInSource" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "symbolColsInSource" ((PVar "index") (PVar "line") (PVar "text") (PVar "symbol")) (EMatch (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (ELit (LInt 0))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "start")) () (EApp (EApp (EVar "symbolColsGo") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "identPairAt") (EMethodRef "index")) (EVar "start"))) (EApp (EApp (EVar "findAll") (EVar "identTokenRe")) (EVar "text")))) (EVar "symbol")))))
(DTypeSig false "identPairAt" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Int") (TyFun (TyCon "Match") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "identPairAt" ((PVar "index") (PVar "start") (PVar "m")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EBinOp "+" (EVar "start") (EFieldAccess (EVar "m") "start"))) (arm (PCon "Some" (PTuple PWild (PVar "col"))) () (ETuple (EFieldAccess (EVar "m") "text") (EVar "col"))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "identifier regex returned a non-source boundary"))))))
(DTypeSig false "symbolColsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "symbolColsGo" ((PList) PWild) (EListLit))
(DFunDef false "symbolColsGo" ((PCons (PTuple (PVar "name") (PVar "col")) (PVar "rest")) (PVar "symbol")) (EIf (EBinOp "==" (EVar "name") (EVar "symbol")) (EBinOp "::" (EVar "col") (EApp (EApp (EVar "symbolColsGo") (EVar "rest")) (EVar "symbol"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "symbolColsGo") (EVar "rest")) (EVar "symbol")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "describeIdentifiers" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "String")))
(DFunDef false "describeIdentifiers" ((PList)) (ELit (LString "(none)")))
(DFunDef false "describeIdentifiers" ((PVar "ids")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "identColDesc")) (EVar "ids"))))
(DTypeSig false "identColDesc" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "String")))
(DFunDef false "identColDesc" ((PVar "pair")) (EApp (EVar "stringConcat") (EListLit (EApp (EVar "fst") (EVar "pair")) (ELit (LString " (col ")) (EApp (EVar "intToString") (EApp (EVar "snd") (EVar "pair"))) (ELit (LString ")")))))
(DTypeSig false "medakaTypeAtSchema" (TyCon "Json"))
(DFunDef false "medakaTypeAtSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to query."))))))) (ETuple (ELit (LString "line")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based line of the position (LSP-style, first line is 0)."))))))) (ETuple (ELit (LString "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based UTF-16 column. Alternative to 'symbol' — provide exactly one."))))))) (ETuple (ELit (LString "symbol")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Name to locate on 'line' instead of counting columns — resolved server-side against the line's own text. Alternative to 'col' — provide exactly one.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file"))) (EApp (EVar "JString") (ELit (LString "line")))))))))
(DTypeSig false "runTypeAtTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTypeAtTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_type_at"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: provide exactly one of 'col' (integer) or 'symbol' (string), not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: missing argument — provide 'col' (integer) or 'symbol' (string)")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EMethodRef "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_type_at: line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'"))))))) (arm (PCon "Some" (PVar "lineText")) () (EMatch (EApp (EApp (EApp (EApp (EVar "symbolColsInSource") (EMethodRef "index")) (EVar "line")) (EVar "lineText")) (EVar "symbol")) (arm (PList) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " of '")) (EVar "path") (ELit (LString "' — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EVar "identifiersInLine") (EVar "lineText")))))))) (arm (PList (PVar "col")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtOneCol") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col"))) (arm (PVar "cols") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtManyCols") (EMethodRef "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols"))))))))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_type_at: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig false "typeAtOneCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "ToolReply"))))))))))
(DFunDef false "typeAtOneCol" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPoint") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EVar "ty")))) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EApp (EVar "typeAtMissNote") (EVar "src")) (EVar "line")) (EVar "col")))))))
(DTypeSig false "typeAtMissNote" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "typeAtMissNote" ((PVar "src") (PVar "line") (PVar "col")) (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "Some" (PVar "lineText")) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString " — identifiers on this line: ")) (EApp (EVar "describeIdentifiers") (EApp (EVar "identifiersInLine") (EVar "lineText"))))))))
(DTypeSig false "typeAtManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyEffect ("IO") None (TyCon "ToolReply"))))))))))))
(DFunDef false "typeAtManyCols" ((PVar "index") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols")) (EBlock (DoLet false false (PVar "header") (EApp (EVar "stringConcat") (EListLit (ELit (LString "'")) (EVar "symbol") (ELit (LString "' is ambiguous on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " — ")) (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "cols"))) (ELit (LString " matches:"))))) (DoLet false false (PVar "answers") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "typeAtPointsWithIndex") (EMethodRef "index")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols"))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "zipWith") (EVar "typeAtColLine")) (EVar "cols")) (EVar "answers"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "PlainText") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EBinOp "::" (EVar "header") (EVar "bodies"))))))))
(DTypeSig false "typeAtColLine" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "Some" (PVar "ty"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": ")) (EVar "ty"))))
(DFunDef false "typeAtColLine" ((PVar "col") (PCon "None")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "  col ")) (EApp (EVar "intToString") (EVar "col")) (ELit (LString ": no symbol")))))
(DTypeSig false "medakaSymbolsSchema" (TyCon "Json"))
(DFunDef false "medakaSymbolsSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to list symbols for.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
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
(DFunDef false "symbolsResult" ((PVar "path") (PVar "src") (PVar "revision") (PVar "syntax")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "snapshotSyntaxResult") (EVar "syntax"))) (DoLet false false (PTuple (PVar "completeness") (PVar "stop")) (EMatch (EApp (EVar "recoveredCompleteness") (EVar "result")) (arm (PCon "Complete") () (ETuple (ELit (LString "complete")) (EVar "JNull"))) (arm (PCon "Partial" (PVar "why")) () (ETuple (ELit (LString "partial")) (EApp (EVar "JString") (EApp (EVar "stopName") (EVar "why"))))))) (DoLet false false (PTuple (PVar "regions") (PVar "diagnostics")) (EMatch (EApp (EVar "snapshotSyntaxSnapshot") (EVar "syntax")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EVar "sourceEndUtf16Position") (EVar "src"))) (DoExpr (ETuple (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "end")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (ELit (LString "recoveryBudget"))))))) (EListLit))))) (arm (PCon "Some" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) () (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "region")) (EMatch (EApp (EVar "invalidExtent") (EVar "region")) (arm (PCon "SourceExtent" (PVar "start") (PVar "end")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "start")) (EApp (EApp (EVar "regionPosition") (EMethodRef "index")) (EVar "start"))) (ETuple (ELit (LString "end")) (EApp (EApp (EVar "regionPosition") (EMethodRef "index")) (EVar "end"))) (ETuple (ELit (LString "reason")) (EApp (EVar "JString") (EApp (EVar "reasonName") (EApp (EVar "invalidReason") (EVar "region"))))))))))) (EApp (EVar "invalidRegions") (EVar "result"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EVar "JNull")) (EApp (EApp (EVar "parseDiagnosticToDiag") (EVar "path")) (EVar "d"))))) (EApp (EVar "recoveredDiagnostics") (EVar "result"))))))) (DoLet false false (PVar "parse") (EListLit (ETuple (ELit (LString "origin")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EApp (EVar "uriOfPath") (EVar "path")))) (ETuple (ELit (LString "version")) (EVar "JNull")) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (ELit (LInt 0))))))) (ETuple (ELit (LString "completeness")) (EApp (EVar "JString") (EVar "completeness"))) (ETuple (ELit (LString "stop")) (EVar "stop")) (ETuple (ELit (LString "invalidRegions")) (EApp (EVar "jArray") (EVar "regions"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EVar "diagnostics"))))) (DoExpr (EMatch (EApp (EApp (EVar "symbolsFromRecovered") (EVar "revision")) (EVar "syntax")) (arm (PCon "Err" PWild) () (EApp (EVar "toolArgError") (ELit (LString "medaka_symbols: snapshot mismatch")))) (arm (PCon "Ok" (PVar "symbols")) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Outline") (EVar "symbols")) (EVar "parse"))))))))
(DTypeSig false "runSymbolsTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runSymbolsTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EApp (EApp (EVar "runSymbolsCached") (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (EVar "args")))
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_symbols: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_symbols"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
(DTypeSig false "medakaDefinitionSchema" (TyCon "Json"))
(DFunDef false "medakaDefinitionSchema" () (EVar "medakaTypeAtSchema"))
(DTypeSig false "positionParams" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "positionParams" ((PVar "line") (PVar "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))))))
(DTypeSig false "definitionAtCol" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json")))))))
(DFunDef false "definitionAtCol" ((PVar "path") (PVar "src") (PVar "line") (PVar "col") (PVar "parsed")) (EMatch (EApp (EApp (EApp (EApp (EVar "definitionResultParsed") (EVar "path")) (EVar "src")) (EApp (EApp (EVar "positionParams") (EVar "line")) (EVar "col"))) (EVar "parsed")) (arm (PCon "JNull") () (EApp (EApp (EApp (EVar "definitionMissNote") (EVar "line")) (EApp (EVar "Some") (EVar "col"))) (EVar "src"))) (arm (PVar "hit") () (EVar "hit"))))
(DTypeSig false "definitionMissNote" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Json")))))
(DFunDef false "definitionMissNote" ((PVar "line") (PVar "maybeCol") (PVar "src")) (EBlock (DoLet false false (PVar "posDesc") (EMatch (EVar "maybeCol") (arm (PCon "Some" (PVar "col")) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "None") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line"))))))) (DoExpr (EMatch (EApp (EApp (EVar "lineTextAt") (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at ")) (EVar "posDesc")))))))) (arm (PCon "Some" (PVar "lineText")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no symbol at ")) (EVar "posDesc"))))) (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "identPairJson")) (EApp (EVar "identifiersInLine") (EVar "lineText"))))))))))))
(DTypeSig false "identPairJson" (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "identPairJson" ((PVar "pair")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "fst") (EVar "pair")))) (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EApp (EVar "snd") (EVar "pair")))))))
(DTypeSig false "definitionManyCols" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyCon "Json")))))))))
(DFunDef false "definitionManyCols" ((PVar "index") (PVar "path") (PVar "src") (PVar "line") (PVar "symbol") (PVar "cols") (PVar "parsed")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "ambiguous")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "symbol")) (EApp (EVar "JString") (EVar "symbol"))) (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "zipWith") (EVar "definitionOneMatch")) (EVar "cols")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "definitionResultsParsed") (EMethodRef "index")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "cols")) (EVar "parsed"))))))))
(DTypeSig false "definitionOneMatch" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "definitionOneMatch" ((PVar "col") (PVar "result")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "col")) (EApp (EVar "JInt") (EVar "col"))) (ETuple (ELit (LString "result")) (EVar "result")))))
(DTypeSig false "runDefinitionTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runDefinitionTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EApp (EApp (EVar "runDefinitionCached") (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (EVar "args")))
(DTypeSig false "runDefinitionCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpSyntaxState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "runDefinitionCached" ((PVar "state") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_definition"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple PWild (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoLet false false (PVar "parsed") (EMatch (EApp (EVar "snapshotSyntaxSource") (EVar "prepared")) (arm (PCon "None") () (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (arm (PCon "Some" PWild) () (EApp (EVar "structuralParsed") (EVar "prepared"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args")) (EApp (EVar "fieldSymbol") (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: provide exactly one of 'col' (integer) or 'symbol' (string), not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: missing argument — provide 'col' (integer) or 'symbol' (string)")))) (arm (PTuple (PCon "Some" (PVar "col")) (PCon "None")) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EVar "definitionAtCol") (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "parsed"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "symbol"))) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "lineTextAtIndexed") (EMethodRef "index")) (EVar "src")) (EVar "line")) (arm (PCon "None") () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " does not exist in '")) (EVar "path") (ELit (LString "'"))))))))))) (arm (PCon "Some" (PVar "lineText")) () (EMatch (EApp (EApp (EApp (EApp (EVar "symbolColsInSource") (EMethodRef "index")) (EVar "line")) (EVar "lineText")) (EVar "symbol")) (arm (PList) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "matches")) (EApp (EVar "jArray") (EListLit))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no identifier named '")) (EVar "symbol") (ELit (LString "' on line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString " of '")) (EVar "path") (ELit (LString "'")))))) (ETuple (ELit (LString "identifiersOnLine")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "identPairJson")) (EApp (EVar "identifiersInLine") (EVar "lineText")))))))))) (arm (PList (PVar "col")) () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EVar "definitionAtCol") (EVar "path")) (EVar "src")) (EVar "line")) (EVar "col")) (EVar "parsed"))))) (arm (PVar "cols") () (EApp (EVar "succeeded") (EApp (EVar "DefinitionAnswer") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "definitionManyCols") (EMethodRef "index")) (EVar "path")) (EVar "src")) (EVar "line")) (EVar "symbol")) (EVar "cols")) (EVar "parsed"))))))))))))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_definition: missing or invalid argument — require 'file' (string), 'line' (integer), and one of 'col' (integer) or 'symbol' (string)"))))))
(DTypeSig false "medakaReferencesSchema" (TyCon "Json"))
(DFunDef false "medakaReferencesSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file to query."))))))) (ETuple (ELit (LString "line")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based line of the position (LSP-style, first line is 0)."))))))) (ETuple (ELit (LString "col")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "integer")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "0-based UTF-16 column of the position (first column is 0)."))))))) (ETuple (ELit (LString "includeDeclaration")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Include the symbol's own declaration site in the result. Default true.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file"))) (EApp (EVar "JString") (ELit (LString "line"))) (EApp (EVar "JString") (ELit (LString "col")))))))))
(DTypeSig false "referencesParams" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Json")))))
(DFunDef false "referencesParams" ((PVar "line") (PVar "col") (PVar "includeDecl")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "position")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))) (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "col")))))) (ETuple (ELit (LString "context")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "includeDeclaration")) (EApp (EVar "JBool") (EVar "includeDecl")))))))))
(DTypeSig false "runReferencesTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runReferencesTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "line"))) (EVar "args")) (EApp (EApp (EVar "fieldInt") (ELit (LString "col"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "Some" (PVar "line")) (PCon "Some" (PVar "col"))) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_references"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PVar "includeDecl") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "includeDeclaration"))) (EVar "True")) (EVar "args"))) (DoLet false false (PVar "key") (EApp (EVar "mcpDocumentKey") (EVar "path"))) (DoLet false false (PVar "docs") (EApp (EApp (EApp (EVar "docsPut") (EVar "key")) (EVar "src")) (EVar "emptyDocs"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "referencesResult") (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "key")) (EVar "src")) (EApp (EApp (EApp (EVar "referencesParams") (EVar "line")) (EVar "col")) (EVar "includeDecl"))) (EVar "docs"))) (DoExpr (EApp (EVar "succeeded") (EApp (EVar "ReferenceLocations") (EVar "result")))))))) (arm PWild () (EApp (EVar "toolArgError") (ELit (LString "medaka_references: missing or invalid argument — require 'file' (string), 'line' (integer), and 'col' (integer)"))))))
(DTypeSig false "medakaFmtSchema" (TyCon "Json"))
(DFunDef false "medakaFmtSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to a .mdk file to format. READ ONLY — the file is never written; the formatted text is returned for the caller to apply."))))))) (ETuple (ELit (LString "source")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Inline Medaka source to format (no file on disk)."))))))) (ETuple (ELit (LString "check")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "boolean")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "If true, report clean/dirty instead of returning the formatted text (default false).")))))))))))))
(DTypeSig false "fieldBoolOr" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "fieldBoolOr" ((PVar "key") (PVar "dflt") (PVar "j")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "Some" (PCon "JBool" (PVar "b"))) () (EVar "b")) (arm PWild () (EVar "dflt"))))
(DTypeSig false "fmtResult" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyCon "ToolReply"))))
(DFunDef false "fmtResult" ((PVar "check") (PVar "src")) (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Err" (PVar "failure")) () (EVar "failure")) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "succeeded") (EIf (EVar "check") (EApp (EVar "FormatVerdict") (EBinOp "==" (EVar "formatted") (EVar "src"))) (EApp (EVar "PlainText") (EVar "formatted")))))))
(DTypeSig false "fmtOutcome" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "String"))))
(DFunDef false "fmtOutcome" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "toks") (PVar "pairs")) () (EMatch (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "toks")) (EVar "pairs")) (arm (PCon "Err" (PVar "e")) () (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoLet false false (PVar "offset") (EApp (EApp (EApp (EVar "clampSourcePositionToOffset") (EMethodRef "index")) (EApp (EVar "parseErrorLine") (EVar "e"))) (EApp (EVar "parseErrorCol") (EVar "e")))) (DoLet false false (PVar "loc") (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "offset")) (arm (PCon "Some" (PTuple (PVar "line") (PVar "col"))) () (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", col ")) (EApp (EVar "intToString") (EVar "col"))))) (arm (PCon "None") () (ELit (LString "unknown position"))))) (DoExpr (EApp (EVar "Err") (EApp (EVar "toolArgError") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka_fmt: source does not parse (")) (EVar "loc") (ELit (LString "): ")) (EApp (EVar "parseErrorMessage") (EVar "e"))))))))) (arm (PCon "Ok" (PVar "formatted")) () (EApp (EVar "Ok") (EVar "formatted")))))))
(DTypeSig false "fmtFileResult" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "fmtFileResult" ((PVar "check") (PVar "path") (PVar "src")) (EMatch (EApp (EVar "pinnedRefusal") (EVar "path")) (arm (PCon "Some" (PVar "refusal")) ((GBool (EApp (EVar "not") (EVar "check")))) (EMatch (EApp (EVar "fmtOutcome") (EVar "src")) (arm (PCon "Ok" (PVar "formatted")) ((GBool (EBinOp "/=" (EVar "formatted") (EVar "src")))) (EApp (EVar "toolArgError") (EVar "refusal"))) (arm PWild () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src"))))) (arm PWild () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src")))))
(DTypeSig false "runFmtTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runFmtTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EVar "fieldBoolOr") (ELit (LString "check"))) (EVar "False")) (EVar "args"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (EApp (EApp (EVar "fieldStr") (ELit (LString "source"))) (EVar "args"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" PWild)) () (EApp (EVar "toolArgError") (ELit (LString "medaka_fmt: provide exactly one of 'file' or 'source', not both")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "toolArgError") (ELit (LString "medaka_fmt: missing argument — provide exactly one of 'file' or 'source'")))) (arm (PTuple (PCon "Some" (PVar "path")) (PCon "None")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_fmt"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "fmtFileResult") (EVar "check")) (EVar "path")) (EVar "src"))))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "src"))) () (EApp (EApp (EVar "fmtResult") (EVar "check")) (EVar "src")))))))
(DTypeSig false "medakaLintSchema" (TyCon "Json"))
(DFunDef false "medakaLintSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "paths")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "array")))) (ETuple (ELit (LString "items")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string"))))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Paths to .mdk files to lint."))))))) (ETuple (ELit (LString "deny")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to promote to error severity (mirrors --deny)."))))))) (ETuple (ELit (LString "only")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to keep, dropping findings from every other rule (mirrors --only)."))))))) (ETuple (ELit (LString "disable")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Comma-separated rule names to suppress (mirrors --disable).")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "paths")))))))))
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
(DTypeSig false "anyTripleHasErr" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Bool")))
(DFunDef false "anyTripleHasErr" ((PList)) (EVar "False"))
(DFunDef false "anyTripleHasErr" ((PCons (PTuple PWild PWild (PVar "diags")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "anyDiagErr") (EVar "diags")) (EApp (EVar "anyTripleHasErr") (EVar "rest"))))
(DTypeSig false "anyDiagErr" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Bool")))
(DFunDef false "anyDiagErr" ((PList)) (EVar "False"))
(DFunDef false "anyDiagErr" ((PCons (PVar "d") (PVar "rest"))) (EBinOp "||" (EApp (EVar "diagIsError") (EVar "d")) (EApp (EVar "anyDiagErr") (EVar "rest"))))
(DTypeSig false "runLintTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runLintTool" ((PVar "_runtimeSrc") (PVar "_coreSrc") (PVar "_stdlibDir") (PVar "args")) (EMatch (EApp (EVar "pathsArg") (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_lint: missing or invalid argument — require 'paths' (array of strings)")))) (arm (PCon "Some" (PVar "paths")) () (EMatch (EApp (EVar "firstUnreadable") (EVar "paths")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "e"))) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_lint"))) (EVar "path")) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "lintReadable") (EVar "paths")) (EVar "args")))))))
(DTypeSig false "firstUnreadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "firstUnreadable" ((PList)) (EVar "None"))
(DFunDef false "firstUnreadable" ((PCons (PVar "path") (PVar "rest"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "e")))) (arm (PCon "Ok" PWild) () (EApp (EVar "firstUnreadable") (EVar "rest")))))
(DTypeSig false "lintReadable" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "lintReadable" ((PVar "paths") (PVar "args")) (EBlock (DoLet false false (PVar "disable") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "disable"))) (EVar "args"))) (DoLet false false (PVar "only") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "only"))) (EVar "args"))) (DoLet false false (PVar "deny") (EApp (EApp (EVar "lintNameListArg") (ELit (LString "deny"))) (EVar "args"))) (DoLet false false (PVar "indexResult") (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EVar "only")) (EVar "disable")) (EVar "paths"))) (DoExpr (EMatch (EVar "indexResult") (arm (PCon "Err" (PVar "faults")) () (EApp (EVar "failed") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EApp (EApp (EMethodRef "map") (ELam ((PRec "StdlibIndexError" ((rf "path" None) (rf "source" None) (rf "diagnostic" None)) false)) (ETuple (EVar "path") (EVar "source") (EListLit (EVar "diagnostic"))))) (EVar "faults")))))) (arm (PCon "Ok" (PVar "idx")) () (EBlock (DoLet false false (PVar "quads") (EApp (EApp (EApp (EApp (EApp (EVar "lintPathsToDiagQuads") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "paths"))) (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "dropQuadParse")) (EVar "quads"))) (DoLet false false (PVar "cross") (EApp (EApp (EApp (EApp (EApp (EVar "projectMcpFindings") (EVar "idx")) (EVar "disable")) (EVar "only")) (EVar "deny")) (EVar "quads"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeProjectIntoTriples") (EVar "cross")) (EVar "triples"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "DiagnosticFiles") (EApp (EVar "cjAllToJson") (EVar "merged")))) (EApp (EVar "anyTripleHasErr") (EVar "merged"))))))))))
(DTypeSig false "mcpTestDefaultEngines" (TyApp (TyCon "List") (TyCon "Engine")))
(DFunDef false "mcpTestDefaultEngines" () (EListLit (EVar "EngNative")))
(DTypeSig false "mcpTestEngineHasNative" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "Bool")))
(DFunDef false "mcpTestEngineHasNative" ((PList)) (EVar "False"))
(DFunDef false "mcpTestEngineHasNative" ((PCons (PCon "EngNative") PWild)) (EVar "True"))
(DFunDef false "mcpTestEngineHasNative" ((PCons PWild (PVar "rest"))) (EApp (EVar "mcpTestEngineHasNative") (EVar "rest")))
(DTypeSig false "mcpTestEnginesArg" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Engine")))))
(DFunDef false "mcpTestEnginesArg" ((PVar "args")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "engine"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "mcpTestDefaultEngines"))) (arm (PCon "Some" (PCon "JString" (PLit (LString "native")))) () (EApp (EVar "Ok") (EListLit (EVar "EngNative")))) (arm (PCon "Some" (PCon "JString" (PLit (LString "eval")))) () (EApp (EVar "Ok") (EListLit (EVar "EngInterp")))) (arm (PCon "Some" (PCon "JString" (PVar "other"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_test: unknown engine '")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' — 'engine' must be \"native\" (default) or \"eval\""))))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (ELit (LString "medaka_test: 'engine' must be a string, \"native\" (default) or \"eval\""))))))
(DTypeSig false "mcpTestCaveat" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "mcpTestCaveat" ((PVar "engines")) (EIf (EApp (EVar "mcpTestEngineHasNative") (EVar "engines")) (ELit (LString "Results are under the NATIVE backend, the same engine `medaka test` defaults to, for both doctests and property tests. If the native build is unavailable (no clang), engine \"eval\" asks for the interpreter instead.")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "⚠️ RESULTS ARE UNDER THE INTERPRETER (")) (EApp (EVar "$core.display") (EApp (EVar "engineName") (EVar "EngInterp")))) (ELit (LString "), NOT the native backend — report as \"passes under eval\", never unqualified (#81)."))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mcpTestDescription" (TyCon "String"))
(DFunDef false "mcpTestDescription" () (ELit (LString "FIRST CHOICE for running a file's doctests/property tests instead of `medaka test` via Bash. Give `file`. Runs under the native backend by default, like `medaka test` (one clang build per call); optional `engine` \"eval\" runs the interpreter instead. Bare `test \"…\"` decls are NOT run here.")))
(DTypeSig false "medakaTestSchema" (TyCon "Json"))
(DFunDef false "medakaTestSchema" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Path to the .mdk file whose doctests (and property tests, if any) to run."))))))) (ETuple (ELit (LString "engine")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "string")))) (ETuple (ELit (LString "enum")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "native"))) (EApp (EVar "JString") (ELit (LString "eval")))))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (ELit (LString "Execution engine for doctests and property tests. Default \"native\" (what `medaka test` defaults to); \"eval\" runs the interpreter.")))))))))) (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JString") (ELit (LString "file")))))))))
(DTypeSig false "exampleJson" (TyFun (TyTuple (TyCon "Example") (TyCon "ExResult")) (TyCon "Json")))
(DFunDef false "exampleJson" ((PTuple (PVar "ex") (PVar "res"))) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EBinOp "-" (EApp (EVar "exampleLine") (EVar "ex")) (ELit (LInt 1))))) (ETuple (ELit (LString "input")) (EApp (EVar "JString") (EApp (EVar "exampleInput") (EVar "ex"))))) (EApp (EVar "exResultJsonFields") (EVar "res")))))
(DTypeSig false "doctestsJson" (TyFun (TyCon "RunResult") (TyCon "Json")))
(DFunDef false "doctestsJson" ((PVar "run")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "total")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runPassed") (EVar "run")) (EApp (EVar "runFailed") (EVar "run"))) (EApp (EVar "runErrors") (EVar "run"))))) (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EApp (EVar "runPassed") (EVar "run")))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EApp (EVar "runFailed") (EVar "run")))) (ETuple (ELit (LString "errors")) (EApp (EVar "JInt") (EApp (EVar "runErrors") (EVar "run")))) (ETuple (ELit (LString "examples")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "exampleJson")) (EApp (EVar "runDetails") (EVar "run"))))))))
(DTypeSig false "propJson" (TyFun (TyCon "GradedProp") (TyCon "Json")))
(DFunDef false "propJson" ((PVar "row")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "gradedPropRaw") (EVar "row"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "propResultEngine") (EVar "p")))) (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EApp (EVar "propResultName") (EVar "p")))) (ETuple (ELit (LString "status")) (EApp (EVar "JString") (EApp (EVar "gradedPropStatus") (EVar "row")))) (ETuple (ELit (LString "rawStatus")) (EApp (EVar "JString") (EApp (EVar "gradedPropRawStatus") (EVar "row")))) (ETuple (ELit (LString "detail")) (EApp (EVar "JString") (EApp (EVar "propResultDetail") (EVar "p")))) (ETuple (ELit (LString "failureKind")) (EApp (EVar "propFailureKindJson") (EApp (EVar "propResultFailureKind") (EVar "p")))) (ETuple (ELit (LString "seed")) (EApp (EVar "JInt") (EApp (EVar "propResultSeed") (EVar "p")))) (ETuple (ELit (LString "cases")) (EApp (EVar "JInt") (EApp (EVar "propResultCases") (EVar "p"))))) (EApp (EVar "issueField") (EApp (EVar "gradedPropIssue") (EVar "row")))) (EApp (EVar "pinField") (EApp (EVar "gradedPropPinDetail") (EVar "row"))))))))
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
(DTypeSig false "testReportOk" (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyCon "Bool")))))
(DFunDef false "testReportOk" ((PVar "typeError") (PVar "runs") (PVar "props")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "typeError")) (EApp (EVar "allDoctestRunsOk") (EVar "runs"))) (EApp (EVar "allPropsPass") (EVar "props"))))
(DTypeSig false "allDoctestRunsOk" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyCon "Bool")))
(DFunDef false "allDoctestRunsOk" ((PList)) (EVar "True"))
(DFunDef false "allDoctestRunsOk" ((PCons (PTuple PWild (PVar "run")) (PVar "rest"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "runFailed") (EVar "run")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "runErrors") (EVar "run")) (ELit (LInt 0)))) (EApp (EVar "allDoctestRunsOk") (EVar "rest"))))
(DTypeSig false "doctestRunEngineNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyApp (TyCon "List") (TyCon "Engine"))))
(DFunDef false "doctestRunEngineNames" ((PList)) (EListLit))
(DFunDef false "doctestRunEngineNames" ((PCons (PTuple (PVar "e") PWild) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "doctestRunEngineNames") (EVar "rest"))))
(DTypeSig false "primaryEngineName" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyCon "String")))
(DFunDef false "primaryEngineName" ((PList)) (ELit (LString "unknown")))
(DFunDef false "primaryEngineName" ((PCons (PVar "e") PWild)) (EApp (EVar "engineName") (EVar "e")))
(DTypeSig false "typeErrorField" (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typeErrorField" ((PCon "None")) (EListLit))
(DFunDef false "typeErrorField" ((PCon "Some" (PCon "TestSetupError" (PVar "errText")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EVar "errText")))))
(DFunDef false "typeErrorField" ((PCon "Some" (PCon "TestDiagnosticError" (PVar "triples")))) (EListLit (ETuple (ELit (LString "typeError")) (EApp (EVar "JString") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EDictApp "flatMap") (EVar "testDiagnosticMessages")) (EVar "triples"))))) (ETuple (ELit (LString "typeDiagnostics")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "testDiagnosticFile")) (EVar "triples"))))))
(DTypeSig false "testDiagnosticMessages" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "testDiagnosticMessages" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild)) (EVar "message"))) (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags"))))
(DTypeSig false "testDiagnosticFile" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "testDiagnosticFile" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig false "typecheckSkippedField" (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "typecheckSkippedField" ((PCon "False")) (EListLit))
(DFunDef false "typecheckSkippedField" ((PCon "True")) (EListLit (ETuple (ELit (LString "typecheckSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "testDeclsSkippedField" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))
(DFunDef false "testDeclsSkippedField" () (EListLit (ETuple (ELit (LString "testDeclsSkipped")) (EApp (EVar "JBool") (EVar "True")))))
(DTypeSig false "testReportJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "TestReportError")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Engine") (TyCon "RunResult"))) (TyFun (TyApp (TyCon "List") (TyCon "GradedProp")) (TyFun (TyCon "Bool") (TyCon "Json"))))))))
(DFunDef false "testReportJson" ((PVar "path") (PVar "requested") (PVar "typeError") (PVar "runs") (PVar "props") (PVar "typecheckSkipped")) (EBlock (DoLet false false (PVar "engines") (EIf (EApp (EVar "isNone") (EVar "typeError")) (EApp (EVar "doctestRunEngineNames") (EVar "runs")) (EVar "requested"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "engine")) (EApp (EVar "JString") (EApp (EVar "primaryEngineName") (EVar "engines")))) (ETuple (ELit (LString "note")) (EApp (EVar "JString") (EApp (EVar "mcpTestCaveat") (EVar "engines"))))) (EApp (EVar "typeErrorField") (EVar "typeError"))) (EApp (EVar "typecheckSkippedField") (EVar "typecheckSkipped"))) (EVar "testDeclsSkippedField")) (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "doctestsJson") (EApp (EVar "primaryDoctestRun") (EVar "runs")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "propJson")) (EVar "props")))) (ETuple (ELit (LString "summary")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "passed")) (EApp (EVar "JInt") (EBinOp "+" (EApp (EVar "runPassed") (EApp (EVar "primaryDoctestRun") (EVar "runs"))) (EApp (EVar "countPassProps") (EVar "props"))))) (ETuple (ELit (LString "failed")) (EApp (EVar "JInt") (EBinOp "+" (EBinOp "+" (EApp (EVar "runFailed") (EApp (EVar "primaryDoctestRun") (EVar "runs"))) (EApp (EVar "runErrors") (EApp (EVar "primaryDoctestRun") (EVar "runs")))) (EApp (EVar "countFailProps") (EVar "props"))))) (ETuple (ELit (LString "knownRed")) (EApp (EVar "JInt") (EApp (EVar "knownRedCountProps") (EVar "props")))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EApp (EApp (EApp (EVar "testReportOk") (EVar "typeError")) (EVar "runs")) (EVar "props")))))))))))))
(DTypeSig false "runTestTool" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))))
(DFunDef false "runTestTool" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_test: missing or invalid argument — require 'file' (string)")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "mcpTestEnginesArg") (EVar "args")) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "toolArgError") (EVar "msg"))) (arm (PCon "Ok" (PVar "engines")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_test"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "tsrc")) () (EMatch (EApp (EVar "parseResult") (EVar "tsrc")) (arm (PCon "Err" (PVar "err")) () (EBlock (DoLet false false (PVar "failure") (EApp (EVar "Some") (EApp (EVar "TestDiagnosticError") (EListLit (ETuple (EVar "path") (EVar "tsrc") (EListLit (EApp (EApp (EVar "parseErrDiag") (EVar "path")) (EVar "err")))))))) (DoExpr (EApp (EVar "failed") (EApp (EVar "TestReport") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "failure")) (EListLit)) (EListLit)) (EVar "False"))))))) (arm (PCon "Ok" (PVar "decls")) () (EBlock (DoLet false false (PTuple (PVar "typeError") (PVar "runs") (PVar "props") (PVar "_testResults") (PVar "typecheckSkipped")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runTestGradedReportParts") (EVar "engines")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "path")) (EVar "tsrc")) (EApp (EVar "desugar") (EVar "decls"))) (EVar "stdlibDir")) (ELit (LInt 100))) (EVar "None")) (EVar "False"))) (DoExpr (EApp (EApp (EVar "judged") (EApp (EVar "TestReport") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "testReportJson") (EVar "path")) (EVar "engines")) (EVar "typeError")) (EVar "runs")) (EVar "props")) (EVar "typecheckSkipped")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "testReportOk") (EVar "typeError")) (EVar "runs")) (EVar "props")))))))))))))))
(DTypeSig false "handleToolsCall" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))))))))))
(DFunDef false "handleToolsCall" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "idJson") (PVar "params") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "unknown")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isKnownTool") (EVar "name")) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "session") "syntaxState")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Unknown tool: ")) (EVar "name"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EVar "stalenessCheck") (ELit LUnit))) (DoLet false false (PVar "augmented") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "session") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "augmented"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EApp (EVar "traceOutcome") (EVar "name")) (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "responseWireSize" (TyFun (TyCon "Json") (TyCon "Int")))
(DFunDef false "responseWireSize" ((PVar "response")) (EBinOp "+" (EApp (EVar "byteLength") (EApp (EVar "render") (EVar "response"))) (ELit (LInt 1))))
(DTypeSig false "isKnownTool" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKnownTool" ((PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupTool") (EVar "name")) (EVar "mcpTools"))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "String") (TyFun (TyCon "ToolReply") (TyCon "String"))))
(DFunDef false "traceOutcome" ((PVar "name") (PVar "reply")) (EMatch (EFieldAccess (EVar "reply") "body") (arm (PCon "DiagnosticFiles" PWild) ((GBool (EBinOp "==" (EVar "name") (ELit (LString "medaka_check"))))) (ELit (LString "success"))) (arm PWild () (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "dispatchMsg" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "msg") (PVar "stalenessCheck") (PVar "serverVersion")) (EMatch (EApp (EVar "asArray") (EVar "msg")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported")))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))) (arm (PCon "None") () (EMatch (EApp (EVar "methodOf") (EVar "msg")) (arm (PCon "None") () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PCon "Some" (PVar "meth")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (DoLet false false PWild (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EVar "unit") (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))))) (DoExpr (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/cancelled"))) (EApp (EApp (EApp (EVar "recordProtocol") (EVar "trace")) (ELit (LString "cancel_requested"))) (EVar "requestId")) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "notifications/initialized"))) (EVar "unit") (EMatch (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg")) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "idJson")) () (EIf (EBinOp "==" (EVar "meth") (ELit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "session") "style")) (EApp (EVar "replyStyle") (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "msg"))) (EVar "serverVersion"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EVar "serverVersion")) (EVar "stdlibDir")) (EApp (EVar "stalenessCheck") (ELit LUnit))) (EVar "result")) (EVar "result")))))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "ping"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "shutdown"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))) (EIf (EBinOp "==" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "idJson")) (EVar "params")) (EVar "stalenessCheck")) (EVar "serverVersion")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EVar "trace")) (EVar "requestId")) (ELit (LString "protocol")))) (DoLet false false (PVar "response") (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 32601)))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "Method not found: ")) (EVar "meth"))))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response")))))))))))))))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "TraceContext") (TyFun (TyCon "String") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))))
(DFunDef false "handleLine" ((PVar "trace") (PVar "requestId") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "raw") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (EVar "unit") (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "logMcp") (EApp (EVar "stringConcat") (EListLit (ELit (LString "parse error (skipped): ")) (EVar "e"))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "msg")) (EVar "stalenessCheck")) (EVar "serverVersion"))))))))
(DTypeSig false "serveLoop" (TyFun (TyCon "TraceContext") (TyFun (TyCon "McpSession") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))))
(DFunDef false "serveLoop" ((PVar "trace") (PVar "session") (PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "staleCheck") (PVar "serverVer")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (EVar "unit")) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EVar "trace") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "handleLine") (EVar "trace")) (EVar "requestId")) (EVar "session")) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "raw")) (EVar "staleCheck")) (EVar "serverVer"))) (DoExpr (EApp (EVar "go") (ELit LUnit))))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "runMcpServer" ((PVar "runtimeSrc") (PVar "coreSrc") (PVar "stdlibDir") (PVar "stalenessCheck") (PVar "serverVersion")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoLet false false (PVar "path") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))))) (DoLet false false (PVar "settings") (EIf (EBinOp "==" (EVar "path") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))) (DoLet false false (PVar "trace") (ERecordCreate "TraceContext" ((fa "traceSettings" (EVar "settings")) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "serveLoop") (EVar "trace")) (ERecordCreate "McpSession" ((fa "syntaxState" (EApp (EVar "Ref") (EVar "emptyMcpSyntaxState"))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))) (EVar "runtimeSrc")) (EVar "coreSrc")) (EVar "stdlibDir")) (EVar "stalenessCheck")) (EVar "serverVersion")))))
