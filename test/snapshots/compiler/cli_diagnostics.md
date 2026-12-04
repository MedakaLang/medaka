# META
source_lines=127
stages=DESUGAR,MARK
# SOURCE
import driver.interface_files.{
  loadPreludeInterface, PreludeInputs(..), SideFile(..), staleLine, FileVerdict,
  checkPreludeElab, loadPreludeElab, preludeDeclsVerdict, reportStaleLine
}
import support.util.{joinNl}
import support.stage_count.{stageExit}
import support.timer.{emitAbortTotal, flushPerfSinkProse}
import driver.diagnostics.{
  Diag(..), pendingStaleNotice, pendingPreludeNotices, readDiagSrc, diagIsWarn,
  cohWarnsOfTriple, joinedOrNone, renderTripleErrors, isCoherenceWarn
}

export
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

-- The loader puts the entry last. Only imported warnings hidden by the
-- coherence filter contribute to the additional-diagnostics count.
export
locatedProjectDiags : List (String, List Diag) ->
  <IO> (Option String, List (String, String, List Diag), Int)
locatedProjectDiags results =
  let triples = map readDiagSrc results
  (
    joinedOrNone (flatMap renderTripleErrors triples),
    map cohWarnsOfTriple triples,
    length (flatMap hiddenWarnsOfTriple (dropEntryTriple triples)),
  )

hiddenWarnsOfTriple : (String, String, List Diag) -> List Diag
hiddenWarnsOfTriple (_, _, diags) = filter isHiddenNonEntryWarn diags

isHiddenNonEntryWarn : Diag -> Bool
isHiddenNonEntryWarn d = diagIsWarn d && not (isCoherenceWarn d)

dropEntryTriple : List (String, String, List Diag) ->
  List (String, String, List Diag)
dropEntryTriple [] = []
dropEntryTriple [_] = []
dropEntryTriple (t :: rest) = t :: dropEntryTriple rest
# DESUGAR
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "FileVerdict" false) (mem "checkPreludeElab" false) (mem "loadPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false) (mem "flushPerfSinkProse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "pendingStaleNotice" false) (mem "pendingPreludeNotices" false) (mem "readDiagSrc" false) (mem "diagIsWarn" false) (mem "cohWarnsOfTriple" false) (mem "joinedOrNone" false) (mem "renderTripleErrors" false) (mem "isCoherenceWarn" false))))
(DTypeSig true "reportTrees" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))))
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
(DTypeSig true "locatedProjectDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int")))))
(DFunDef false "locatedProjectDiags" ((PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EVar "map") (EVar "readDiagSrc")) (EVar "results"))) (DoExpr (ETuple (EApp (EVar "joinedOrNone") (EApp (EApp (EVar "flatMap") (EVar "renderTripleErrors")) (EVar "triples"))) (EApp (EApp (EVar "map") (EVar "cohWarnsOfTriple")) (EVar "triples")) (EApp (EVar "length") (EApp (EApp (EVar "flatMap") (EVar "hiddenWarnsOfTriple")) (EApp (EVar "dropEntryTriple") (EVar "triples"))))))))
(DTypeSig false "hiddenWarnsOfTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "hiddenWarnsOfTriple" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EVar "filter") (EVar "isHiddenNonEntryWarn")) (EVar "diags")))
(DTypeSig false "isHiddenNonEntryWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isHiddenNonEntryWarn" ((PVar "d")) (EBinOp "&&" (EApp (EVar "diagIsWarn") (EVar "d")) (EApp (EVar "not") (EApp (EVar "isCoherenceWarn") (EVar "d")))))
(DTypeSig false "dropEntryTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "dropEntryTriple" ((PList)) (EListLit))
(DFunDef false "dropEntryTriple" ((PList PWild)) (EListLit))
(DFunDef false "dropEntryTriple" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EVar "t") (EApp (EVar "dropEntryTriple") (EVar "rest"))))
# MARK
(DUse false (UseGroup ("driver" "interface_files") ((mem "loadPreludeInterface" false) (mem "PreludeInputs" true) (mem "SideFile" true) (mem "staleLine" false) (mem "FileVerdict" false) (mem "checkPreludeElab" false) (mem "loadPreludeElab" false) (mem "preludeDeclsVerdict" false) (mem "reportStaleLine" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "emitAbortTotal" false) (mem "flushPerfSinkProse" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" true) (mem "pendingStaleNotice" false) (mem "pendingPreludeNotices" false) (mem "readDiagSrc" false) (mem "diagIsWarn" false) (mem "cohWarnsOfTriple" false) (mem "joinedOrNone" false) (mem "renderTripleErrors" false) (mem "isCoherenceWarn" false))))
(DTypeSig true "reportTrees" (TyFun (TyApp (TyCon "Option") (TyFun (TyCon "String") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyCon "FileVerdict") (TyEffect ("IO") None (TyCon "Unit"))))))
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
(DTypeSig true "locatedProjectDiags" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "Int")))))
(DFunDef false "locatedProjectDiags" ((PVar "results")) (EBlock (DoLet false false (PVar "triples") (EApp (EApp (EMethodRef "map") (EVar "readDiagSrc")) (EVar "results"))) (DoExpr (ETuple (EApp (EVar "joinedOrNone") (EApp (EApp (EDictApp "flatMap") (EVar "renderTripleErrors")) (EVar "triples"))) (EApp (EApp (EMethodRef "map") (EVar "cohWarnsOfTriple")) (EVar "triples")) (EApp (EMethodRef "length") (EApp (EApp (EDictApp "flatMap") (EVar "hiddenWarnsOfTriple")) (EApp (EVar "dropEntryTriple") (EVar "triples"))))))))
(DTypeSig false "hiddenWarnsOfTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyApp (TyCon "List") (TyCon "Diag"))))
(DFunDef false "hiddenWarnsOfTriple" ((PTuple PWild PWild (PVar "diags"))) (EApp (EApp (EMethodRef "filter") (EVar "isHiddenNonEntryWarn")) (EVar "diags")))
(DTypeSig false "isHiddenNonEntryWarn" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "isHiddenNonEntryWarn" ((PVar "d")) (EBinOp "&&" (EApp (EVar "diagIsWarn") (EVar "d")) (EApp (EVar "not") (EApp (EVar "isCoherenceWarn") (EVar "d")))))
(DTypeSig false "dropEntryTriple" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))
(DFunDef false "dropEntryTriple" ((PList)) (EListLit))
(DFunDef false "dropEntryTriple" ((PList PWild)) (EListLit))
(DFunDef false "dropEntryTriple" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EVar "t") (EApp (EVar "dropEntryTriple") (EVar "rest"))))
