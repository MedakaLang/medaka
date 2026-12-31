# META
source_lines=386
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp.mdk — the `medaka mcp` server: a JSON-RPC 2.0 session over stdio that
-- answers coding agents.  It holds the handshake, the registry of the tools (`mcpTools`)
-- with the dispatch of a call to one, and the session loop; each tool is a module.
--
-- A message is one line of JSON, not a `Content-Length` frame as in `tools/lsp.mdk`: the
-- transport is newline-delimited, and `json.render` writes no line break.

import driver.emitter_stamp.{listenForEmitters}
import driver.interface_files.{PreludeInputs}
import driver.profile_select.{carryManifestProfile}
import driver.source_stamp.{BuildSources}
import json.{Json(..), jObject, jArray, render, parse, get, asArray, asObject}
import list.{lookup}
import string.{stripCR}
import support.util.{joinWith}
import tools.agent_symbols.{flushStores}
import tools.lsp_message.{responseMsg, errorMsg, fieldOr, fieldStr, methodOf}
import tools.mcp_check.{medakaCheckSchema, runCheckTool}
import tools.mcp_dispatch.{explainDescription, explainSchema}
import tools.mcp_edits.{renameDescription, renameReply, renameSchema}
import tools.mcp_explain.{runExplainTool}
import tools.mcp_find.{findReply, McpState(..), newMcpState}
import tools.mcp_identity.{identityRequested}
import tools.mcp_navigation.{findSchema}
import tools.mcp_notices.{stalePreludeNotice, noticedResult, attachIdentity}
import tools.mcp_reply.{ReplyStyle(..), ToolReply, replyStyle, toolArgError}
import tools.mcp_run_tests.{mcpTestDescription, medakaTestSchema, runTestTool}
import tools.mcp_schema.{argumentFault}
import tools.mcp_summary.{intField}
import tools.mcp_telemetry.{
  TraceToken, TraceContext(..), TraceSettings(..), beginCall, finishCall,
  recordProtocol
}
import tools.mcp_wire.{writeMessage, logMcp, logMcpCall, responseWireSize}
import tools.probe_transcript.{emptyInputRef}
import tools.request_id.{requestIdIn}
import types.target_profile.{selectedProfile}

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
-- client's `protocolVersion` back if the server supports it, else
-- fall back to `mcpLatestVersion` (also covers a missing/non-string field).
negotiateVersion : Json -> String
negotiateVersion params = match fieldStr "protocolVersion" params
  Some v if elem v mcpSupportedVersions => v
  _ => mcpLatestVersion

-- [serverVersion] is the bare version, without the commit and the date of the build: a
-- protocol field that changes with every commit could be pinned by no golden.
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

toolsListResult : Json
toolsListResult = jObject [("tools", jArray (map toolDescriptor mcpTools))]

-- A tool: what `tools/list` says of it and what answers a call.  Both read the one record
-- in `mcpTools`, so a tool is added by writing its module and one record there.
data McpTool = McpTool {
  name : String,
  description : String,
  schema : Json,
  answer : Ref McpState -> PreludeInputs -> Json -> <IO> ToolReply,
}

-- A description says when its tool is better than grep or a shell, not only what it
-- computes: a model reaches for those by default (#847). An agent pays for the
-- descriptions, and for the argument texts, with every request, so a rule of one argument
-- stands at that argument alone.
mcpTools : List McpTool
mcpTools = [
  McpTool {
    name = "medaka_check",
    description =
      "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`.",
    schema = medakaCheckSchema,
    answer = state => runCheckTool (!state).msSymbols,
  },
  McpTool {
    name = "medaka_find",
    description =
      "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere.",
    schema = findSchema,
    answer = findReply,
  },
  McpTool {
    name = "medaka_explain",
    description = explainDescription,
    schema = explainSchema,
    answer = _ => runExplainTool,
  },
  McpTool {
    name = "medaka_rename",
    description = renameDescription,
    schema = renameSchema,
    answer = state => renameReply (!state).msSymbols,
  },
  McpTool {
    name = "medaka_test",
    description = mcpTestDescription,
    schema = medakaTestSchema,
    answer = _ => runTestTool,
  },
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
toolDescriptor (McpTool { name, description, schema, ... }) =
  jObject
    ([
        ("name", JString name),
        ("description", JString description),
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

-- The answer of the tool [name] to the arguments [given]; `None` when there is no such
-- tool, which is an error of the protocol and not of the call.
callTool : Ref McpState ->
  PreludeInputs ->
  String ->
  Json ->
  <IO> Option ToolReply
callTool state prelude name given = match lookupTool name
  Some tool => Some (match argumentFault tool.schema given
    Some fault => toolArgError "\{name}: \{fault}"
    None => tool.answer state prelude (lineFromZero given))
  None =>
    map
      (now => toolArgError "\{name} is \{now} in this server")
      (lookup name renamedTools)

-- A caller counts lines from 1, as a file reader and `medaka check` do; what answers
-- counts them from 0, as the language server does.
lineFromZero : Json -> Json
lineFromZero args = match (asObject args, intField "line" args)
  (Some members, Some line) =>
    jObject
      (map
        ((key, value) =>
          if key == "line" then (key, JInt (line - 1)) else (key, value))
        (toList members))
  _ => args

lookupTool : String -> Option McpTool
lookupTool name = find (tool => tool.name == name) mcpTools

-- A server while it runs: what the driver gave it, and what outlives one request, which
-- is the state of the tools and the style the last `initialize` chose for results.
data Server = Server {
  prelude : PreludeInputs,
  -- asked again at each call: the sources may change while the server runs
  buildSources : Unit -> <IO> BuildSources,
  version : String,
  telemetry : TraceContext,
  state : Ref McpState,
  style : Ref ReplyStyle,
}

handleToolsCall : Server -> String -> Json -> Json -> <IO> Unit
handleToolsCall server requestId idJson params = match fieldStr "name" params
  None =>
    let token = beginCall server.telemetry requestId "unknown"
    refuse token (errorMsg idJson (-32602) "tools/call: missing 'name'")
  Some name =>
    let safeName = if isSome (lookupTool name) then name else "unknown"
    let token = beginCall server.telemetry requestId safeName
    let args = fieldOr "arguments" params
    let stdlibDir = server.prelude.pnStdlibDir
    logMcpCall "tools/call" name (render args)
    selectToolProfile stdlibDir args
    if identityRequested params then listenForEmitters ()
    match callTool server.state server.prelude name args
      None => refuse token (errorMsg idJson (-32601) "Unknown tool: \{name}")
      Some reply =>
        let sources = server.buildSources ()
        let result =
          noticedResult
              !server.style
              (identityRequested params)
              sources
              (stalePreludeNotice ())
              reply
            |> attachIdentity params server.version stdlibDir sources
        let response = responseMsg idJson result
        writeMessage response
        finishCall token (traceOutcome reply) (responseWireSize response)

-- Send [response], a protocol error, and end the call it answers.
refuse : TraceToken -> Json -> <IO> Unit
refuse token response =
  writeMessage response
  finishCall token "protocol_error" (responseWireSize response)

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

-- One decoded JSON-RPC message.  One with an `id` key is a request and gets a
-- response; one without is a notification and gets none, whatever its method.
-- The key is looked up, since an `id` of null is there.  A batch array, which this
-- transport does not take, is answered with one Invalid Request.
dispatchMsg : Server -> String -> Json -> <IO> Unit
dispatchMsg server requestId msg = match (asArray msg, methodOf msg)
  (Some _, _) =>
    let token = beginCall server.telemetry requestId "protocol"
    refuse
      token
      (errorMsg
        JNull
        (-32600)
        "Invalid Request: batch requests are not supported")
  (None, None) => logMcp "ignored: message has no string 'method' field"
  (None, Some meth) =>
    -- `handleToolsCall` logs a call with its tool and arguments
    if meth /= "tools/call" then logMcpCall meth "" ""
    match (meth, get "id" msg)
      ("notifications/cancelled", _) =>
        recordProtocol server.telemetry "cancel_requested" requestId
      ("notifications/initialized", _) | (_, None) => ()
      (_, Some idJson) =>
        answerRequest server requestId idJson (fieldOr "params" msg) meth

answerRequest : Server -> String -> Json -> Json -> String -> <IO> Unit
answerRequest server _ idJson params "initialize" =
  server.style :=
    replyStyle
      (optionOr "" (getEnv "MEDAKA_MCP_STRUCTURED") /= "")
      (fieldStr "protocolVersion" params)
  let result = initializeResultFor (negotiateVersion params) server.version
  let stdlibDir = server.prelude.pnStdlibDir
  let identified =
    if identityRequested params then
      attachIdentity
        params
        server.version
        stdlibDir
        (server.buildSources ())
        result
    else
      result
  writeMessage (responseMsg idJson identified)
answerRequest _ _ idJson _ ("ping" | "shutdown") =
  writeMessage (responseMsg idJson (jObject []))
answerRequest _ _ idJson _ "tools/list" =
  writeMessage (responseMsg idJson toolsListResult)
answerRequest server requestId idJson params "tools/call" =
  handleToolsCall server requestId idJson params
answerRequest server requestId idJson _ meth =
  let token = beginCall server.telemetry requestId "protocol"
  refuse token (errorMsg idJson (-32601) "Method not found: \{meth}")

-- Parse and dispatch one input line.  A blank line is skipped.  A line that is
-- not JSON is answered with the parse error, under the id it holds when that
-- can be read: the client that wrote it waits for an answer to that id.
handleLine : Server -> String -> String -> <IO> Unit
handleLine server requestId raw =
  let line = stripCR raw
  if line /= "" then match parse line
    Err why =>
      logMcp "parse error: \{why}"
      let token = beginCall server.telemetry requestId "protocol"
      refuse token (errorMsg (requestIdIn line) (-32700) why)
    Ok msg => dispatchMsg server requestId msg

-- The session loop: one JSON object per line until the end of stdin.
serveLoop : Server -> <IO> Unit
serveLoop server = match readLineOpt ()
  None => ()
  Some raw =>
    let counter = server.telemetry.traceCounter
    let requestId = intToString !counter
    counter := !counter + 1
    handleLine server requestId raw
    -- after the answer, so that no caller waits for the store
    flushStores (!server.state).msSymbols
    serveLoop server

-- Serve a session.  [buildSources] compares the sources with what the binary was built
-- from, and [version] is the bare version: this module sits below the driver, which
-- knows both.
export
runMcpServer : PreludeInputs ->
  (Unit -> <IO> BuildSources) ->
  String ->
  <IO> Unit
runMcpServer prelude buildSources version =
  logMcp "medaka mcp server start"
  emptyInputRef := True
  serveLoop Server {
    prelude = prelude,
    buildSources = buildSources,
    version = version,
    telemetry = TraceContext {
      traceSettings = traceSettingsOfEnv (),
      traceCounter = Ref 0,
    },
    state = Ref (newMcpState ()),
    style = Ref JsonText,
  }

traceSettingsOfEnv : Unit -> <IO> Option TraceSettings
traceSettingsOfEnv () = match getEnv "MEDAKA_MCP_TRACE"
  None | Some "" => None
  Some path => Some TraceSettings {
    tracePath = path,
    traceSession = optionOr "session" (getEnv "MEDAKA_MCP_TRACE_SESSION"),
    traceClassification =
      if getEnv "MEDAKA_MCP_TRACE_CLASS" == Some "probe" then
        "probe"
      else
        "organic",
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "flushStores" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false))))
(DUse false (UseGroup ("tools" "mcp_check") ((mem "medakaCheckSchema" false) (mem "runCheckTool" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "explainDescription" false) (mem "explainSchema" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "renameDescription" false) (mem "renameReply" false) (mem "renameSchema" false))))
(DUse false (UseGroup ("tools" "mcp_explain") ((mem "runExplainTool" false))))
(DUse false (UseGroup ("tools" "mcp_find") ((mem "findReply" false) (mem "McpState" true) (mem "newMcpState" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityRequested" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "findSchema" false))))
(DUse false (UseGroup ("tools" "mcp_notices") ((mem "stalePreludeNotice" false) (mem "noticedResult" false) (mem "attachIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyStyle" true) (mem "ToolReply" false) (mem "replyStyle" false) (mem "toolArgError" false))))
(DUse false (UseGroup ("tools" "mcp_run_tests") ((mem "mcpTestDescription" false) (mem "medakaTestSchema" false) (mem "runTestTool" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "argumentFault" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceToken" false) (mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("tools" "mcp_wire") ((mem "writeMessage" false) (mem "logMcp" false) (mem "logMcpCall" false) (mem "responseWireSize" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "emptyInputRef" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DTypeSig false "mcpSupportedVersions" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mcpSupportedVersions" () (EListLit (ELit (LString "2024-11-05")) (ELit (LString "2025-03-26")) (ELit (LString "2025-06-18")) (ELit (LString "2025-11-25"))))
(DTypeSig false "mcpLatestVersion" (TyCon "String"))
(DFunDef false "mcpLatestVersion" () (ELit (LString "2025-11-25")))
(DTypeSig false "negotiateVersion" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "negotiateVersion" ((PVar "params")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params")) (arm (PCon "Some" (PVar "v")) ((GBool (EApp (EApp (EVar "elem") (EVar "v")) (EVar "mcpSupportedVersions")))) (EVar "v")) (arm PWild () (EVar "mcpLatestVersion"))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))) (ETuple (ELit (LString "instructions")) (EApp (EVar "JString") (EVar "serverInstructions"))))))
(DTypeSig false "serverInstructions" (TyCon "String"))
(DFunDef false "serverInstructions" () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EListLit (ELit (LString "The Medaka compiler, as tools, for work on `.mdk` files. Which to call, by what you want to know:")) (ELit (LString "- Did an edit break something? medaka_check with no argument, or with the `paths` you edited where there is no git repository: it checks the files that changed and every file that depends on them in one process, and a later call checks only what changed since, which is much faster than a shell loop of `medaka check`; `fix` formats them too.")) (ELit (LString "- Where is a name used, declared or implemented? medaka_find with the `name`: it answers by binder, with the source line of each use, so it is right where grep is not, under shadowing and for names several modules declare. It says when it lacks no use, and lists the comments and strings that write the name.")) (ELit (LString "- Which exports of a file does no other file use? medaka_find with the `file` and `what: \"uses\"`, in one call.")) (ELit (LString "- Does the project or the library already have a function for this? medaka_find with a `query` of several words or of a type, such as `List a -> Int -> Option a`: it searches names, signatures and doc comments. Ask before writing one.")) (ELit (LString "- Rename something everywhere? medaka_rename: the whole project, written and checked: code, doctests, and the comments and test titles that name it.")) (ELit (LString "- Which `impl` does a call use, or what type has an expression? medaka_explain, as the typechecker decided it (`file` alone lists every dispatch of the file): reading the source gets overlapping impls, default methods and derived instances wrong.")) (ELit (LString "- Do a file's tests pass? medaka_test runs its doctests, properties and `test` blocks, as `medaka test <file>` does, and answers with the failures.")) (ELit (LString "- A string, a word of a comment, or a file that is not `.mdk`? grep: these tools read code.")) (ELit (LString "An answer that may lack something says INCOMPLETE in its first lines, before what it found. Answers are text. A place in them is `path:line:col`, as `medaka check` prints it: the line from 1, the column from 0.")))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConNamed (field "name" (TyCon "String")) (field "description" (TyCon "String")) (field "schema" (TyCon "Json")) (field "answer" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_check"))) (fa "description" (ELit (LString "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`."))) (fa "schema" (EVar "medakaCheckSchema")) (fa "answer" (ELam ((PVar "state")) (EApp (EVar "runCheckTool") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_find"))) (fa "description" (ELit (LString "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere."))) (fa "schema" (EVar "findSchema")) (fa "answer" (EVar "findReply")))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_explain"))) (fa "description" (EVar "explainDescription")) (fa "schema" (EVar "explainSchema")) (fa "answer" (ELam (PWild) (EVar "runExplainTool"))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_rename"))) (fa "description" (EVar "renameDescription")) (fa "schema" (EVar "renameSchema")) (fa "answer" (ELam ((PVar "state")) (EApp (EVar "renameReply") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_test"))) (fa "description" (EVar "mcpTestDescription")) (fa "schema" (EVar "medakaTestSchema")) (fa "answer" (ELam (PWild) (EVar "runTestTool")))))))
(DTypeSig false "renamedTools" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedTools" () (EListLit (ETuple (ELit (LString "medaka_symbols")) (ELit (LString "medaka_find, with `query` or `file`"))) (ETuple (ELit (LString "medaka_definition")) (ELit (LString "medaka_find, with `what: \"definition\"`"))) (ETuple (ELit (LString "medaka_references")) (ELit (LString "medaka_find"))) (ETuple (ELit (LString "medaka_implementations")) (ELit (LString "medaka_find, with `what: \"impls\"`"))) (ETuple (ELit (LString "medaka_type_at")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_explain_dispatch")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_fmt")) (ELit (LString "medaka_check, with `fix`"))) (ETuple (ELit (LString "medaka_lint")) (ELit (LString "medaka_check, with `lint`")))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PRec "McpTool" ((rf "name" None) (rf "description" None) (rf "schema" None)) true)) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema"))) (EIf (EApp (EApp (EVar "elem") (EVar "name")) (EVar "loadedUpFront")) (EListLit (ETuple (ELit (LString "_meta")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "anthropic/alwaysLoad")) (EApp (EVar "JBool") (EVar "True"))))))) (EListLit)))))
(DTypeSig false "loadedUpFront" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loadedUpFront" () (EListLit (ELit (LString "medaka_check")) (ELit (LString "medaka_find"))))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "prelude") (PVar "name") (PVar "given")) (EMatch (EApp (EVar "lookupTool") (EVar "name")) (arm (PCon "Some" (PVar "tool")) () (EApp (EVar "Some") (EMatch (EApp (EApp (EVar "argumentFault") (EFieldAccess (EVar "tool") "schema")) (EVar "given")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EApp (EFieldAccess (EVar "tool") "answer") (EVar "state")) (EVar "prelude")) (EApp (EVar "lineFromZero") (EVar "given"))))))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "now")) (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "now"))) (ELit (LString " in this server")))))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "renamedTools"))))))
(DTypeSig false "lineFromZero" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "lineFromZero" ((PVar "args")) (EMatch (ETuple (EApp (EVar "asObject") (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "members")) (PCon "Some" (PVar "line"))) () (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EIf (EBinOp "==" (EVar "key") (ELit (LString "line"))) (ETuple (EVar "key") (EApp (EVar "JInt") (EBinOp "-" (EVar "line") (ELit (LInt 1))))) (ETuple (EVar "key") (EVar "value"))))) (EApp (EVar "toList") (EVar "members"))))) (arm PWild () (EVar "args"))))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "McpTool"))))
(DFunDef false "lookupTool" ((PVar "name")) (EApp (EApp (EVar "find") (ELam ((PVar "tool")) (EBinOp "==" (EFieldAccess (EVar "tool") "name") (EVar "name")))) (EVar "mcpTools")))
(DData Private "Server" () ((variant "Server" (ConNamed (field "prelude" (TyCon "PreludeInputs")) (field "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources")))) (field "version" (TyCon "String")) (field "telemetry" (TyCon "TraceContext")) (field "state" (TyApp (TyCon "Ref") (TyCon "McpState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DTypeSig false "handleToolsCall" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleToolsCall" ((PVar "server") (PVar "requestId") (PVar "idJson") (PVar "params")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "unknown")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'"))))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isSome") (EApp (EVar "lookupTool") (EVar "name"))) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "server") "prelude") "pnStdlibDir")) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EVar "listenForEmitters") (ELit LUnit)) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "server") "state")) (EFieldAccess (EVar "server") "prelude")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown tool: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EFieldAccess (EVar "server") "buildSources") (ELit LUnit))) (DoLet false false (PVar "result") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "server") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EFieldAccess (EVar "server") "version")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EVar "traceOutcome") (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "refuse" (TyFun (TyCon "TraceToken") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuse" ((PVar "token") (PVar "response")) (EBlock (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response"))))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "ToolReply") (TyCon "String")))
(DFunDef false "traceOutcome" ((PVar "reply")) (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "dispatchMsg" ((PVar "server") (PVar "requestId") (PVar "msg")) (EMatch (ETuple (EApp (EVar "asArray") (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" PWild) PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "meth"))) () (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit))) (DoExpr (EMatch (ETuple (EVar "meth") (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg"))) (arm (PTuple (PLit (LString "notifications/cancelled")) PWild) () (EApp (EApp (EApp (EVar "recordProtocol") (EFieldAccess (EVar "server") "telemetry")) (ELit (LString "cancel_requested"))) (EVar "requestId"))) (arm (POr (PTuple (PLit (LString "notifications/initialized")) PWild) (PTuple PWild (PCon "None"))) () (ELit LUnit)) (arm (PTuple PWild (PCon "Some" (PVar "idJson"))) () (EApp (EApp (EApp (EApp (EApp (EVar "answerRequest") (EVar "server")) (EVar "requestId")) (EVar "idJson")) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (EVar "meth")))))))))
(DTypeSig false "answerRequest" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "answerRequest" ((PVar "server") PWild (PVar "idJson") (PVar "params") (PLit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "server") "style")) (EApp (EApp (EVar "replyStyle") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_STRUCTURED")))) (ELit (LString "")))) (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "params"))) (EFieldAccess (EVar "server") "version"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "server") "prelude") "pnStdlibDir")) (DoLet false false (PVar "identified") (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EFieldAccess (EVar "server") "version")) (EVar "stdlibDir")) (EApp (EFieldAccess (EVar "server") "buildSources") (ELit LUnit))) (EVar "result")) (EVar "result"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "identified"))))))
(DFunDef false "answerRequest" (PWild PWild (PVar "idJson") PWild (POr (PLit (LString "ping")) (PLit (LString "shutdown")))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))))
(DFunDef false "answerRequest" (PWild PWild (PVar "idJson") PWild (PLit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))))
(DFunDef false "answerRequest" ((PVar "server") (PVar "requestId") (PVar "idJson") (PVar "params") (PLit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "server")) (EVar "requestId")) (EVar "idJson")) (EVar "params")))
(DFunDef false "answerRequest" ((PVar "server") (PVar "requestId") (PVar "idJson") PWild (PVar "meth")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString ""))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleLine" ((PVar "server") (PVar "requestId") (PVar "raw")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "/=" (EVar "line") (ELit (LString ""))) (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logMcp") (EBinOp "++" (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "line"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "server")) (EVar "requestId")) (EVar "msg")))) (ELit LUnit)))))
(DTypeSig false "serveLoop" (TyFun (TyCon "Server") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "serveLoop" ((PVar "server")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EFieldAccess (EVar "server") "telemetry") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "handleLine") (EVar "server")) (EVar "requestId")) (EVar "raw"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EUnOp "!" (EFieldAccess (EVar "server") "state")) "msSymbols"))) (DoExpr (EApp (EVar "serveLoop") (EVar "server")))))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runMcpServer" ((PVar "prelude") (PVar "buildSources") (PVar "version")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "emptyInputRef")) (EVar "True"))) (DoExpr (EApp (EVar "serveLoop") (ERecordCreate "Server" ((fa "prelude" (EVar "prelude")) (fa "buildSources" (EVar "buildSources")) (fa "version" (EVar "version")) (fa "telemetry" (ERecordCreate "TraceContext" ((fa "traceSettings" (EApp (EVar "traceSettingsOfEnv") (ELit LUnit))) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (fa "state" (EApp (EVar "Ref") (EApp (EVar "newMcpState") (ELit LUnit)))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))))))
(DTypeSig false "traceSettingsOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TraceSettings")))))
(DFunDef false "traceSettingsOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (EVar "None")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asArray" false) (mem "asObject" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "stripCR" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "flushStores" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "responseMsg" false) (mem "errorMsg" false) (mem "fieldOr" false) (mem "fieldStr" false) (mem "methodOf" false))))
(DUse false (UseGroup ("tools" "mcp_check") ((mem "medakaCheckSchema" false) (mem "runCheckTool" false))))
(DUse false (UseGroup ("tools" "mcp_dispatch") ((mem "explainDescription" false) (mem "explainSchema" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "renameDescription" false) (mem "renameReply" false) (mem "renameSchema" false))))
(DUse false (UseGroup ("tools" "mcp_explain") ((mem "runExplainTool" false))))
(DUse false (UseGroup ("tools" "mcp_find") ((mem "findReply" false) (mem "McpState" true) (mem "newMcpState" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityRequested" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "findSchema" false))))
(DUse false (UseGroup ("tools" "mcp_notices") ((mem "stalePreludeNotice" false) (mem "noticedResult" false) (mem "attachIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyStyle" true) (mem "ToolReply" false) (mem "replyStyle" false) (mem "toolArgError" false))))
(DUse false (UseGroup ("tools" "mcp_run_tests") ((mem "mcpTestDescription" false) (mem "medakaTestSchema" false) (mem "runTestTool" false))))
(DUse false (UseGroup ("tools" "mcp_schema") ((mem "argumentFault" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "intField" false))))
(DUse false (UseGroup ("tools" "mcp_telemetry") ((mem "TraceToken" false) (mem "TraceContext" true) (mem "TraceSettings" true) (mem "beginCall" false) (mem "finishCall" false) (mem "recordProtocol" false))))
(DUse false (UseGroup ("tools" "mcp_wire") ((mem "writeMessage" false) (mem "logMcp" false) (mem "logMcpCall" false) (mem "responseWireSize" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "emptyInputRef" false))))
(DUse false (UseGroup ("tools" "request_id") ((mem "requestIdIn" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DTypeSig false "mcpSupportedVersions" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "mcpSupportedVersions" () (EListLit (ELit (LString "2024-11-05")) (ELit (LString "2025-03-26")) (ELit (LString "2025-06-18")) (ELit (LString "2025-11-25"))))
(DTypeSig false "mcpLatestVersion" (TyCon "String"))
(DFunDef false "mcpLatestVersion" () (ELit (LString "2025-11-25")))
(DTypeSig false "negotiateVersion" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "negotiateVersion" ((PVar "params")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params")) (arm (PCon "Some" (PVar "v")) ((GBool (EApp (EApp (EDictApp "elem") (EVar "v")) (EVar "mcpSupportedVersions")))) (EVar "v")) (arm PWild () (EVar "mcpLatestVersion"))))
(DTypeSig false "initializeResultFor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Json"))))
(DFunDef false "initializeResultFor" ((PVar "protocolVersion") (PVar "serverVersion")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "protocolVersion")) (EApp (EVar "JString") (EVar "protocolVersion"))) (ETuple (ELit (LString "capabilities")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jObject") (EListLit)))))) (ETuple (ELit (LString "serverInfo")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "serverVersion")))))) (ETuple (ELit (LString "instructions")) (EApp (EVar "JString") (EVar "serverInstructions"))))))
(DTypeSig false "serverInstructions" (TyCon "String"))
(DFunDef false "serverInstructions" () (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EListLit (ELit (LString "The Medaka compiler, as tools, for work on `.mdk` files. Which to call, by what you want to know:")) (ELit (LString "- Did an edit break something? medaka_check with no argument, or with the `paths` you edited where there is no git repository: it checks the files that changed and every file that depends on them in one process, and a later call checks only what changed since, which is much faster than a shell loop of `medaka check`; `fix` formats them too.")) (ELit (LString "- Where is a name used, declared or implemented? medaka_find with the `name`: it answers by binder, with the source line of each use, so it is right where grep is not, under shadowing and for names several modules declare. It says when it lacks no use, and lists the comments and strings that write the name.")) (ELit (LString "- Which exports of a file does no other file use? medaka_find with the `file` and `what: \"uses\"`, in one call.")) (ELit (LString "- Does the project or the library already have a function for this? medaka_find with a `query` of several words or of a type, such as `List a -> Int -> Option a`: it searches names, signatures and doc comments. Ask before writing one.")) (ELit (LString "- Rename something everywhere? medaka_rename: the whole project, written and checked: code, doctests, and the comments and test titles that name it.")) (ELit (LString "- Which `impl` does a call use, or what type has an expression? medaka_explain, as the typechecker decided it (`file` alone lists every dispatch of the file): reading the source gets overlapping impls, default methods and derived instances wrong.")) (ELit (LString "- Do a file's tests pass? medaka_test runs its doctests, properties and `test` blocks, as `medaka test <file>` does, and answers with the failures.")) (ELit (LString "- A string, a word of a comment, or a file that is not `.mdk`? grep: these tools read code.")) (ELit (LString "An answer that may lack something says INCOMPLETE in its first lines, before what it found. Answers are text. A place in them is `path:line:col`, as `medaka check` prints it: the line from 1, the column from 0.")))))
(DTypeSig false "toolsListResult" (TyCon "Json"))
(DFunDef false "toolsListResult" () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "tools")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "toolDescriptor")) (EVar "mcpTools")))))))
(DData Private "McpTool" () ((variant "McpTool" (ConNamed (field "name" (TyCon "String")) (field "description" (TyCon "String")) (field "schema" (TyCon "Json")) (field "answer" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))))) ())
(DTypeSig false "mcpTools" (TyApp (TyCon "List") (TyCon "McpTool")))
(DFunDef false "mcpTools" () (EListLit (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_check"))) (fa "description" (ELit (LString "Type-check Medaka: diagnostics as `path:line:col`, with codes and help. With no argument it checks your change: the .mdk files that differ from the last commit and every file of their project that depends on them, in one process, and it names the tests that reach them. Call it after an edit, instead of `medaka check` in a shell loop. Or give `paths`, checked with the files that depend on them, or `source`."))) (fa "schema" (EVar "medakaCheckSchema")) (fa "answer" (ELam ((PVar "state")) (EApp (EVar "runCheckTool") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_find"))) (fa "description" (ELit (LString "Find by meaning, not by spelling. `name`: where it is declared and every use of it in the project, each with its source line: right under shadowing, aliases and equal names, where grep is not. The answer says when it lacks no use, and lists the comments and strings that write the name, so no grep need follow it. `what` narrows that to the definition or to `impl`s. `query`: declarations by a part of their name. `file` alone: its outline; `file` with `what: \"uses\"`: how much the other files use each of its exports, and which they use nowhere."))) (fa "schema" (EVar "findSchema")) (fa "answer" (EVar "findReply")))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_explain"))) (fa "description" (EVar "explainDescription")) (fa "schema" (EVar "explainSchema")) (fa "answer" (ELam (PWild) (EVar "runExplainTool"))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_rename"))) (fa "description" (EVar "renameDescription")) (fa "schema" (EVar "renameSchema")) (fa "answer" (ELam ((PVar "state")) (EApp (EVar "renameReply") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")))))) (ERecordCreate "McpTool" ((fa "name" (ELit (LString "medaka_test"))) (fa "description" (EVar "mcpTestDescription")) (fa "schema" (EVar "medakaTestSchema")) (fa "answer" (ELam (PWild) (EVar "runTestTool")))))))
(DTypeSig false "renamedTools" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "renamedTools" () (EListLit (ETuple (ELit (LString "medaka_symbols")) (ELit (LString "medaka_find, with `query` or `file`"))) (ETuple (ELit (LString "medaka_definition")) (ELit (LString "medaka_find, with `what: \"definition\"`"))) (ETuple (ELit (LString "medaka_references")) (ELit (LString "medaka_find"))) (ETuple (ELit (LString "medaka_implementations")) (ELit (LString "medaka_find, with `what: \"impls\"`"))) (ETuple (ELit (LString "medaka_type_at")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_explain_dispatch")) (ELit (LString "medaka_explain"))) (ETuple (ELit (LString "medaka_fmt")) (ELit (LString "medaka_check, with `fix`"))) (ETuple (ELit (LString "medaka_lint")) (ELit (LString "medaka_check, with `lint`")))))
(DTypeSig false "toolDescriptor" (TyFun (TyCon "McpTool") (TyCon "Json")))
(DFunDef false "toolDescriptor" ((PRec "McpTool" ((rf "name" None) (rf "description" None) (rf "schema" None)) true)) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description"))) (ETuple (ELit (LString "inputSchema")) (EVar "schema"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "name")) (EVar "loadedUpFront")) (EListLit (ETuple (ELit (LString "_meta")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "anthropic/alwaysLoad")) (EApp (EVar "JBool") (EVar "True"))))))) (EListLit)))))
(DTypeSig false "loadedUpFront" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "loadedUpFront" () (EListLit (ELit (LString "medaka_check")) (ELit (LString "medaka_find"))))
(DTypeSig false "callTool" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "ToolReply"))))))))
(DFunDef false "callTool" ((PVar "state") (PVar "prelude") (PVar "name") (PVar "given")) (EMatch (EApp (EVar "lookupTool") (EVar "name")) (arm (PCon "Some" (PVar "tool")) () (EApp (EVar "Some") (EMatch (EApp (EApp (EVar "argumentFault") (EFieldAccess (EVar "tool") "schema")) (EVar "given")) (arm (PCon "Some" (PVar "fault")) () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EApp (EFieldAccess (EVar "tool") "answer") (EVar "state")) (EVar "prelude")) (EApp (EVar "lineFromZero") (EVar "given"))))))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "now")) (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is "))) (EApp (EVar "$core.display") (EVar "now"))) (ELit (LString " in this server")))))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "renamedTools"))))))
(DTypeSig false "lineFromZero" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "lineFromZero" ((PVar "args")) (EMatch (ETuple (EApp (EVar "asObject") (EVar "args")) (EApp (EApp (EVar "intField") (ELit (LString "line"))) (EVar "args"))) (arm (PTuple (PCon "Some" (PVar "members")) (PCon "Some" (PVar "line"))) () (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EIf (EBinOp "==" (EVar "key") (ELit (LString "line"))) (ETuple (EVar "key") (EApp (EVar "JInt") (EBinOp "-" (EVar "line") (ELit (LInt 1))))) (ETuple (EVar "key") (EVar "value"))))) (EApp (EMethodRef "toList") (EVar "members"))))) (arm PWild () (EVar "args"))))
(DTypeSig false "lookupTool" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "McpTool"))))
(DFunDef false "lookupTool" ((PVar "name")) (EApp (EApp (EDictApp "find") (ELam ((PVar "tool")) (EBinOp "==" (EFieldAccess (EVar "tool") "name") (EVar "name")))) (EVar "mcpTools")))
(DData Private "Server" () ((variant "Server" (ConNamed (field "prelude" (TyCon "PreludeInputs")) (field "buildSources" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources")))) (field "version" (TyCon "String")) (field "telemetry" (TyCon "TraceContext")) (field "state" (TyApp (TyCon "Ref") (TyCon "McpState"))) (field "style" (TyApp (TyCon "Ref") (TyCon "ReplyStyle")))))) ())
(DTypeSig false "handleToolsCall" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "handleToolsCall" ((PVar "server") (PVar "requestId") (PVar "idJson") (PVar "params")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "name"))) (EVar "params")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "unknown")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32602)))) (ELit (LString "tools/call: missing 'name'"))))))) (arm (PCon "Some" (PVar "name")) () (EBlock (DoLet false false (PVar "safeName") (EIf (EApp (EVar "isSome") (EApp (EVar "lookupTool") (EVar "name"))) (EVar "name") (ELit (LString "unknown")))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (EVar "safeName"))) (DoLet false false (PVar "args") (EApp (EApp (EVar "fieldOr") (ELit (LString "arguments"))) (EVar "params"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "server") "prelude") "pnStdlibDir")) (DoExpr (EApp (EApp (EApp (EVar "logMcpCall") (ELit (LString "tools/call"))) (EVar "name")) (EApp (EVar "render") (EVar "args")))) (DoExpr (EApp (EApp (EVar "selectToolProfile") (EVar "stdlibDir")) (EVar "args"))) (DoExpr (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EVar "listenForEmitters") (ELit LUnit)) (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "callTool") (EFieldAccess (EVar "server") "state")) (EFieldAccess (EVar "server") "prelude")) (EVar "name")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Unknown tool: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "reply")) () (EBlock (DoLet false false (PVar "sources") (EApp (EFieldAccess (EVar "server") "buildSources") (ELit LUnit))) (DoLet false false (PVar "result") (EBinOp "|>" (EApp (EApp (EApp (EApp (EApp (EVar "noticedResult") (EUnOp "!" (EFieldAccess (EVar "server") "style"))) (EApp (EVar "identityRequested") (EVar "params"))) (EVar "sources")) (EApp (EVar "stalePreludeNotice") (ELit LUnit))) (EVar "reply")) (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EFieldAccess (EVar "server") "version")) (EVar "stdlibDir")) (EVar "sources")))) (DoLet false false (PVar "response") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "result"))) (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (EApp (EVar "traceOutcome") (EVar "reply"))) (EApp (EVar "responseWireSize") (EVar "response"))))))))))))
(DTypeSig false "refuse" (TyFun (TyCon "TraceToken") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "refuse" ((PVar "token") (PVar "response")) (EBlock (DoExpr (EApp (EVar "writeMessage") (EVar "response"))) (DoExpr (EApp (EApp (EApp (EVar "finishCall") (EVar "token")) (ELit (LString "protocol_error"))) (EApp (EVar "responseWireSize") (EVar "response"))))))
(DTypeSig false "traceOutcome" (TyFun (TyCon "ToolReply") (TyCon "String")))
(DFunDef false "traceOutcome" ((PVar "reply")) (EIf (EFieldAccess (EVar "reply") "isError") (ELit (LString "tool_error")) (ELit (LString "success"))))
(DTypeSig false "selectToolProfile" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "selectToolProfile" ((PVar "stdlibDir") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "Some" (PVar "path")) () (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and medaka_check reports it"))) (EApp (EApp (EVar "carryManifestProfile") (EVar "stdlibDir")) (EVar "path")))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None")))))
(DTypeSig false "dispatchMsg" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "dispatchMsg" ((PVar "server") (PVar "requestId") (PVar "msg")) (EMatch (ETuple (EApp (EVar "asArray") (EVar "msg")) (EApp (EVar "methodOf") (EVar "msg"))) (arm (PTuple (PCon "Some" PWild) PWild) () (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "JNull")) (EUnOp "-" (ELit (LInt 32600)))) (ELit (LString "Invalid Request: batch requests are not supported"))))))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "logMcp") (ELit (LString "ignored: message has no string 'method' field")))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "meth"))) () (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "meth") (ELit (LString "tools/call"))) (EApp (EApp (EApp (EVar "logMcpCall") (EVar "meth")) (ELit (LString ""))) (ELit (LString ""))) (ELit LUnit))) (DoExpr (EMatch (ETuple (EVar "meth") (EApp (EApp (EVar "get") (ELit (LString "id"))) (EVar "msg"))) (arm (PTuple (PLit (LString "notifications/cancelled")) PWild) () (EApp (EApp (EApp (EVar "recordProtocol") (EFieldAccess (EVar "server") "telemetry")) (ELit (LString "cancel_requested"))) (EVar "requestId"))) (arm (POr (PTuple (PLit (LString "notifications/initialized")) PWild) (PTuple PWild (PCon "None"))) () (ELit LUnit)) (arm (PTuple PWild (PCon "Some" (PVar "idJson"))) () (EApp (EApp (EApp (EApp (EApp (EVar "answerRequest") (EVar "server")) (EVar "requestId")) (EVar "idJson")) (EApp (EApp (EVar "fieldOr") (ELit (LString "params"))) (EVar "msg"))) (EVar "meth")))))))))
(DTypeSig false "answerRequest" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "answerRequest" ((PVar "server") PWild (PVar "idJson") (PVar "params") (PLit (LString "initialize"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "server") "style")) (EApp (EApp (EVar "replyStyle") (EBinOp "/=" (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_STRUCTURED")))) (ELit (LString "")))) (EApp (EApp (EVar "fieldStr") (ELit (LString "protocolVersion"))) (EVar "params"))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "initializeResultFor") (EApp (EVar "negotiateVersion") (EVar "params"))) (EFieldAccess (EVar "server") "version"))) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EFieldAccess (EVar "server") "prelude") "pnStdlibDir")) (DoLet false false (PVar "identified") (EIf (EApp (EVar "identityRequested") (EVar "params")) (EApp (EApp (EApp (EApp (EApp (EVar "attachIdentity") (EVar "params")) (EFieldAccess (EVar "server") "version")) (EVar "stdlibDir")) (EApp (EFieldAccess (EVar "server") "buildSources") (ELit LUnit))) (EVar "result")) (EVar "result"))) (DoExpr (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "identified"))))))
(DFunDef false "answerRequest" (PWild PWild (PVar "idJson") PWild (POr (PLit (LString "ping")) (PLit (LString "shutdown")))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EApp (EVar "jObject") (EListLit)))))
(DFunDef false "answerRequest" (PWild PWild (PVar "idJson") PWild (PLit (LString "tools/list"))) (EApp (EVar "writeMessage") (EApp (EApp (EVar "responseMsg") (EVar "idJson")) (EVar "toolsListResult"))))
(DFunDef false "answerRequest" ((PVar "server") (PVar "requestId") (PVar "idJson") (PVar "params") (PLit (LString "tools/call"))) (EApp (EApp (EApp (EApp (EVar "handleToolsCall") (EVar "server")) (EVar "requestId")) (EVar "idJson")) (EVar "params")))
(DFunDef false "answerRequest" ((PVar "server") (PVar "requestId") (PVar "idJson") PWild (PVar "meth")) (EBlock (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EVar "idJson")) (EUnOp "-" (ELit (LInt 32601)))) (EBinOp "++" (EBinOp "++" (ELit (LString "Method not found: ")) (EApp (EVar "$core.display") (EVar "meth"))) (ELit (LString ""))))))))
(DTypeSig false "handleLine" (TyFun (TyCon "Server") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "handleLine" ((PVar "server") (PVar "requestId") (PVar "raw")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "stripCR") (EVar "raw"))) (DoExpr (EIf (EBinOp "/=" (EVar "line") (ELit (LString ""))) (EMatch (EApp (EVar "parse") (EVar "line")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "logMcp") (EBinOp "++" (EBinOp "++" (ELit (LString "parse error: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoLet false false (PVar "token") (EApp (EApp (EApp (EVar "beginCall") (EFieldAccess (EVar "server") "telemetry")) (EVar "requestId")) (ELit (LString "protocol")))) (DoExpr (EApp (EApp (EVar "refuse") (EVar "token")) (EApp (EApp (EApp (EVar "errorMsg") (EApp (EVar "requestIdIn") (EVar "line"))) (EUnOp "-" (ELit (LInt 32700)))) (EVar "why")))))) (arm (PCon "Ok" (PVar "msg")) () (EApp (EApp (EApp (EVar "dispatchMsg") (EVar "server")) (EVar "requestId")) (EVar "msg")))) (ELit LUnit)))))
(DTypeSig false "serveLoop" (TyFun (TyCon "Server") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "serveLoop" ((PVar "server")) (EMatch (EApp (EVar "readLineOpt") (ELit LUnit)) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "raw")) () (EBlock (DoLet false false (PVar "counter") (EFieldAccess (EFieldAccess (EVar "server") "telemetry") "traceCounter")) (DoLet false false (PVar "requestId") (EApp (EVar "intToString") (EUnOp "!" (EVar "counter")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "counter")) (EBinOp "+" (EUnOp "!" (EVar "counter")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "handleLine") (EVar "server")) (EVar "requestId")) (EVar "raw"))) (DoExpr (EApp (EVar "flushStores") (EFieldAccess (EUnOp "!" (EFieldAccess (EVar "server") "state")) "msSymbols"))) (DoExpr (EApp (EVar "serveLoop") (EVar "server")))))))
(DTypeSig true "runMcpServer" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "runMcpServer" ((PVar "prelude") (PVar "buildSources") (PVar "version")) (EBlock (DoExpr (EApp (EVar "logMcp") (ELit (LString "medaka mcp server start")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "emptyInputRef")) (EVar "True"))) (DoExpr (EApp (EVar "serveLoop") (ERecordCreate "Server" ((fa "prelude" (EVar "prelude")) (fa "buildSources" (EVar "buildSources")) (fa "version" (EVar "version")) (fa "telemetry" (ERecordCreate "TraceContext" ((fa "traceSettings" (EApp (EVar "traceSettingsOfEnv") (ELit LUnit))) (fa "traceCounter" (EApp (EVar "Ref") (ELit (LInt 0))))))) (fa "state" (EApp (EVar "Ref") (EApp (EVar "newMcpState") (ELit LUnit)))) (fa "style" (EApp (EVar "Ref") (EVar "JsonText")))))))))
(DTypeSig false "traceSettingsOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TraceSettings")))))
(DFunDef false "traceSettingsOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE"))) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (EVar "None")) (arm (PCon "Some" (PVar "path")) () (EApp (EVar "Some") (ERecordCreate "TraceSettings" ((fa "tracePath" (EVar "path")) (fa "traceSession" (EApp (EApp (EVar "optionOr") (ELit (LString "session"))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_SESSION"))))) (fa "traceClassification" (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MCP_TRACE_CLASS"))) (EApp (EVar "Some") (ELit (LString "probe")))) (ELit (LString "probe")) (ELit (LString "organic"))))))))))
