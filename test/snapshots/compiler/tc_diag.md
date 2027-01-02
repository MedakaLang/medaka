# META
source_lines=952
stages=DESUGAR,MARK
# SOURCE
-- tc_diag: the emission API over `TcDiag` (`recordTypeError`, the `pushTypeError*` family,
-- ambiguity replacement), the detection counter, and the context-needing builders beside their
-- emitters (`noImplHint`).
--
-- Spec: DIAGNOSTIC-CODES-DESIGN.md; ERROR-QUALITY.md; A5.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_scope`, `tc_unify`,
-- `tc_decls_variance`, `tc_decls_types`, `tc_decls`, `tc_foreign`, `tc_solve_givens`,
-- `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_diag_text.{
  appliedArgs, listElementHint, shapeOfGoalHint, helpedKey,
  boundaryAmbiguityMsg, findTupleCand, helpText, locKey, msgAtKey, noImplAdvice,
  noImplFoundMsg, startKey, noImplImportAdvice, otherIfaceNote,
  deferredTwinAdvice, tupleImplArity, tupleImplIface, tupleImplLimitHint,
  writtenDiag
}
import types.tc_malformed_heads.{
  goalIsIllKinded, malformedHeadReaches, wrongCountReaches
}
import types.tc_types.{GraphCtx(..), ModuleCtx(..)}
import types.tc_class_env.{ceRowIface, ceRowMethods, ceRowOrd}
import types.tc_decl_envs.{CeRow}
import types.tc_method_env.{importerMethodRows}
import types.tc_state.{wMark, wPush, wWindow}
import types.tc_mono.{
  headTyconMono, headTyconNameMono, matchTyMonos, monoUnboundIds
}
import types.tc_impl_env.{ieRowIface, ieRowOfIface, ieRowsAll, ieRowTys}
import support.diag_codes.{DiagCode(..), codeText}
import support.stage_count.{noteTypeError}
import types.effect_param_decode.{domainTop}
import types.effect_rows.{EffLabel(..), labelKey}
import types.type_spelling.{TypeScope, anyScope, qualifyTypes, typeScopeOf}
import types.iface_spelling.{
  ifaceHome, IfaceView(..), WrittenIface(..), writtenIface
}
import types.impl_orphan.{builtinImplHome}
import frontend.ast.{
  Ident(..),
  identModule,
  identOriginFold,
  identOriginOf,
  Loc(..),
  NameRef(..),
  Ns(..),
  orElseLoc,
  TabKey(..),
  Ty,
  TyConOrigin(..),
}
import types.repr.{
  IfaceRef(..), Mono(..), ifaceLabelAmong, normalize, ppMono, tupleSpine
}
import list.{findMap, lookup, reverse}
import map as IdMap
export import types.publish.{tcCode, TcDiag(..), tcLoc, tcMsg}
import types.publish.{Behind(..), Clash(..), frozenClash}
import support.ordmap.{omEmpty, omHasKey, omInsert, omLookup, OrdMap}
import support.util.{
  anyList, dedup, filterList, isNonEmptyL, listLen, preludeModuleId
}
import types.registry.{HeadKey(..)}
import types.report_sites.{
  ReportSite, ReportSites, addSite, noSites, sharesSite
}

-- The same question asked during a drive, of the live sticky flag.
export
typeErrorsArmed : GraphCtx -> Unit -> Bool
typeErrorsArmed gctx _ = gctx.typeErrorsSticky.value

-- issue 1146 — the sole writer of the `typeErrors` channel.  Every push, deduped
-- or not, helper-mediated or not, funnels through here, so the three facts one push
-- establishes cannot drift apart at one site and not another: the diagnostic is
-- STORED, the build/run sticky gate is ARMED, and an error OCCURRED.
--
-- It is NOT the sole writer of `ModuleCells.mcCells.errorsDetected` — that would put the
-- counter back in step with the list.  The counter
-- is bumped by `noteTypeErrorDetected` below, from here AND from each dedup
-- short-circuit, so it counts errors DETECTED rather than errors STORED.  Do not
-- "restore" the equality: a region containing only a deduped push must still answer
-- `erredDuring` True, or a diagnostics decision reaches a control decision again.
--
-- ONE standing obligation, and it is not discharged here: anywhere the channel is
-- ROLLED BACK, this counter must be rolled back WITH it, or a region straddling the
-- rollback would see a detection that no longer has a diagnostic behind it.  No site
-- rolls the channel back within one module record's lifetime today: `checkGraphFinish`
-- rolls back only the two cells that OUTLIVE a module (`typeErrorsSticky` and its
-- message list), around a memo path's drain.  Any future rollback of `typeErrors`
-- owes the same pairing.
--
-- The funnel is not cosmetic: every push, `recordDoMonadError`'s included, goes
-- through `recordTypeError`, so the counter cannot miss one.
--
-- #2068: it is also the sole writer of `typeErrorMsgSetRef`, the membership
-- INDEX the `pushTypeErrorOnce*` helpers and `alreadyReportedAt` test instead of
-- re-scanning the channel (it holds the rendered message and a message-at-site
-- key).  Keeping the insert HERE — inside the one funnel — is what makes the
-- index unable to disagree with the channel: there is no second push site to
-- forget.  A rollback of the channel owes the index the same pairing the counter
-- states above; today there is none within a module record's lifetime (see there).
export
recordTypeError : ModuleCtx -> TcDiag -> Unit
recordTypeError mctx raw =
  let d = writtenDiag raw
  mctx.mcGraph.typeErrorsSticky := True
  mctx.mcGraph.typeErrorsStickyDiags :=
    (mctx.mcCells.currentModuleRef.value, d)
      :: mctx.mcGraph.typeErrorsStickyDiags.value
  noteTypeErrorDetected mctx ()
  noteTypeError (_ => tracedError mctx d)
  indexTypeError mctx d
  wPush mctx.mcCells.typeErrors d

-- What the type-error trace says of [d]: its code, then the binding, the span and
-- the message.
tracedError : ModuleCtx -> TcDiag -> (String, String)
tracedError mctx (TcDiag code _ at msg _ _ _) =
  let binding = match mctx.mcCells.currentFn.value
    "" => "-"
    name => name
  let span = match at
    Some (Loc file line col _ _) =>
      let start = "\{intToString line}:\{intToString col}"
      if file == "" then start else "\{file}:\{start}"
    None => "-"
  (
    codeText code,
    "\{mctx.mcCells.currentModuleRef.value}.\{binding}\t\{span}\t\{msg}",
  )

-- Enters [d] in the two indexes the duplicate tests read.
indexTypeError : ModuleCtx -> TcDiag -> Unit
indexTypeError mctx (TcDiag _ _ at msg help _ _) =
  let key = helpedKey msg help
  mctx.mcCells.typeErrorMsgSetRef :=
    mctx.mcCells.typeErrorMsgSetRef.value
      |> omInsert msg ()
      |> omInsert (msgAtKey msg at) ()
  mctx.mcCells.typeErrorSitesRef :=
    omInsert
      key
      (addSite (reportSite mctx at) (sitesOf mctx key))
      mctx.mcCells.typeErrorSitesRef.value

-- Runs [k], which elaborates again what a declaration of this module or an
-- earlier one writes, in the record of [mctx], and takes back out of this
-- module's errors each one the drive has said: a module that was checked said
-- it in its own check, and one served from a store was replayed with the errors
-- of the check that stored it.  The same error recorded here would be said
-- twice, the second time under this module's file at a line of the other's, or
-- where the text gives the error no place, at the use that led here; so an
-- error is the same whatever its place.  One not said yet stays.  Every cell
-- `recordTypeError` and `recordOncePerBinding` write is put back before the
-- errors that stay are recorded again, which is the pairing a rollback of the
-- channel owes.
export
leavingSaidErrors : ModuleCtx -> (Unit -> a) -> a
leavingSaidErrors mctx k =
  let said = mctx.mcGraph.typeErrorsStickyDiags.value
  let isSaid d = any ((_, e) => tcCode e == tcCode d && tcMsg e == tcMsg d) said
  let (result, errors) = takingErrors mctx k
  each (recordTypeError mctx) (filter (d => not (isSaid d)) errors)
  result

-- What [k] gives, read for its result alone: none of its errors is recorded.
export
withoutErrors : ModuleCtx -> (Unit -> a) -> a
withoutErrors mctx k = fst (takingErrors mctx k)

-- Runs [k], a judgement of its own, as if nothing had been reported before it, records
-- the errors it finds and says whether there were any.  The helpers that report a message
-- once would otherwise keep silent on an error another judgement has reported.
export
findsErrors : ModuleCtx -> (Unit -> Unit) -> Bool
findsErrors mctx k =
  let cells = mctx.mcCells
  let msgs = cells.typeErrorMsgSetRef.value
  let sites = cells.typeErrorSitesRef.value
  let keys = cells.typeErrorKeySetRef.value
  cells.typeErrorMsgSetRef := omEmpty
  cells.typeErrorSitesRef := omEmpty
  cells.typeErrorKeySetRef := omEmpty
  let (_, errors) = takingErrors mctx k
  cells.typeErrorMsgSetRef := msgs
  cells.typeErrorSitesRef := sites
  cells.typeErrorKeySetRef := keys
  each (recordTypeError mctx) errors
  isNonEmptyL errors

-- [k]'s result and the errors it recorded, oldest first, with every cell that
-- `recordTypeError` and `recordOncePerBinding` write put back as it was.
takingErrors : ModuleCtx -> (Unit -> a) -> (a, List TcDiag)
takingErrors mctx k =
  let cells = mctx.mcCells
  let w = cells.typeErrors
  let items = w.items.value
  let mark = wMark w
  let sticky = mctx.mcGraph.typeErrorsSticky.value
  let stickyDiags = mctx.mcGraph.typeErrorsStickyDiags.value
  let detected = cells.errorsDetected.value
  let msgs = cells.typeErrorMsgSetRef.value
  let sites = cells.typeErrorSitesRef.value
  let keys = cells.typeErrorKeySetRef.value
  let result = k ()
  match wWindow w mark
    [] => (result, [])
    added =>
      w.items := items
      w.n := mark
      mctx.mcGraph.typeErrorsSticky := sticky
      mctx.mcGraph.typeErrorsStickyDiags := stickyDiags
      cells.errorsDetected := detected
      cells.typeErrorMsgSetRef := msgs
      cells.typeErrorSitesRef := sites
      cells.typeErrorKeySetRef := keys
      (result, reverse added)

-- Where the text [key] (`helpedKey`) was reported.
sitesOf : ModuleCtx -> String -> ReportSites
sitesOf mctx key =
  optionOr noSites (omLookup key mctx.mcCells.typeErrorSitesRef.value)

-- The counter's ONLY incrementing statement, so "an error was
-- detected" is written in one place whether or not the diagnostic is stored.
-- Called from `recordTypeError` (stored) and from all three dedup short-circuits
-- (detected, suppressed as a duplicate).  It deliberately does NOT arm
-- `typeErrorsSticky`: a short-circuit means an identical message is already in the
-- channel, which armed it at its own push, and nothing clears it within the drive.
-- A goal another report explains (`malformedImplAnswers`) is the same case.
export
noteTypeErrorDetected : ModuleCtx -> Unit -> Unit
noteTypeErrorDetected mctx _ =
  mctx.mcCells.errorsDetected := mctx.mcCells.errorsDetected.value + 1

-- THE polling convention for "did region [act] DETECT an error" (issue 1146).
--
-- Measuring `listLen typeErrors` before and after the region would make the diagnostic
-- accumulator load-bearing CONTROL FLOW rather than a report: any change to how
-- many entries land in it — a dedup-key change, a rendering change, a
-- loc-selection change — could silently flip an
-- inference branch, and a gated `unify` that does not run is a type error that is not
-- caught.  Sites read the occurrence COUNTER, through this ONE combinator, so the
-- judgment is implemented once and no diagnostics decision reaches a control decision:
-- the counter records DETECTIONS, and no dedup, rendering, ordering, loc-selection or
-- code-selection choice changes whether an error was detected.
--
-- Read the answer as "an error was detected in [act]", NOT as "[act] added a
-- diagnostic" — those differ, and the difference is the point.  Do not
-- re-derive it from `typeErrors`; that reintroduces the coupling this removes.
--
-- Medaka is STRICT, so [act] must be a thunk: `erredDuring (_ => work)`.  Passing
-- the region's VALUE would evaluate it before the first read and always answer False.
export
erredDuring : ModuleCtx -> (Unit -> a) -> (Bool, a)
erredDuring mctx act =
  let before = mctx.mcCells.errorsDetected.value
  let result = act ()
  (mctx.mcCells.errorsDetected.value /= before, result)

-- Push one type-error message at the span of the construct around it.
export
pushTypeError : ModuleCtx -> DiagCode -> String -> Unit
pushTypeError mctx code msg = pushTypeErrorAt mctx code None msg

-- `pushTypeError` with a `help:` line.
export
pushTypeErrorHelp : ModuleCtx -> DiagCode -> String -> String -> Unit
pushTypeErrorHelp mctx code msg help =
  recordOncePerBinding
    mctx
    (TcDiag code 1 mctx.mcLoc msg (helpText help) None TcAlone)

-- `pushTypeErrorHelp` at [loc], or at the enclosing construct where there is none, for a
-- report that keeps what it was made from ([behind]).
export
pushTypeErrorBehind : ModuleCtx ->
  DiagCode ->
  Option Loc ->
  String ->
  String ->
  Behind ->
  Unit
pushTypeErrorBehind mctx code loc msg help behind =
  recordOncePerBinding
    mctx
    (TcDiag code 1 (orElseLoc loc mctx.mcLoc) msg (helpText help) None behind)

-- Push one type-error message attributed to [loc] rather than the enclosing
-- construct (#414).  `None` falls back to the enclosing construct's span.
export
pushTypeErrorAt : ModuleCtx -> DiagCode -> Option Loc -> String -> Unit
pushTypeErrorAt mctx code loc msg =
  recordOncePerBinding
    mctx
    (TcDiag code 1 (orElseLoc loc mctx.mcLoc) msg None None TcAlone)

-- The same diagnostic at the same span is one diagnostic: a default body
-- checked generically and again as each instance's copy, two checks deriving one
-- obligation, or one unification meeting its fault at two places of a type, report it
-- once.  The identity is the binding, the
-- span and the text: an unlocated diagnostic is never folded, and a probe
-- that parses without location state (every span degenerate and equal)
-- still keeps one report per binding.
export
recordOncePerBinding : ModuleCtx -> TcDiag -> Unit
recordOncePerBinding mctx (d@(TcDiag _ _ _ msg _ _ _)) =
  recordOncePerBindingAs mctx msg d

-- The same for a [d] whose text may say more than [msg], which alone identifies it.
-- Of a text that says more and one that does not, the first is the report kept.
export
recordOncePerBindingAs : ModuleCtx -> String -> TcDiag -> Unit
recordOncePerBindingAs mctx msg (d@(TcDiag code _ at _ help _ _)) =
  let key =
    "\{code}\t\{mctx.mcCells.currentFn.value}\t\{locKey at}\t\{helpedKey msg help}"
  if isSome at && omHasKey key mctx.mcCells.typeErrorKeySetRef.value then
    if tcMsg d == msg then
      noteTypeErrorDetected mctx ()
    else
      let plain = tcMsg (writtenDiag (TcDiag code 1 at msg help None TcAlone))
      let site = locKey at
      replaceReport
        mctx
        (e => tcCode e == code && tcMsg e == plain && locKey (tcLoc e) == site)
        (writtenDiag d)
  else
    mctx.mcCells.typeErrorKeySetRef :=
      omInsert key () mctx.mcCells.typeErrorKeySetRef.value
    recordTypeError mctx d

-- One diagnostic per message, for a push that has no span of its own: the span it
-- takes is that of the construct around it, and the constructs around one written
-- type differ (a declaration's name, its field), so the message identifies the mistake.
-- The duplicate still counts as a detection: dedup is a presentation judgment keyed on
-- rendered text, and what an inference branch reads must not follow it.
--
-- The membership test is an OrdMap lookup on `typeErrorMsgSetRef`, not a scan of the
-- channel, which would be quadratic in a program's distinct diagnostics (#2068).
export
pushTypeErrorOnce : ModuleCtx -> DiagCode -> String -> Unit
pushTypeErrorOnce mctx code msg =
  recordUnlessSeen
    mctx
    (omHasKey msg mctx.mcCells.typeErrorMsgSetRef.value)
    (TcDiag code 1 mctx.mcLoc msg None None TcAlone)

-- The dedup funnel: record [d] unless [seen] says its duplicate is already in the
-- channel, in which case only the detection counter moves.
recordUnlessSeen : ModuleCtx -> Bool -> TcDiag -> Unit
recordUnlessSeen mctx seen d =
  if seen then noteTypeErrorDetected mctx () else recordTypeError mctx d

alreadyReportedAt : ModuleCtx -> String -> Option Loc -> Bool
alreadyReportedAt mctx msg None =
  omHasKey msg mctx.mcCells.typeErrorMsgSetRef.value
alreadyReportedAt mctx msg at =
  omHasKey (msgAtKey msg at) mctx.mcCells.typeErrorMsgSetRef.value

-- One diagnostic per message and place.  Several checks reach one goal (the module's
-- obligation check and the call-site instantiation; `x + x` and the `+ 1` around it),
-- and one mistake is one diagnostic, so the place is the expression
-- (`pushTypeErrorOncePerExpr`); the same text at two others is two mistakes.
-- [loc] is the span recorded with the obligation, since the check of a goal runs
-- outside every construct; `None` falls back to the record's `mcLoc`.
export
pushTypeErrorOnceAt : ModuleCtx -> DiagCode -> Option Loc -> String -> Unit
pushTypeErrorOnceAt mctx code loc msg =
  pushTypeErrorOncePerExpr
    mctx
    (TcDiag code 1 (orElseLoc loc mctx.mcLoc) msg None None TcAlone)

-- Like `pushTypeErrorOnceAt`, but the place is the span alone, so a span inside
-- another is a second diagnostic too.  For messages that describe one site's own fault.
-- An ambiguous goal folds on its span whatever its text (`pushAmbiguityAt`).
export
pushTypeErrorOncePerSite : ModuleCtx -> DiagCode -> Option Loc -> String -> Unit
pushTypeErrorOncePerSite mctx code loc msg =
  pushTypeErrorHelpOncePerSite mctx code loc msg ""

-- `pushTypeErrorOncePerSite` with a `help:` line, or none where [help] is empty.
export
pushTypeErrorHelpOncePerSite : ModuleCtx ->
  DiagCode ->
  Option Loc ->
  String ->
  String ->
  Unit
pushTypeErrorHelpOncePerSite mctx code loc msg help =
  recordOncePerSite
    mctx
    (TcDiag code 1 (orElseLoc loc mctx.mcLoc) msg (helpText help) None TcAlone)

export
recordOncePerSite : ModuleCtx -> TcDiag -> Unit
recordOncePerSite mctx d =
  recordUnlessSeen mctx (alreadyReportedAt mctx (tcMsg d) (tcLoc d)) d

-- A `T-AMBIGUOUS-INSTANCE` is one diagnostic per span, however many checks judge
-- the goal there: the boundary, the module's obligation check and the selector each
-- reach the same verdict on it.  Its text does not identify it, since the short
-- message names only the interface, so two goals at two spans are two diagnostics.
-- Of two messages at one span the one that names the goal and its candidates
-- ([goal], a `AmbiguousGoal`) is kept.  An unlocated one folds on its text.
export
pushAmbiguityAt : ModuleCtx -> Option Clash -> Option Loc -> String -> Unit
pushAmbiguityAt mctx goal loc msg =
  let at = orElseLoc loc mctx.mcLoc
  let code = TAmbiguousInstance
  let namesGoal = isSome goal
  let behind = option TcAlone (TcClash << frozenClash) goal
  if isNone at then
    pushTypeErrorOnce mctx code msg
  else
    let site = locKey at
    match omLookup site mctx.mcCells.ambiguitySitesRef.value
      None =>
        mctx.mcCells.ambiguitySitesRef :=
          omInsert site namesGoal mctx.mcCells.ambiguitySitesRef.value
        recordTypeError mctx (TcDiag code 1 at msg None None behind)
      Some named =>
        if namesGoal && not named then
          mctx.mcCells.ambiguitySitesRef :=
            omInsert site True mctx.mcCells.ambiguitySitesRef.value
          replaceReport
            mctx
            (e => tcCode e == TAmbiguousInstance && locKey (tcLoc e) == site)
            (writtenDiag (TcDiag code 1 at msg None None behind))
        else
          noteTypeErrorDetected mctx ()

-- Puts [d] in place of each recorded diagnostic that [same] picks, in the module's
-- channel and the sticky one.
replaceReport : ModuleCtx -> (TcDiag -> Bool) -> TcDiag -> Unit
replaceReport mctx same d =
  let swap e = if same e then d else e
  noteTypeErrorDetected mctx ()
  noteTypeError (_ => tracedError mctx d)
  indexTypeError mctx d
  mctx.mcCells.typeErrors.items := map swap !mctx.mcCells.typeErrors.items
  mctx.mcGraph.typeErrorsStickyDiags :=
    map ((m, e) => (m, swap e)) mctx.mcGraph.typeErrorsStickyDiags.value

-- A boundary's `T-AMBIGUOUS-INSTANCE` on the goal [args]: one undetermined
-- variable is one diagnostic, however many goals at however many spans pose it, so
-- a goal sharing a boundary-owned variable with one already reported folds into
-- it.  Only the variables the boundary owns ([rigidIds] and scheme-quantified ones
-- excluded) identify the cause: two goals that share only a rigid variable are two
-- defects.  The selector and the obligation check cannot tell a rigid variable
-- from an open one, so they fold on the span alone (`pushAmbiguityAt`).
-- [iface] names the goal's interface, and [heads] are the impls it could mean.
export
pushBoundaryAmbiguity : ModuleCtx ->
  OrdMap Unit ->
  List Mono ->
  Option Loc ->
  String ->
  List (List Ty) ->
  Unit
pushBoundaryAmbiguity mctx rigidIds args loc iface heads =
  let reported = mctx.mcCells.ambiguityVarsRef
  let ids =
    filterList (boundaryOwnsOpen mctx rigidIds) (flatMap monoUnboundIds args)
  if anyList (i => IdMap.has i reported.value) ids then
    noteTypeErrorDetected mctx ()
  else
    reported := fold (m i => IdMap.insert i () m) reported.value ids
    pushAmbiguityAt mctx None loc (boundaryAmbiguityMsg iface args ids heads)

-- One diagnostic per message, help and expression.  Two spans are two mistakes unless
-- one holds the other: an operator and the literal under it, or a call and the call that
-- is its argument, pose one failing goal between them (`x + 1` at a `String`), and so do
-- the parts of one expression (`noteExprPart`).  An unlocated report cannot be told from
-- another, so it folds with any.
export
pushTypeErrorOncePerExpr : ModuleCtx -> TcDiag -> Unit
pushTypeErrorOncePerExpr mctx (d@(TcDiag _ _ at msg help _ _)) =
  let reported = sitesOf mctx (helpedKey msg help)
  recordUnlessSeen mctx (sharesSite (reportSite mctx at) reported) d

-- A report's span with that of the expression it is part of.
reportSite : ModuleCtx -> Option Loc -> ReportSite
reportSite mctx = map (at => (at, wholeExprOf mctx at))

-- Notes that the span [part] poses its goals together with [whole], a span that stands
-- for the expression both are in: the statements of a `do` block, or the operators of a
-- chain, whose spans do not nest.
export
noteExprPart : ModuleCtx -> Loc -> Loc -> Unit
noteExprPart mctx part whole =
  let parts = mctx.mcCells.exprPartsRef.value
  let key = startKey part
  mctx.mcCells.exprPartsRef :=
    IdMap.insert key ((part, whole) :: optionOr [] (IdMap.get key parts)) parts

-- The span standing for the expression that [at] is part of, itself when it is part of
-- none.
export
wholeExprOf : ModuleCtx -> Loc -> Loc
wholeExprOf mctx at =
  mctx.mcCells.exprPartsRef.value
    |> IdMap.get (startKey at)
    |> optionOr []
    |> lookup at
    |> optionOr at

-- Push a type error that carries a human `help` string and an optional
-- machine-applicable `fix` (ERROR-QUALITY dim F), a plain (Loc, String)
-- span+replacement pair, converted to a real `Fix` in driver/diagnostics.mdk.
export
pushTypeErrorHelpFixAt : ModuleCtx ->
  DiagCode ->
  Option Loc ->
  String ->
  String ->
  Option (Loc, String) ->
  Unit
pushTypeErrorHelpFixAt mctx code loc msg help fix =
  pushTypeErrorOncePerExpr
    mctx
    (TcDiag code 1 (orElseLoc loc mctx.mcLoc) msg (helpText help) fix TcAlone)

-- One diagnostic per message and help, wherever it stands: the literals of one join
-- (`numlitMismatchPush`, compiler/types/tc_solve_check.mdk) share their cause.
export
recordOncePerHelp : ModuleCtx -> TcDiag -> Unit
recordOncePerHelp mctx (d@(TcDiag _ _ _ msg help _ _)) =
  recordUnlessSeen
    mctx
    (omHasKey (helpedKey msg help) mctx.mcCells.typeErrorSitesRef.value)
    d

-- surface-site lookup: does [m] (a type appearing in a no-impl / mismatch error)
-- equal a recorded tuple-call residual?  Compared by normalized rendering — the
-- residual IS the very type that flows into the error, so they render identically.
tupleCallHintFor : ModuleCtx -> Mono -> Option (String, Option (Loc, String))
tupleCallHintFor mctx m =
  findTupleCand (ppMono (normalize m)) mctx.mcCells.tupleCallCandidates.value

-- first tuple-call hint matching any of the offending types in an error.
export
firstTupleCallHint : ModuleCtx ->
  List Mono ->
  Option (String, Option (Loc, String))
firstTupleCallHint mctx monos = findMap (tupleCallHintFor mctx) monos

-- [i] is neither held rigid nor quantified by a registered scheme.
export
boundaryOwnsOpen : ModuleCtx -> OrdMap Unit -> Int -> Bool
boundaryOwnsOpen mctx rigidIds i =
  not (omHasKey (intToString i) rigidIds)
    && not (IdMap.has i mctx.mcCells.deferrableVarIds.value)

-- Actionable-fix hint (F dimension) for a `No impl of <iface> for <ty>` reject:
-- only when [args] is a single user-declared data type (a `dataParamKindsRef`
-- hit) does "add deriving" / "write an impl" read as concrete, applicable
-- advice — a builtin (String/Int/Bool/…) can't take `deriving`, and a function
-- type is structurally un-implementable, so both stay hint-free (unchanged
-- message) rather than print misleading advice.  A stdlib-owned type is
-- hint-free too for the derivable interfaces (`headIsStdlibOwned`).
-- The question is asked by bare name and yields no row, so two modules' types of one name
-- can only make it offer the advice for the other one.
noImplHint : ModuleCtx -> IfaceRef -> List Mono -> Option String
noImplHint mctx iface [arg] = match tupleSpine arg
  Some items if listLen items > tupleImplArity
    && tupleImplIface iface.irName
    && ifaceIsStdlibOwned mctx.mcGraph iface =>
    Some (tupleImplLimitHint iface.irName (listLen items))
  _ => noImplHintNamed mctx iface arg
noImplHint _mctx _ _ = None

noImplHintNamed : ModuleCtx -> IfaceRef -> Mono -> Option String
noImplHintNamed mctx iface arg = do
  n <- headTyconNameMono arg
  if ifaceIsStdlibOwned mctx.mcGraph iface
    && headIsStdlibOwned mctx.mcGraph arg then
    unimportedImplHint mctx iface.irName n
  else
    noImplHintFor mctx iface n (appliedArgs arg) (implModules mctx iface arg)

-- The import that brings a builtin type's impl of [iface] into the scope of the
-- module being checked, when that is all the goal lacks.
export
unimportedImplHint : ModuleCtx -> String -> String -> Option String
unimportedImplHint mctx iface n = do
  home <- builtinImplHome iface n
  if omHasKey home (importClosure mctx) then
    None
  else
    Some (noImplImportAdvice iface n home)

importClosure : ModuleCtx -> OrdMap Unit
importClosure mctx =
  optionOr
    omEmpty
    (omLookup
      mctx.mcCells.currentModuleRef.value
      mctx.mcGraph.declEnvsRef.value.deReach)

-- The program's modules that may declare an impl of [iface] at the head of [arg],
-- empty when the module being checked is one of them (`impl_orphan.mdk`).
implModules : ModuleCtx -> IfaceRef -> Mono -> List String
implModules mctx iface arg =
  let here = mctx.mcCells.currentModuleRef.value
  let increments = mctx.mcGraph.config.value.tcIncrements
  let mayDeclare m =
    m == here || omHasKey here increments && omHasKey m increments
  let headOrigin = match headTyconMono arg
    Some (HkDecl (TkIdent (Ident _ io _))) => Some io
    _ => None
  match (identOriginOf iface.irOrigin, headOrigin)
    (Some a, Some b) =>
      let homes = dedup (map (identOriginFold "core" identity) [a, b])
      if any mayDeclare homes then
        []
      else
        filterList (m => not (stdlibOwnsModule mctx.mcGraph m)) homes
    _ => []

-- The stdlib's interface at the stdlib's type has no impl a program can
-- write: the type cannot take `deriving`, and an `impl` would be an orphan
-- (docs/spec/language-design.md "No Orphan Instances", `impl_orphan.mdk`).
-- Either side owned by the program leaves a remedy of `noImplAdvice` open.
-- The prelude is the stdlib's whatever the driver knows of the other modules.
-- A type or interface with no resolved identity is taken as the program's.
export
stdlibOwnsModule : GraphCtx -> String -> Bool
stdlibOwnsModule gctx mid =
  mid == preludeModuleId || omHasKey mid gctx.config.value.tcStdlibOwned

headIsStdlibOwned : GraphCtx -> Mono -> Bool
headIsStdlibOwned gctx arg = match headTyconMono arg
  Some (HkDecl (TkIdent (Ident _ io _))) =>
    identOriginFold True (stdlibOwnsModule gctx) io
  _ => False

ifaceIsStdlibOwned : GraphCtx -> IfaceRef -> Bool
ifaceIsStdlibOwned gctx iface = match identOriginOf iface.irOrigin
  Some io => identOriginFold True (stdlibOwnsModule gctx) io
  None => False

noImplHintFor : ModuleCtx ->
  IfaceRef ->
  String ->
  Int ->
  List String ->
  Option String
noImplHintFor mctx iface n applied homes
  -- #2158: was `tabHasName n mctx.mcCells.dataParamKindsRef.value`, an O(n)
  -- linear scan re-run per no-impl diagnostic. `dataParamNameIndexRef` is the
  -- same bare-name membership question (built from `tabKeyName` over exactly
  -- the same keys, kept in lockstep at every dataParamKindsRef write site —
  -- see the field's comment on `ModuleCtx`), answered via `omHasKey` instead.
  | omHasKey n mctx.mcCells.dataParamNameIndexRef.value =
    -- An impl that goes in another module is written with that module's names.
    let written = match homes
      [] => writtenIfaceHere mctx iface
      _ => WrittenIface { wiName = iface.irName, wiImport = None }
    Some (noImplAdvice written.wiName written.wiImport n applied homes)
  | otherwise = None

-- How the module being checked writes [iface].
export
writtenIfaceHere : ModuleCtx -> IfaceRef -> WrittenIface
writtenIfaceHere mctx iface = match mctx.mcCells.methodScopeCtxRef.value
  None => WrittenIface { wiName = iface.irName, wiImport = None }
  Some (_, imports, ord) =>
    let rows =
      filterList
        (r => (ceRowIface r).irName == iface.irName)
        mctx.mcGraph.declEnvsRef.value.deIfaces.ceRows
    let home = ifaceHome iface
    let isIt = r => ifaceHome (ceRowIface r) == home
    let others = filterList (r => not (isIt r)) rows
    let carriedBy = picked mid => anyList (moduleCarries mctx mid) picked
    writtenIface
      IfaceView {
        ivHome = home,
        ivOwn = anyList (r => isIt r && ceRowOrd r == ord) rows,
        ivOwnOther = anyList (r => ceRowOrd r == ord) others,
        ivCarries = carriedBy (filterList isIt rows),
        ivOther = carriedBy others,
      }
      imports
      iface.irName

-- Whether the module [mid] declares the interface of [row] or re-exports it, which
-- its methods' identities show.
moduleCarries : ModuleCtx -> String -> CeRow -> Bool
moduleCarries mctx mid row =
  let home = ifaceHome (ceRowIface row)
  let names = map (m => m.cmName) (ceRowMethods row)
  let here = mctx.mcCells.currentModuleRef.value
  mid == home
    || anyList
      ((_, i@(Ident _ _ n)) => identModule i == home && elem n names)
      (importerMethodRows mctx.mcGraph here mid)

-- Another interface that [args] implement and that declares a method of [iface]'s
-- by the same name: the impl the program has, for a call that means the other one.
sameMethodElsewhere : ModuleCtx ->
  IfaceRef ->
  List Mono ->
  Option (IfaceRef, String)
sameMethodElsewhere mctx iface args =
  let rows = mctx.mcGraph.declEnvsRef.value.deIfaces.ceRows
  let home = ifaceHome iface
  let isIt =
    r =>
      (ceRowIface r).irName == iface.irName && ifaceHome (ceRowIface r) == home
  let names = map (m => m.cmName) (flatMap ceRowMethods (filterList isIt rows))
  let impls = ieRowsAll mctx.mcCells.bodyImplEnvRef.value
  let implemented =
    r =>
      anyList
        (row =>
          ieRowOfIface (ceRowIface r) row
            && isSome (matchTyMonos (ieRowTys row) args))
        impls
  findMap
    (r => do
      method <- find (m => elem m.cmName names) (ceRowMethods r)
      if not (isIt r) && implemented r then
        Some (ceRowIface r, method.cmName)
      else
        None)
    rows

-- The help of a `T-NO-IMPL`: the impl to add, and the impl the program has of an
-- interface the call may have meant.
noImplHelp : ModuleCtx -> IfaceRef -> List Mono -> Option String
noImplHelp mctx iface args = match deferredTwin mctx iface args
  Some twin => Some (deferredTwinAdvice iface.irName twin)
  None => match noImplShapeHelp mctx iface args
    None => implOrOtherIfaceHelp mctx iface args
    help => help

-- The help that the shape of the goal alone gives: a prelude interface wanted at
-- a function, arithmetic at a string or a list, or an element of a list set.
noImplShapeHelp : ModuleCtx -> IfaceRef -> List Mono -> Option String
noImplShapeHelp mctx iface [arg]
  | ifaceIsStdlibOwned mctx.mcGraph iface = shapeOfGoalHint iface.irName arg
noImplShapeHelp mctx iface [target, _, _]
  | iface.irName == "IndexMut" && ifaceIsStdlibOwned mctx.mcGraph iface =
    listElementHint target
noImplShapeHelp _ _ _ = None

-- The type of a goal of one of the prelude's sequencing interfaces that implements
-- the interface's deferred counterpart instead: a type whose values are recorded
-- to run later, applied to the row they perform.
deferredTwin : ModuleCtx -> IfaceRef -> List Mono -> Option String
deferredTwin mctx iface [arg]
  | elem iface.irName ["Mappable", "Applicative", "Thenable"]
    && ifaceIsStdlibOwned mctx.mcGraph iface = match normalize arg
    TApp unapplied (TEff _) =>
      let twin = "Deferred\{iface.irName}"
      let isTwin =
        row =>
          (ieRowIface row).irName == twin
            && ifaceIsStdlibOwned mctx.mcGraph (ieRowIface row)
            && isSome (matchTyMonos (ieRowTys row) [unapplied])
      if anyList isTwin (ieRowsAll mctx.mcCells.bodyImplEnvRef.value) then
        Some (ppTypeHere mctx unapplied)
      else
        None
    _ => None
deferredTwin _ _ _ = None

implOrOtherIfaceHelp : ModuleCtx -> IfaceRef -> List Mono -> Option String
implOrOtherIfaceHelp mctx iface args =
  let note =
    map
      ((other, method) =>
        otherIfaceNote (ifaceLabelHere mctx other) (typesHere mctx args) method)
      (sameMethodElsewhere mctx iface args)
  match (noImplHint mctx iface args, note)
    (Some hint, Some n) => Some "\{hint}; \{n}"
    (hint, None) => hint
    (None, _) => note

-- Pushes [msg], whose remedy writes the interface [written], once.  An interface the
-- module cannot name yet needs its import too, which is the help.
export
pushNamingIface : ModuleCtx ->
  DiagCode ->
  Option Loc ->
  WrittenIface ->
  String ->
  Unit
pushNamingIface mctx code loc written msg = match written.wiImport
  None => pushTypeErrorOnceAt mctx code loc msg
  Some line =>
    pushTypeErrorHelpFixAt
      mctx
      code
      loc
      msg
      "add `\{line}`, so that `\{written.wiName}` names the interface here"
      None

-- Push a `No impl of …` type error, appending + recording the actionable-fix
-- hint (via `pushTypeErrorHelpFixAt`) when one applies; otherwise behaves
-- like `pushTypeErrorOncePerExpr`.
export
pushNoImplError : ModuleCtx -> IfaceRef -> Option Loc -> List Mono -> Unit
pushNoImplError mctx iface loc args =
  if malformedImplAnswers mctx iface args then
    noteMalformedImplAnswer mctx loc
  else
    pushNoImplErrorAs mctx iface loc args args

-- `pushNoImplError` for a goal [args] whose open variables nothing determines,
-- printed as [shown].
export
pushUndeterminedNoImpl : ModuleCtx ->
  IfaceRef ->
  Option Loc ->
  List Mono ->
  List Mono ->
  Unit
pushUndeterminedNoImpl mctx iface loc args shown =
  if malformedImplAnswers mctx iface args then
    noteMalformedImplAnswer mctx loc
  else
    pushNoImplErrorAs mctx iface loc args shown

-- What a bare type name means in the module being checked.
export
typeScopeHere : ModuleCtx -> TypeScope
typeScopeHere mctx =
  typeScopeIn mctx.mcGraph mctx.mcCells.currentModuleRef.value

-- What a bare type name means in the module [mid].
export
typeScopeIn : GraphCtx -> String -> TypeScope
typeScopeIn gctx mid = match gctx.markSetsRef.value
  None => anyScope
  Some marks =>
    let meaning = marks.msNamespace mid
    let spellings = marks.msSpellings mid
    -- The labels are read on demand, and the scope holds the domains, not the drive.
    let domains = gctx.effectDomainIndex.value
    let labelled l = match meaning NsEffect l
      Some (Global (Ident _ o n)) =>
        let origin = identOriginFold OriginBuiltin OriginModule o
        Some (l, domainTop (omLookup (labelKey (EffLabel n origin)) domains))
      _ => None
    typeScopeOf (meaning NsType) (_ => filterMap labelled (spellings NsEffect))

-- [ts], the types of one message, as the module being checked reads them.
export
typesHere : ModuleCtx -> List Mono -> List Mono
typesHere mctx ts = qualifyTypes (typeScopeHere mctx) ts

-- [t] alone in a message.
export
ppTypeHere : ModuleCtx -> Mono -> String
ppTypeHere mctx t = match typesHere mctx [normalize t]
  [shown] => ppMono shown
  _ => ppMono t

-- [iface] in prose: its spelling, with its module where a module the one being
-- checked reaches declares another of that spelling.  An interface of a module
-- it does not reach is in none of its types, and what a module's errors say may
-- not change with a module it does not import: a check store prints them again
-- as they were written.  A module with no reach row is a drive's only one, and
-- every interface counts.
export
ifaceLabelHere : ModuleCtx -> IfaceRef -> String
ifaceLabelHere mctx iface =
  let envs = mctx.mcGraph.declEnvsRef.value
  let ifaces = map ceRowIface envs.deIfaces.ceRows
  let reached = match omLookup mctx.mcCells.currentModuleRef.value envs.deReach
    Some reach =>
      -- An interface no module declares is in every module's reach.
      filter
        (other => match other.irOrigin
          OriginModule m => omHasKey m reach
          _ => True)
        ifaces
    None => ifaces
  ifaceLabelAmong reached iface

-- An impl whose head misapplies an alias or a constructor, or gives its interface the
-- wrong number of types, is rejected where it is written, and so is such a constraint.
-- A goal either may have been meant for is not reported a second time.
export
malformedImplAnswers : ModuleCtx -> IfaceRef -> List Mono -> Bool
malformedImplAnswers mctx iface args =
  let envs = mctx.mcGraph.declEnvsRef.value
  let impls = mctx.mcCells.bodyImplEnvRef.value
  malformedHeadReaches mctx iface args
    || goalIsIllKinded mctx iface args
    || wrongCountReaches envs.deIfaces impls iface args

-- Leaves the goal at [loc] unreported, for `malformedImplAnswers`.  Its span is kept,
-- so the evidence hole it leaves is dropped beside the impl's own diagnostic too.
export
noteMalformedImplAnswer : ModuleCtx -> Option Loc -> Unit
noteMalformedImplAnswer mctx loc =
  noteTypeErrorDetected mctx ()
  if isSome loc then
    mctx.mcCells.explainedSpans :=
      locKey loc :: mctx.mcCells.explainedSpans.value

-- `pushNoImplError` with [help] in place of the help the goal's shape gives.
export
pushNoImplErrorHelp : ModuleCtx ->
  IfaceRef ->
  Option Loc ->
  List Mono ->
  String ->
  Unit
pushNoImplErrorHelp mctx iface loc args help =
  if malformedImplAnswers mctx iface args then
    noteMalformedImplAnswer mctx loc
  else
    pushTypeErrorOncePerExpr
      mctx
      (TcDiag
        TNoImpl
        1
        (orElseLoc loc mctx.mcLoc)
        (noImplFoundMsg (ifaceLabelHere mctx iface) (typesHere mctx args))
        (Some help)
        None
        (TcClash (frozenClash (MissingImpl iface.irName args))))

pushNoImplErrorAs : ModuleCtx ->
  IfaceRef ->
  Option Loc ->
  List Mono ->
  List Mono ->
  Unit
pushNoImplErrorAs mctx iface loc args shown = match firstTupleCallHint mctx args
  -- P0-16: the un-implementable type IS a tuple-call residual (e.g. `println
  -- (add(1, 2))` → `No impl of Display for ((Int, Int) -> (Int, Int))`) — append
  -- the "call with spaces, not parentheses" hint + machine fix.
  Some (help, fix) => push (Some help) fix
  None => push (noImplHelp mctx iface args) None
  where
    msg = noImplFoundMsg (ifaceLabelHere mctx iface) (typesHere mctx shown)
    lacks = TcClash (frozenClash (MissingImpl iface.irName args))
    push help fix =
      pushTypeErrorOncePerExpr
        mctx
        (TcDiag TNoImpl 1 (orElseLoc loc mctx.mcLoc) msg help fix lacks)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appliedArgs" false) (mem "listElementHint" false) (mem "shapeOfGoalHint" false) (mem "helpedKey" false) (mem "boundaryAmbiguityMsg" false) (mem "findTupleCand" false) (mem "helpText" false) (mem "locKey" false) (mem "msgAtKey" false) (mem "noImplAdvice" false) (mem "noImplFoundMsg" false) (mem "startKey" false) (mem "noImplImportAdvice" false) (mem "otherIfaceNote" false) (mem "deferredTwinAdvice" false) (mem "tupleImplArity" false) (mem "tupleImplIface" false) (mem "tupleImplLimitHint" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_malformed_heads") ((mem "goalIsIllKinded" false) (mem "malformedHeadReaches" false) (mem "wrongCountReaches" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowOrd" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CeRow" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "importerMethodRows" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wMark" false) (mem "wPush" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "matchTyMonos" false) (mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowIface" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "codeText" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "noteTypeError" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "anyScope" false) (mem "qualifyTypes" false) (mem "typeScopeOf" false))))
(DUse false (UseGroup ("types" "iface_spelling") ((mem "ifaceHome" false) (mem "IfaceView" true) (mem "WrittenIface" true) (mem "writtenIface" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "builtinImplHome" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "identModule" false) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "Loc" true) (mem "NameRef" true) (mem "Ns" true) (mem "orElseLoc" false) (mem "TabKey" true) (mem "Ty" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "ifaceLabelAmong" false) (mem "normalize" false) (mem "ppMono" false) (mem "tupleSpine" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse true (UseGroup ("types" "publish") ((mem "tcCode" false) (mem "TcDiag" true) (mem "tcLoc" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSite" false) (mem "ReportSites" false) (mem "addSite" false) (mem "noSites" false) (mem "sharesSite" false))))
(DTypeSig true "typeErrorsArmed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "typeErrorsArmed" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EVar "gctx") "typeErrorsSticky") "value"))
(DTypeSig true "recordTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordTypeError" ((PVar "mctx") (PVar "raw")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "writtenDiag") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value") (EVar "d")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")))) (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "noteTypeError") (ELam (PWild) (EApp (EApp (EVar "tracedError") (EVar "mctx")) (EVar "d"))))) (DoExpr (EApp (EApp (EVar "indexTypeError") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors")) (EVar "d")))))
(DTypeSig false "tracedError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "tracedError" ((PVar "mctx") (PCon "TcDiag" (PVar "code") PWild (PVar "at") (PVar "msg") PWild PWild PWild)) (EBlock (DoLet false false (PVar "binding") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (arm (PLit (LString "")) () (ELit (LString "-"))) (arm (PVar "name") () (EVar "name")))) (DoLet false false (PVar "span") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) () (EBlock (DoLet false false (PVar "start") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "file") (ELit (LString ""))) (EVar "start") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit (LString "-"))))) (DoExpr (ETuple (EApp (EVar "codeText") (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "span"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))))
(DTypeSig false "indexTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "indexTypeError" ((PVar "mctx") (PCon "TcDiag" PWild PWild (PVar "at") (PVar "msg") (PVar "help") PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value") (EApp (EApp (EVar "omInsert") (EVar "msg")) (ELit LUnit))) (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "msgAtKey") (EVar "msg")) (EVar "at"))) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "addSite") (EApp (EApp (EVar "reportSite") (EVar "mctx")) (EVar "at"))) (EApp (EApp (EVar "sitesOf") (EVar "mctx")) (EVar "key")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))))))
(DTypeSig true "leavingSaidErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "leavingSaidErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "said") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false true (PVar "isSaid") (ELam ((PVar "d")) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "e"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EApp (EVar "tcCode") (EVar "d"))) (EBinOp "==" (EApp (EVar "tcMsg") (EVar "e")) (EApp (EVar "tcMsg") (EVar "d")))))) (EVar "said")))) (DoLet false false (PTuple (PVar "result") (PVar "errors")) (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordTypeError") (EVar "mctx"))) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isSaid") (EVar "d"))))) (EVar "errors")))) (DoExpr (EVar "result"))))
(DTypeSig true "withoutErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "withoutErrors" ((PVar "mctx") (PVar "k")) (EApp (EVar "fst") (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))))
(DTypeSig true "findsErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "findsErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false false (PVar "msgs") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorMsgSetRef") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorSitesRef") "value")) (DoLet false false (PVar "keys") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorKeySetRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "omEmpty"))) (DoLet false false (PTuple PWild (PVar "errors")) (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "msgs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "sites"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "keys"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordTypeError") (EVar "mctx"))) (EVar "errors"))) (DoExpr (EApp (EVar "isNonEmptyL") (EVar "errors")))))
(DTypeSig false "takingErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "takingErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false false (PVar "w") (EFieldAccess (EVar "cells") "typeErrors")) (DoLet false false (PVar "items") (EFieldAccess (EFieldAccess (EVar "w") "items") "value")) (DoLet false false (PVar "mark") (EApp (EVar "wMark") (EVar "w"))) (DoLet false false (PVar "sticky") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value")) (DoLet false false (PVar "stickyDiags") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false false (PVar "detected") (EFieldAccess (EFieldAccess (EVar "cells") "errorsDetected") "value")) (DoLet false false (PVar "msgs") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorMsgSetRef") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorSitesRef") "value")) (DoLet false false (PVar "keys") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorKeySetRef") "value")) (DoLet false false (PVar "result") (EApp (EVar "k") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "wWindow") (EVar "w")) (EVar "mark")) (arm (PList) () (ETuple (EVar "result") (EListLit))) (arm (PVar "added") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EVar "mark"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "sticky"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EVar "stickyDiags"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "errorsDetected")) (EVar "detected"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "msgs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "sites"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "keys"))) (DoExpr (ETuple (EVar "result") (EApp (EVar "reverse") (EVar "added"))))))))))
(DTypeSig false "sitesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ReportSites"))))
(DFunDef false "sitesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "noSites")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))))
(DTypeSig true "noteTypeErrorDetected" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "noteTypeErrorDetected" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value") (ELit (LInt 1)))))
(DTypeSig true "erredDuring" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyCon "Bool") (TyVar "a")))))
(DFunDef false "erredDuring" ((PVar "mctx") (PVar "act")) (EBlock (DoLet false false (PVar "before") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value")) (DoLet false false (PVar "result") (EApp (EVar "act") (ELit LUnit))) (DoExpr (ETuple (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value") (EVar "before")) (EVar "result")))))
(DTypeSig true "pushTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushTypeError" ((PVar "mctx") (PVar "code") (PVar "msg")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "code")) (EVar "None")) (EVar "msg")))
(DTypeSig true "pushTypeErrorHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorHelp" ((PVar "mctx") (PVar "code") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "pushTypeErrorBehind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Behind") (TyCon "Unit"))))))))
(DFunDef false "pushTypeErrorBehind" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help") (PVar "behind")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "behind"))))
(DTypeSig true "pushTypeErrorAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerBinding" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild PWild (PVar "msg") PWild PWild PWild))) (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EVar "mctx")) (EVar "msg")) (EVar "d")))
(DTypeSig true "recordOncePerBindingAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "recordOncePerBindingAs" ((PVar "mctx") (PVar "msg") (PAs "d" (PCon "TcDiag" (PVar "code") PWild (PVar "at") PWild (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EVar "at")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "at")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef") "value"))) (EIf (EBinOp "==" (EApp (EVar "tcMsg") (EVar "d")) (EVar "msg")) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EBlock (DoLet false false (PVar "plain") (EApp (EVar "tcMsg") (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))))) (DoLet false false (PVar "site") (EApp (EVar "locKey") (EVar "at"))) (DoExpr (EApp (EApp (EApp (EVar "replaceReport") (EVar "mctx")) (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EVar "code")) (EBinOp "==" (EApp (EVar "tcMsg") (EVar "e")) (EVar "plain"))) (EBinOp "==" (EApp (EVar "locKey") (EApp (EVar "tcLoc") (EVar "e"))) (EVar "site"))))) (EApp (EVar "writtenDiag") (EVar "d")))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef") "value")))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EVar "d"))))))))
(DTypeSig true "pushTypeErrorOnce" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushTypeErrorOnce" ((PVar "mctx") (PVar "code") (PVar "msg")) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "omHasKey") (EVar "msg")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig false "recordUnlessSeen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "recordUnlessSeen" ((PVar "mctx") (PVar "seen") (PVar "d")) (EIf (EVar "seen") (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EVar "d"))))
(DTypeSig false "alreadyReportedAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))
(DFunDef false "alreadyReportedAt" ((PVar "mctx") (PVar "msg") (PCon "None")) (EApp (EApp (EVar "omHasKey") (EVar "msg")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value")))
(DFunDef false "alreadyReportedAt" ((PVar "mctx") (PVar "msg") (PVar "at")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "msgAtKey") (EVar "msg")) (EVar "at"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value")))
(DTypeSig true "pushTypeErrorOnceAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorOnceAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "pushTypeErrorOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorOncePerSite" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")) (ELit (LString ""))))
(DTypeSig true "pushTypeErrorHelpOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushTypeErrorHelpOncePerSite" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordOncePerSite") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerSite" ((PVar "mctx") (PVar "d")) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EApp (EVar "alreadyReportedAt") (EVar "mctx")) (EApp (EVar "tcMsg") (EVar "d"))) (EApp (EVar "tcLoc") (EVar "d")))) (EVar "d")))
(DTypeSig true "pushAmbiguityAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Clash")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushAmbiguityAt" ((PVar "mctx") (PVar "goal") (PVar "loc") (PVar "msg")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "code") (EVar "TAmbiguousInstance")) (DoLet false false (PVar "namesGoal") (EApp (EVar "isSome") (EVar "goal"))) (DoLet false false (PVar "behind") (EApp (EApp (EApp (EVar "option") (EVar "TcAlone")) (EBinOp "<<" (EVar "TcClash") (EVar "frozenClash"))) (EVar "goal"))) (DoExpr (EIf (EApp (EVar "isNone") (EVar "at")) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "code")) (EVar "msg")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "locKey") (EVar "at"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "site")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "namesGoal")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "behind")))))) (arm (PCon "Some" (PVar "named")) () (EIf (EBinOp "&&" (EVar "namesGoal") (EApp (EVar "not") (EVar "named"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "True")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "replaceReport") (EVar "mctx")) (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EVar "TAmbiguousInstance")) (EBinOp "==" (EApp (EVar "locKey") (EApp (EVar "tcLoc") (EVar "e"))) (EVar "site"))))) (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "behind")))))) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)))))))))))
(DTypeSig false "replaceReport" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "TcDiag") (TyCon "Bool")) (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "replaceReport" ((PVar "mctx") (PVar "same") (PVar "d")) (EBlock (DoLet false true (PVar "swap") (ELam ((PVar "e")) (EIf (EApp (EVar "same") (EVar "e")) (EVar "d") (EVar "e")))) (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "noteTypeError") (ELam (PWild) (EApp (EApp (EVar "tracedError") (EVar "mctx")) (EVar "d"))))) (DoExpr (EApp (EApp (EVar "indexTypeError") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items")) (EApp (EApp (EVar "map") (EVar "swap")) (EUnOp "!" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "e"))) (ETuple (EVar "m") (EApp (EVar "swap") (EVar "e"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value"))))))
(DTypeSig true "pushBoundaryAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "Unit"))))))))
(DFunDef false "pushBoundaryAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "loc") (PVar "iface") (PVar "heads")) (EBlock (DoLet false false (PVar "reported") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguityVarsRef")) (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EVar "reported") "value")))) (EVar "ids")) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reported")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EVar "reported") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "None")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "boundaryAmbiguityMsg") (EVar "iface")) (EVar "args")) (EVar "ids")) (EVar "heads")))))))))
(DTypeSig true "pushTypeErrorOncePerExpr" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "pushTypeErrorOncePerExpr" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild (PVar "at") (PVar "msg") (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "reported") (EApp (EApp (EVar "sitesOf") (EVar "mctx")) (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help")))) (DoExpr (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "sharesSite") (EApp (EApp (EVar "reportSite") (EVar "mctx")) (EVar "at"))) (EVar "reported"))) (EVar "d")))))
(DTypeSig false "reportSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ReportSite"))))
(DFunDef false "reportSite" ((PVar "mctx")) (EApp (EVar "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "at"))))))
(DTypeSig true "noteExprPart" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "noteExprPart" ((PVar "mctx") (PVar "part") (PVar "whole")) (EBlock (DoLet false false (PVar "parts") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef") "value")) (DoLet false false (PVar "key") (EApp (EVar "startKey") (EVar "part"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EBinOp "::" (ETuple (EVar "part") (EVar "whole")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EVar "parts"))))) (EVar "parts"))))))
(DTypeSig true "wholeExprOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "wholeExprOf" ((PVar "mctx") (PVar "at")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef") "value") (EApp (EVar "IdMap.get") (EApp (EVar "startKey") (EVar "at")))) (EApp (EVar "optionOr") (EListLit))) (EApp (EVar "lookup") (EVar "at"))) (EApp (EVar "optionOr") (EVar "at"))))
(DTypeSig true "pushTypeErrorHelpFixAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit"))))))))
(DFunDef false "pushTypeErrorHelpFixAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "fix")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerHelp" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild PWild (PVar "msg") (PVar "help") PWild PWild))) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))) (EVar "d")))
(DTypeSig false "tupleCallHintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "tupleCallHintFor" ((PVar "mctx") (PVar "m")) (EApp (EApp (EVar "findTupleCand") (EApp (EVar "ppMono") (EApp (EVar "normalize") (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))
(DTypeSig true "firstTupleCallHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "firstTupleCallHint" ((PVar "mctx") (PVar "monos")) (EApp (EApp (EVar "findMap") (EApp (EVar "tupleCallHintFor") (EVar "mctx"))) (EVar "monos")))
(DTypeSig true "boundaryOwnsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "boundaryOwnsOpen" ((PVar "mctx") (PVar "rigidIds") (PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "rigidIds"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))))
(DTypeSig false "noImplHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHint" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EMatch (EApp (EVar "tupleSpine") (EVar "arg")) (arm (PCon "Some" (PVar "items")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (EVar "tupleImplArity")) (EApp (EVar "tupleImplIface") (EFieldAccess (EVar "iface") "irName"))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))))) (EApp (EVar "Some") (EApp (EApp (EVar "tupleImplLimitHint") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "items"))))) (arm PWild () (EApp (EApp (EApp (EVar "noImplHintNamed") (EVar "mctx")) (EVar "iface")) (EVar "arg")))))
(DFunDef false "noImplHint" ((PVar "_mctx") PWild PWild) (EVar "None"))
(DTypeSig false "noImplHintNamed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHintNamed" ((PVar "mctx") (PVar "iface") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconNameMono") (EVar "arg"))) (ELam ((PVar "n")) (EIf (EBinOp "&&" (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EApp (EApp (EVar "headIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "arg"))) (EApp (EApp (EApp (EVar "unimportedImplHint") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "noImplHintFor") (EVar "mctx")) (EVar "iface")) (EVar "n")) (EApp (EVar "appliedArgs") (EVar "arg"))) (EApp (EApp (EApp (EVar "implModules") (EVar "mctx")) (EVar "iface")) (EVar "arg")))))))
(DTypeSig true "unimportedImplHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unimportedImplHint" ((PVar "mctx") (PVar "iface") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "builtinImplHome") (EVar "iface")) (EVar "n"))) (ELam ((PVar "home")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "home")) (EApp (EVar "importClosure") (EVar "mctx"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "noImplImportAdvice") (EVar "iface")) (EVar "n")) (EVar "home")))))))
(DTypeSig false "importClosure" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "importClosure" ((PVar "mctx")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach"))))
(DTypeSig false "implModules" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implModules" ((PVar "mctx") (PVar "iface") (PVar "arg")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "mayDeclare") (ELam ((PVar "m")) (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "here")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "here")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "increments")))))) (DoLet false false (PVar "headOrigin") (EMatch (EApp (EVar "headTyconMono") (EVar "arg")) (arm (PCon "Some" (PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "io") PWild)))) () (EApp (EVar "Some") (EVar "io"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (ETuple (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (EVar "headOrigin")) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "homes") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (EVar "identity"))) (EListLit (EVar "a") (EVar "b"))))) (DoExpr (EIf (EApp (EApp (EVar "any") (EVar "mayDeclare")) (EVar "homes")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "m"))))) (EVar "homes")))))) (arm PWild () (EListLit))))))
(DTypeSig true "stdlibOwnsModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibOwnsModule" ((PVar "gctx") (PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcStdlibOwned"))))
(DTypeSig false "headIsStdlibOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "headIsStdlibOwned" ((PVar "gctx") (PVar "arg")) (EMatch (EApp (EVar "headTyconMono") (EVar "arg")) (arm (PCon "Some" (PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "io") PWild)))) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (EApp (EVar "stdlibOwnsModule") (EVar "gctx"))) (EVar "io"))) (arm PWild () (EVar "False"))))
(DTypeSig false "ifaceIsStdlibOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ifaceIsStdlibOwned" ((PVar "gctx") (PVar "iface")) (EMatch (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (arm (PCon "Some" (PVar "io")) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (EApp (EVar "stdlibOwnsModule") (EVar "gctx"))) (EVar "io"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "noImplHintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "noImplHintFor" ((PVar "mctx") (PVar "iface") (PVar "n") (PVar "applied") (PVar "homes")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "homes") (arm (PList) () (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (arm PWild () (ERecordCreate "WrittenIface" ((fa "wiName" (EFieldAccess (EVar "iface") "irName")) (fa "wiImport" (EVar "None"))))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "noImplAdvice") (EFieldAccess (EVar "written") "wiName")) (EFieldAccess (EVar "written") "wiImport")) (EVar "n")) (EVar "applied")) (EVar "homes"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "writtenIfaceHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyCon "WrittenIface"))))
(DFunDef false "writtenIfaceHere" ((PVar "mctx") (PVar "iface")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (ERecordCreate "WrittenIface" ((fa "wiName" (EFieldAccess (EVar "iface") "irName")) (fa "wiImport" (EVar "None"))))) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "ord"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EApp (EVar "ceRowIface") (EVar "r")) "irName") (EFieldAccess (EVar "iface") "irName")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces") "ceRows"))) (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EVar "iface"))) (DoLet false false (PVar "isIt") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "home")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isIt") (EVar "r"))))) (EVar "rows"))) (DoLet false false (PVar "carriedBy") (ELam ((PVar "picked") (PVar "mid")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "moduleCarries") (EVar "mctx")) (EVar "mid"))) (EVar "picked")))) (DoExpr (EApp (EApp (EApp (EVar "writtenIface") (ERecordCreate "IfaceView" ((fa "ivHome" (EVar "home")) (fa "ivOwn" (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "isIt") (EVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "ord"))))) (EVar "rows"))) (fa "ivOwnOther" (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "ord")))) (EVar "others"))) (fa "ivCarries" (EApp (EVar "carriedBy") (EApp (EApp (EVar "filterList") (EVar "isIt")) (EVar "rows")))) (fa "ivOther" (EApp (EVar "carriedBy") (EVar "others")))))) (EVar "imports")) (EFieldAccess (EVar "iface") "irName")))))))
(DTypeSig false "moduleCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "CeRow") (TyCon "Bool")))))
(DFunDef false "moduleCarries" ((PVar "mctx") (PVar "mid") (PVar "row")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "row")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EVar "ceRowMethods") (EVar "row")))) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "home")) (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PAs "i" (PCon "Ident" PWild PWild (PVar "n"))))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (EVar "home")) (EApp (EApp (EVar "elem") (EVar "n")) (EVar "names"))))) (EApp (EApp (EApp (EVar "importerMethodRows") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "here")) (EVar "mid")))))))
(DTypeSig false "sameMethodElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "IfaceRef") (TyCon "String")))))))
(DFunDef false "sameMethodElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces") "ceRows")) (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EVar "iface"))) (DoLet false false (PVar "isIt") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EApp (EVar "ceRowIface") (EVar "r")) "irName") (EFieldAccess (EVar "iface") "irName")) (EBinOp "==" (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "home"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EApp (EVar "flatMap") (EVar "ceRowMethods")) (EApp (EApp (EVar "filterList") (EVar "isIt")) (EVar "rows"))))) (DoLet false false (PVar "impls") (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (DoLet false false (PVar "implemented") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "row")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")))))) (EVar "impls")))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "m")) (EApp (EApp (EVar "elem") (EFieldAccess (EVar "m") "cmName")) (EVar "names")))) (EApp (EVar "ceRowMethods") (EVar "r")))) (ELam ((PVar "method")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isIt") (EVar "r"))) (EApp (EVar "implemented") (EVar "r"))) (EApp (EVar "Some") (ETuple (EApp (EVar "ceRowIface") (EVar "r")) (EFieldAccess (EVar "method") "cmName"))) (EVar "None")))))) (EVar "rows")))))
(DTypeSig false "noImplHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHelp" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "deferredTwin") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "twin")) () (EApp (EVar "Some") (EApp (EApp (EVar "deferredTwinAdvice") (EFieldAccess (EVar "iface") "irName")) (EVar "twin")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "noImplShapeHelp") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "implOrOtherIfaceHelp") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PVar "help") () (EVar "help"))))))
(DTypeSig false "noImplShapeHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplShapeHelp" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EIf (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EApp (EApp (EVar "shapeOfGoalHint") (EFieldAccess (EVar "iface") "irName")) (EVar "arg")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noImplShapeHelp" ((PVar "mctx") (PVar "iface") (PList (PVar "target") PWild PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "IndexMut"))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))) (EApp (EVar "listElementHint") (EVar "target")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noImplShapeHelp" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "deferredTwin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "deferredTwin" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "elem") (EFieldAccess (EVar "iface") "irName")) (EListLit (ELit (LString "Mappable")) (ELit (LString "Applicative")) (ELit (LString "Thenable")))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TApp" (PVar "unapplied") (PCon "TEff" PWild)) () (EBlock (DoLet false false (PVar "twin") (EBinOp "++" (EBinOp "++" (ELit (LString "Deferred")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "")))) (DoLet false false (PVar "isTwin") (ELam ((PVar "row")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EApp (EVar "ieRowIface") (EVar "row")) "irName") (EVar "twin")) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row")))) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EListLit (EVar "unapplied"))))))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "isTwin")) (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (EApp (EVar "Some") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "unapplied"))) (EVar "None"))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "deferredTwin" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "implOrOtherIfaceHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "implOrOtherIfaceHelp" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "note") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "other") (PVar "method"))) (EApp (EApp (EApp (EVar "otherIfaceNote") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "other"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))) (EVar "method")))) (EApp (EApp (EApp (EVar "sameMethodElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "noImplHint") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "note")) (arm (PTuple (PCon "Some" (PVar "hint")) (PCon "Some" (PVar "n"))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (arm (PTuple (PVar "hint") (PCon "None")) () (EVar "hint")) (arm (PTuple (PCon "None") PWild) () (EVar "note"))))))
(DTypeSig true "pushNamingIface" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "WrittenIface") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushNamingIface" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "written") (PVar "msg")) (EMatch (EFieldAccess (EVar "written") "wiImport") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg"))) (arm (PCon "Some" (PVar "line")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`, so that `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString "` names the interface here")))) (EVar "None")))))
(DTypeSig true "pushNoImplError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "pushNoImplError" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorAs") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "args"))))
(DTypeSig true "pushUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "pushUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "shown")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorAs") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "shown"))))
(DTypeSig true "typeScopeHere" (TyFun (TyCon "ModuleCtx") (TyCon "TypeScope")))
(DFunDef false "typeScopeHere" ((PVar "mctx")) (EApp (EApp (EVar "typeScopeIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")))
(DTypeSig true "typeScopeIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "TypeScope"))))
(DFunDef false "typeScopeIn" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "None") () (EVar "anyScope")) (arm (PCon "Some" (PVar "marks")) () (EBlock (DoLet false false (PVar "meaning") (EApp (EFieldAccess (EVar "marks") "msNamespace") (EVar "mid"))) (DoLet false false (PVar "spellings") (EApp (EFieldAccess (EVar "marks") "msSpellings") (EVar "mid"))) (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value")) (DoLet false true (PVar "labelled") (ELam ((PVar "l")) (EMatch (EApp (EApp (EVar "meaning") (EVar "NsEffect")) (EVar "l")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "o") (PVar "n")))) () (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "OriginBuiltin")) (EVar "OriginModule")) (EVar "o"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "l") (EApp (EVar "domainTop") (EApp (EApp (EVar "omLookup") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "n")) (EVar "origin")))) (EVar "domains")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EVar "typeScopeOf") (EApp (EVar "meaning") (EVar "NsType"))) (ELam (PWild) (EApp (EApp (EVar "filterMap") (EVar "labelled")) (EApp (EVar "spellings") (EVar "NsEffect"))))))))))
(DTypeSig true "typesHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "typesHere" ((PVar "mctx") (PVar "ts")) (EApp (EApp (EVar "qualifyTypes") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "ts")))
(DTypeSig true "ppTypeHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "String"))))
(DFunDef false "ppTypeHere" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EListLit (EApp (EVar "normalize") (EVar "t")))) (arm (PList (PVar "shown")) () (EApp (EVar "ppMono") (EVar "shown"))) (arm PWild () (EApp (EVar "ppMono") (EVar "t")))))
(DTypeSig true "ifaceLabelHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyCon "String"))))
(DFunDef false "ifaceLabelHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "ifaces") (EApp (EApp (EVar "map") (EVar "ceRowIface")) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows"))) (DoLet false false (PVar "reached") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EVar "envs") "deReach")) (arm (PCon "Some" (PVar "reach")) () (EApp (EApp (EVar "filter") (ELam ((PVar "other")) (EMatch (EFieldAccess (EVar "other") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "reach"))) (arm PWild () (EVar "True"))))) (EVar "ifaces"))) (arm (PCon "None") () (EVar "ifaces")))) (DoExpr (EApp (EApp (EVar "ifaceLabelAmong") (EVar "reached")) (EVar "iface")))))
(DTypeSig true "malformedImplAnswers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedImplAnswers" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "malformedHeadReaches") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "goalIsIllKinded") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "wrongCountReaches") (EFieldAccess (EVar "envs") "deIfaces")) (EVar "impls")) (EVar "iface")) (EVar "args"))))))
(DTypeSig true "noteMalformedImplAnswer" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))
(DFunDef false "noteMalformedImplAnswer" ((PVar "mctx") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "loc")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "explainedSpans")) (EBinOp "::" (EApp (EVar "locKey") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "explainedSpans") "value"))) (ELit LUnit)))))
(DTypeSig true "pushNoImplErrorHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushNoImplErrorHelp" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "help")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "noImplFoundMsg") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EApp (EVar "Some") (EVar "help"))) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args"))))))))
(DTypeSig false "pushNoImplErrorAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "pushNoImplErrorAs" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "shown")) (ELetGroup ((lgb "msg" (clause () (EApp (EApp (EVar "noImplFoundMsg") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "shown"))))) (lgb "lacks" (clause () (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args")))))) (lgb "push" (clause ((PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "fix")) (EVar "lacks")))))) (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EVar "mctx")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EVar "push") (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EVar "push") (EApp (EApp (EApp (EVar "noImplHelp") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EVar "None"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appliedArgs" false) (mem "listElementHint" false) (mem "shapeOfGoalHint" false) (mem "helpedKey" false) (mem "boundaryAmbiguityMsg" false) (mem "findTupleCand" false) (mem "helpText" false) (mem "locKey" false) (mem "msgAtKey" false) (mem "noImplAdvice" false) (mem "noImplFoundMsg" false) (mem "startKey" false) (mem "noImplImportAdvice" false) (mem "otherIfaceNote" false) (mem "deferredTwinAdvice" false) (mem "tupleImplArity" false) (mem "tupleImplIface" false) (mem "tupleImplLimitHint" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_malformed_heads") ((mem "goalIsIllKinded" false) (mem "malformedHeadReaches" false) (mem "wrongCountReaches" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowIface" false) (mem "ceRowMethods" false) (mem "ceRowOrd" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "CeRow" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "importerMethodRows" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wMark" false) (mem "wPush" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headTyconMono" false) (mem "headTyconNameMono" false) (mem "matchTyMonos" false) (mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowIface" false) (mem "ieRowOfIface" false) (mem "ieRowsAll" false) (mem "ieRowTys" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true) (mem "codeText" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "noteTypeError" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "anyScope" false) (mem "qualifyTypes" false) (mem "typeScopeOf" false))))
(DUse false (UseGroup ("types" "iface_spelling") ((mem "ifaceHome" false) (mem "IfaceView" true) (mem "WrittenIface" true) (mem "writtenIface" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "builtinImplHome" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "identModule" false) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "Loc" true) (mem "NameRef" true) (mem "Ns" true) (mem "orElseLoc" false) (mem "TabKey" true) (mem "Ty" false) (mem "TyConOrigin" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "ifaceLabelAmong" false) (mem "normalize" false) (mem "ppMono" false) (mem "tupleSpine" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false) (mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse true (UseGroup ("types" "publish") ((mem "tcCode" false) (mem "TcDiag" true) (mem "tcLoc" false) (mem "tcMsg" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "dedup" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true))))
(DUse false (UseGroup ("types" "report_sites") ((mem "ReportSite" false) (mem "ReportSites" false) (mem "addSite" false) (mem "noSites" false) (mem "sharesSite" false))))
(DTypeSig true "typeErrorsArmed" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "typeErrorsArmed" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EVar "gctx") "typeErrorsSticky") "value"))
(DTypeSig true "recordTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordTypeError" ((PVar "mctx") (PVar "raw")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "writtenDiag") (EVar "raw"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value") (EVar "d")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")))) (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "noteTypeError") (ELam (PWild) (EApp (EApp (EVar "tracedError") (EVar "mctx")) (EVar "d"))))) (DoExpr (EApp (EApp (EVar "indexTypeError") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors")) (EVar "d")))))
(DTypeSig false "tracedError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "tracedError" ((PVar "mctx") (PCon "TcDiag" (PVar "code") PWild (PVar "at") (PVar "msg") PWild PWild PWild)) (EBlock (DoLet false false (PVar "binding") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (arm (PLit (LString "")) () (ELit (LString "-"))) (arm (PVar "name") () (EVar "name")))) (DoLet false false (PVar "span") (EMatch (EVar "at") (arm (PCon "Some" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) () (EBlock (DoLet false false (PVar "start") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "==" (EVar "file") (ELit (LString ""))) (EVar "start") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString ""))))))) (arm (PCon "None") () (ELit (LString "-"))))) (DoExpr (ETuple (EApp (EVar "codeText") (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "binding"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "span"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))))
(DTypeSig false "indexTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "indexTypeError" ((PVar "mctx") (PCon "TcDiag" PWild PWild (PVar "at") (PVar "msg") (PVar "help") PWild PWild)) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value") (EApp (EApp (EVar "omInsert") (EVar "msg")) (ELit LUnit))) (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "msgAtKey") (EVar "msg")) (EVar "at"))) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EApp (EVar "addSite") (EApp (EApp (EVar "reportSite") (EVar "mctx")) (EVar "at"))) (EApp (EApp (EVar "sitesOf") (EVar "mctx")) (EVar "key")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))))))
(DTypeSig true "leavingSaidErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "leavingSaidErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "said") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false true (PVar "isSaid") (ELam ((PVar "d")) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "e"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EApp (EVar "tcCode") (EVar "d"))) (EBinOp "==" (EApp (EVar "tcMsg") (EVar "e")) (EApp (EVar "tcMsg") (EVar "d")))))) (EVar "said")))) (DoLet false false (PTuple (PVar "result") (PVar "errors")) (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordTypeError") (EVar "mctx"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "isSaid") (EVar "d"))))) (EVar "errors")))) (DoExpr (EVar "result"))))
(DTypeSig true "withoutErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "withoutErrors" ((PVar "mctx") (PVar "k")) (EApp (EVar "fst") (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))))
(DTypeSig true "findsErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "findsErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false false (PVar "msgs") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorMsgSetRef") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorSitesRef") "value")) (DoLet false false (PVar "keys") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorKeySetRef") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "omEmpty"))) (DoLet false false (PTuple PWild (PVar "errors")) (EApp (EApp (EVar "takingErrors") (EVar "mctx")) (EVar "k"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "msgs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "sites"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "keys"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordTypeError") (EVar "mctx"))) (EVar "errors"))) (DoExpr (EApp (EVar "isNonEmptyL") (EVar "errors")))))
(DTypeSig false "takingErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "TcDiag"))))))
(DFunDef false "takingErrors" ((PVar "mctx") (PVar "k")) (EBlock (DoLet false false (PVar "cells") (EFieldAccess (EVar "mctx") "mcCells")) (DoLet false false (PVar "w") (EFieldAccess (EVar "cells") "typeErrors")) (DoLet false false (PVar "items") (EFieldAccess (EFieldAccess (EVar "w") "items") "value")) (DoLet false false (PVar "mark") (EApp (EVar "wMark") (EVar "w"))) (DoLet false false (PVar "sticky") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value")) (DoLet false false (PVar "stickyDiags") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value")) (DoLet false false (PVar "detected") (EFieldAccess (EFieldAccess (EVar "cells") "errorsDetected") "value")) (DoLet false false (PVar "msgs") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorMsgSetRef") "value")) (DoLet false false (PVar "sites") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorSitesRef") "value")) (DoLet false false (PVar "keys") (EFieldAccess (EFieldAccess (EVar "cells") "typeErrorKeySetRef") "value")) (DoLet false false (PVar "result") (EApp (EVar "k") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "wWindow") (EVar "w")) (EVar "mark")) (arm (PList) () (ETuple (EVar "result") (EListLit))) (arm (PVar "added") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "items")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "w") "n")) (EVar "mark"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky")) (EVar "sticky"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EVar "stickyDiags"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "errorsDetected")) (EVar "detected"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorMsgSetRef")) (EVar "msgs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorSitesRef")) (EVar "sites"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "cells") "typeErrorKeySetRef")) (EVar "keys"))) (DoExpr (ETuple (EVar "result") (EApp (EVar "reverse") (EVar "added"))))))))))
(DTypeSig false "sitesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ReportSites"))))
(DFunDef false "sitesOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "optionOr") (EVar "noSites")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))))
(DTypeSig true "noteTypeErrorDetected" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "noteTypeErrorDetected" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value") (ELit (LInt 1)))))
(DTypeSig true "erredDuring" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyTuple (TyCon "Bool") (TyVar "a")))))
(DFunDef false "erredDuring" ((PVar "mctx") (PVar "act")) (EBlock (DoLet false false (PVar "before") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value")) (DoLet false false (PVar "result") (EApp (EVar "act") (ELit LUnit))) (DoExpr (ETuple (EBinOp "/=" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "errorsDetected") "value") (EVar "before")) (EVar "result")))))
(DTypeSig true "pushTypeError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushTypeError" ((PVar "mctx") (PVar "code") (PVar "msg")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "code")) (EVar "None")) (EVar "msg")))
(DTypeSig true "pushTypeErrorHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorHelp" ((PVar "mctx") (PVar "code") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "pushTypeErrorBehind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Behind") (TyCon "Unit"))))))))
(DFunDef false "pushTypeErrorBehind" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help") (PVar "behind")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "behind"))))
(DTypeSig true "pushTypeErrorAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerBinding" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild PWild (PVar "msg") PWild PWild PWild))) (EApp (EApp (EApp (EVar "recordOncePerBindingAs") (EVar "mctx")) (EVar "msg")) (EVar "d")))
(DTypeSig true "recordOncePerBindingAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "recordOncePerBindingAs" ((PVar "mctx") (PVar "msg") (PAs "d" (PCon "TcDiag" (PVar "code") PWild (PVar "at") PWild (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "locKey") (EVar "at")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help")))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isSome") (EVar "at")) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef") "value"))) (EIf (EBinOp "==" (EApp (EVar "tcMsg") (EVar "d")) (EVar "msg")) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EBlock (DoLet false false (PVar "plain") (EApp (EVar "tcMsg") (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))))) (DoLet false false (PVar "site") (EApp (EVar "locKey") (EVar "at"))) (DoExpr (EApp (EApp (EApp (EVar "replaceReport") (EVar "mctx")) (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EVar "code")) (EBinOp "==" (EApp (EVar "tcMsg") (EVar "e")) (EVar "plain"))) (EBinOp "==" (EApp (EVar "locKey") (EApp (EVar "tcLoc") (EVar "e"))) (EVar "site"))))) (EApp (EVar "writtenDiag") (EVar "d")))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorKeySetRef") "value")))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EVar "d"))))))))
(DTypeSig true "pushTypeErrorOnce" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "pushTypeErrorOnce" ((PVar "mctx") (PVar "code") (PVar "msg")) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "omHasKey") (EVar "msg")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig false "recordUnlessSeen" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "recordUnlessSeen" ((PVar "mctx") (PVar "seen") (PVar "d")) (EIf (EVar "seen") (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EVar "d"))))
(DTypeSig false "alreadyReportedAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))))
(DFunDef false "alreadyReportedAt" ((PVar "mctx") (PVar "msg") (PCon "None")) (EApp (EApp (EVar "omHasKey") (EVar "msg")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value")))
(DFunDef false "alreadyReportedAt" ((PVar "mctx") (PVar "msg") (PVar "at")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "msgAtKey") (EVar "msg")) (EVar "at"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorMsgSetRef") "value")))
(DTypeSig true "pushTypeErrorOnceAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorOnceAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "pushTypeErrorOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushTypeErrorOncePerSite" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg")) (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")) (ELit (LString ""))))
(DTypeSig true "pushTypeErrorHelpOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushTypeErrorHelpOncePerSite" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help")) (EApp (EApp (EVar "recordOncePerSite") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "None")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerSite" ((PVar "mctx") (PVar "d")) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EApp (EVar "alreadyReportedAt") (EVar "mctx")) (EApp (EVar "tcMsg") (EVar "d"))) (EApp (EVar "tcLoc") (EVar "d")))) (EVar "d")))
(DTypeSig true "pushAmbiguityAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Clash")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushAmbiguityAt" ((PVar "mctx") (PVar "goal") (PVar "loc") (PVar "msg")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "code") (EVar "TAmbiguousInstance")) (DoLet false false (PVar "namesGoal") (EApp (EVar "isSome") (EVar "goal"))) (DoLet false false (PVar "behind") (EApp (EApp (EApp (EVar "option") (EVar "TcAlone")) (EBinOp "<<" (EVar "TcClash") (EVar "frozenClash"))) (EVar "goal"))) (DoExpr (EIf (EApp (EVar "isNone") (EVar "at")) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "code")) (EVar "msg")) (EBlock (DoLet false false (PVar "site") (EApp (EVar "locKey") (EVar "at"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "site")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "namesGoal")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")))) (DoExpr (EApp (EApp (EVar "recordTypeError") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "behind")))))) (arm (PCon "Some" (PVar "named")) () (EIf (EBinOp "&&" (EVar "namesGoal") (EApp (EVar "not") (EVar "named"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "site")) (EVar "True")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguitySitesRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "replaceReport") (EVar "mctx")) (ELam ((PVar "e")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "tcCode") (EVar "e")) (EVar "TAmbiguousInstance")) (EBinOp "==" (EApp (EVar "locKey") (EApp (EVar "tcLoc") (EVar "e"))) (EVar "site"))))) (EApp (EVar "writtenDiag") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EVar "at")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "behind")))))) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)))))))))))
(DTypeSig false "replaceReport" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "TcDiag") (TyCon "Bool")) (TyFun (TyCon "TcDiag") (TyCon "Unit")))))
(DFunDef false "replaceReport" ((PVar "mctx") (PVar "same") (PVar "d")) (EBlock (DoLet false true (PVar "swap") (ELam ((PVar "e")) (EIf (EApp (EVar "same") (EVar "e")) (EVar "d") (EVar "e")))) (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EVar "noteTypeError") (ELam (PWild) (EApp (EApp (EVar "tracedError") (EVar "mctx")) (EVar "d"))))) (DoExpr (EApp (EApp (EVar "indexTypeError") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items")) (EApp (EApp (EMethodRef "map") (EVar "swap")) (EUnOp "!" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrors") "items"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "e"))) (ETuple (EVar "m") (EApp (EVar "swap") (EVar "e"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsStickyDiags") "value"))))))
(DTypeSig true "pushBoundaryAmbiguity" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))) (TyCon "Unit"))))))))
(DFunDef false "pushBoundaryAmbiguity" ((PVar "mctx") (PVar "rigidIds") (PVar "args") (PVar "loc") (PVar "iface") (PVar "heads")) (EBlock (DoLet false false (PVar "reported") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ambiguityVarsRef")) (DoLet false false (PVar "ids") (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "boundaryOwnsOpen") (EVar "mctx")) (EVar "rigidIds"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EVar "reported") "value")))) (EVar "ids")) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reported")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EVar "reported") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushAmbiguityAt") (EVar "mctx")) (EVar "None")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "boundaryAmbiguityMsg") (EVar "iface")) (EVar "args")) (EVar "ids")) (EVar "heads")))))))))
(DTypeSig true "pushTypeErrorOncePerExpr" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "pushTypeErrorOncePerExpr" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild (PVar "at") (PVar "msg") (PVar "help") PWild PWild))) (EBlock (DoLet false false (PVar "reported") (EApp (EApp (EVar "sitesOf") (EVar "mctx")) (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help")))) (DoExpr (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "sharesSite") (EApp (EApp (EVar "reportSite") (EVar "mctx")) (EVar "at"))) (EVar "reported"))) (EVar "d")))))
(DTypeSig false "reportSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ReportSite"))))
(DFunDef false "reportSite" ((PVar "mctx")) (EApp (EMethodRef "map") (ELam ((PVar "at")) (ETuple (EVar "at") (EApp (EApp (EVar "wholeExprOf") (EVar "mctx")) (EVar "at"))))))
(DTypeSig true "noteExprPart" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Unit")))))
(DFunDef false "noteExprPart" ((PVar "mctx") (PVar "part") (PVar "whole")) (EBlock (DoLet false false (PVar "parts") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef") "value")) (DoLet false false (PVar "key") (EApp (EVar "startKey") (EVar "part"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "key")) (EBinOp "::" (ETuple (EVar "part") (EVar "whole")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IdMap.get") (EVar "key")) (EVar "parts"))))) (EVar "parts"))))))
(DTypeSig true "wholeExprOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "wholeExprOf" ((PVar "mctx") (PVar "at")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "exprPartsRef") "value") (EApp (EVar "IdMap.get") (EApp (EVar "startKey") (EVar "at")))) (EApp (EVar "optionOr") (EListLit))) (EApp (EVar "lookup") (EVar "at"))) (EApp (EVar "optionOr") (EVar "at"))))
(DTypeSig true "pushTypeErrorHelpFixAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Unit"))))))))
(DFunDef false "pushTypeErrorHelpFixAt" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "msg") (PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EApp (EVar "helpText") (EVar "help"))) (EVar "fix")) (EVar "TcAlone"))))
(DTypeSig true "recordOncePerHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TcDiag") (TyCon "Unit"))))
(DFunDef false "recordOncePerHelp" ((PVar "mctx") (PAs "d" (PCon "TcDiag" PWild PWild PWild (PVar "msg") (PVar "help") PWild PWild))) (EApp (EApp (EApp (EVar "recordUnlessSeen") (EVar "mctx")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "helpedKey") (EVar "msg")) (EVar "help"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "typeErrorSitesRef") "value"))) (EVar "d")))
(DTypeSig false "tupleCallHintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "tupleCallHintFor" ((PVar "mctx") (PVar "m")) (EApp (EApp (EVar "findTupleCand") (EApp (EVar "ppMono") (EApp (EVar "normalize") (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))
(DTypeSig true "firstTupleCallHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "firstTupleCallHint" ((PVar "mctx") (PVar "monos")) (EApp (EApp (EVar "findMap") (EApp (EVar "tupleCallHintFor") (EVar "mctx"))) (EVar "monos")))
(DTypeSig true "boundaryOwnsOpen" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "boundaryOwnsOpen" ((PVar "mctx") (PVar "rigidIds") (PVar "i")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "i"))) (EVar "rigidIds"))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "deferrableVarIds") "value")))))
(DTypeSig false "noImplHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHint" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EMatch (EApp (EVar "tupleSpine") (EVar "arg")) (arm (PCon "Some" (PVar "items")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "items")) (EVar "tupleImplArity")) (EApp (EVar "tupleImplIface") (EFieldAccess (EVar "iface") "irName"))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))))) (EApp (EVar "Some") (EApp (EApp (EVar "tupleImplLimitHint") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "items"))))) (arm PWild () (EApp (EApp (EApp (EVar "noImplHintNamed") (EVar "mctx")) (EVar "iface")) (EVar "arg")))))
(DFunDef false "noImplHint" ((PVar "_mctx") PWild PWild) (EVar "None"))
(DTypeSig false "noImplHintNamed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHintNamed" ((PVar "mctx") (PVar "iface") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "headTyconNameMono") (EVar "arg"))) (ELam ((PVar "n")) (EIf (EBinOp "&&" (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EApp (EApp (EVar "headIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "arg"))) (EApp (EApp (EApp (EVar "unimportedImplHint") (EVar "mctx")) (EFieldAccess (EVar "iface") "irName")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "noImplHintFor") (EVar "mctx")) (EVar "iface")) (EVar "n")) (EApp (EVar "appliedArgs") (EVar "arg"))) (EApp (EApp (EApp (EVar "implModules") (EVar "mctx")) (EVar "iface")) (EVar "arg")))))))
(DTypeSig true "unimportedImplHint" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "unimportedImplHint" ((PVar "mctx") (PVar "iface") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "builtinImplHome") (EVar "iface")) (EVar "n"))) (ELam ((PVar "home")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "home")) (EApp (EVar "importClosure") (EVar "mctx"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "noImplImportAdvice") (EVar "iface")) (EVar "n")) (EVar "home")))))))
(DTypeSig false "importClosure" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "importClosure" ((PVar "mctx")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach"))))
(DTypeSig false "implModules" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implModules" ((PVar "mctx") (PVar "iface") (PVar "arg")) (EBlock (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "mayDeclare") (ELam ((PVar "m")) (EBinOp "||" (EBinOp "==" (EVar "m") (EVar "here")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "here")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "increments")))))) (DoLet false false (PVar "headOrigin") (EMatch (EApp (EVar "headTyconMono") (EVar "arg")) (arm (PCon "Some" (PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "io") PWild)))) () (EApp (EVar "Some") (EVar "io"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (ETuple (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (EVar "headOrigin")) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) () (EBlock (DoLet false false (PVar "homes") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "identOriginFold") (ELit (LString "core"))) (EVar "identity"))) (EListLit (EVar "a") (EVar "b"))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EVar "mayDeclare")) (EVar "homes")) (EListLit) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "stdlibOwnsModule") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "m"))))) (EVar "homes")))))) (arm PWild () (EListLit))))))
(DTypeSig true "stdlibOwnsModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "stdlibOwnsModule" ((PVar "gctx") (PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcStdlibOwned"))))
(DTypeSig false "headIsStdlibOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "headIsStdlibOwned" ((PVar "gctx") (PVar "arg")) (EMatch (EApp (EVar "headTyconMono") (EVar "arg")) (arm (PCon "Some" (PCon "HkDecl" (PCon "TkIdent" (PCon "Ident" PWild (PVar "io") PWild)))) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (EApp (EVar "stdlibOwnsModule") (EVar "gctx"))) (EVar "io"))) (arm PWild () (EVar "False"))))
(DTypeSig false "ifaceIsStdlibOwned" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ifaceIsStdlibOwned" ((PVar "gctx") (PVar "iface")) (EMatch (EApp (EVar "identOriginOf") (EFieldAccess (EVar "iface") "irOrigin")) (arm (PCon "Some" (PVar "io")) () (EApp (EApp (EApp (EVar "identOriginFold") (EVar "True")) (EApp (EVar "stdlibOwnsModule") (EVar "gctx"))) (EVar "io"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "noImplHintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "noImplHintFor" ((PVar "mctx") (PVar "iface") (PVar "n") (PVar "applied") (PVar "homes")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EBlock (DoLet false false (PVar "written") (EMatch (EVar "homes") (arm (PList) () (EApp (EApp (EVar "writtenIfaceHere") (EVar "mctx")) (EVar "iface"))) (arm PWild () (ERecordCreate "WrittenIface" ((fa "wiName" (EFieldAccess (EVar "iface") "irName")) (fa "wiImport" (EVar "None"))))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "noImplAdvice") (EFieldAccess (EVar "written") "wiName")) (EFieldAccess (EVar "written") "wiImport")) (EVar "n")) (EVar "applied")) (EVar "homes"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "writtenIfaceHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyCon "WrittenIface"))))
(DFunDef false "writtenIfaceHere" ((PVar "mctx") (PVar "iface")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (ERecordCreate "WrittenIface" ((fa "wiName" (EFieldAccess (EVar "iface") "irName")) (fa "wiImport" (EVar "None"))))) (arm (PCon "Some" (PTuple PWild (PVar "imports") (PVar "ord"))) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EApp (EVar "ceRowIface") (EVar "r")) "irName") (EFieldAccess (EVar "iface") "irName")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces") "ceRows"))) (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EVar "iface"))) (DoLet false false (PVar "isIt") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "home")))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "isIt") (EVar "r"))))) (EVar "rows"))) (DoLet false false (PVar "carriedBy") (ELam ((PVar "picked") (PVar "mid")) (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "moduleCarries") (EVar "mctx")) (EVar "mid"))) (EVar "picked")))) (DoExpr (EApp (EApp (EApp (EVar "writtenIface") (ERecordCreate "IfaceView" ((fa "ivHome" (EVar "home")) (fa "ivOwn" (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EVar "isIt") (EVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "ord"))))) (EVar "rows"))) (fa "ivOwnOther" (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "ord")))) (EVar "others"))) (fa "ivCarries" (EApp (EVar "carriedBy") (EApp (EApp (EVar "filterList") (EVar "isIt")) (EVar "rows")))) (fa "ivOther" (EApp (EVar "carriedBy") (EVar "others")))))) (EVar "imports")) (EFieldAccess (EVar "iface") "irName")))))))
(DTypeSig false "moduleCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "CeRow") (TyCon "Bool")))))
(DFunDef false "moduleCarries" ((PVar "mctx") (PVar "mid") (PVar "row")) (EBlock (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "row")))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EVar "ceRowMethods") (EVar "row")))) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "home")) (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PAs "i" (PCon "Ident" PWild PWild (PVar "n"))))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (EVar "home")) (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "names"))))) (EApp (EApp (EApp (EVar "importerMethodRows") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "here")) (EVar "mid")))))))
(DTypeSig false "sameMethodElsewhere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "IfaceRef") (TyCon "String")))))))
(DFunDef false "sameMethodElsewhere" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "rows") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deIfaces") "ceRows")) (DoLet false false (PVar "home") (EApp (EVar "ifaceHome") (EVar "iface"))) (DoLet false false (PVar "isIt") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EApp (EVar "ceRowIface") (EVar "r")) "irName") (EFieldAccess (EVar "iface") "irName")) (EBinOp "==" (EApp (EVar "ifaceHome") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "home"))))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "cmName"))) (EApp (EApp (EDictApp "flatMap") (EVar "ceRowMethods")) (EApp (EApp (EVar "filterList") (EVar "isIt")) (EVar "rows"))))) (DoLet false false (PVar "impls") (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (DoLet false false (PVar "implemented") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EApp (EVar "ceRowIface") (EVar "r"))) (EVar "row")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EVar "args")))))) (EVar "impls")))) (DoExpr (EApp (EApp (EVar "findMap") (ELam ((PVar "r")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "m")) (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "m") "cmName")) (EVar "names")))) (EApp (EVar "ceRowMethods") (EVar "r")))) (ELam ((PVar "method")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isIt") (EVar "r"))) (EApp (EVar "implemented") (EVar "r"))) (EApp (EVar "Some") (ETuple (EApp (EVar "ceRowIface") (EVar "r")) (EFieldAccess (EVar "method") "cmName"))) (EVar "None")))))) (EVar "rows")))))
(DTypeSig false "noImplHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplHelp" ((PVar "mctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "deferredTwin") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "Some" (PVar "twin")) () (EApp (EVar "Some") (EApp (EApp (EVar "deferredTwinAdvice") (EFieldAccess (EVar "iface") "irName")) (EVar "twin")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "noImplShapeHelp") (EVar "mctx")) (EVar "iface")) (EVar "args")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "implOrOtherIfaceHelp") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (arm (PVar "help") () (EVar "help"))))))
(DTypeSig false "noImplShapeHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "noImplShapeHelp" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EIf (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EApp (EApp (EVar "shapeOfGoalHint") (EFieldAccess (EVar "iface") "irName")) (EVar "arg")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noImplShapeHelp" ((PVar "mctx") (PVar "iface") (PList (PVar "target") PWild PWild)) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString "IndexMut"))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))) (EApp (EVar "listElementHint") (EVar "target")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "noImplShapeHelp" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "deferredTwin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "deferredTwin" ((PVar "mctx") (PVar "iface") (PList (PVar "arg"))) (EIf (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EFieldAccess (EVar "iface") "irName")) (EListLit (ELit (LString "Mappable")) (ELit (LString "Applicative")) (ELit (LString "Thenable")))) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TApp" (PVar "unapplied") (PCon "TEff" PWild)) () (EBlock (DoLet false false (PVar "twin") (EBinOp "++" (EBinOp "++" (ELit (LString "Deferred")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString "")))) (DoLet false false (PVar "isTwin") (ELam ((PVar "row")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EApp (EVar "ieRowIface") (EVar "row")) "irName") (EVar "twin")) (EApp (EApp (EVar "ifaceIsStdlibOwned") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "ieRowIface") (EVar "row")))) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EVar "ieRowTys") (EVar "row"))) (EListLit (EVar "unapplied"))))))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EVar "isTwin")) (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value"))) (EApp (EVar "Some") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "unapplied"))) (EVar "None"))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "deferredTwin" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "implOrOtherIfaceHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "implOrOtherIfaceHelp" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "note") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "other") (PVar "method"))) (EApp (EApp (EApp (EVar "otherIfaceNote") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "other"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args"))) (EVar "method")))) (EApp (EApp (EApp (EVar "sameMethodElsewhere") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EVar "noImplHint") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "note")) (arm (PTuple (PCon "Some" (PVar "hint")) (PCon "Some" (PVar "n"))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "hint"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (arm (PTuple (PVar "hint") (PCon "None")) () (EVar "hint")) (arm (PTuple (PCon "None") PWild) () (EVar "note"))))))
(DTypeSig true "pushNamingIface" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DiagCode") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "WrittenIface") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushNamingIface" ((PVar "mctx") (PVar "code") (PVar "loc") (PVar "written") (PVar "msg")) (EMatch (EFieldAccess (EVar "written") "wiImport") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg"))) (arm (PCon "Some" (PVar "line")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "code")) (EVar "loc")) (EVar "msg")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "add `")) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString "`, so that `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "written") "wiName"))) (ELit (LString "` names the interface here")))) (EVar "None")))))
(DTypeSig true "pushNoImplError" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "pushNoImplError" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorAs") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "args"))))
(DTypeSig true "pushUndeterminedNoImpl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "pushUndeterminedNoImpl" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "shown")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "pushNoImplErrorAs") (EVar "mctx")) (EVar "iface")) (EVar "loc")) (EVar "args")) (EVar "shown"))))
(DTypeSig true "typeScopeHere" (TyFun (TyCon "ModuleCtx") (TyCon "TypeScope")))
(DFunDef false "typeScopeHere" ((PVar "mctx")) (EApp (EApp (EVar "typeScopeIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")))
(DTypeSig true "typeScopeIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "TypeScope"))))
(DFunDef false "typeScopeIn" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "None") () (EVar "anyScope")) (arm (PCon "Some" (PVar "marks")) () (EBlock (DoLet false false (PVar "meaning") (EApp (EFieldAccess (EVar "marks") "msNamespace") (EVar "mid"))) (DoLet false false (PVar "spellings") (EApp (EFieldAccess (EVar "marks") "msSpellings") (EVar "mid"))) (DoLet false false (PVar "domains") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value")) (DoLet false true (PVar "labelled") (ELam ((PVar "l")) (EMatch (EApp (EApp (EVar "meaning") (EVar "NsEffect")) (EVar "l")) (arm (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "o") (PVar "n")))) () (EBlock (DoLet false false (PVar "origin") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "OriginBuiltin")) (EVar "OriginModule")) (EVar "o"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "l") (EApp (EVar "domainTop") (EApp (EApp (EVar "omLookup") (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EVar "n")) (EVar "origin")))) (EVar "domains")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EVar "typeScopeOf") (EApp (EVar "meaning") (EVar "NsType"))) (ELam (PWild) (EApp (EApp (EMethodRef "filterMap") (EVar "labelled")) (EApp (EVar "spellings") (EVar "NsEffect"))))))))))
(DTypeSig true "typesHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "typesHere" ((PVar "mctx") (PVar "ts")) (EApp (EApp (EVar "qualifyTypes") (EApp (EVar "typeScopeHere") (EVar "mctx"))) (EVar "ts")))
(DTypeSig true "ppTypeHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "String"))))
(DFunDef false "ppTypeHere" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EListLit (EApp (EVar "normalize") (EVar "t")))) (arm (PList (PVar "shown")) () (EApp (EVar "ppMono") (EVar "shown"))) (arm PWild () (EApp (EVar "ppMono") (EVar "t")))))
(DTypeSig true "ifaceLabelHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyCon "String"))))
(DFunDef false "ifaceLabelHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "ifaces") (EApp (EApp (EMethodRef "map") (EVar "ceRowIface")) (EFieldAccess (EFieldAccess (EVar "envs") "deIfaces") "ceRows"))) (DoLet false false (PVar "reached") (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EFieldAccess (EVar "envs") "deReach")) (arm (PCon "Some" (PVar "reach")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "other")) (EMatch (EFieldAccess (EVar "other") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "reach"))) (arm PWild () (EVar "True"))))) (EVar "ifaces"))) (arm (PCon "None") () (EVar "ifaces")))) (DoExpr (EApp (EApp (EVar "ifaceLabelAmong") (EVar "reached")) (EVar "iface")))))
(DTypeSig true "malformedImplAnswers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedImplAnswers" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "malformedHeadReaches") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "goalIsIllKinded") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "wrongCountReaches") (EFieldAccess (EVar "envs") "deIfaces")) (EVar "impls")) (EVar "iface")) (EVar "args"))))))
(DTypeSig true "noteMalformedImplAnswer" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))
(DFunDef false "noteMalformedImplAnswer" ((PVar "mctx") (PVar "loc")) (EBlock (DoExpr (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isSome") (EVar "loc")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "explainedSpans")) (EBinOp "::" (EApp (EVar "locKey") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "explainedSpans") "value"))) (ELit LUnit)))))
(DTypeSig true "pushNoImplErrorHelp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "pushNoImplErrorHelp" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "help")) (EIf (EApp (EApp (EApp (EVar "malformedImplAnswers") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EApp (EApp (EVar "noteMalformedImplAnswer") (EVar "mctx")) (EVar "loc")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "noImplFoundMsg") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "args")))) (EApp (EVar "Some") (EVar "help"))) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args"))))))))
(DTypeSig false "pushNoImplErrorAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit")))))))
(DFunDef false "pushNoImplErrorAs" ((PVar "mctx") (PVar "iface") (PVar "loc") (PVar "args") (PVar "shown")) (ELetGroup ((lgb "msg" (clause () (EApp (EApp (EVar "noImplFoundMsg") (EApp (EApp (EVar "ifaceLabelHere") (EVar "mctx")) (EVar "iface"))) (EApp (EApp (EVar "typesHere") (EVar "mctx")) (EVar "shown"))))) (lgb "lacks" (clause () (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EFieldAccess (EVar "iface") "irName")) (EVar "args")))))) (lgb "push" (clause ((PVar "help") (PVar "fix")) (EApp (EApp (EVar "pushTypeErrorOncePerExpr") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "fix")) (EVar "lacks")))))) (EMatch (EApp (EApp (EVar "firstTupleCallHint") (EVar "mctx")) (EVar "args")) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EApp (EApp (EVar "push") (EApp (EVar "Some") (EVar "help"))) (EVar "fix"))) (arm (PCon "None") () (EApp (EApp (EVar "push") (EApp (EApp (EApp (EVar "noImplHelp") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EVar "None"))))))
