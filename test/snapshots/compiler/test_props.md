# META
source_lines=542
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_props.mdk — the property phase: planning a file's
-- properties, elaborating the bridges custom `Arbitrary` parameters need, and
-- running the compiled engines' rows.
--
-- The interpreter's rows come from the worker child (`tools/test_worker.mdk`),
-- which plans with the functions here.

import frontend.ast.{Decl(..), Loc(..), PropParam(..), Ty}
import list.{findMap, zipWith}
import tools.target_parse.{TestTarget}
import types.publish.{TcDiag(..), eachReport, tcLoc}
import tools.doctest.{Engine(..), engineName}
import tools.native_props.{runNativePlannedPropRequests}
import tools.native_probe.{NativeArmResults(..), NativePropLeaf, armResultsFor}
import tools.probe_backend.{probeBackendOf}
import tools.prop_plan.{
  PlanModule(..), CustomPlan(..), GenPlan, PlanEnv, PlanError(..),
  PlanErrorReason(..), customPlansReachable, planErrorText
}
import tools.prop_runner.{
  hasProps, preparePlannedPropRequests, PreparedPropRequest(..), PropHelper(..),
  PropResult(..), PropStatus(..), PropFailureKind(..), PropRequest(..)
}
import tools.prop_helpers.{PropHelpers(..), propHelpersForPlans}
import tools.eval_props.{EvalWorkerRows(..)}
import tools.test_pins.{TargetPins}
import support.diag_codes.{DiagCode(..)}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert, omKeys, omLookup}
import support.util.{filterList, reverseL, anyList}
import types.tc_diag_text.{tcDiagGoalKey}
import tools.test_options.{TestOptions}
import tools.test_selection.{propRequestsFor}
import tools.test_trees.{
  EngineRows, HelperDrive(..), ProgramTrees, elaboratedRootProps, perfRow
}

-- What came of elaborating the bridges custom `Arbitrary` parameters need, a
-- second graph elaboration beside the program's own: the graph with the accepted
-- [helpers] in its last module, why the typechecker rejected the bridge of each
-- route word it rejected, and a [fault] when a bridge changed a diagnostic
-- outside its own source, which leaves no helper in use.
public export data HelperValidation = HelperValidation {
  trees : ProgramTrees,
  helpers : List PropHelper,
  rejected : OrdMap BridgeRefusal,
  fault : Option String,
}

-- Why no bridge for a carrier typechecks, in the words of the property.
public export data BridgeRefusal = BridgeRefusal PlanErrorReason String

-- A bridge names bindings the program does not have, so its report is repeated only
-- where the report is of a goal, whose text is made of the carrier's types.  The
-- instance's own methods are checked at their declaration, so what a bridge can
-- still break is a bound the carrier is written at.
bridgeRefusal : TcDiag -> BridgeRefusal
bridgeRefusal (TcDiag code _ _ message _ _ _) = match code
  TNoImpl | TAmbiguousInstance => BridgeRefusal PEUnusableArbitrary message
  TAuthority => BridgeRefusal PEBounded ""
  _ => BridgeRefusal PEUnusableArbitrary ""

-- [requests] planned against the program's root module, under the `prop-plan`
-- row.
export
planProps : TestTarget ->
  ProgramTrees ->
  List PropRequest ->
  <IO> Result PlanError (PlanEnv, List PreparedPropRequest)
planProps target trees requests =
  let root = rootPlanModuleId trees.written.modules target.path
  let modules = planModules trees
  let props = elaboratedRootProps trees.modules target.decls
  perfRow "prop-plan" root (_ =>
    preparePlannedPropRequests root modules requests props)

-- Prop phase as pure data: same single-file/multi-module split as the human
-- path, with raw engine outcomes graded only after both engines complete.
-- The raw runner stays ledger-agnostic. A command report builds this index once
-- for its selected file, derives per-engine requests (including a pin's replay
-- seed/case count), then grades the raw rows separately.
export
propsReportPinned : TestOptions ->
  TestTarget ->
  TargetPins ->
  Result String ProgramTrees ->
  EngineRows ->
  <IO> List PropResult
propsReportPinned options target pins trees rows
  | not (hasProps target.decls) = []
  | otherwise = match trees
    Err _ => []
    Ok program => nativePropRowsOr options.engines rows.merged (_ =>
      propsReportEngines options target pins program rows.worker)

-- The merged probe's property rows when [engines] is the one engine that built
-- it, else the rows [run] computes.
nativePropRowsOr : List Engine ->
  Option NativeArmResults ->
  (Unit -> <IO> List PropResult) ->
  <IO> List PropResult
nativePropRowsOr [engine] native run = match armResultsFor engine native
  Some (NativeArmResults _ _ rows _ _) => rows
  None => run ()
nativePropRowsOr _ _ run = run ()

-- The parent keeps the native engine in-process, but isolates every interpreter
-- property batch. A language panic cannot cross this process boundary, so native
-- results still arrive after a panicking generator, shrinker, or property body.
propsReportEngines : TestOptions ->
  TestTarget ->
  TargetPins ->
  ProgramTrees ->
  EvalWorkerRows ->
  <IO> List PropResult
propsReportEngines options target pins trees worker = flatMap rowsOf options.engines
  where
    rowsOf engine = match probeBackendOf engine
      None => workerPropRows worker
      Some backend =>
        let leaf = runNativePlannedPropRequests backend
        compiledPropRows options target pins engine leaf trees

-- One compiled engine's properties, run on [leaf].  Bridges are elaborated only
-- for a file with a custom `Arbitrary` parameter.  The plan that finds them is
-- made from the interpreter's requests: a pin can give each engine its own seed
-- and case count, so these are not the requests the engine runs.
compiledPropRows : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  NativePropLeaf ->
  ProgramTrees ->
  <IO> List PropResult
compiledPropRows options target pins engine leaf trees =
  let requests = propRequestsFor options target pins engine
  let structural =
    _ => leaf target.path target.source (planModules trees) requests
  match planProps target trees (propRequestsFor options target pins EngInterp)
    Err _ => structural ()
    Ok (planEnv, planned) =>
      let plans = preparedPlans planned
      match customPlansReachable planEnv plans
        [] => structural ()
        _ =>
          perfRow "test-elab" "bridges" (_ =>
              validateHelperPlans planEnv trees plans)
            |> bridgedPropRows engine leaf target requests

-- The compiled property phase on the leaf the merged probe hands it: the path
-- `propsReportEngines` takes for a compiled engine.
export
nativePropPhase : TestOptions ->
  TestTarget ->
  TargetPins ->
  Engine ->
  Result String ProgramTrees ->
  NativePropLeaf ->
  <IO> List PropResult
nativePropPhase options target pins engine trees leaf
  | not (hasProps target.decls) = []
  | otherwise = match trees
    Err _ => []
    Ok program => compiledPropRows options target pins engine leaf program

-- What the interpreter worker answered for one file is an `EvalWorkerRows`. The
-- run asks once, at the first phase it reaches, and every phase reads it.
workerPropRows : EvalWorkerRows -> List PropResult
workerPropRows (EvalWorkerRows props _) = props

export
preparedPlans : List PreparedPropRequest -> List GenPlan
preparedPlans rows = preparedPlansGo rows []

preparedPlansGo : List PreparedPropRequest -> List GenPlan -> List GenPlan
preparedPlansGo [] acc = reverseL acc
preparedPlansGo ((PreparedRun _ _ plans) :: rest) acc =
  preparedPlansGo rest (prependPlans plans acc)
preparedPlansGo (_ :: rest) acc = preparedPlansGo rest acc

prependPlans : List GenPlan -> List GenPlan -> List GenPlan
prependPlans [] acc = acc
prependPlans (plan :: rest) acc = prependPlans rest (plan :: acc)

-- Elaborates the program of [trees] with the bridges [plans] need, dropping the
-- plans of each bridge the typechecker rejects until the rest elaborate.  The
-- program's own diagnostics are keyed by their complete typecheck goal.  A
-- helper pass is allowed to add only diagnostics located in a synthetic helper
-- body.  Both elaborations are those of [trees]'s own drive (`HelperDrive`),
-- and a program left with no bridge keeps [trees].
export
validateHelperPlans : PlanEnv ->
  ProgramTrees ->
  List GenPlan ->
  <IO> HelperValidation
validateHelperPlans planEnv trees plans0 = go (helperDiagIndex (trees.helperDrive.own ())) plans0 omEmpty
  where
    withoutHelpers rejected fault = HelperValidation {
      trees = trees,
      helpers = [],
      rejected = rejected,
      fault = fault,
    }
    go known plans rejected =
      let (PropHelpers helpers decls) = propHelpersForPlans planEnv plans
      match helpers
        [] => withoutHelpers rejected None
        _ =>
          let (bridged, diags) = trees.helperDrive.bridged decls
          let delta = helperDiagDelta known diags
          let helperFiles = helperFileIndex helpers 0 omEmpty
          let (bad, unexpected) =
            helperDiagFailures helperFiles delta omEmpty False
          if isEmpty (omKeys bad) then
            if unexpected then
              withoutHelpers
                rejected
                (Some
                  "property helper elaboration produced an unattributed diagnostic")
            else
              HelperValidation {
                trees = bridged,
                helpers = helpers,
                rejected = rejected,
                fault = None,
              }
          else
            let merged = mergeHelperFailures rejected bad
            go known (filterHelperPlans planEnv merged plans) merged

helperDiagIndex : List (String, TcDiag) -> OrdMap Unit
helperDiagIndex [] = omEmpty
helperDiagIndex (diag :: rest) =
  omInsert (tcDiagGoalKey diag) () (helperDiagIndex rest)

helperDiagDelta : OrdMap Unit -> List (String, TcDiag) -> List (String, TcDiag)
helperDiagDelta _ [] = []
helperDiagDelta baseline (diag :: rest)
  | omHasKey (tcDiagGoalKey diag) baseline = helperDiagDelta baseline rest
  | otherwise = diag :: helperDiagDelta baseline rest

helperFileIndex : List PropHelper -> Int -> OrdMap String -> OrdMap String
helperFileIndex [] _ acc = acc
helperFileIndex ((PropHelper word _ _) :: rest) i acc =
  helperFileIndex
    rest
    (i + 1)
    (omInsert "<property-helper:\{intToString i}>" word acc)

helperDiagFailures : OrdMap String ->
  List (String, TcDiag) ->
  OrdMap BridgeRefusal ->
  Bool ->
  (OrdMap BridgeRefusal, Bool)
helperDiagFailures files diags bad unexpected =
  placedHelperFailures
    files
    (flatMap ((mid, d) => map (r => (mid, r)) (eachReport d)) diags)
    bad
    unexpected

placedHelperFailures : OrdMap String ->
  List (String, TcDiag) ->
  OrdMap BridgeRefusal ->
  Bool ->
  (OrdMap BridgeRefusal, Bool)
placedHelperFailures _ [] bad unexpected = (bad, unexpected)
placedHelperFailures files ((_, diag) :: rest) bad unexpected = match tcLoc diag
  Some (Loc file _ _ _ _) => match omLookup file files
    Some word =>
      placedHelperFailures
        files
        rest
        (omInsert word (bridgeRefusal diag) bad)
        unexpected
    None => placedHelperFailures files rest bad True
  None => placedHelperFailures files rest bad True

mergeHelperFailures : OrdMap BridgeRefusal ->
  OrdMap BridgeRefusal ->
  OrdMap BridgeRefusal
mergeHelperFailures prior next = mergeHelperFailureKeys (omKeys next) prior next

mergeHelperFailureKeys : List String ->
  OrdMap BridgeRefusal ->
  OrdMap BridgeRefusal ->
  OrdMap BridgeRefusal
mergeHelperFailureKeys [] acc _ = acc
mergeHelperFailureKeys (word :: rest) acc next = match omLookup word next
  None => mergeHelperFailureKeys rest acc next
  Some refusal => mergeHelperFailureKeys rest (omInsert word refusal acc) next

filterHelperPlans : PlanEnv ->
  OrdMap BridgeRefusal ->
  List GenPlan ->
  List GenPlan
filterHelperPlans env rejected =
  filterList (planHasNoRejectedCarrier env rejected)

planHasNoRejectedCarrier : PlanEnv -> OrdMap BridgeRefusal -> GenPlan -> Bool
planHasNoRejectedCarrier env rejected plan =
  not (anyList (customRejected rejected) (customPlansReachable env [plan]))

plansHaveNoRejectedCarrier : PlanEnv ->
  OrdMap BridgeRefusal ->
  List GenPlan ->
  Bool
plansHaveNoRejectedCarrier env rejected plans =
  not (anyList (customRejected rejected) (customPlansReachable env plans))

customRejected : OrdMap BridgeRefusal -> CustomPlan -> Bool
customRejected rejected (CustomPlan _ _ word) = omHasKey word rejected

-- One compiled engine's properties over the graph [validation] elaborated.  A
-- row whose bridge did not elaborate reports that; the rest run on [leaf].
bridgedPropRows : Engine ->
  NativePropLeaf ->
  TestTarget ->
  List PropRequest ->
  HelperValidation ->
  <IO> List PropResult
bridgedPropRows engine leaf target requests validation =
  let label = engineName engine
  match planProps target validation.trees requests
    Err err => preparedResults (map (preparedPlanError label err) requests)
    Ok (env, planned) =>
      runPreparedNativeRows
        label
        leaf
        (rejectUnbridged env label validation planned)
        target
        (planModules validation.trees)

-- Marks the rows whose bridge did not elaborate.  When elaborating the bridges
-- changed a diagnostic outside their own source, no bridge is trusted: every row
-- that needs one is a protocol error, and the structural rows run against the
-- original graph.
export
rejectUnbridged : PlanEnv ->
  String ->
  HelperValidation ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectUnbridged env label validation rows = match validation.fault
  Some message => rejectPreparedProtocolCustom env label message rows
  None => rejectPreparedHelpers env label validation.rejected rows

runPreparedNativeRows : String ->
  NativePropLeaf ->
  List PreparedPropRequest ->
  TestTarget ->
  List PlanModule ->
  <IO> List PropResult
runPreparedNativeRows engine leaf rows target modules =
  mergeNativePreparedRows
    engine
    rows
    (leaf target.path target.source modules (preparedRequests rows))

preparedRequests : List PreparedPropRequest -> List PropRequest
preparedRequests [] = []
preparedRequests ((PreparedRun request _ _) :: rest) =
  request :: preparedRequests rest
preparedRequests (_ :: rest) = preparedRequests rest

export
preparedResults : List PreparedPropRequest -> List PropResult
preparedResults [] = []
preparedResults ((PreparedResult result) :: rest) =
  result :: preparedResults rest
preparedResults (_ :: rest) = preparedResults rest

mergeNativePreparedRows : String ->
  List PreparedPropRequest ->
  List PropResult ->
  List PropResult
mergeNativePreparedRows _ [] [] = []
mergeNativePreparedRows engine [] (_ :: _) =
  [unexpectedNativeProtocolResult engine]
mergeNativePreparedRows engine ((PreparedResult result) :: rest) native =
  propResultForEngine engine result
    :: mergeNativePreparedRows engine rest native
mergeNativePreparedRows engine ((PreparedRun request _ _) :: rest) [] =
  nativeProtocolResult engine request :: mergeNativePreparedRows engine rest []
mergeNativePreparedRows engine ((PreparedRun _ _ _) :: rest) (native :: nativeRest) =
  native :: mergeNativePreparedRows engine rest nativeRest

export
preparedPlanError : String -> PlanError -> PropRequest -> PreparedPropRequest
preparedPlanError engine err (PropRequest name seed cases) =
  PreparedResult
    (PropResult
      engine
      name
      PropErroredResult
      (Some PropCapabilityError)
      (planErrorText err)
      seed
      cases)

rejectPreparedHelpers : PlanEnv ->
  String ->
  OrdMap BridgeRefusal ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectPreparedHelpers env engine rejected requests = go requests
  where
    go [] = []
    go ((row@(PreparedResult _)) :: rest) = row :: go rest
    go ((row@(PreparedRun request decl plans)) :: rest) =
      let next = go rest
      if plansHaveNoRejectedCarrier env rejected plans then
        row :: next
      else
        PreparedResult
            (helperCapabilityResult env engine request decl rejected plans)
          :: next

rejectPreparedProtocolCustom : PlanEnv ->
  String ->
  String ->
  List PreparedPropRequest ->
  List PreparedPropRequest
rejectPreparedProtocolCustom env engine message requests = go requests
  where
    go [] = []
    go ((row@(PreparedResult _)) :: rest) = row :: go rest
    go ((row@(PreparedRun request _ plans)) :: rest) =
      let next = go rest
      match customPlansReachable env plans
        [] => row :: next
        _ =>
          PreparedResult (helperProtocolResult engine message request) :: next

export
helperProtocolResult : String -> String -> PropRequest -> PropResult
helperProtocolResult engine message (PropRequest name seed cases) =
  PropResult
    engine
    name
    PropErroredResult
    (Some PropProtocolError)
    message
    seed
    cases

helperCapabilityResult : PlanEnv ->
  String ->
  PropRequest ->
  Decl ->
  OrdMap BridgeRefusal ->
  List GenPlan ->
  PropResult
helperCapabilityResult env engine (PropRequest name seed cases) decl rejected plans =
  match firstRejectedParam env rejected (propParamNames decl) plans
    Some (param, carrier, BridgeRefusal reason detail) =>
      let err = PlanError name param carrier reason detail
      PropResult
        engine
        name
        PropErroredResult
        (Some PropCapabilityError)
        (planErrorText err)
        seed
        cases
    None =>
      PropResult
        engine
        name
        PropErroredResult
        (Some PropProtocolError)
        "property helper rejection lost its carrier"
        seed
        cases

propParamNames : Decl -> List String
propParamNames (DProp _ _ params _ _) = map ((PropParam n _ _ _) => n) params
propParamNames _ = []

-- The first of the parameters [names] whose plan needs a bridge that was rejected,
-- with the carrier of that bridge.
firstRejectedParam : PlanEnv ->
  OrdMap BridgeRefusal ->
  List String ->
  List GenPlan ->
  Option (String, Ty, BridgeRefusal)
firstRejectedParam env rejected names plans =
  let refusalOf (CustomPlan _ carrier word) =
    map (refusal => (carrier, refusal)) (omLookup word rejected)
  let refused name plan =
    customPlansReachable env [plan]
      |> findMap refusalOf
      |> map ((carrier, refusal) => (name, carrier, refusal))
  findMap identity (zipWith refused names plans)

nativeProtocolResult : String -> PropRequest -> PropResult
nativeProtocolResult engine (PropRequest name seed cases) =
  PropResult
    engine
    name
    PropErroredResult
    (Some PropProtocolError)
    "\{engine} property runner returned no selected result"
    seed
    cases

unexpectedNativeProtocolResult : String -> PropResult
unexpectedNativeProtocolResult engine =
  PropResult
    engine
    "<\{engine} property runner>"
    PropErroredResult
    (Some PropProtocolError)
    "\{engine} property runner returned an unexpected selected result"
    0
    0

propResultForEngine : String -> PropResult -> PropResult
propResultForEngine engine (PropResult _ name status kind detail seed cases) =
  PropResult engine name status kind detail seed cases

-- The loader and elaborator produce these graphs in the same dependency-first
-- order. Keep the source declarations beside their elaborated counterparts so
-- native property planning retains spelling while it keys semantics by the
-- resolved declarations; do not reconstruct names from mangled runtime tags.
planModules : ProgramTrees -> List PlanModule
planModules trees =
  PlanModule "core" trees.written.core trees.core
    :: planModulesGo trees.written.modules trees.modules

planModulesGo : List (String, List Decl) ->
  List (String, List Decl) ->
  List PlanModule
planModulesGo [] [] = []
planModulesGo ((_rawId, rawDecls) :: rawRest) ((runtimeId, runtimeDecls) :: runtimeRest) =
  PlanModule runtimeId rawDecls runtimeDecls
    :: planModulesGo rawRest runtimeRest
planModulesGo _ _ = []

rootPlanModuleId : List (String, List Decl) -> String -> String
rootPlanModuleId [] fallback = fallback
rootPlanModuleId [(moduleId, _)] _ = moduleId
rootPlanModuleId (_ :: rest) fallback = rootPlanModuleId rest fallback
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "PropParam" true) (mem "Ty" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zipWith" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "eachReport" false) (mem "tcLoc" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "preparePlannedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" true))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "reverseL" false) (mem "anyList" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "tcDiagGoalKey" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "propRequestsFor" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" false) (mem "HelperDrive" true) (mem "ProgramTrees" false) (mem "elaboratedRootProps" false) (mem "perfRow" false))))
(DData Public "HelperValidation" () ((variant "HelperValidation" (ConNamed (field "trees" (TyCon "ProgramTrees")) (field "helpers" (TyApp (TyCon "List") (TyCon "PropHelper"))) (field "rejected" (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal"))) (field "fault" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "BridgeRefusal" () ((variant "BridgeRefusal" (ConPos (TyCon "PlanErrorReason") (TyCon "String")))) ())
(DTypeSig false "bridgeRefusal" (TyFun (TyCon "TcDiag") (TyCon "BridgeRefusal")))
(DFunDef false "bridgeRefusal" ((PCon "TcDiag" (PVar "code") PWild PWild (PVar "message") PWild PWild PWild)) (EMatch (EVar "code") (arm (POr (PCon "TNoImpl") (PCon "TAmbiguousInstance")) () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEUnusableArbitrary")) (EVar "message"))) (arm (PCon "TAuthority") () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEBounded")) (ELit (LString "")))) (arm PWild () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEUnusableArbitrary")) (ELit (LString ""))))))
(DTypeSig true "planProps" (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "planProps" ((PVar "target") (PVar "trees") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "modules") (EApp (EVar "planModules") (EVar "trees"))) (DoLet false false (PVar "props") (EApp (EApp (EVar "elaboratedRootProps") (EFieldAccess (EVar "trees") "modules")) (EFieldAccess (EVar "target") "decls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "props")))))))
(DTypeSig true "propsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "rows") "merged")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "program")) (EFieldAccess (EVar "rows") "worker")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
(DTypeSig false "propsReportEngines" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "ProgramTrees") (TyFun (TyCon "EvalWorkerRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportEngines" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "worker")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EBlock (DoLet false false (PVar "leaf") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "trees"))))))))) (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "compiledPropRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "compiledPropRows" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "leaf") (PVar "trees")) (EBlock (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (DoLet false false (PVar "structural") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "planModules") (EVar "trees"))) (EVar "requests")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (arm (PCon "Err" PWild) () (EApp (EVar "structural") (ELit LUnit))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planned"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EVar "structural") (ELit LUnit))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "bridges"))) (ELam (PWild) (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "trees")) (EVar "plans")))) (EApp (EApp (EApp (EApp (EVar "bridgedPropRows") (EVar "engine")) (EVar "leaf")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig true "nativePropPhase" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "nativePropPhase" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "trees") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "program")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig true "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig true "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyEffect ("IO") None (TyCon "HelperValidation"))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "trees") (PVar "plans0")) (ELetGroup ((lgb "withoutHelpers" (clause ((PVar "rejected") (PVar "fault")) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "trees")) (fa "helpers" (EListLit)) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "fault")))))) (lgb "go" (clause ((PVar "known") (PVar "plans") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "bridged") (PVar "diags")) (EApp (EFieldAccess (EFieldAccess (EVar "trees") "helperDrive") "bridged") (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "known")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "bridged")) (fa "helpers" (EVar "helpers")) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "None"))))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "known")) (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (EVar "merged")))))))))))))) (EApp (EApp (EApp (EVar "go") (EApp (EVar "helperDiagIndex") (EApp (EFieldAccess (EFieldAccess (EVar "trees") "helperDrive") "own") (ELit LUnit)))) (EVar "plans0")) (EVar "omEmpty"))))
(DTypeSig false "helperDiagIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "helperDiagIndex" ((PList)) (EVar "omEmpty"))
(DFunDef false "helperDiagIndex" ((PCons (PVar "diag") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (ELit LUnit)) (EApp (EVar "helperDiagIndex") (EVar "rest"))))
(DTypeSig false "helperDiagDelta" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "helperDiagDelta" (PWild (PList)) (EListLit))
(DFunDef false "helperDiagDelta" ((PVar "baseline") (PCons (PVar "diag") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (EVar "baseline")) (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "diag") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "helperFileIndex" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "helperFileIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "helperFileIndex" ((PCons (PCon "PropHelper" (PVar "word") PWild PWild) (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (ELit (LString "<property-helper:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ">")))) (EVar "word")) (EVar "acc"))))
(DTypeSig false "helperDiagFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyCon "Bool")))))))
(DFunDef false "helperDiagFailures" ((PVar "files") (PVar "diags") (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "mid") (PVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "mid") (EVar "r")))) (EApp (EVar "eachReport") (EVar "d"))))) (EVar "diags"))) (EVar "bad")) (EVar "unexpected")))
(DTypeSig false "placedHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyCon "Bool")))))))
(DFunDef false "placedHelperFailures" (PWild (PList) (PVar "bad") (PVar "unexpected")) (ETuple (EVar "bad") (EVar "unexpected")))
(DFunDef false "placedHelperFailures" ((PVar "files") (PCons (PTuple PWild (PVar "diag")) (PVar "rest")) (PVar "bad") (PVar "unexpected")) (EMatch (EApp (EVar "tcLoc") (EVar "diag")) (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "files")) (arm (PCon "Some" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EApp (EVar "bridgeRefusal") (EVar "diag"))) (EVar "bad"))) (EVar "unexpected"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True")))))
(DTypeSig false "mergeHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")))))
(DFunDef false "mergeHelperFailures" ((PVar "prior") (PVar "next")) (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EApp (EVar "omKeys") (EVar "next"))) (EVar "prior")) (EVar "next")))
(DTypeSig false "mergeHelperFailureKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal"))))))
(DFunDef false "mergeHelperFailureKeys" ((PList) (PVar "acc") PWild) (EVar "acc"))
(DFunDef false "mergeHelperFailureKeys" ((PCons (PVar "word") (PVar "rest")) (PVar "acc") (PVar "next")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EVar "acc")) (EVar "next"))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "refusal")) (EVar "acc"))) (EVar "next")))))
(DTypeSig false "filterHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "filterHelperPlans" ((PVar "env") (PVar "rejected")) (EApp (EVar "filterList") (EApp (EApp (EVar "planHasNoRejectedCarrier") (EVar "env")) (EVar "rejected"))))
(DTypeSig false "planHasNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "GenPlan") (TyCon "Bool")))))
(DFunDef false "planHasNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plan")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))))))
(DTypeSig false "plansHaveNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "Bool")))))
(DFunDef false "plansHaveNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plans")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")))))
(DTypeSig false "customRejected" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "CustomPlan") (TyCon "Bool"))))
(DFunDef false "customRejected" ((PVar "rejected") (PCon "CustomPlan" PWild PWild (PVar "word"))) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")))
(DTypeSig false "bridgedPropRows" (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "bridgedPropRows" ((PVar "engine") (PVar "leaf") (PVar "target") (PVar "requests") (PVar "validation")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "preparedResults") (EApp (EApp (EVar "map") (EApp (EApp (EVar "preparedPlanError") (EVar "label")) (EVar "err"))) (EVar "requests")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "planned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "label")) (EVar "leaf")) (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "env")) (EVar "label")) (EVar "validation")) (EVar "planned"))) (EVar "target")) (EApp (EVar "planModules") (EFieldAccess (EVar "validation") "trees"))))))))
(DTypeSig true "rejectUnbridged" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectUnbridged" ((PVar "env") (PVar "label") (PVar "validation") (PVar "rows")) (EMatch (EFieldAccess (EVar "validation") "fault") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "label")) (EVar "message")) (EVar "rows"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "label")) (EFieldAccess (EVar "validation") "rejected")) (EVar "rows")))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
(DTypeSig false "preparedRequests" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "preparedRequests" ((PList)) (EListLit))
(DFunDef false "preparedRequests" ((PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "request") (EApp (EVar "preparedRequests") (EVar "rest"))))
(DFunDef false "preparedRequests" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedRequests") (EVar "rest")))
(DTypeSig true "preparedResults" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "preparedResults" ((PList)) (EListLit))
(DFunDef false "preparedResults" ((PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBinOp "::" (EVar "result") (EApp (EVar "preparedResults") (EVar "rest"))))
(DFunDef false "preparedResults" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedResults") (EVar "rest")))
(DTypeSig false "mergeNativePreparedRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "PropResult"))))))
(DFunDef false "mergeNativePreparedRows" (PWild (PList) (PList)) (EListLit))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PList) (PCons PWild PWild)) (EListLit (EApp (EVar "unexpectedNativeProtocolResult") (EVar "engine"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest")) (PVar "native")) (EBinOp "::" (EApp (EApp (EVar "propResultForEngine") (EVar "engine")) (EVar "result")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "native"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EVar "nativeProtocolResult") (EVar "engine")) (EVar "request")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EListLit))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" PWild PWild PWild) (PVar "rest")) (PCons (PVar "native") (PVar "nativeRest"))) (EBinOp "::" (EVar "native") (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "nativeRest"))))
(DTypeSig true "preparedPlanError" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PreparedPropRequest")))))
(DFunDef false "preparedPlanError" ((PVar "engine") (PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))
(DTypeSig false "rejectPreparedHelpers" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedHelpers" ((PVar "env") (PVar "engine") (PVar "rejected") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") (PVar "decl") (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "plansHaveNoRejectedCarrier") (EVar "env")) (EVar "rejected")) (EVar "plans")) (EBinOp "::" (EVar "row") (EVar "next")) (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "helperCapabilityResult") (EVar "env")) (EVar "engine")) (EVar "request")) (EVar "decl")) (EVar "rejected")) (EVar "plans"))) (EVar "next")))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "rejectPreparedProtocolCustom" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedProtocolCustom" ((PVar "env") (PVar "engine") (PVar "message") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")) (arm (PList) () (EBinOp "::" (EVar "row") (EVar "next"))) (arm PWild () (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "helperProtocolResult") (EVar "engine")) (EVar "message")) (EVar "request"))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig true "helperProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult")))))
(DFunDef false "helperProtocolResult" ((PVar "engine") (PVar "message") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "helperCapabilityResult" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "PropResult"))))))))
(DFunDef false "helperCapabilityResult" ((PVar "env") (PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "decl") (PVar "rejected") (PVar "plans")) (EMatch (EApp (EApp (EApp (EApp (EVar "firstRejectedParam") (EVar "env")) (EVar "rejected")) (EApp (EVar "propParamNames") (EVar "decl"))) (EVar "plans")) (arm (PCon "Some" (PTuple (PVar "param") (PVar "carrier") (PCon "BridgeRefusal" (PVar "reason") (PVar "detail")))) () (EBlock (DoLet false false (PVar "err") (EApp (EApp (EApp (EApp (EApp (EVar "PlanError") (EVar "name")) (EVar "param")) (EVar "carrier")) (EVar "reason")) (EVar "detail"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property helper rejection lost its carrier"))) (EVar "seed")) (EVar "cases")))))
(DTypeSig false "propParamNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propParamNames" ((PCon "DProp" PWild PWild (PVar "params") PWild PWild)) (EApp (EApp (EVar "map") (ELam ((PCon "PropParam" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "params")))
(DFunDef false "propParamNames" (PWild) (EListLit))
(DTypeSig false "firstRejectedParam" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Ty") (TyCon "BridgeRefusal"))))))))
(DFunDef false "firstRejectedParam" ((PVar "env") (PVar "rejected") (PVar "names") (PVar "plans")) (EBlock (DoLet false true (PVar "refusalOf") (ELam ((PCon "CustomPlan" PWild (PVar "carrier") (PVar "word"))) (EApp (EApp (EVar "map") (ELam ((PVar "refusal")) (ETuple (EVar "carrier") (EVar "refusal")))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "rejected"))))) (DoLet false true (PVar "refused") (ELam ((PVar "name")) (ELam ((PVar "plan")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))) (EApp (EVar "findMap") (EVar "refusalOf"))) (EApp (EVar "map") (ELam ((PTuple (PVar "carrier") (PVar "refusal"))) (ETuple (EVar "name") (EVar "carrier") (EVar "refusal")))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "identity")) (EApp (EApp (EApp (EVar "zipWith") (EVar "refused")) (EVar "names")) (EVar "plans"))))))
(DTypeSig false "nativeProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "nativeProtocolResult" ((PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned no selected result")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "unexpectedNativeProtocolResult" (TyFun (TyCon "String") (TyCon "PropResult")))
(DFunDef false "unexpectedNativeProtocolResult" ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner>")))) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned an unexpected selected result")))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "propResultForEngine" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "propResultForEngine" ((PVar "engine") (PCon "PropResult" PWild (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "PlanModule"))))
(DFunDef false "planModules" ((PVar "trees")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "trees") "written") "core")) (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EVar "planModulesGo") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "PropParam" true) (mem "Ty" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "zipWith" false))))
(DUse false (UseGroup ("tools" "target_parse") ((mem "TestTarget" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "eachReport" false) (mem "tcLoc" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Engine" true) (mem "engineName" false))))
(DUse false (UseGroup ("tools" "native_props") ((mem "runNativePlannedPropRequests" false))))
(DUse false (UseGroup ("tools" "native_probe") ((mem "NativeArmResults" true) (mem "NativePropLeaf" false) (mem "armResultsFor" false))))
(DUse false (UseGroup ("tools" "probe_backend") ((mem "probeBackendOf" false))))
(DUse false (UseGroup ("tools" "prop_plan") ((mem "PlanModule" true) (mem "CustomPlan" true) (mem "GenPlan" false) (mem "PlanEnv" false) (mem "PlanError" true) (mem "PlanErrorReason" true) (mem "customPlansReachable" false) (mem "planErrorText" false))))
(DUse false (UseGroup ("tools" "prop_runner") ((mem "hasProps" false) (mem "preparePlannedPropRequests" false) (mem "PreparedPropRequest" true) (mem "PropHelper" true) (mem "PropResult" true) (mem "PropStatus" true) (mem "PropFailureKind" true) (mem "PropRequest" true))))
(DUse false (UseGroup ("tools" "prop_helpers") ((mem "PropHelpers" true) (mem "propHelpersForPlans" false))))
(DUse false (UseGroup ("tools" "eval_props") ((mem "EvalWorkerRows" true))))
(DUse false (UseGroup ("tools" "test_pins") ((mem "TargetPins" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "reverseL" false) (mem "anyList" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "tcDiagGoalKey" false))))
(DUse false (UseGroup ("tools" "test_options") ((mem "TestOptions" false))))
(DUse false (UseGroup ("tools" "test_selection") ((mem "propRequestsFor" false))))
(DUse false (UseGroup ("tools" "test_trees") ((mem "EngineRows" false) (mem "HelperDrive" true) (mem "ProgramTrees" false) (mem "elaboratedRootProps" false) (mem "perfRow" false))))
(DData Public "HelperValidation" () ((variant "HelperValidation" (ConNamed (field "trees" (TyCon "ProgramTrees")) (field "helpers" (TyApp (TyCon "List") (TyCon "PropHelper"))) (field "rejected" (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal"))) (field "fault" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DData Public "BridgeRefusal" () ((variant "BridgeRefusal" (ConPos (TyCon "PlanErrorReason") (TyCon "String")))) ())
(DTypeSig false "bridgeRefusal" (TyFun (TyCon "TcDiag") (TyCon "BridgeRefusal")))
(DFunDef false "bridgeRefusal" ((PCon "TcDiag" (PVar "code") PWild PWild (PVar "message") PWild PWild PWild)) (EMatch (EVar "code") (arm (POr (PCon "TNoImpl") (PCon "TAmbiguousInstance")) () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEUnusableArbitrary")) (EVar "message"))) (arm (PCon "TAuthority") () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEBounded")) (ELit (LString "")))) (arm PWild () (EApp (EApp (EVar "BridgeRefusal") (EVar "PEUnusableArbitrary")) (ELit (LString ""))))))
(DTypeSig true "planProps" (TyFun (TyCon "TestTarget") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "PlanError")) (TyTuple (TyCon "PlanEnv") (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))))
(DFunDef false "planProps" ((PVar "target") (PVar "trees") (PVar "requests")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootPlanModuleId") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "target") "path"))) (DoLet false false (PVar "modules") (EApp (EVar "planModules") (EVar "trees"))) (DoLet false false (PVar "props") (EApp (EApp (EVar "elaboratedRootProps") (EFieldAccess (EVar "trees") "modules")) (EFieldAccess (EVar "target") "decls"))) (DoExpr (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "prop-plan"))) (EVar "root")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "preparePlannedPropRequests") (EVar "root")) (EVar "modules")) (EVar "requests")) (EVar "props")))))))
(DTypeSig true "propsReportPinned" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "EngineRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportPinned" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "rows")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EVar "nativePropRowsOr") (EFieldAccess (EVar "options") "engines")) (EFieldAccess (EVar "rows") "merged")) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "propsReportEngines") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "program")) (EFieldAccess (EVar "rows") "worker")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "nativePropRowsOr" (TyFun (TyApp (TyCon "List") (TyCon "Engine")) (TyFun (TyApp (TyCon "Option") (TyCon "NativeArmResults")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))
(DFunDef false "nativePropRowsOr" ((PList (PVar "engine")) (PVar "native") (PVar "run")) (EMatch (EApp (EApp (EVar "armResultsFor") (EVar "engine")) (EVar "native")) (arm (PCon "Some" (PCon "NativeArmResults" PWild PWild (PVar "rows") PWild PWild)) () (EVar "rows")) (arm (PCon "None") () (EApp (EVar "run") (ELit LUnit)))))
(DFunDef false "nativePropRowsOr" (PWild PWild (PVar "run")) (EApp (EVar "run") (ELit LUnit)))
(DTypeSig false "propsReportEngines" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "ProgramTrees") (TyFun (TyCon "EvalWorkerRows") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "propsReportEngines" ((PVar "options") (PVar "target") (PVar "pins") (PVar "trees") (PVar "worker")) (ELetGroup ((lgb "rowsOf" (clause ((PVar "engine")) (EMatch (EApp (EVar "probeBackendOf") (EVar "engine")) (arm (PCon "None") () (EApp (EVar "workerPropRows") (EVar "worker"))) (arm (PCon "Some" (PVar "backend")) () (EBlock (DoLet false false (PVar "leaf") (EApp (EVar "runNativePlannedPropRequests") (EVar "backend"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "trees"))))))))) (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EFieldAccess (EVar "options") "engines"))))
(DTypeSig false "compiledPropRows" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "ProgramTrees") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "compiledPropRows" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "leaf") (PVar "trees")) (EBlock (DoLet false false (PVar "requests") (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine"))) (DoLet false false (PVar "structural") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EApp (EVar "planModules") (EVar "trees"))) (EVar "requests")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EVar "trees")) (EApp (EApp (EApp (EApp (EVar "propRequestsFor") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "EngInterp"))) (arm (PCon "Err" PWild) () (EApp (EVar "structural") (ELit LUnit))) (arm (PCon "Ok" (PTuple (PVar "planEnv") (PVar "planned"))) () (EBlock (DoLet false false (PVar "plans") (EApp (EVar "preparedPlans") (EVar "planned"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "planEnv")) (EVar "plans")) (arm (PList) () (EApp (EVar "structural") (ELit LUnit))) (arm PWild () (EBinOp "|>" (EApp (EApp (EApp (EVar "perfRow") (ELit (LString "test-elab"))) (ELit (LString "bridges"))) (ELam (PWild) (EApp (EApp (EApp (EVar "validateHelperPlans") (EVar "planEnv")) (EVar "trees")) (EVar "plans")))) (EApp (EApp (EApp (EApp (EVar "bridgedPropRows") (EVar "engine")) (EVar "leaf")) (EVar "target")) (EVar "requests"))))))))))))
(DTypeSig true "nativePropPhase" (TyFun (TyCon "TestOptions") (TyFun (TyCon "TestTarget") (TyFun (TyCon "TargetPins") (TyFun (TyCon "Engine") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ProgramTrees")) (TyFun (TyCon "NativePropLeaf") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult"))))))))))
(DFunDef false "nativePropPhase" ((PVar "options") (PVar "target") (PVar "pins") (PVar "engine") (PVar "trees") (PVar "leaf")) (EIf (EApp (EVar "not") (EApp (EVar "hasProps") (EFieldAccess (EVar "target") "decls"))) (EListLit) (EIf (EVar "otherwise") (EMatch (EVar "trees") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "program")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compiledPropRows") (EVar "options")) (EVar "target")) (EVar "pins")) (EVar "engine")) (EVar "leaf")) (EVar "program")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "workerPropRows" (TyFun (TyCon "EvalWorkerRows") (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "workerPropRows" ((PCon "EvalWorkerRows" (PVar "props") PWild)) (EVar "props"))
(DTypeSig true "preparedPlans" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "GenPlan"))))
(DFunDef false "preparedPlans" ((PVar "rows")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rows")) (EListLit)))
(DTypeSig false "preparedPlansGo" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "preparedPlansGo" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "preparedPlansGo" ((PCons (PCon "PreparedRun" PWild PWild (PVar "plans")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EApp (EApp (EVar "prependPlans") (EVar "plans")) (EVar "acc"))))
(DFunDef false "preparedPlansGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "preparedPlansGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "prependPlans" (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan")))))
(DFunDef false "prependPlans" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependPlans" ((PCons (PVar "plan") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "prependPlans") (EVar "rest")) (EBinOp "::" (EVar "plan") (EVar "acc"))))
(DTypeSig true "validateHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "ProgramTrees") (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyEffect ("IO") None (TyCon "HelperValidation"))))))
(DFunDef false "validateHelperPlans" ((PVar "planEnv") (PVar "trees") (PVar "plans0")) (ELetGroup ((lgb "withoutHelpers" (clause ((PVar "rejected") (PVar "fault")) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "trees")) (fa "helpers" (EListLit)) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "fault")))))) (lgb "go" (clause ((PVar "known") (PVar "plans") (PVar "rejected")) (EBlock (DoLet false false (PCon "PropHelpers" (PVar "helpers") (PVar "decls")) (EApp (EApp (EVar "propHelpersForPlans") (EVar "planEnv")) (EVar "plans"))) (DoExpr (EMatch (EVar "helpers") (arm (PList) () (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EVar "None"))) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "bridged") (PVar "diags")) (EApp (EFieldAccess (EFieldAccess (EVar "trees") "helperDrive") "bridged") (EVar "decls"))) (DoLet false false (PVar "delta") (EApp (EApp (EVar "helperDiagDelta") (EVar "known")) (EVar "diags"))) (DoLet false false (PVar "helperFiles") (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "helpers")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoLet false false (PTuple (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "helperDiagFailures") (EVar "helperFiles")) (EVar "delta")) (EVar "omEmpty")) (EVar "False"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EApp (EVar "omKeys") (EVar "bad"))) (EIf (EVar "unexpected") (EApp (EApp (EVar "withoutHelpers") (EVar "rejected")) (EApp (EVar "Some") (ELit (LString "property helper elaboration produced an unattributed diagnostic")))) (ERecordCreate "HelperValidation" ((fa "trees" (EVar "bridged")) (fa "helpers" (EVar "helpers")) (fa "rejected" (EVar "rejected")) (fa "fault" (EVar "None"))))) (EBlock (DoLet false false (PVar "merged") (EApp (EApp (EVar "mergeHelperFailures") (EVar "rejected")) (EVar "bad"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "known")) (EApp (EApp (EApp (EVar "filterHelperPlans") (EVar "planEnv")) (EVar "merged")) (EVar "plans"))) (EVar "merged")))))))))))))) (EApp (EApp (EApp (EVar "go") (EApp (EVar "helperDiagIndex") (EApp (EFieldAccess (EFieldAccess (EVar "trees") "helperDrive") "own") (ELit LUnit)))) (EVar "plans0")) (EVar "omEmpty"))))
(DTypeSig false "helperDiagIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "helperDiagIndex" ((PList)) (EVar "omEmpty"))
(DFunDef false "helperDiagIndex" ((PCons (PVar "diag") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (ELit LUnit)) (EApp (EVar "helperDiagIndex") (EVar "rest"))))
(DTypeSig false "helperDiagDelta" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))))))
(DFunDef false "helperDiagDelta" (PWild (PList)) (EListLit))
(DFunDef false "helperDiagDelta" ((PVar "baseline") (PCons (PVar "diag") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "tcDiagGoalKey") (EVar "diag"))) (EVar "baseline")) (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "diag") (EApp (EApp (EVar "helperDiagDelta") (EVar "baseline")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "helperFileIndex" (TyFun (TyApp (TyCon "List") (TyCon "PropHelper")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "helperFileIndex" ((PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "helperFileIndex" ((PCons (PCon "PropHelper" (PVar "word") PWild PWild) (PVar "rest")) (PVar "i") (PVar "acc")) (EApp (EApp (EApp (EVar "helperFileIndex") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EBinOp "++" (EBinOp "++" (ELit (LString "<property-helper:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ">")))) (EVar "word")) (EVar "acc"))))
(DTypeSig false "helperDiagFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyCon "Bool")))))))
(DFunDef false "helperDiagFailures" ((PVar "files") (PVar "diags") (PVar "bad") (PVar "unexpected")) (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "mid") (PVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "mid") (EVar "r")))) (EApp (EVar "eachReport") (EVar "d"))))) (EVar "diags"))) (EVar "bad")) (EVar "unexpected")))
(DTypeSig false "placedHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TcDiag"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "Bool") (TyTuple (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyCon "Bool")))))))
(DFunDef false "placedHelperFailures" (PWild (PList) (PVar "bad") (PVar "unexpected")) (ETuple (EVar "bad") (EVar "unexpected")))
(DFunDef false "placedHelperFailures" ((PVar "files") (PCons (PTuple PWild (PVar "diag")) (PVar "rest")) (PVar "bad") (PVar "unexpected")) (EMatch (EApp (EVar "tcLoc") (EVar "diag")) (arm (PCon "Some" (PCon "Loc" (PVar "file") PWild PWild PWild PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "files")) (arm (PCon "Some" (PVar "word")) () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EApp (EVar "bridgeRefusal") (EVar "diag"))) (EVar "bad"))) (EVar "unexpected"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "placedHelperFailures") (EVar "files")) (EVar "rest")) (EVar "bad")) (EVar "True")))))
(DTypeSig false "mergeHelperFailures" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")))))
(DFunDef false "mergeHelperFailures" ((PVar "prior") (PVar "next")) (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EApp (EVar "omKeys") (EVar "next"))) (EVar "prior")) (EVar "next")))
(DTypeSig false "mergeHelperFailureKeys" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal"))))))
(DFunDef false "mergeHelperFailureKeys" ((PList) (PVar "acc") PWild) (EVar "acc"))
(DFunDef false "mergeHelperFailureKeys" ((PCons (PVar "word") (PVar "rest")) (PVar "acc") (PVar "next")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "next")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EVar "acc")) (EVar "next"))) (arm (PCon "Some" (PVar "refusal")) () (EApp (EApp (EApp (EVar "mergeHelperFailureKeys") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "word")) (EVar "refusal")) (EVar "acc"))) (EVar "next")))))
(DTypeSig false "filterHelperPlans" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "List") (TyCon "GenPlan"))))))
(DFunDef false "filterHelperPlans" ((PVar "env") (PVar "rejected")) (EApp (EVar "filterList") (EApp (EApp (EVar "planHasNoRejectedCarrier") (EVar "env")) (EVar "rejected"))))
(DTypeSig false "planHasNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "GenPlan") (TyCon "Bool")))))
(DFunDef false "planHasNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plan")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))))))
(DTypeSig false "plansHaveNoRejectedCarrier" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "Bool")))))
(DFunDef false "plansHaveNoRejectedCarrier" ((PVar "env") (PVar "rejected") (PVar "plans")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "customRejected") (EVar "rejected"))) (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")))))
(DTypeSig false "customRejected" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyCon "CustomPlan") (TyCon "Bool"))))
(DFunDef false "customRejected" ((PVar "rejected") (PCon "CustomPlan" PWild PWild (PVar "word"))) (EApp (EApp (EVar "omHasKey") (EVar "word")) (EVar "rejected")))
(DTypeSig false "bridgedPropRows" (TyFun (TyCon "Engine") (TyFun (TyCon "NativePropLeaf") (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PropRequest")) (TyFun (TyCon "HelperValidation") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "bridgedPropRows" ((PVar "engine") (PVar "leaf") (PVar "target") (PVar "requests") (PVar "validation")) (EBlock (DoLet false false (PVar "label") (EApp (EVar "engineName") (EVar "engine"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "planProps") (EVar "target")) (EFieldAccess (EVar "validation") "trees")) (EVar "requests")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "preparedResults") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "preparedPlanError") (EVar "label")) (EVar "err"))) (EVar "requests")))) (arm (PCon "Ok" (PTuple (PVar "env") (PVar "planned"))) () (EApp (EApp (EApp (EApp (EApp (EVar "runPreparedNativeRows") (EVar "label")) (EVar "leaf")) (EApp (EApp (EApp (EApp (EVar "rejectUnbridged") (EVar "env")) (EVar "label")) (EVar "validation")) (EVar "planned"))) (EVar "target")) (EApp (EVar "planModules") (EFieldAccess (EVar "validation") "trees"))))))))
(DTypeSig true "rejectUnbridged" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "HelperValidation") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectUnbridged" ((PVar "env") (PVar "label") (PVar "validation") (PVar "rows")) (EMatch (EFieldAccess (EVar "validation") "fault") (arm (PCon "Some" (PVar "message")) () (EApp (EApp (EApp (EApp (EVar "rejectPreparedProtocolCustom") (EVar "env")) (EVar "label")) (EVar "message")) (EVar "rows"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "rejectPreparedHelpers") (EVar "env")) (EVar "label")) (EFieldAccess (EVar "validation") "rejected")) (EVar "rows")))))
(DTypeSig false "runPreparedNativeRows" (TyFun (TyCon "String") (TyFun (TyCon "NativePropLeaf") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyCon "TestTarget") (TyFun (TyApp (TyCon "List") (TyCon "PlanModule")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "PropResult")))))))))
(DFunDef false "runPreparedNativeRows" ((PVar "engine") (PVar "leaf") (PVar "rows") (PVar "target") (PVar "modules")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rows")) (EApp (EApp (EApp (EApp (EVar "leaf") (EFieldAccess (EVar "target") "path")) (EFieldAccess (EVar "target") "source")) (EVar "modules")) (EApp (EVar "preparedRequests") (EVar "rows")))))
(DTypeSig false "preparedRequests" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropRequest"))))
(DFunDef false "preparedRequests" ((PList)) (EListLit))
(DFunDef false "preparedRequests" ((PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "request") (EApp (EVar "preparedRequests") (EVar "rest"))))
(DFunDef false "preparedRequests" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedRequests") (EVar "rest")))
(DTypeSig true "preparedResults" (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PropResult"))))
(DFunDef false "preparedResults" ((PList)) (EListLit))
(DFunDef false "preparedResults" ((PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest"))) (EBinOp "::" (EVar "result") (EApp (EVar "preparedResults") (EVar "rest"))))
(DFunDef false "preparedResults" ((PCons PWild (PVar "rest"))) (EApp (EVar "preparedResults") (EVar "rest")))
(DTypeSig false "mergeNativePreparedRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyFun (TyApp (TyCon "List") (TyCon "PropResult")) (TyApp (TyCon "List") (TyCon "PropResult"))))))
(DFunDef false "mergeNativePreparedRows" (PWild (PList) (PList)) (EListLit))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PList) (PCons PWild PWild)) (EListLit (EApp (EVar "unexpectedNativeProtocolResult") (EVar "engine"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedResult" (PVar "result")) (PVar "rest")) (PVar "native")) (EBinOp "::" (EApp (EApp (EVar "propResultForEngine") (EVar "engine")) (EVar "result")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "native"))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" (PVar "request") PWild PWild) (PVar "rest")) (PList)) (EBinOp "::" (EApp (EApp (EVar "nativeProtocolResult") (EVar "engine")) (EVar "request")) (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EListLit))))
(DFunDef false "mergeNativePreparedRows" ((PVar "engine") (PCons (PCon "PreparedRun" PWild PWild PWild) (PVar "rest")) (PCons (PVar "native") (PVar "nativeRest"))) (EBinOp "::" (EVar "native") (EApp (EApp (EApp (EVar "mergeNativePreparedRows") (EVar "engine")) (EVar "rest")) (EVar "nativeRest"))))
(DTypeSig true "preparedPlanError" (TyFun (TyCon "String") (TyFun (TyCon "PlanError") (TyFun (TyCon "PropRequest") (TyCon "PreparedPropRequest")))))
(DFunDef false "preparedPlanError" ((PVar "engine") (PVar "err") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))
(DTypeSig false "rejectPreparedHelpers" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedHelpers" ((PVar "env") (PVar "engine") (PVar "rejected") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") (PVar "decl") (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "plansHaveNoRejectedCarrier") (EVar "env")) (EVar "rejected")) (EVar "plans")) (EBinOp "::" (EVar "row") (EVar "next")) (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "helperCapabilityResult") (EVar "env")) (EVar "engine")) (EVar "request")) (EVar "decl")) (EVar "rejected")) (EVar "plans"))) (EVar "next")))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig false "rejectPreparedProtocolCustom" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PreparedPropRequest")) (TyApp (TyCon "List") (TyCon "PreparedPropRequest")))))))
(DFunDef false "rejectPreparedProtocolCustom" ((PVar "env") (PVar "engine") (PVar "message") (PVar "requests")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "row" (PCon "PreparedResult" PWild)) (PVar "rest"))) (EBinOp "::" (EVar "row") (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PAs "row" (PCon "PreparedRun" (PVar "request") PWild (PVar "plans"))) (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EVar "plans")) (arm (PList) () (EBinOp "::" (EVar "row") (EVar "next"))) (arm PWild () (EBinOp "::" (EApp (EVar "PreparedResult") (EApp (EApp (EApp (EVar "helperProtocolResult") (EVar "engine")) (EVar "message")) (EVar "request"))) (EVar "next"))))))))) (EApp (EVar "go") (EVar "requests"))))
(DTypeSig true "helperProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult")))))
(DFunDef false "helperProtocolResult" ((PVar "engine") (PVar "message") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EVar "message")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "helperCapabilityResult" (TyFun (TyCon "PlanEnv") (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyFun (TyCon "Decl") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyCon "PropResult"))))))))
(DFunDef false "helperCapabilityResult" ((PVar "env") (PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases")) (PVar "decl") (PVar "rejected") (PVar "plans")) (EMatch (EApp (EApp (EApp (EApp (EVar "firstRejectedParam") (EVar "env")) (EVar "rejected")) (EApp (EVar "propParamNames") (EVar "decl"))) (EVar "plans")) (arm (PCon "Some" (PTuple (PVar "param") (PVar "carrier") (PCon "BridgeRefusal" (PVar "reason") (PVar "detail")))) () (EBlock (DoLet false false (PVar "err") (EApp (EApp (EApp (EApp (EApp (EVar "PlanError") (EVar "name")) (EVar "param")) (EVar "carrier")) (EVar "reason")) (EVar "detail"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropCapabilityError"))) (EApp (EVar "planErrorText") (EVar "err"))) (EVar "seed")) (EVar "cases"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (ELit (LString "property helper rejection lost its carrier"))) (EVar "seed")) (EVar "cases")))))
(DTypeSig false "propParamNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "propParamNames" ((PCon "DProp" PWild PWild (PVar "params") PWild PWild)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "PropParam" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "params")))
(DFunDef false "propParamNames" (PWild) (EListLit))
(DTypeSig false "firstRejectedParam" (TyFun (TyCon "PlanEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "BridgeRefusal")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GenPlan")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Ty") (TyCon "BridgeRefusal"))))))))
(DFunDef false "firstRejectedParam" ((PVar "env") (PVar "rejected") (PVar "names") (PVar "plans")) (EBlock (DoLet false true (PVar "refusalOf") (ELam ((PCon "CustomPlan" PWild (PVar "carrier") (PVar "word"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "refusal")) (ETuple (EVar "carrier") (EVar "refusal")))) (EApp (EApp (EVar "omLookup") (EVar "word")) (EVar "rejected"))))) (DoLet false true (PVar "refused") (ELam ((PVar "name")) (ELam ((PVar "plan")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "customPlansReachable") (EVar "env")) (EListLit (EVar "plan"))) (EApp (EVar "findMap") (EVar "refusalOf"))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "carrier") (PVar "refusal"))) (ETuple (EVar "name") (EVar "carrier") (EVar "refusal")))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "identity")) (EApp (EApp (EApp (EVar "zipWith") (EVar "refused")) (EVar "names")) (EVar "plans"))))))
(DTypeSig false "nativeProtocolResult" (TyFun (TyCon "String") (TyFun (TyCon "PropRequest") (TyCon "PropResult"))))
(DFunDef false "nativeProtocolResult" ((PVar "engine") (PCon "PropRequest" (PVar "name") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned no selected result")))) (EVar "seed")) (EVar "cases")))
(DTypeSig false "unexpectedNativeProtocolResult" (TyFun (TyCon "String") (TyCon "PropResult")))
(DFunDef false "unexpectedNativeProtocolResult" ((PVar "engine")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EBinOp "++" (EBinOp "++" (ELit (LString "<")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner>")))) (EVar "PropErroredResult")) (EApp (EVar "Some") (EVar "PropProtocolError"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "engine"))) (ELit (LString " property runner returned an unexpected selected result")))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "propResultForEngine" (TyFun (TyCon "String") (TyFun (TyCon "PropResult") (TyCon "PropResult"))))
(DFunDef false "propResultForEngine" ((PVar "engine") (PCon "PropResult" PWild (PVar "name") (PVar "status") (PVar "kind") (PVar "detail") (PVar "seed") (PVar "cases"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "PropResult") (EVar "engine")) (EVar "name")) (EVar "status")) (EVar "kind")) (EVar "detail")) (EVar "seed")) (EVar "cases")))
(DTypeSig false "planModules" (TyFun (TyCon "ProgramTrees") (TyApp (TyCon "List") (TyCon "PlanModule"))))
(DFunDef false "planModules" ((PVar "trees")) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (ELit (LString "core"))) (EFieldAccess (EFieldAccess (EVar "trees") "written") "core")) (EFieldAccess (EVar "trees") "core")) (EApp (EApp (EVar "planModulesGo") (EFieldAccess (EFieldAccess (EVar "trees") "written") "modules")) (EFieldAccess (EVar "trees") "modules"))))
(DTypeSig false "planModulesGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "PlanModule")))))
(DFunDef false "planModulesGo" ((PList) (PList)) (EListLit))
(DFunDef false "planModulesGo" ((PCons (PTuple (PVar "_rawId") (PVar "rawDecls")) (PVar "rawRest")) (PCons (PTuple (PVar "runtimeId") (PVar "runtimeDecls")) (PVar "runtimeRest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "PlanModule") (EVar "runtimeId")) (EVar "rawDecls")) (EVar "runtimeDecls")) (EApp (EApp (EVar "planModulesGo") (EVar "rawRest")) (EVar "runtimeRest"))))
(DFunDef false "planModulesGo" (PWild PWild) (EListLit))
(DTypeSig false "rootPlanModuleId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "rootPlanModuleId" ((PList) (PVar "fallback")) (EVar "fallback"))
(DFunDef false "rootPlanModuleId" ((PList (PTuple (PVar "moduleId") PWild)) PWild) (EVar "moduleId"))
(DFunDef false "rootPlanModuleId" ((PCons PWild (PVar "rest")) (PVar "fallback")) (EApp (EApp (EVar "rootPlanModuleId") (EVar "rest")) (EVar "fallback")))
