# META
source_lines=96
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_identity.mdk — what an MCP worker says about itself.
--
-- A supervisor that routes calls to compiler workers has to know which compiler
-- answered. A hash of the file it launched does not say: the file can be
-- replaced between the hash and the launch. The answer here comes from the
-- running process, out of the stamp linked into its image.
--
-- A client asks with "_meta": {"medaka-lang.dev/identity": true} in the params of
-- an initialize or tools/call request, and the result carries the identity under
-- the same key of its own "_meta". A result nobody asked it of is unchanged.
--
-- The state under "sources" is "matching" only when the stamp was compared with the
-- compiler and stdlib sources under the worker's root and found equal. A worker
-- with no stamp or no compiler sources answers "unknown", which is not a match.
-- "covers" lists the files that comparison is about. A change to any other file,
-- `runtime/*.c` among them, leaves the state as it was.
--
-- "emitter" is about the other binary an answer can rest on, the
-- medaka_emitter that compiled a native test, in the same words. "unused"
-- says that the call ran none.
import json.{Json(..), jArray, jObject, get}
import driver.source_stamp.{BuildSources(..)}
import types.target_profile.{TargetProfile(..), selectedProfile}

export
identityKey : String
identityKey = "medaka-lang.dev/identity"

identityVersion : Int
identityVersion = 1

-- Whether a request's params ask for the worker's identity.
export
identityRequested : Json -> Bool
identityRequested params = match get "_meta" params
  Some meta => get identityKey meta == Some (JBool True)
  None => False

-- The identity of this process: [version] is the release it reports, [stdlibDir]
-- the library it reads, [sources] how its stamp compares with the tree it
-- serves, and [emitter] how that of the emitter the call ran does, if it ran one.
export
workerIdentity : String ->
  String ->
  BuildSources ->
  Option BuildSources ->
  <IO> Json
workerIdentity version stdlibDir sources emitter = jObject [
  ("identityVersion", JInt identityVersion),
  ("version", JString version),
  ("build", stamp (buildFingerprint ())),
  ("commit", stamp (buildCommit ())),
  ("stdlib", JString stdlibDir),
  (
    "sources",
    jObject [
      ("state", JString (sourcesState sources)),
      ("covers", jArray (map JString stampedSources)),
    ],
  ),
  (
    "emitter",
    jObject [
      ("state", JString (option "unused" sourcesState emitter)),
      ("covers", jArray (map JString emitterStampedSources)),
    ],
  ),
  (
    "profile",
    match !selectedProfile
      None => JNull
      Some (TargetProfile name _ _ _) => JString name,
  ),
]

-- What the stamp is computed from, `*_test.mdk` files left out.
stampedSources : List String
stampedSources = ["compiler/**/*.mdk", "stdlib/**/*.mdk"]

-- What the emitter's stamp is computed from: its entry, all that the entry
-- imports, the library and the runtime.
emitterStampedSources : List String
emitterStampedSources = [
  "compiler/entries/llvm_emit_modules_main.mdk and its imports",
  "stdlib/**/*.mdk",
  "runtime/**",
]

-- An empty stamp is one the build did not bake.
stamp : String -> Json
stamp text = if text == "" then JNull else JString text

sourcesState : BuildSources -> String
sourcesState UnknownSources = "unknown"
sourcesState MatchingSources = "matching"
sourcesState (StaleSources _) = "stale"
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "get" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" true) (mem "selectedProfile" false))))
(DTypeSig true "identityKey" (TyCon "String"))
(DFunDef false "identityKey" () (ELit (LString "medaka-lang.dev/identity")))
(DTypeSig false "identityVersion" (TyCon "Int"))
(DFunDef false "identityVersion" () (ELit (LInt 1)))
(DTypeSig true "identityRequested" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "identityRequested" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "_meta"))) (EVar "params")) (arm (PCon "Some" (PVar "meta")) () (EBinOp "==" (EApp (EApp (EVar "get") (EVar "identityKey")) (EVar "meta")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "workerIdentity" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "Option") (TyCon "BuildSources")) (TyEffect ("IO") None (TyCon "Json")))))))
(DFunDef false "workerIdentity" ((PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "emitter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "identityVersion")) (EApp (EVar "JInt") (EVar "identityVersion"))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "version"))) (ETuple (ELit (LString "build")) (EApp (EVar "stamp") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ETuple (ELit (LString "commit")) (EApp (EVar "stamp") (EApp (EVar "buildCommit") (ELit LUnit)))) (ETuple (ELit (LString "stdlib")) (EApp (EVar "JString") (EVar "stdlibDir"))) (ETuple (ELit (LString "sources")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "state")) (EApp (EVar "JString") (EApp (EVar "sourcesState") (EVar "sources")))) (ETuple (ELit (LString "covers")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "stampedSources"))))))) (ETuple (ELit (LString "emitter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "state")) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "option") (ELit (LString "unused"))) (EVar "sourcesState")) (EVar "emitter")))) (ETuple (ELit (LString "covers")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "emitterStampedSources"))))))) (ETuple (ELit (LString "profile")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PCon "TargetProfile" (PVar "name") PWild PWild PWild)) () (EApp (EVar "JString") (EVar "name"))))))))
(DTypeSig false "stampedSources" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "stampedSources" () (EListLit (ELit (LString "compiler/**/*.mdk")) (ELit (LString "stdlib/**/*.mdk"))))
(DTypeSig false "emitterStampedSources" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitterStampedSources" () (EListLit (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk and its imports")) (ELit (LString "stdlib/**/*.mdk")) (ELit (LString "runtime/**"))))
(DTypeSig false "stamp" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "stamp" ((PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EVar "JNull") (EApp (EVar "JString") (EVar "text"))))
(DTypeSig false "sourcesState" (TyFun (TyCon "BuildSources") (TyCon "String")))
(DFunDef false "sourcesState" ((PCon "UnknownSources")) (ELit (LString "unknown")))
(DFunDef false "sourcesState" ((PCon "MatchingSources")) (ELit (LString "matching")))
(DFunDef false "sourcesState" ((PCon "StaleSources" PWild)) (ELit (LString "stale")))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "get" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "TargetProfile" true) (mem "selectedProfile" false))))
(DTypeSig true "identityKey" (TyCon "String"))
(DFunDef false "identityKey" () (ELit (LString "medaka-lang.dev/identity")))
(DTypeSig false "identityVersion" (TyCon "Int"))
(DFunDef false "identityVersion" () (ELit (LInt 1)))
(DTypeSig true "identityRequested" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "identityRequested" ((PVar "params")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "_meta"))) (EVar "params")) (arm (PCon "Some" (PVar "meta")) () (EBinOp "==" (EApp (EApp (EVar "get") (EVar "identityKey")) (EVar "meta")) (EApp (EVar "Some") (EApp (EVar "JBool") (EVar "True"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "workerIdentity" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "Option") (TyCon "BuildSources")) (TyEffect ("IO") None (TyCon "Json")))))))
(DFunDef false "workerIdentity" ((PVar "version") (PVar "stdlibDir") (PVar "sources") (PVar "emitter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "identityVersion")) (EApp (EVar "JInt") (EVar "identityVersion"))) (ETuple (ELit (LString "version")) (EApp (EVar "JString") (EVar "version"))) (ETuple (ELit (LString "build")) (EApp (EVar "stamp") (EApp (EVar "buildFingerprint") (ELit LUnit)))) (ETuple (ELit (LString "commit")) (EApp (EVar "stamp") (EApp (EVar "buildCommit") (ELit LUnit)))) (ETuple (ELit (LString "stdlib")) (EApp (EVar "JString") (EVar "stdlibDir"))) (ETuple (ELit (LString "sources")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "state")) (EApp (EVar "JString") (EApp (EVar "sourcesState") (EVar "sources")))) (ETuple (ELit (LString "covers")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "stampedSources"))))))) (ETuple (ELit (LString "emitter")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "state")) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "option") (ELit (LString "unused"))) (EVar "sourcesState")) (EVar "emitter")))) (ETuple (ELit (LString "covers")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "emitterStampedSources"))))))) (ETuple (ELit (LString "profile")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EVar "JNull")) (arm (PCon "Some" (PCon "TargetProfile" (PVar "name") PWild PWild PWild)) () (EApp (EVar "JString") (EVar "name"))))))))
(DTypeSig false "stampedSources" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "stampedSources" () (EListLit (ELit (LString "compiler/**/*.mdk")) (ELit (LString "stdlib/**/*.mdk"))))
(DTypeSig false "emitterStampedSources" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "emitterStampedSources" () (EListLit (ELit (LString "compiler/entries/llvm_emit_modules_main.mdk and its imports")) (ELit (LString "stdlib/**/*.mdk")) (ELit (LString "runtime/**"))))
(DTypeSig false "stamp" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "stamp" ((PVar "text")) (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EVar "JNull") (EApp (EVar "JString") (EVar "text"))))
(DTypeSig false "sourcesState" (TyFun (TyCon "BuildSources") (TyCon "String")))
(DFunDef false "sourcesState" ((PCon "UnknownSources")) (ELit (LString "unknown")))
(DFunDef false "sourcesState" ((PCon "MatchingSources")) (ELit (LString "matching")))
(DFunDef false "sourcesState" ((PCon "StaleSources" PWild)) (ELit (LString "stale")))
