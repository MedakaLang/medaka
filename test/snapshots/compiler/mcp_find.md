# META
source_lines=229
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_find.mdk — the MCP tool `medaka_find`: which of its answers the
-- arguments ask for, the outline of a file, and the parses kept for the next one.

import driver.interface_files.{PreludeInputs}
import driver.parse_diag_adapter.{parseDiagnosticToDiag}
import frontend.recovery_result.{
  SourceExtent(..), InvalidReason(..), RecoveryStop(..),
  RecoveryCompleteness(..), invalidExtent, invalidReason, invalidRegions,
  recoveredDiagnostics, recoveredCompleteness
}
import frontend.syntax_source.{syntaxSourceText}
import json.{Json(..), jObject, jArray, get}
import list.{take, lookup}
import support.source_index.{
  SourceIndex, offsetToUtf16Position, sourceEndUtf16Position
}
import tools.agent_rename.{wordMentions}
import tools.agent_symbols.{Session, newSession}
import tools.lsp_diagnostics.{diagnosticJsonOr}
import tools.lsp_message.{fieldStr}
import tools.lsp_placement.{uriOfPath}
import tools.mcp_edits.{defaultLimit}
import tools.mcp_navigation.{
  asksForSearch, definitionReply, fileUsesReply, implementationsReply,
  referencesReply, searchReply
}
import tools.mcp_reply.{
  ReplyBody(..), ToolReply, succeeded, toolArgError, cannotReadFile
}
import tools.rename_check.{fieldReaders}
import tools.snapshot_syntax.{
  PreparedSyntax, parseSnapshotSyntax, snapshotSyntaxResult,
  snapshotSyntaxSnapshot, snapshotSyntaxSource, defaultParseOptions
}
import tools.source_snapshot.{
  SourceRevision(..), SourceSnapshot(..), SnapshotId(..)
}
import tools.syntax_cache.{
  SyntaxCache, emptySyntaxCache, defaultSyntaxCacheLimits, lookupSyntax,
  insertSyntax
}
import tools.syntax_queries.{symbolsFromRecovered, jPosition}

navigated : (Json -> ReplyBody) -> Result String Json -> ToolReply
navigated body (Ok json) = succeeded (body json)
navigated _ (Err message) = toolArgError message

-- medaka_find: a name's declaration and uses, declarations by a part of their name,
-- or a file's outline.
export
findReply : Ref McpState -> PreludeInputs -> Json -> <IO> ToolReply
findReply state toolchain args =
  let stdlibDir = toolchain.pnStdlibDir
  let session = (!state).msSymbols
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

-- What outlives one call: the syntax of the last files outlined, with the number each
-- one's text was given, and the session of the symbol index.
public export data McpState = McpState {
  msSyntax : SyntaxCache,
  msGenerations : List (String, Int),
  msNextGeneration : Int,
  msSymbols : Session,
}

export
newMcpState : Unit -> McpState
newMcpState () = McpState {
  msSyntax = emptySyntaxCache defaultSyntaxCacheLimits,
  msGenerations = [],
  msNextGeneration = 0,
  msSymbols = newSession (),
}

-- The syntax of [src], the text of the file at [path], with its revision: the one kept
-- of the file while its text is the same, else a new parse, which is then kept.
mcpPrepared : Ref McpState ->
  String ->
  String ->
  <IO> (SourceRevision, PreparedSyntax)
mcpPrepared state path src =
  let uri = uriOfPath path
  let held = !state
  let found = do
    generation <- lookup uri held.msGenerations
    prepared <- lookupSyntax
      (SnapshotId uri generation)
      None
      defaultParseOptions
      held.msSyntax
    syntax <- snapshotSyntaxSource prepared
    if syntaxSourceText syntax == src then Some (generation, prepared) else None
  match found
    Some (generation, prepared) =>
      (SourceRevision uri None generation src, prepared)
    None =>
      let revision = SourceRevision uri None held.msNextGeneration src
      let prepared = parseSnapshotSyntax revision
      let others = filter ((key, _) => key /= uri) held.msGenerations
      state := { held |
        msSyntax = insertSyntax defaultParseOptions prepared held.msSyntax,
        msGenerations = take 4 ((uri, held.msNextGeneration) :: others),
        msNextGeneration = held.msNextGeneration + 1,
      }
      (revision, prepared)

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

runSymbolsCached : Ref McpState -> String -> Json -> <IO> ToolReply
runSymbolsCached state stdlibDir args =
  if asksForSearch args then
    navigated SearchAnswer (searchReply (!state).msSymbols stdlibDir args)
  else
    outlineFile state args

outlineFile : Ref McpState -> Json -> <IO> ToolReply
outlineFile state args = match fieldStr "file" args
  None =>
    toolArgError
      "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project"
  Some path => match readFile path
    Err e => cannotReadFile "medaka_find" path e
    Ok src =>
      let (revision, prepared) = mcpPrepared state path src
      symbolsResult path src revision prepared
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "lookup" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToUtf16Position" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "wordMentions" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "defaultLimit" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "asksForSearch" false) (mem "definitionReply" false) (mem "fileUsesReply" false) (mem "implementationsReply" false) (mem "referencesReply" false) (mem "searchReply" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "fieldReaders" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DTypeSig false "navigated" (TyFun (TyFun (TyCon "Json") (TyCon "ReplyBody")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "ToolReply"))))
(DFunDef false "navigated" ((PVar "body") (PCon "Ok" (PVar "json"))) (EApp (EVar "succeeded") (EApp (EVar "body") (EVar "json"))))
(DFunDef false "navigated" (PWild (PCon "Err" (PVar "message"))) (EApp (EVar "toolArgError") (EVar "message")))
(DTypeSig true "findReply" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "findReply" ((PVar "state") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "session") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")) (DoLet false true (PVar "isGiven") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull")) (PCon "Some" (PCon "JString" (PLit (LString ""))))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isGiven")) (EListLit (ELit (LString "name")) (ELit (LString "line")) (ELit (LString "handle"))))) (EIf (EBinOp "&&" (EApp (EVar "isGiven") (ELit (LString "file"))) (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args")) (EApp (EVar "Some") (ELit (LString "uses"))))) (EMatch (EApp (EApp (EApp (EVar "fileUsesReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EIf (EBinOp "||" (EApp (EVar "isGiven") (ELit (LString "query"))) (EApp (EVar "isGiven") (ELit (LString "file")))) (EApp (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "stdlibDir")) (EVar "args")) (EApp (EVar "toolArgError") (ELit (LString "medaka_find: give a `name`, a `query`, or a `file` to outline"))))) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString "uses"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args"))) (arm (PLit (LString "uses")) () (EApp (EApp (EVar "navigated") (EVar "ReferencesAnswer")) (EApp (EApp (EApp (EApp (EApp (EVar "referencesReply") (ELam ((PVar "snap")) (EApp (EApp (EApp (EVar "fieldReaders") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")))) (EVar "wordMentions")) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "definition")) () (EApp (EApp (EVar "navigated") (EVar "DefinitionAnswer")) (EApp (EApp (EApp (EVar "definitionReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "impls")) () (EApp (EApp (EVar "navigated") (EVar "ImplementationsAnswer")) (EApp (EApp (EApp (EVar "implementationsReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PVar "other") () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: `what` is \"uses\", \"definition\" or \"impls\", not \"")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "\""))))))))))
(DData Public "McpState" () ((variant "McpState" (ConNamed (field "msSyntax" (TyCon "SyntaxCache")) (field "msGenerations" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "msNextGeneration" (TyCon "Int")) (field "msSymbols" (TyCon "Session"))))) ())
(DTypeSig true "newMcpState" (TyFun (TyCon "Unit") (TyCon "McpState")))
(DFunDef false "newMcpState" ((PLit LUnit)) (ERecordCreate "McpState" ((fa "msSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "msGenerations" (EListLit)) (fa "msNextGeneration" (ELit (LInt 0))) (fa "msSymbols" (EApp (EVar "newSession") (ELit LUnit))))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "held") "msGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "held") "msSyntax"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EFieldAccess (EVar "held") "msNextGeneration")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EFieldAccess (EVar "held") "msGenerations"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "held") ((fa "msSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "held") "msSyntax"))) (fa "msGenerations" (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EFieldAccess (EVar "held") "msNextGeneration")) (EVar "others")))) (fa "msNextGeneration" (EBinOp "+" (EFieldAccess (EVar "held") "msNextGeneration") (ELit (LInt 1)))))))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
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
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "stdlibDir") (PVar "args")) (EIf (EApp (EVar "asksForSearch") (EVar "args")) (EApp (EApp (EVar "navigated") (EVar "SearchAnswer")) (EApp (EApp (EApp (EVar "searchReply") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")) (EVar "stdlibDir")) (EVar "args"))) (EApp (EApp (EVar "outlineFile") (EVar "state")) (EVar "args"))))
(DTypeSig false "outlineFile" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "outlineFile" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_find"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "parseDiagnosticToDiag" false))))
(DUse false (UseGroup ("frontend" "recovery_result") ((mem "SourceExtent" true) (mem "InvalidReason" true) (mem "RecoveryStop" true) (mem "RecoveryCompleteness" true) (mem "invalidExtent" false) (mem "invalidReason" false) (mem "invalidRegions" false) (mem "recoveredDiagnostics" false) (mem "recoveredCompleteness" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "syntaxSourceText" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "get" false))))
(DUse false (UseGroup ("list") ((mem "take" false) (mem "lookup" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToUtf16Position" false) (mem "sourceEndUtf16Position" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "wordMentions" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "newSession" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false))))
(DUse false (UseGroup ("tools" "lsp_message") ((mem "fieldStr" false))))
(DUse false (UseGroup ("tools" "lsp_placement") ((mem "uriOfPath" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "defaultLimit" false))))
(DUse false (UseGroup ("tools" "mcp_navigation") ((mem "asksForSearch" false) (mem "definitionReply" false) (mem "fileUsesReply" false) (mem "implementationsReply" false) (mem "referencesReply" false) (mem "searchReply" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyBody" true) (mem "ToolReply" false) (mem "succeeded" false) (mem "toolArgError" false) (mem "cannotReadFile" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "fieldReaders" false))))
(DUse false (UseGroup ("tools" "snapshot_syntax") ((mem "PreparedSyntax" false) (mem "parseSnapshotSyntax" false) (mem "snapshotSyntaxResult" false) (mem "snapshotSyntaxSnapshot" false) (mem "snapshotSyntaxSource" false) (mem "defaultParseOptions" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceRevision" true) (mem "SourceSnapshot" true) (mem "SnapshotId" true))))
(DUse false (UseGroup ("tools" "syntax_cache") ((mem "SyntaxCache" false) (mem "emptySyntaxCache" false) (mem "defaultSyntaxCacheLimits" false) (mem "lookupSyntax" false) (mem "insertSyntax" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "symbolsFromRecovered" false) (mem "jPosition" false))))
(DTypeSig false "navigated" (TyFun (TyFun (TyCon "Json") (TyCon "ReplyBody")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyCon "ToolReply"))))
(DFunDef false "navigated" ((PVar "body") (PCon "Ok" (PVar "json"))) (EApp (EVar "succeeded") (EApp (EVar "body") (EVar "json"))))
(DFunDef false "navigated" (PWild (PCon "Err" (PVar "message"))) (EApp (EVar "toolArgError") (EVar "message")))
(DTypeSig true "findReply" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "findReply" ((PVar "state") (PVar "toolchain") (PVar "args")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (DoLet false false (PVar "session") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")) (DoLet false true (PVar "isGiven") (ELam ((PVar "key")) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "args")) (arm (POr (PCon "None") (PCon "Some" (PCon "JNull")) (PCon "Some" (PCon "JString" (PLit (LString ""))))) () (EVar "False")) (arm (PCon "Some" PWild) () (EVar "True"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isGiven")) (EListLit (ELit (LString "name")) (ELit (LString "line")) (ELit (LString "handle"))))) (EIf (EBinOp "&&" (EApp (EVar "isGiven") (ELit (LString "file"))) (EBinOp "==" (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args")) (EApp (EVar "Some") (ELit (LString "uses"))))) (EMatch (EApp (EApp (EApp (EVar "fileUsesReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PVar "text") (PVar "doc"))) () (EApp (EVar "succeeded") (EApp (EApp (EVar "Worded") (EVar "text")) (EVar "doc")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "toolArgError") (EVar "why")))) (EIf (EBinOp "||" (EApp (EVar "isGiven") (ELit (LString "query"))) (EApp (EVar "isGiven") (ELit (LString "file")))) (EApp (EApp (EApp (EVar "runSymbolsCached") (EVar "state")) (EVar "stdlibDir")) (EVar "args")) (EApp (EVar "toolArgError") (ELit (LString "medaka_find: give a `name`, a `query`, or a `file` to outline"))))) (EMatch (EApp (EApp (EVar "optionOr") (ELit (LString "uses"))) (EApp (EApp (EVar "fieldStr") (ELit (LString "what"))) (EVar "args"))) (arm (PLit (LString "uses")) () (EApp (EApp (EVar "navigated") (EVar "ReferencesAnswer")) (EApp (EApp (EApp (EApp (EApp (EVar "referencesReply") (ELam ((PVar "snap")) (EApp (EApp (EApp (EVar "fieldReaders") (EVar "toolchain")) (EVar "snap")) (EVar "defaultLimit")))) (EVar "wordMentions")) (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "definition")) () (EApp (EApp (EVar "navigated") (EVar "DefinitionAnswer")) (EApp (EApp (EApp (EVar "definitionReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PLit (LString "impls")) () (EApp (EApp (EVar "navigated") (EVar "ImplementationsAnswer")) (EApp (EApp (EApp (EVar "implementationsReply") (EVar "session")) (EVar "stdlibDir")) (EVar "args")))) (arm (PVar "other") () (EApp (EVar "toolArgError") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka_find: `what` is \"uses\", \"definition\" or \"impls\", not \"")) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "\""))))))))))
(DData Public "McpState" () ((variant "McpState" (ConNamed (field "msSyntax" (TyCon "SyntaxCache")) (field "msGenerations" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "msNextGeneration" (TyCon "Int")) (field "msSymbols" (TyCon "Session"))))) ())
(DTypeSig true "newMcpState" (TyFun (TyCon "Unit") (TyCon "McpState")))
(DFunDef false "newMcpState" ((PLit LUnit)) (ERecordCreate "McpState" ((fa "msSyntax" (EApp (EVar "emptySyntaxCache") (EVar "defaultSyntaxCacheLimits"))) (fa "msGenerations" (EListLit)) (fa "msNextGeneration" (ELit (LInt 0))) (fa "msSymbols" (EApp (EVar "newSession") (ELit LUnit))))))
(DTypeSig false "mcpPrepared" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "SourceRevision") (TyCon "PreparedSyntax")))))))
(DFunDef false "mcpPrepared" ((PVar "state") (PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "uri") (EApp (EVar "uriOfPath") (EVar "path"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "state"))) (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "uri")) (EFieldAccess (EVar "held") "msGenerations"))) (ELam ((PVar "generation")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "lookupSyntax") (EApp (EApp (EVar "SnapshotId") (EVar "uri")) (EVar "generation"))) (EVar "None")) (EVar "defaultParseOptions")) (EFieldAccess (EVar "held") "msSyntax"))) (ELam ((PVar "prepared")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "snapshotSyntaxSource") (EVar "prepared"))) (ELam ((PVar "syntax")) (EIf (EBinOp "==" (EApp (EVar "syntaxSourceText") (EVar "syntax")) (EVar "src")) (EApp (EVar "Some") (ETuple (EVar "generation") (EVar "prepared"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "generation") (PVar "prepared"))) () (ETuple (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EVar "generation")) (EVar "src")) (EVar "prepared"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "revision") (EApp (EApp (EApp (EApp (EVar "SourceRevision") (EVar "uri")) (EVar "None")) (EFieldAccess (EVar "held") "msNextGeneration")) (EVar "src"))) (DoLet false false (PVar "prepared") (EApp (EVar "parseSnapshotSyntax") (EVar "revision"))) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") PWild)) (EBinOp "/=" (EVar "key") (EVar "uri")))) (EFieldAccess (EVar "held") "msGenerations"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "held") ((fa "msSyntax" (EApp (EApp (EApp (EVar "insertSyntax") (EVar "defaultParseOptions")) (EVar "prepared")) (EFieldAccess (EVar "held") "msSyntax"))) (fa "msGenerations" (EApp (EApp (EVar "take") (ELit (LInt 4))) (EBinOp "::" (ETuple (EVar "uri") (EFieldAccess (EVar "held") "msNextGeneration")) (EVar "others")))) (fa "msNextGeneration" (EBinOp "+" (EFieldAccess (EVar "held") "msNextGeneration") (ELit (LInt 1)))))))) (DoExpr (ETuple (EVar "revision") (EVar "prepared")))))))))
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
(DTypeSig false "runSymbolsCached" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply"))))))
(DFunDef false "runSymbolsCached" ((PVar "state") (PVar "stdlibDir") (PVar "args")) (EIf (EApp (EVar "asksForSearch") (EVar "args")) (EApp (EApp (EVar "navigated") (EVar "SearchAnswer")) (EApp (EApp (EApp (EVar "searchReply") (EFieldAccess (EUnOp "!" (EVar "state")) "msSymbols")) (EVar "stdlibDir")) (EVar "args"))) (EApp (EApp (EVar "outlineFile") (EVar "state")) (EVar "args"))))
(DTypeSig false "outlineFile" (TyFun (TyApp (TyCon "Ref") (TyCon "McpState")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "ToolReply")))))
(DFunDef false "outlineFile" ((PVar "state") (PVar "args")) (EMatch (EApp (EApp (EVar "fieldStr") (ELit (LString "file"))) (EVar "args")) (arm (PCon "None") () (EApp (EVar "toolArgError") (ELit (LString "medaka_find: missing or invalid argument — require 'file' (string), or 'query' (string) to search the project")))) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "cannotReadFile") (ELit (LString "medaka_find"))) (EVar "path")) (EVar "e"))) (arm (PCon "Ok" (PVar "src")) () (EBlock (DoLet false false (PTuple (PVar "revision") (PVar "prepared")) (EApp (EApp (EApp (EVar "mcpPrepared") (EVar "state")) (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "symbolsResult") (EVar "path")) (EVar "src")) (EVar "revision")) (EVar "prepared")))))))))
