# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_reply.mdk — a tool's answer, and the result it becomes.
--
-- A session that named revision 2025-06-18 or a later one gets the answer as
-- text: lines a model reads and acts on. A client that is given both a text and
-- `structuredContent` may show its model the document alone, which is several
-- times the size, so the document is sent only to a server that was asked for it
-- (`MEDAKA_MCP_STRUCTURED`). Any other session gets the document rendered into
-- the text block.
import json.{Json(..), asObject, asString, jArray, jObject, parse, render}
import tools.mcp_summary.{
  definitionSummary, diagnosticsSummary, implementationsSummary, outlineSummary,
  referencesSummary, searchSummary, testSummary
}

-- What a tool found, before the session decides how it is sent.
public export data ReplyBody =
  | PlainText String
  -- A rendered `{"files": [...]}` diagnostics document.
  | DiagnosticFiles String
  | TestReport Json
  -- The outline's symbols, and what is known of the parse they came from.
  | Outline (List Json) (List (String, Json))
  -- A navigation tool's answer: an array of locations, or an object saying why
  -- there is not one or what it may lack.
  | DefinitionAnswer Json
  | ReferencesAnswer Json
  | ImplementationsAnswer Json
  | SearchAnswer Json
  | FormatVerdict Bool
  -- An answer whose tool wrote both the text and the document.
  | Worded String Json

-- [notices] are extra members of the result itself, beside `content`. A client
-- may show its model none of those, so the structured form says them twice more:
-- as text blocks of their own and as `remarks` in `structuredContent`.
public export data ToolReply = ToolReply {
  body : ReplyBody,
  isError : Bool,
  notices : List (String, Json),
}

-- `Text` is the answer in lines, `Structured` the same with the JSON document
-- beside it, `JsonText` the document as the text.
public export data ReplyStyle = JsonText | Text | Structured

firstStructuredRevision : String
firstStructuredRevision = "2025-06-18"

{- | How to answer a session whose handshake asked for revision [asked], in a
   server that sends the document too when [withDocument].

   Revisions are ISO dates, so they compare as text. A client that named none
   gets the document as text, as it did before there was a summary. -}
export
replyStyle : Bool -> Option String -> ReplyStyle
replyStyle withDocument (Some revision)
  | revision >= firstStructuredRevision =
    if withDocument then Structured else Text
replyStyle _ _ = JsonText

export
toolResult : ReplyStyle -> ToolReply -> Json
toolResult style reply =
  let (text, structured) = match style
    JsonText => jsonTextParts reply.body
    Text => (fst (structuredParts reply.body), None)
    Structured => structuredParts reply.body
  let remarks = match style
    JsonText => []
    _ => filterMap (snd >> asString) reply.notices
  jObject
    ([
        ("content", jArray (map textBlock (text :: remarks))),
        ("isError", JBool reply.isError),
      ]
      ++ option
        []
        (doc => [("structuredContent", withRemarks remarks doc)])
        structured
      ++ reply.notices)

textBlock : String -> Json
textBlock text = jObject [("type", JString "text"), ("text", JString text)]

withRemarks : List String -> Json -> Json
withRemarks (remarks@(_ :: _)) (JObject members) =
  jObject (toList members ++ [("remarks", jArray (map JString remarks))])
withRemarks _ doc = doc

-- The text block and `structuredContent` of a session without the latter in its
-- revision. An outline's parse metadata is the one document it is sent there.
jsonTextParts : ReplyBody -> (String, Option Json)
jsonTextParts (PlainText text) = (text, None)
jsonTextParts (DiagnosticFiles text) = (text, None)
jsonTextParts (TestReport report) = (render report, None)
jsonTextParts (Outline symbols parse) =
  (render (jArray symbols), Some (jObject parse))
jsonTextParts (DefinitionAnswer answer) = (render answer, None)
jsonTextParts (ReferencesAnswer answer) = (render answer, None)
jsonTextParts (ImplementationsAnswer answer) = (render answer, None)
jsonTextParts (SearchAnswer answer) = (render answer, None)
jsonTextParts (FormatVerdict clean) = (render (verdictDocument clean), None)
jsonTextParts (Worded _ doc) = (render doc, None)

structuredParts : ReplyBody -> (String, Option Json)
structuredParts (PlainText text) = (text, None)
structuredParts (DiagnosticFiles text) = match parse text
  Ok doc => summarized diagnosticsSummary doc
  Err _ => (text, None)
structuredParts (TestReport report) =
  summarized testSummary (withoutMember "note" report)
structuredParts (Outline symbols parse) =
  summarized outlineSummary (jObject (("symbols", jArray symbols) :: parse))
structuredParts (DefinitionAnswer answer) =
  summarized definitionSummary (locationsObject answer)
structuredParts (ReferencesAnswer answer) =
  summarized referencesSummary (locationsObject answer)
structuredParts (ImplementationsAnswer answer) =
  summarized implementationsSummary answer
structuredParts (SearchAnswer answer) = summarized searchSummary answer
structuredParts (FormatVerdict clean) =
  summarized (_ => verdictSummary clean) (verdictDocument clean)
structuredParts (Worded text doc) = (text, Some doc)

-- `structuredContent` has to be an object.
locationsObject : Json -> Json
locationsObject (locations@(JArray _)) = jObject [("locations", locations)]
locationsObject answer = answer

summarized : (Json -> String) -> Json -> (String, Option Json)
summarized summary doc = (summary doc, Some doc)

withoutMember : String -> Json -> Json
withoutMember key j = match asObject j
  None => j
  Some members => jObject (filter ((name, _) => name /= key) (toList members))

verdictDocument : Bool -> Json
verdictDocument clean = jObject [("clean", JBool clean)]

verdictSummary : Bool -> String
verdictSummary True = "Already formatted."
verdictSummary False =
  "Not formatted. Call again without `check` for the formatted text."
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asObject" false) (mem "asString" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "render" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "definitionSummary" false) (mem "diagnosticsSummary" false) (mem "implementationsSummary" false) (mem "outlineSummary" false) (mem "referencesSummary" false) (mem "searchSummary" false) (mem "testSummary" false))))
(DData Public "ReplyBody" () ((variant "PlainText" (ConPos (TyCon "String"))) (variant "DiagnosticFiles" (ConPos (TyCon "String"))) (variant "TestReport" (ConPos (TyCon "Json"))) (variant "Outline" (ConPos (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (variant "DefinitionAnswer" (ConPos (TyCon "Json"))) (variant "ReferencesAnswer" (ConPos (TyCon "Json"))) (variant "ImplementationsAnswer" (ConPos (TyCon "Json"))) (variant "SearchAnswer" (ConPos (TyCon "Json"))) (variant "FormatVerdict" (ConPos (TyCon "Bool"))) (variant "Worded" (ConPos (TyCon "String") (TyCon "Json")))) ())
(DData Public "ToolReply" () ((variant "ToolReply" (ConNamed (field "body" (TyCon "ReplyBody")) (field "isError" (TyCon "Bool")) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "ReplyStyle" () ((variant "JsonText" (ConPos)) (variant "Text" (ConPos)) (variant "Structured" (ConPos))) ())
(DTypeSig false "firstStructuredRevision" (TyCon "String"))
(DFunDef false "firstStructuredRevision" () (ELit (LString "2025-06-18")))
(DTypeSig true "replyStyle" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "ReplyStyle"))))
(DFunDef false "replyStyle" ((PVar "withDocument") (PCon "Some" (PVar "revision"))) (EIf (EBinOp ">=" (EVar "revision") (EVar "firstStructuredRevision")) (EIf (EVar "withDocument") (EVar "Structured") (EVar "Text")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replyStyle" (PWild PWild) (EVar "JsonText"))
(DTypeSig true "toolResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "ToolReply") (TyCon "Json"))))
(DFunDef false "toolResult" ((PVar "style") (PVar "reply")) (EBlock (DoLet false false (PTuple (PVar "text") (PVar "structured")) (EMatch (EVar "style") (arm (PCon "JsonText") () (EApp (EVar "jsonTextParts") (EFieldAccess (EVar "reply") "body"))) (arm (PCon "Text") () (ETuple (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))) (EVar "None"))) (arm (PCon "Structured") () (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))))) (DoLet false false (PVar "remarks") (EMatch (EVar "style") (arm (PCon "JsonText") () (EListLit)) (arm PWild () (EApp (EApp (EVar "filterMap") (EBinOp ">>" (EVar "snd") (EVar "asString"))) (EFieldAccess (EVar "reply") "notices"))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "content")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "textBlock")) (EBinOp "::" (EVar "text") (EVar "remarks"))))) (ETuple (ELit (LString "isError")) (EApp (EVar "JBool") (EFieldAccess (EVar "reply") "isError")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "doc")) (EListLit (ETuple (ELit (LString "structuredContent")) (EApp (EApp (EVar "withRemarks") (EVar "remarks")) (EVar "doc")))))) (EVar "structured"))) (EFieldAccess (EVar "reply") "notices"))))))
(DTypeSig false "textBlock" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "textBlock" ((PVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "text")))) (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))))))
(DTypeSig false "withRemarks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "withRemarks" ((PAs "remarks" (PCons PWild PWild)) (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "members")) (EListLit (ETuple (ELit (LString "remarks")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "remarks"))))))))
(DFunDef false "withRemarks" (PWild (PVar "doc")) (EVar "doc"))
(DTypeSig false "jsonTextParts" (TyFun (TyCon "ReplyBody") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "jsonTextParts" ((PCon "PlainText" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "DiagnosticFiles" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "TestReport" (PVar "report"))) (ETuple (EApp (EVar "render") (EVar "report")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "Outline" (PVar "symbols") (PVar "parse"))) (ETuple (EApp (EVar "render") (EApp (EVar "jArray") (EVar "symbols"))) (EApp (EVar "Some") (EApp (EVar "jObject") (EVar "parse")))))
(DFunDef false "jsonTextParts" ((PCon "DefinitionAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "ReferencesAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "ImplementationsAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "SearchAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "FormatVerdict" (PVar "clean"))) (ETuple (EApp (EVar "render") (EApp (EVar "verdictDocument") (EVar "clean"))) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "Worded" PWild (PVar "doc"))) (ETuple (EApp (EVar "render") (EVar "doc")) (EVar "None")))
(DTypeSig false "structuredParts" (TyFun (TyCon "ReplyBody") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "structuredParts" ((PCon "PlainText" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "structuredParts" ((PCon "DiagnosticFiles" (PVar "text"))) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "summarized") (EVar "diagnosticsSummary")) (EVar "doc"))) (arm (PCon "Err" PWild) () (ETuple (EVar "text") (EVar "None")))))
(DFunDef false "structuredParts" ((PCon "TestReport" (PVar "report"))) (EApp (EApp (EVar "summarized") (EVar "testSummary")) (EApp (EApp (EVar "withoutMember") (ELit (LString "note"))) (EVar "report"))))
(DFunDef false "structuredParts" ((PCon "Outline" (PVar "symbols") (PVar "parse"))) (EApp (EApp (EVar "summarized") (EVar "outlineSummary")) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "symbols")) (EApp (EVar "jArray") (EVar "symbols"))) (EVar "parse")))))
(DFunDef false "structuredParts" ((PCon "DefinitionAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "definitionSummary")) (EApp (EVar "locationsObject") (EVar "answer"))))
(DFunDef false "structuredParts" ((PCon "ReferencesAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "referencesSummary")) (EApp (EVar "locationsObject") (EVar "answer"))))
(DFunDef false "structuredParts" ((PCon "ImplementationsAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "implementationsSummary")) (EVar "answer")))
(DFunDef false "structuredParts" ((PCon "SearchAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "searchSummary")) (EVar "answer")))
(DFunDef false "structuredParts" ((PCon "FormatVerdict" (PVar "clean"))) (EApp (EApp (EVar "summarized") (ELam (PWild) (EApp (EVar "verdictSummary") (EVar "clean")))) (EApp (EVar "verdictDocument") (EVar "clean"))))
(DFunDef false "structuredParts" ((PCon "Worded" (PVar "text") (PVar "doc"))) (ETuple (EVar "text") (EApp (EVar "Some") (EVar "doc"))))
(DTypeSig false "locationsObject" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "locationsObject" ((PAs "locations" (PCon "JArray" PWild))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "locations")) (EVar "locations")))))
(DFunDef false "locationsObject" ((PVar "answer")) (EVar "answer"))
(DTypeSig false "summarized" (TyFun (TyFun (TyCon "Json") (TyCon "String")) (TyFun (TyCon "Json") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "summarized" ((PVar "summary") (PVar "doc")) (ETuple (EApp (EVar "summary") (EVar "doc")) (EApp (EVar "Some") (EVar "doc"))))
(DTypeSig false "withoutMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "withoutMember" ((PVar "key") (PVar "j")) (EMatch (EApp (EVar "asObject") (EVar "j")) (arm (PCon "None") () (EVar "j")) (arm (PCon "Some" (PVar "members")) () (EApp (EVar "jObject") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (EVar "key")))) (EApp (EVar "toList") (EVar "members")))))))
(DTypeSig false "verdictDocument" (TyFun (TyCon "Bool") (TyCon "Json")))
(DFunDef false "verdictDocument" ((PVar "clean")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EVar "clean"))))))
(DTypeSig false "verdictSummary" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "verdictSummary" ((PCon "True")) (ELit (LString "Already formatted.")))
(DFunDef false "verdictSummary" ((PCon "False")) (ELit (LString "Not formatted. Call again without `check` for the formatted text.")))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asObject" false) (mem "asString" false) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "render" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "definitionSummary" false) (mem "diagnosticsSummary" false) (mem "implementationsSummary" false) (mem "outlineSummary" false) (mem "referencesSummary" false) (mem "searchSummary" false) (mem "testSummary" false))))
(DData Public "ReplyBody" () ((variant "PlainText" (ConPos (TyCon "String"))) (variant "DiagnosticFiles" (ConPos (TyCon "String"))) (variant "TestReport" (ConPos (TyCon "Json"))) (variant "Outline" (ConPos (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (variant "DefinitionAnswer" (ConPos (TyCon "Json"))) (variant "ReferencesAnswer" (ConPos (TyCon "Json"))) (variant "ImplementationsAnswer" (ConPos (TyCon "Json"))) (variant "SearchAnswer" (ConPos (TyCon "Json"))) (variant "FormatVerdict" (ConPos (TyCon "Bool"))) (variant "Worded" (ConPos (TyCon "String") (TyCon "Json")))) ())
(DData Public "ToolReply" () ((variant "ToolReply" (ConNamed (field "body" (TyCon "ReplyBody")) (field "isError" (TyCon "Bool")) (field "notices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))) ())
(DData Public "ReplyStyle" () ((variant "JsonText" (ConPos)) (variant "Text" (ConPos)) (variant "Structured" (ConPos))) ())
(DTypeSig false "firstStructuredRevision" (TyCon "String"))
(DFunDef false "firstStructuredRevision" () (ELit (LString "2025-06-18")))
(DTypeSig true "replyStyle" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "ReplyStyle"))))
(DFunDef false "replyStyle" ((PVar "withDocument") (PCon "Some" (PVar "revision"))) (EIf (EBinOp ">=" (EVar "revision") (EVar "firstStructuredRevision")) (EIf (EVar "withDocument") (EVar "Structured") (EVar "Text")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "replyStyle" (PWild PWild) (EVar "JsonText"))
(DTypeSig true "toolResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "ToolReply") (TyCon "Json"))))
(DFunDef false "toolResult" ((PVar "style") (PVar "reply")) (EBlock (DoLet false false (PTuple (PVar "text") (PVar "structured")) (EMatch (EVar "style") (arm (PCon "JsonText") () (EApp (EVar "jsonTextParts") (EFieldAccess (EVar "reply") "body"))) (arm (PCon "Text") () (ETuple (EApp (EVar "fst") (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))) (EVar "None"))) (arm (PCon "Structured") () (EApp (EVar "structuredParts") (EFieldAccess (EVar "reply") "body"))))) (DoLet false false (PVar "remarks") (EMatch (EVar "style") (arm (PCon "JsonText") () (EListLit)) (arm PWild () (EApp (EApp (EMethodRef "filterMap") (EBinOp ">>" (EVar "snd") (EVar "asString"))) (EFieldAccess (EVar "reply") "notices"))))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "content")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "textBlock")) (EBinOp "::" (EVar "text") (EVar "remarks"))))) (ETuple (ELit (LString "isError")) (EApp (EVar "JBool") (EFieldAccess (EVar "reply") "isError")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "doc")) (EListLit (ETuple (ELit (LString "structuredContent")) (EApp (EApp (EVar "withRemarks") (EVar "remarks")) (EVar "doc")))))) (EVar "structured"))) (EFieldAccess (EVar "reply") "notices"))))))
(DTypeSig false "textBlock" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "textBlock" ((PVar "text")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "text")))) (ETuple (ELit (LString "text")) (EApp (EVar "JString") (EVar "text"))))))
(DTypeSig false "withRemarks" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "withRemarks" ((PAs "remarks" (PCons PWild PWild)) (PCon "JObject" (PVar "members"))) (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "members")) (EListLit (ETuple (ELit (LString "remarks")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "remarks"))))))))
(DFunDef false "withRemarks" (PWild (PVar "doc")) (EVar "doc"))
(DTypeSig false "jsonTextParts" (TyFun (TyCon "ReplyBody") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "jsonTextParts" ((PCon "PlainText" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "DiagnosticFiles" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "TestReport" (PVar "report"))) (ETuple (EApp (EVar "render") (EVar "report")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "Outline" (PVar "symbols") (PVar "parse"))) (ETuple (EApp (EVar "render") (EApp (EVar "jArray") (EVar "symbols"))) (EApp (EVar "Some") (EApp (EVar "jObject") (EVar "parse")))))
(DFunDef false "jsonTextParts" ((PCon "DefinitionAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "ReferencesAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "ImplementationsAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "SearchAnswer" (PVar "answer"))) (ETuple (EApp (EVar "render") (EVar "answer")) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "FormatVerdict" (PVar "clean"))) (ETuple (EApp (EVar "render") (EApp (EVar "verdictDocument") (EVar "clean"))) (EVar "None")))
(DFunDef false "jsonTextParts" ((PCon "Worded" PWild (PVar "doc"))) (ETuple (EApp (EVar "render") (EVar "doc")) (EVar "None")))
(DTypeSig false "structuredParts" (TyFun (TyCon "ReplyBody") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "structuredParts" ((PCon "PlainText" (PVar "text"))) (ETuple (EVar "text") (EVar "None")))
(DFunDef false "structuredParts" ((PCon "DiagnosticFiles" (PVar "text"))) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "summarized") (EVar "diagnosticsSummary")) (EVar "doc"))) (arm (PCon "Err" PWild) () (ETuple (EVar "text") (EVar "None")))))
(DFunDef false "structuredParts" ((PCon "TestReport" (PVar "report"))) (EApp (EApp (EVar "summarized") (EVar "testSummary")) (EApp (EApp (EVar "withoutMember") (ELit (LString "note"))) (EVar "report"))))
(DFunDef false "structuredParts" ((PCon "Outline" (PVar "symbols") (PVar "parse"))) (EApp (EApp (EVar "summarized") (EVar "outlineSummary")) (EApp (EVar "jObject") (EBinOp "::" (ETuple (ELit (LString "symbols")) (EApp (EVar "jArray") (EVar "symbols"))) (EVar "parse")))))
(DFunDef false "structuredParts" ((PCon "DefinitionAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "definitionSummary")) (EApp (EVar "locationsObject") (EVar "answer"))))
(DFunDef false "structuredParts" ((PCon "ReferencesAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "referencesSummary")) (EApp (EVar "locationsObject") (EVar "answer"))))
(DFunDef false "structuredParts" ((PCon "ImplementationsAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "implementationsSummary")) (EVar "answer")))
(DFunDef false "structuredParts" ((PCon "SearchAnswer" (PVar "answer"))) (EApp (EApp (EVar "summarized") (EVar "searchSummary")) (EVar "answer")))
(DFunDef false "structuredParts" ((PCon "FormatVerdict" (PVar "clean"))) (EApp (EApp (EVar "summarized") (ELam (PWild) (EApp (EVar "verdictSummary") (EVar "clean")))) (EApp (EVar "verdictDocument") (EVar "clean"))))
(DFunDef false "structuredParts" ((PCon "Worded" (PVar "text") (PVar "doc"))) (ETuple (EVar "text") (EApp (EVar "Some") (EVar "doc"))))
(DTypeSig false "locationsObject" (TyFun (TyCon "Json") (TyCon "Json")))
(DFunDef false "locationsObject" ((PAs "locations" (PCon "JArray" PWild))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "locations")) (EVar "locations")))))
(DFunDef false "locationsObject" ((PVar "answer")) (EVar "answer"))
(DTypeSig false "summarized" (TyFun (TyFun (TyCon "Json") (TyCon "String")) (TyFun (TyCon "Json") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "summarized" ((PVar "summary") (PVar "doc")) (ETuple (EApp (EVar "summary") (EVar "doc")) (EApp (EVar "Some") (EVar "doc"))))
(DTypeSig false "withoutMember" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Json"))))
(DFunDef false "withoutMember" ((PVar "key") (PVar "j")) (EMatch (EApp (EVar "asObject") (EVar "j")) (arm (PCon "None") () (EVar "j")) (arm (PCon "Some" (PVar "members")) () (EApp (EVar "jObject") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (EVar "key")))) (EApp (EMethodRef "toList") (EVar "members")))))))
(DTypeSig false "verdictDocument" (TyFun (TyCon "Bool") (TyCon "Json")))
(DFunDef false "verdictDocument" ((PVar "clean")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "clean")) (EApp (EVar "JBool") (EVar "clean"))))))
(DTypeSig false "verdictSummary" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "verdictSummary" ((PCon "True")) (ELit (LString "Already formatted.")))
(DFunDef false "verdictSummary" ((PCon "False")) (ELit (LString "Not formatted. Call again without `check` for the formatted text.")))
