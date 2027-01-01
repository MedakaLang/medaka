# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
import driver.interface_files.{
  loadPreludeInterface, PreludeInputs(..), SideFile(..), staleLine, FileVerdict,
  checkPreludeElab, loadPreludeElab, preludeDeclsVerdict, reportStaleLine
}
import support.util.{joinNl}
import support.stage_count.{stageExit}
import support.timer.{emitAbortTotal, flushPerfSinkProse}
import driver.diagnostics.{FileDiags(..), Diag(..), sourceReadDiag}
import driver.diag_json.{cjAllToJson}
import driver.run_envelope.{pendingStaleNotice, pendingPreludeNotices}
import driver.diag_report.{
  readDiagSrc, joinedOrNone, projectWarnings, renderFileErrors
}
import support.ordmap.{OrdMap}
import driver.source_read.{sourceNotUtf8Line, unreadableLine}

reportTrees : Option (String -> Unit) ->
  (String -> <IO> Unit) ->
  FileVerdict ->
  <IO> Unit
reportTrees staging stop verdict =
  reportStaleLine stop staging (staleLine TreesFile verdict)

export
reportDecls : Option (String -> Unit) ->
  (String -> <IO> Unit) ->
  PreludeInputs ->
  <IO> Unit
reportDecls staging stop prelude =
  reportStaleLine
    stop
    staging
    (staleLine DeclsFile (preludeDeclsVerdict prelude))

export
deferredInto : Bool -> String -> Option (String -> Unit)
deferredInto False _ = None
deferredInto True field = Some (msg =>
  pendingPreludeNotices := !pendingPreludeNotices ++ [(field, msg)])

export
takeShippedPrelude : (String -> Option (String -> Unit)) ->
  PreludeInputs ->
  <IO> Unit
takeShippedPrelude stagingFor prelude =
  let _ = loadPreludeInterface prelude
  reportTrees
    (stagingFor "stalePreludeTrees")
    runAbort
    (loadPreludeElab prelude)
  reportDecls (stagingFor "stalePreludeDecls") runAbort prelude

export
reportShippedHeaders : (String -> Option (String -> Unit)) ->
  PreludeInputs ->
  <IO> Unit
reportShippedHeaders stagingFor prelude =
  reportTrees
    (stagingFor "stalePreludeTrees")
    runAbort
    (checkPreludeElab prelude)
  reportDecls (stagingFor "stalePreludeDecls") runAbort prelude

export
flushStaleNoticeProse : Unit -> <IO> Unit
flushStaleNoticeProse _ =
  let _ = match !pendingStaleNotice
    None => ()
    Some msg =>
      pendingStaleNotice := None
      setAbortReport "" ""
      ePutStrLn msg
  let notices = !pendingPreludeNotices
  pendingPreludeNotices := []
  emitWarningLines (map snd notices)

export
dieMsg : String -> <IO> Unit
-- The shipped CLI cannot depend on the entry probe that also prints and exits.
-- lint-disable-next-line rule-duplicate-body
dieMsg msg =
  emitAbortTotal ()
  ePutStrLn msg
  stageExit 1

export
runAbort : String -> <IO> Unit
-- Flush deferred warnings before timing and the final diagnostic on prose exits.
runAbort msg =
  flushStaleNoticeProse ()
  emitAbortTotal ()
  flushPerfSinkProse ()
  dieMsg msg

export
orExit : Result String a -> <IO> a
orExit (Ok v) = v
orExit (Err msg) =
  runAbort msg
  panic msg

export
emitWarningLines : List String -> <IO> Unit
emitWarningLines [] = ()
emitWarningLines ls = ePutStrLn (joinNl ls)

-- The errors of a project's files, rendered; the warnings its report shows; and how
-- many more its libraries carry (`projectWarnings`, which reads [foreignOf]).
export
locatedProjectDiags : (Unit -> <IO> OrdMap Unit) ->
  List (String, List Diag) ->
  <IO> (Option String, List FileDiags, Int)
locatedProjectDiags foreignOf results =
  let files = map readDiagSrc results
  match joinedOrNone (flatMap renderFileErrors files)
    Some errText => (Some errText, [], 0)
    None =>
      let (warns, hidden) = projectWarnings foreignOf files
      (None, warns, hidden)

-- The check family's prelude: load `<stdlibDir>/core.mdki` into the prelude
-- cache, and report a stale file on stderr, once per process: the interface,
-- then the declarations `readPreludeSources` took or did not.  Under
-- MEDAKA_STRICT a stale file stops the verb, as a stale binary does.  `run`
-- and `build` do not call this: `run --json`'s machine channel is stderr.
export
loadCheckPrelude : PreludeInputs -> <IO> Unit
loadCheckPrelude prelude =
  let verdict = loadPreludeInterface prelude
  reportStaleLine dieMsg None (staleLine InterfaceFile verdict)
  reportDecls None dieMsg prelude

-- The same load for a verb outside the check family, which prints nothing: a
-- stale file only means core is checked from source.
export
seedCheckPrelude : PreludeInputs -> <IO> Unit
seedCheckPrelude prelude =
  let _ = loadPreludeInterface prelude
  ()

-- A verb that stages no line.
export
unstaged : String -> Option (String -> Unit)
unstaged _ = None

-- The trees' verdict for a verb whose emitter children take them (`build`,
-- `test`), read without decoding them; the children print nothing.  The
-- declarations' verdict is this process's own.
export
reportChildTrees : PreludeInputs -> <IO> Unit
reportChildTrees prelude =
  reportTrees None dieMsg (checkPreludeElab prelude)
  reportDecls None dieMsg prelude

-- `test --json`'s exits that write no stderr envelope: flush the deferred
-- notice as prose first, so a stale-binary verdict is never dropped.
export
testDie : String -> <IO> Unit
testDie msg =
  flushStaleNoticeProse ()
  dieMsg msg

export
testExit : Int -> <IO> Unit
testExit code =
  flushStaleNoticeProse ()
  stageExit code

-- The envelope for a target the entry read refused, unlocated, whose code tells a
-- file that does not exist from a module that does not (`R-MODULE-LOAD`).
export
cjSourceReadJson : String -> Option String -> String
cjSourceReadJson target why = cjAllToJson [
  FileDiags { path = target, source = "", diags = [sourceReadDiag target why] },
]

-- The line `fmt` and the codemods print for a file they could not read: the
-- encoding refusal carries its own path, any other failure is prefixed with it.
export
sourceReadLine : String -> Option String -> String
sourceReadLine file None = "error: \{sourceNotUtf8Line file}"
sourceReadLine file (Some msg) = unreadableLine "\{file}: \{msg}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "FileVerdict" false) (mem "checkPreludeElab" false) (mem "loadPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false) (mem "flushPerfSinkProse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "Diag" true) (mem "sourceReadDiag" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingStaleNotice" false) (mem "pendingPreludeNotices" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "joinedOrNone" false) (mem "projectWarnings" false) (mem "renderFileErrors" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Line" false) (mem "unreadableLine" false))))
(DTypeSig false "reportTrees" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportTrees" ((PVar "staging") (PVar "stop") (PVar "verdict")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "staging")) (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig true "reportDecls" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportDecls" ((PVar "staging") (PVar "stop") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "staging")) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude")))))
(DTypeSig true "deferredInto" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "deferredInto" ((PCon "False") PWild) (EVar "None"))
(DFunDef false "deferredInto" ((PCon "True") (PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "pendingPreludeNotices")) (EBinOp "++" (EUnOp "!" (EVar "pendingPreludeNotices")) (EListLit (ETuple (EVar "field") (EVar "msg"))))))))
(DTypeSig true "takeShippedPrelude" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "takeShippedPrelude" ((PVar "stagingFor") (PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeTrees")))) (EVar "runAbort")) (EApp (EVar "loadPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeDecls")))) (EVar "runAbort")) (EVar "prelude")))))
(DTypeSig true "reportShippedHeaders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportShippedHeaders" ((PVar "stagingFor") (PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeTrees")))) (EVar "runAbort")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeDecls")))) (EVar "runAbort")) (EVar "prelude")))))
(DTypeSig true "flushStaleNoticeProse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushStaleNoticeProse" (PWild) (EBlock (DoLet false false PWild (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "msg")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))))))) (DoLet false false (PVar "notices") (EUnOp "!" (EVar "pendingPreludeNotices"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingPreludeNotices")) (EListLit))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "notices"))))))
(DTypeSig true "dieMsg" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dieMsg" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "runAbort" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAbort" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "flushPerfSinkProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig true "orExit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "orExit" ((PCon "Ok" (PVar "v"))) (EVar "v"))
(DFunDef false "orExit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "runAbort") (EVar "msg"))) (DoExpr (EApp (EVar "panic") (EVar "msg")))))
(DTypeSig true "emitWarningLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitWarningLines" ((PList)) (ELit LUnit))
(DFunDef false "emitWarningLines" ((PVar "ls")) (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "locatedProjectDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileDiags")) (TyCon "Int"))))))
(DFunDef false "locatedProjectDiags" ((PVar "foreignOf") (PVar "results")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "results"))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EApp (EApp (EVar "flatMap") (EVar "renderFileErrors")) (EVar "files"))) (arm (PCon "Some" (PVar "errText")) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "warns") (PVar "hidden")) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "files"))) (DoExpr (ETuple (EVar "None") (EVar "warns") (EVar "hidden")))))))))
(DTypeSig true "loadCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "loadCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig true "seedCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (ELit LUnit))))
(DTypeSig true "unstaged" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unstaged" (PWild) (EVar "None"))
(DTypeSig true "reportChildTrees" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportChildTrees" ((PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EVar "None")) (EVar "dieMsg")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig true "testDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testDie" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig true "testExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (EVar "code")))))
(DTypeSig true "cjSourceReadJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "cjSourceReadJson" ((PVar "target") (PVar "why")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why")))))))))
(DTypeSig true "sourceReadLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "file")))) (ELit (LString ""))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "Some" (PVar "msg"))) (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "FileVerdict" false) (mem "checkPreludeElab" false) (mem "loadPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false) (mem "flushPerfSinkProse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "Diag" true) (mem "sourceReadDiag" false))))
(DUse false (UseGroup ("driver" "diag_json") ((mem "cjAllToJson" false))))
(DUse false (UseGroup ("driver" "run_envelope") ((mem "pendingStaleNotice" false) (mem "pendingPreludeNotices" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "readDiagSrc" false) (mem "joinedOrNone" false) (mem "projectWarnings" false) (mem "renderFileErrors" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Line" false) (mem "unreadableLine" false))))
(DTypeSig false "reportTrees" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportTrees" ((PVar "staging") (PVar "stop") (PVar "verdict")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "staging")) (EApp (EApp (EVar "staleLine") (EVar "TreesFile")) (EVar "verdict"))))
(DTypeSig true "reportDecls" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "reportDecls" ((PVar "staging") (PVar "stop") (PVar "prelude")) (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "stop")) (EVar "staging")) (EApp (EApp (EVar "staleLine") (EVar "DeclsFile")) (EApp (EVar "preludeDeclsVerdict") (EVar "prelude")))))
(DTypeSig true "deferredInto" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "deferredInto" ((PCon "False") PWild) (EVar "None"))
(DFunDef false "deferredInto" ((PCon "True") (PVar "field")) (EApp (EVar "Some") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "pendingPreludeNotices")) (EBinOp "++" (EUnOp "!" (EVar "pendingPreludeNotices")) (EListLit (ETuple (EVar "field") (EVar "msg"))))))))
(DTypeSig true "takeShippedPrelude" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "takeShippedPrelude" ((PVar "stagingFor") (PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeTrees")))) (EVar "runAbort")) (EApp (EVar "loadPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeDecls")))) (EVar "runAbort")) (EVar "prelude")))))
(DTypeSig true "reportShippedHeaders" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))) (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "reportShippedHeaders" ((PVar "stagingFor") (PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeTrees")))) (EVar "runAbort")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EApp (EVar "stagingFor") (ELit (LString "stalePreludeDecls")))) (EVar "runAbort")) (EVar "prelude")))))
(DTypeSig true "flushStaleNoticeProse" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "flushStaleNoticeProse" (PWild) (EBlock (DoLet false false PWild (EMatch (EUnOp "!" (EVar "pendingStaleNotice")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "msg")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingStaleNotice")) (EVar "None"))) (DoExpr (EApp (EApp (EVar "setAbortReport") (ELit (LString ""))) (ELit (LString "")))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))))))) (DoLet false false (PVar "notices") (EUnOp "!" (EVar "pendingPreludeNotices"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "pendingPreludeNotices")) (EListLit))) (DoExpr (EApp (EVar "emitWarningLines") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "notices"))))))
(DTypeSig true "dieMsg" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dieMsg" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "ePutStrLn") (EVar "msg"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 1))))))
(DTypeSig true "runAbort" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "runAbort" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "emitAbortTotal") (ELit LUnit))) (DoExpr (EApp (EVar "flushPerfSinkProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig true "orExit" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "orExit" ((PCon "Ok" (PVar "v"))) (EVar "v"))
(DFunDef false "orExit" ((PCon "Err" (PVar "msg"))) (EBlock (DoExpr (EApp (EVar "runAbort") (EVar "msg"))) (DoExpr (EApp (EVar "panic") (EVar "msg")))))
(DTypeSig true "emitWarningLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "emitWarningLines" ((PList)) (ELit LUnit))
(DFunDef false "emitWarningLines" ((PVar "ls")) (EApp (EVar "ePutStrLn") (EApp (EVar "joinNl") (EVar "ls"))))
(DTypeSig true "locatedProjectDiags" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileDiags")) (TyCon "Int"))))))
(DFunDef false "locatedProjectDiags" ((PVar "foreignOf") (PVar "results")) (EBlock (DoLet false false (PVar "files") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "results"))) (DoExpr (EMatch (EApp (EVar "joinedOrNone") (EApp (EApp (EDictApp "flatMap") (EVar "renderFileErrors")) (EVar "files"))) (arm (PCon "Some" (PVar "errText")) () (ETuple (EApp (EVar "Some") (EVar "errText")) (EListLit) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "warns") (PVar "hidden")) (EApp (EApp (EVar "projectWarnings") (EVar "foreignOf")) (EVar "files"))) (DoExpr (ETuple (EVar "None") (EVar "warns") (EVar "hidden")))))))))
(DTypeSig true "loadCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "loadCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false (PVar "verdict") (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (EApp (EApp (EApp (EVar "reportStaleLine") (EVar "dieMsg")) (EVar "None")) (EApp (EApp (EVar "staleLine") (EVar "InterfaceFile")) (EVar "verdict")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig true "seedCheckPrelude" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "seedCheckPrelude" ((PVar "prelude")) (EBlock (DoLet false false PWild (EApp (EVar "loadPreludeInterface") (EVar "prelude"))) (DoExpr (ELit LUnit))))
(DTypeSig true "unstaged" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unstaged" (PWild) (EVar "None"))
(DTypeSig true "reportChildTrees" (TyFun (TyCon "PreludeInputs") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "reportChildTrees" ((PVar "prelude")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportTrees") (EVar "None")) (EVar "dieMsg")) (EApp (EVar "checkPreludeElab") (EVar "prelude")))) (DoExpr (EApp (EApp (EApp (EVar "reportDecls") (EVar "None")) (EVar "dieMsg")) (EVar "prelude")))))
(DTypeSig true "testDie" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testDie" ((PVar "msg")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "dieMsg") (EVar "msg")))))
(DTypeSig true "testExit" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "testExit" ((PVar "code")) (EBlock (DoExpr (EApp (EVar "flushStaleNoticeProse") (ELit LUnit))) (DoExpr (EApp (EVar "stageExit") (EVar "code")))))
(DTypeSig true "cjSourceReadJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "cjSourceReadJson" ((PVar "target") (PVar "why")) (EApp (EVar "cjAllToJson") (EListLit (ERecordCreate "FileDiags" ((fa "path" (EVar "target")) (fa "source" (ELit (LString ""))) (fa "diags" (EListLit (EApp (EApp (EVar "sourceReadDiag") (EVar "target")) (EVar "why")))))))))
(DTypeSig true "sourceReadLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "None")) (EBinOp "++" (EBinOp "++" (ELit (LString "error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Line") (EVar "file")))) (ELit (LString ""))))
(DFunDef false "sourceReadLine" ((PVar "file") (PCon "Some" (PVar "msg"))) (EApp (EVar "unreadableLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))
