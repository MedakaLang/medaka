# META
source_lines=145
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_record.mdk — what a `medaka test --json` run tells the
-- process that started it, besides its report.
--
-- The report comes once, when every test has ended. A caller that runs tests as a
-- job has to say something true about a run that was stopped or that crashed too:
-- how many tests it selected, which build ran them, and which sources it read. So
-- the caller names a file in `testRecordEnv`, and the run writes there
--
--   { "recordVersion": 1, "file", "finished",
--     "selected": null or { "doctests", "properties", "tests" },
--     "read": [{ "path", "sha256" }], "identity" }
--
-- once when it knows what it selected, and again at its end, when "finished" is
-- true. "read" holds the test file, the modules it imports and the prelude, as the
-- run parsed them. "identity" is that of an MCP worker (`tools/mcp_identity.mdk`).
--
-- The record has no verdicts. A compiled engine's tests run in one program, whose
-- output `runCommand` hands over whole when it ends, so no verdict exists earlier.
--
-- The variable does not reach the tests (`runUnderSeed`), so no `medaka test` that
-- one of them starts writes to the same file.
import driver.emitter_stamp.{emitterSources, emittersHeard, listenForEmitters}
import driver.source_stamp.{BuildSources(..)}
import driver.version.{medakaVersion}
import json.{Json(..), jArray, jObject, render}
import support.content_digest.{sha256Hex}
import support.ordmap.{OrdMap, omEmpty, omInsert, omKeys, omLookup}
import support.path.{dirOf}
import tools.mcp_identity.{workerIdentity}
import tools.probe_transcript.{testRecordEnv}

-- A run being recorded: the file to write, the target and the library directory
-- as the run names them, how the build compared with its sources
-- when the run began, and how to compare them again. [prelude] is what every load
-- reads besides its imports, by path.
export data TestRecord = TestRecord {
  path : String,
  target : String,
  stdlibDir : String,
  began : BuildSources,
  compare : Unit -> <IO> BuildSources,
  selected : Ref (Option (Int, Int, Int)),
  prelude : Ref (List (String, String)),
}

-- The sources the target's load read, by path. None while no run is recorded.
sourcesRead : Ref (Option (OrdMap String))
sourcesRead = Ref None

-- The record of a run of [target] that is about to start, when one was asked for.
export
openTestRecord : String ->
  String ->
  (Unit -> <IO> BuildSources) ->
  <IO> Option TestRecord
openTestRecord stdlibDir target compare = match getEnv testRecordEnv
  None | Some "" => None
  Some path =>
    listenForEmitters ()
    sourcesRead := Some omEmpty
    Some TestRecord {
      path = path,
      target = target,
      stdlibDir = stdlibDir,
      began = compare (),
      compare = compare,
      selected = Ref None,
      prelude = Ref [],
    }

-- Notes what a load of the target read. The graph is loaded once, so this
-- replaces what is known of its imports.
export
noteTestSources : OrdMap String -> Unit
noteTestSources sources = match !sourcesRead
  None => ()
  Some _ => sourcesRead := Some sources

-- Records what the run of [src] selected: its doctests, properties and tests,
-- counted by [count] when a record was asked for. [prelude] is its text by path.
export
recordSelected : Option TestRecord ->
  List (String, String) ->
  String ->
  (Unit -> (Int, Int, Int)) ->
  <IO> Unit
recordSelected None _ _ _ = ()
recordSelected (Some record) prelude src count =
  record.prelude := prelude
  record.selected := Some (count ())
  sourcesRead := map (omInsert record.target src) !sourcesRead
  -- A run that dies after this never says which emitter compiled its tests.
  writeRecord record False record.began (Some UnknownSources)

-- Records the end of the run.
export
closeTestRecord : Option TestRecord -> <IO> Unit
closeTestRecord None = ()
closeTestRecord (Some record) =
  -- A build that did not match when it read the library is no match for having
  -- its sources changed back since.
  let sources = match record.began
    MatchingSources => record.compare ()
    other => other
  let emitter = emitterSources (dirOf record.stdlibDir) (emittersHeard ())
  writeRecord record True sources emitter

writeRecord : TestRecord ->
  Bool ->
  BuildSources ->
  Option BuildSources ->
  <IO> Unit
writeRecord record finished sources emitter =
  let identity = workerIdentity medakaVersion record.stdlibDir sources emitter
  let withPrelude =
    sources =>
      fold (sum (path, src) => omInsert path src sum) sources !record.prelude
  let document = jObject [
    ("recordVersion", JInt 1),
    ("file", JString record.target),
    ("finished", JBool finished),
    ("selected", option JNull countsJson !record.selected),
    ("read", jArray (option [] (withPrelude >> readJson) !sourcesRead)),
    ("identity", identity),
  ]
  bestEffort
    "a caller that finds no record claims nothing for the run"
    (writeFile record.path (render document))

countsJson : (Int, Int, Int) -> Json
countsJson (doctests, properties, tests) = jObject [
  ("doctests", JInt doctests),
  ("properties", JInt properties),
  ("tests", JInt tests),
]

readJson : OrdMap String -> List Json
readJson sources =
  filterMap
    (path =>
      map
        (src =>
          jObject [("path", JString path), ("sha256", JString (sha256Hex src))])
        (omLookup path sources))
    (omKeys sources)
# DESUGAR
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false) (mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testRecordEnv" false))))
(DData Abstract "TestRecord" () ((variant "TestRecord" (ConNamed (field "path" (TyCon "String")) (field "target" (TyCon "String")) (field "stdlibDir" (TyCon "String")) (field "began" (TyCon "BuildSources")) (field "compare" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources")))) (field "selected" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (field "prelude" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))) ())
(DTypeSig false "sourcesRead" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "sourcesRead" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "openTestRecord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestRecord")))))))
(DFunDef false "openTestRecord" ((PVar "stdlibDir") (PVar "target") (PVar "compare")) (EMatch (EApp (EVar "getEnv") (EVar "testRecordEnv")) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (EVar "None")) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EVar "listenForEmitters") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EVar "Some") (EVar "omEmpty")))) (DoExpr (EApp (EVar "Some") (ERecordCreate "TestRecord" ((fa "path" (EVar "path")) (fa "target" (EVar "target")) (fa "stdlibDir" (EVar "stdlibDir")) (fa "began" (EApp (EVar "compare") (ELit LUnit))) (fa "compare" (EVar "compare")) (fa "selected" (EApp (EVar "Ref") (EVar "None"))) (fa "prelude" (EApp (EVar "Ref") (EListLit)))))))))))
(DTypeSig true "noteTestSources" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "noteTestSources" ((PVar "sources")) (EMatch (EUnOp "!" (EVar "sourcesRead")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EVar "Some") (EVar "sources"))))))
(DTypeSig true "recordSelected" (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "recordSelected" ((PCon "None") PWild PWild PWild) (ELit LUnit))
(DFunDef false "recordSelected" ((PCon "Some" (PVar "record")) (PVar "prelude") (PVar "src") (PVar "count")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "record") "prelude")) (EVar "prelude"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "record") "selected")) (EApp (EVar "Some") (EApp (EVar "count") (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "record") "target")) (EVar "src"))) (EUnOp "!" (EVar "sourcesRead"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "record")) (EVar "False")) (EFieldAccess (EVar "record") "began")) (EApp (EVar "Some") (EVar "UnknownSources"))))))
(DTypeSig true "closeTestRecord" (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "closeTestRecord" ((PCon "None")) (ELit LUnit))
(DFunDef false "closeTestRecord" ((PCon "Some" (PVar "record"))) (EBlock (DoLet false false (PVar "sources") (EMatch (EFieldAccess (EVar "record") "began") (arm (PCon "MatchingSources") () (EApp (EFieldAccess (EVar "record") "compare") (ELit LUnit))) (arm (PVar "other") () (EVar "other")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EFieldAccess (EVar "record") "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "record")) (EVar "True")) (EVar "sources")) (EVar "emitter")))))
(DTypeSig false "writeRecord" (TyFun (TyCon "TestRecord") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "Option") (TyCon "BuildSources")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "writeRecord" ((PVar "record") (PVar "finished") (PVar "sources") (PVar "emitter")) (EBlock (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "medakaVersion")) (EFieldAccess (EVar "record") "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoLet false false (PVar "withPrelude") (ELam ((PVar "sources")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "sum") (PTuple (PVar "path") (PVar "src"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EVar "sum")))) (EVar "sources")) (EUnOp "!" (EFieldAccess (EVar "record") "prelude"))))) (DoLet false false (PVar "document") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "recordVersion")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EFieldAccess (EVar "record") "target"))) (ETuple (ELit (LString "finished")) (EApp (EVar "JBool") (EVar "finished"))) (ETuple (ELit (LString "selected")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "countsJson")) (EUnOp "!" (EFieldAccess (EVar "record") "selected")))) (ETuple (ELit (LString "read")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "option") (EListLit)) (EBinOp ">>" (EVar "withPrelude") (EVar "readJson"))) (EUnOp "!" (EVar "sourcesRead"))))) (ETuple (ELit (LString "identity")) (EVar "identity"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a caller that finds no record claims nothing for the run"))) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "record") "path")) (EApp (EVar "render") (EVar "document")))))))
(DTypeSig false "countsJson" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "countsJson" ((PTuple (PVar "doctests") (PVar "properties") (PVar "tests"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "JInt") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "JInt") (EVar "properties"))) (ETuple (ELit (LString "tests")) (EApp (EVar "JInt") (EVar "tests"))))))
(DTypeSig false "readJson" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "readJson" ((PVar "sources")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "path")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "path")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "sha256")) (EApp (EVar "JString") (EApp (EVar "sha256Hex") (EVar "src")))))))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EApp (EVar "omKeys") (EVar "sources"))))
# MARK
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "emitterSources" false) (mem "emittersHeard" false) (mem "listenForEmitters" false))))
(DUse false (UseGroup ("driver" "source_stamp") ((mem "BuildSources" true))))
(DUse false (UseGroup ("driver" "version") ((mem "medakaVersion" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("support" "content_digest") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("tools" "mcp_identity") ((mem "workerIdentity" false))))
(DUse false (UseGroup ("tools" "probe_transcript") ((mem "testRecordEnv" false))))
(DData Abstract "TestRecord" () ((variant "TestRecord" (ConNamed (field "path" (TyCon "String")) (field "target" (TyCon "String")) (field "stdlibDir" (TyCon "String")) (field "began" (TyCon "BuildSources")) (field "compare" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources")))) (field "selected" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (field "prelude" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))) ())
(DTypeSig false "sourcesRead" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "sourcesRead" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig true "openTestRecord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "BuildSources"))) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "TestRecord")))))))
(DFunDef false "openTestRecord" ((PVar "stdlibDir") (PVar "target") (PVar "compare")) (EMatch (EApp (EVar "getEnv") (EVar "testRecordEnv")) (arm (POr (PCon "None") (PCon "Some" (PLit (LString "")))) () (EVar "None")) (arm (PCon "Some" (PVar "path")) () (EBlock (DoExpr (EApp (EVar "listenForEmitters") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EVar "Some") (EVar "omEmpty")))) (DoExpr (EApp (EVar "Some") (ERecordCreate "TestRecord" ((fa "path" (EVar "path")) (fa "target" (EVar "target")) (fa "stdlibDir" (EVar "stdlibDir")) (fa "began" (EApp (EMethodRef "compare") (ELit LUnit))) (fa "compare" (EMethodRef "compare")) (fa "selected" (EApp (EVar "Ref") (EVar "None"))) (fa "prelude" (EApp (EVar "Ref") (EListLit)))))))))))
(DTypeSig true "noteTestSources" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Unit")))
(DFunDef false "noteTestSources" ((PVar "sources")) (EMatch (EUnOp "!" (EVar "sourcesRead")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EVar "Some") (EVar "sources"))))))
(DTypeSig true "recordSelected" (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "recordSelected" ((PCon "None") PWild PWild PWild) (ELit LUnit))
(DFunDef false "recordSelected" ((PCon "Some" (PVar "record")) (PVar "prelude") (PVar "src") (PVar "count")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "record") "prelude")) (EVar "prelude"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "record") "selected")) (EApp (EVar "Some") (EApp (EDictApp "count") (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "sourcesRead")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "record") "target")) (EVar "src"))) (EUnOp "!" (EVar "sourcesRead"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "record")) (EVar "False")) (EFieldAccess (EVar "record") "began")) (EApp (EVar "Some") (EVar "UnknownSources"))))))
(DTypeSig true "closeTestRecord" (TyFun (TyApp (TyCon "Option") (TyCon "TestRecord")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "closeTestRecord" ((PCon "None")) (ELit LUnit))
(DFunDef false "closeTestRecord" ((PCon "Some" (PVar "record"))) (EBlock (DoLet false false (PVar "sources") (EMatch (EFieldAccess (EVar "record") "began") (arm (PCon "MatchingSources") () (EApp (EFieldAccess (EVar "record") "compare") (ELit LUnit))) (arm (PVar "other") () (EVar "other")))) (DoLet false false (PVar "emitter") (EApp (EApp (EVar "emitterSources") (EApp (EVar "dirOf") (EFieldAccess (EVar "record") "stdlibDir"))) (EApp (EVar "emittersHeard") (ELit LUnit)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeRecord") (EVar "record")) (EVar "True")) (EVar "sources")) (EVar "emitter")))))
(DTypeSig false "writeRecord" (TyFun (TyCon "TestRecord") (TyFun (TyCon "Bool") (TyFun (TyCon "BuildSources") (TyFun (TyApp (TyCon "Option") (TyCon "BuildSources")) (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "writeRecord" ((PVar "record") (PVar "finished") (PVar "sources") (PVar "emitter")) (EBlock (DoLet false false (PVar "identity") (EApp (EApp (EApp (EApp (EVar "workerIdentity") (EVar "medakaVersion")) (EFieldAccess (EVar "record") "stdlibDir")) (EVar "sources")) (EVar "emitter"))) (DoLet false false (PVar "withPrelude") (ELam ((PVar "sources")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "sum") (PTuple (PVar "path") (PVar "src"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EDictApp "sum")))) (EVar "sources")) (EUnOp "!" (EFieldAccess (EVar "record") "prelude"))))) (DoLet false false (PVar "document") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "recordVersion")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EFieldAccess (EVar "record") "target"))) (ETuple (ELit (LString "finished")) (EApp (EVar "JBool") (EVar "finished"))) (ETuple (ELit (LString "selected")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "countsJson")) (EUnOp "!" (EFieldAccess (EVar "record") "selected")))) (ETuple (ELit (LString "read")) (EApp (EVar "jArray") (EApp (EApp (EApp (EVar "option") (EListLit)) (EBinOp ">>" (EVar "withPrelude") (EVar "readJson"))) (EUnOp "!" (EVar "sourcesRead"))))) (ETuple (ELit (LString "identity")) (EVar "identity"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a caller that finds no record claims nothing for the run"))) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "record") "path")) (EApp (EVar "render") (EVar "document")))))))
(DTypeSig false "countsJson" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Json")))
(DFunDef false "countsJson" ((PTuple (PVar "doctests") (PVar "properties") (PVar "tests"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "doctests")) (EApp (EVar "JInt") (EVar "doctests"))) (ETuple (ELit (LString "properties")) (EApp (EVar "JInt") (EVar "properties"))) (ETuple (ELit (LString "tests")) (EApp (EVar "JInt") (EVar "tests"))))))
(DTypeSig false "readJson" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Json"))))
(DFunDef false "readJson" ((PVar "sources")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "path")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "sha256")) (EApp (EVar "JString") (EApp (EVar "sha256Hex") (EVar "src")))))))) (EApp (EApp (EVar "omLookup") (EVar "path")) (EVar "sources"))))) (EApp (EVar "omKeys") (EVar "sources"))))
