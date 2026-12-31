# META
source_lines=77
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_notices.mdk — what a result says of the server that made it: that its
-- binary or the interface of its prelude is older than the sources, and its identity when
-- the client asks for that.

import driver.emitter_stamp.{emitterSources, emittersHeard}
import driver.interface_files.{lastPreludeStaleLine}
import driver.source_stamp.{BuildSources(..)}
import json.{Json(..), jObject}
import support.path.{dirOf}
import tools.mcp_identity.{identityKey, identityRequested, workerIdentity}
import tools.mcp_reply.{ReplyStyle, ToolReply, toolResult}

-- A client may keep a server that was started from a binary older than the sources it
-- works on: a subagent gets its parent's, and a rebuild does not replace one that runs.
-- Its answers are then another compiler's, so each result says so.  The driver's
-- fingerprint check is asked again at every call and handed in as a value, since this
-- module sits below the driver.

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
export
stalePreludeNotice : Unit -> <IO> List (String, Json)
stalePreludeNotice _ =
  option
    []
    (line => [("stalePreludeInterface", JString line)])
    (lastPreludeStaleLine ())

-- The result of [reply] with the notices about this server. A caller that asks
-- for the worker's identity judges its sources from that and words the advice
-- itself, so it gets `staleBinary` as a member only.
export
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
export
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyStyle" false) (mem "ToolReply" false) (mem "toolResult" false))))
(DTypeSig false "staleBinaryNotice" (TyFun (TyCon "BuildSources") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "staleBinaryNotice" ((POr (PCon "UnknownSources") (PCon "MatchingSources"))) (EListLit))
(DFunDef false "staleBinaryNotice" ((PCon "StaleSources" (PVar "compilerDir"))) (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "this server's binary predates the compiler source at ")) (EApp (EVar "$core.display") (EVar "compilerDir"))) (ELit (LString " — results may reflect the OLD compiler. Rebuild with 'make medaka' and reconnect (/mcp).")))))))
(DTypeSig true "stalePreludeNotice" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "stalePreludeNotice" (PWild) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "line")) (EListLit (ETuple (ELit (LString "stalePreludeInterface")) (EApp (EVar "JString") (EVar "line")))))) (EApp (EVar "lastPreludeStaleLine") (ELit LUnit))))
(DTypeSig true "noticedResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "ToolReply") (TyCon "Json")))))))
(DFunDef false "noticedResult" ((PVar "style") (PVar "judgesItself") (PVar "sources") (PVar "prelude") (PVar "reply")) (EBlock (DoLet false false (PVar "binary") (EApp (EVar "staleBinaryNotice") (EVar "sources"))) (DoLet false false (PTuple (PVar "told") (PVar "quiet")) (EIf (EVar "judgesItself") (ETuple (EListLit) (EVar "binary")) (ETuple (EVar "binary") (EListLit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "toolResult") (EVar "style")) (ERecordUpdate (EVar "reply") ((fa "notices" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "reply") "notices") (EVar "told")) (EVar "prelude"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EApp (EVar "jsonObjectAppend") (EVar "key")) (EVar "value")) (EVar "acc")))) (EVar "result")) (EVar "quiet")))))
(DTypeSig true "attachIdentity" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EVar "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "lastPreludeStaleLine" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "identityKey" false) (mem "identityRequested" false) (mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ReplyStyle" false) (mem "ToolReply" false) (mem "toolResult" false))))
(DTypeSig false "staleBinaryNotice" (TyFun (TyCon "BuildSources") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "staleBinaryNotice" ((POr (PCon "UnknownSources") (PCon "MatchingSources"))) (EListLit))
(DFunDef false "staleBinaryNotice" ((PCon "StaleSources" (PVar "compilerDir"))) (EListLit (ETuple (ELit (LString "staleBinary")) (EApp (EVar "JString") (EBinOp "++" (EBinOp "++" (ELit (LString "this server's binary predates the compiler source at ")) (EApp (EVar "$core.display") (EVar "compilerDir"))) (ELit (LString " — results may reflect the OLD compiler. Rebuild with 'make medaka' and reconnect (/mcp).")))))))
(DTypeSig true "stalePreludeNotice" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "stalePreludeNotice" (PWild) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "line")) (EListLit (ETuple (ELit (LString "stalePreludeInterface")) (EApp (EVar "JString") (EVar "line")))))) (EApp (EVar "lastPreludeStaleLine") (ELit LUnit))))
(DTypeSig true "noticedResult" (TyFun (TyCon "ReplyStyle") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "ToolReply") (TyCon "Json")))))))
(DFunDef false "noticedResult" ((PVar "style") (PVar "judgesItself") (PVar "sources") (PVar "prelude") (PVar "reply")) (EBlock (DoLet false false (PVar "binary") (EApp (EVar "staleBinaryNotice") (EVar "sources"))) (DoLet false false (PTuple (PVar "told") (PVar "quiet")) (EIf (EVar "judgesItself") (ETuple (EListLit) (EVar "binary")) (ETuple (EVar "binary") (EListLit)))) (DoLet false false (PVar "result") (EApp (EApp (EVar "toolResult") (EVar "style")) (ERecordUpdate (EVar "reply") ((fa "notices" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "reply") "notices") (EVar "told")) (EVar "prelude"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EApp (EVar "jsonObjectAppend") (EVar "key")) (EVar "value")) (EVar "acc")))) (EVar "result")) (EVar "quiet")))))
(DTypeSig true "attachIdentity" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyCon "Json"))))))))
(DFunDef false "attachIdentity" ((PVar "params") (PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "result")) (EIf (EApp (EVar "identityRequested") (EVar "params")) (EBlock (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "version")) (EVar "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoExpr (EApp (EApp (EApp (EVar "jsonObjectAppend") (ELit (LString "_meta"))) (EApp (EVar "jObject") (EListLit (ETuple (EVar "identityKey") (EVar "identity"))))) (EVar "result")))) (EVar "result")))
(DTypeSig false "jsonObjectAppend" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyCon "Json")))))
(DFunDef false "jsonObjectAppend" ((PVar "key") (PVar "value") (PCon "JObject" (PVar "pairs"))) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "pairs")) (EListLit (ETuple (EVar "key") (EVar "value")))))))
(DFunDef false "jsonObjectAppend" (PWild PWild (PVar "other")) (EVar "other"))
