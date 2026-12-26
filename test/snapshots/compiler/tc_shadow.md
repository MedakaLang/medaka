# META
source_lines=367
stages=DESUGAR,MARK
# SOURCE
-- tc_shadow: the standalone value a method-spelled name denotes, the declared-constraint
-- slots of a callee, and the admitted-set occurrence checks.
--
-- Spec: `docs/spec/SHADOW-SEMANTICS.md` section 1 (the ladder, L1-L10).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  funConstraintDeclaredFor,
  AdmittedAnswer(..),
  CDeclared(..),
  CDeclaredPrefix(..),
  CSlot(..),
  EvCell,
  GraphCtx,
  ImplEnv,
  MethodTrackedInstantiation,
  ModuleCtx,
  ShadowDicts(..),
  TcEnv(..),
  ValueScheme,
  siteFor,
}
import types.tc_mono.{nthFunDomain, substMono}
import types.tc_diag_text.{ambiguousShadowHelp, shadowIfaceLabel}
import types.tc_state.{emptyShadowDicts}
import types.tc_env.{
  hasImportDefiner,
  lookupIdxById,
  lookupStandaloneValue,
  methodRowIface,
}
import types.publish.{Behind(..), Clash(..), TcDiag(..), frozenClash}
import types.tc_diag.{pushTypeErrorHelpFixAt, recordOncePerBinding}
import types.tc_scope.{
  ifaceSortKey,
  methodAdmittedHere,
  methodEntryHere,
  methodVisibleHere,
}
import types.tc_unify.{
  clampPrefix,
  predicateSlotArgs,
  predicateSlotCSlots,
  qualConstraintDecl,
  zipSlotVecs,
}
import types.tc_solve_givens.{lookupPredicateSlots}
import types.tc_solve.{admittedSelection}
import frontend.ast.{EvId(..), Loc(..), orElseLoc}
import types.repr.{IfaceRef(..), Mono(..), lookupAssocI, ppMono}
import support.util.{
  allList,
  anyList,
  filterList,
  isEmptyL,
  joinWith,
  listLen,
  reverseL,
}
import list

-- The cells minted for [ev].  A miss is a bug in this file (every `EMethodAt` is
-- minted through `mintMethodCell`), so it panics rather than answering unrouted.
export
methodCellOf : GraphCtx -> EvId -> EvCell
methodCellOf gctx ev = match methodCellLookup gctx ev
  Ok c => c
  Err message => panic message

-- `methodCellOf`'s answer, or the reason it has none.
export
methodCellLookup : GraphCtx -> EvId -> Result String EvCell
methodCellLookup gctx (EvId m n) =
  let g = gctx.graphRun
  let i = n - g.evBase
  let arr = g.evCells.value
  if i < 0 then
    Err "method cell \{m}#\{intToString n} is from an earlier graph"
  else if i >= arrayLength arr then
    Err "method cell \{m}#\{intToString n} was never minted"
  else match arrayGetUnsafe i arr
    Some c => Ok c
    None => Err "method cell \{m}#\{intToString n} was never minted"

-- A declared context at one occurrence.  Its vectors take the occurrence's rows
-- and authorities here; the slot projection below applies the type substitution
-- after superclass expansion.  The three share one instantiation
-- (EFFECTS-SEMANTICS §6.9), so every reader of a callee's context goes through
-- this: a vector left at the scheme's own row is a goal no use can solve.
export
declaredRowsAt : GraphCtx ->
  MethodTrackedInstantiation ->
  CDeclared ->
  CDeclared
declaredRowsAt gctx inst dc =
  let esub = inst.mtiSubstitution.misEffectSubst
  let asub = inst.mtiSubstitution.misAuthSubst
  if isEmptyL esub && isEmptyL asub then
    dc
  else
    CDeclared {
      cdSlots = dc.cdSlots,
      cdPrefix = dc.cdPrefix,
      cdArgs = map (map (substMono gctx [] esub asub)) dc.cdArgs,
    }

export
declaredEffectsAt : GraphCtx ->
  MethodTrackedInstantiation ->
  Option CDeclared ->
  Option CDeclared
declaredEffectsAt gctx inst declared = map (declaredRowsAt gctx inst) declared

-- The ONE resolution for a constrained callee: its declared dict slots AND how many of
-- them its own `=>` context declared (the rest being super slots the super expansion
-- appends downstream), keyed once through `qualConstraintKey`.  There is no slots-only
-- projection: `cdSlots` is keyed by the whole predicate (vector included), and a reader
-- taking only the bare slots expands against a constant `[]` and collapses two slots
-- into one (FIX-shadow-arity-skew).  Take `declaredConstraintFor` and project BOTH
-- halves off the one entry decision, or you re-open this bug by construction.  Two
-- readers re-deriving which entry a name resolves to is the drift `qualConstraintKey`
-- was factored out to remove.
--
-- The prefix is CLAMPED against the slots actually returned (`clampPrefix`).
-- Pairing truncates to the shorter of (ids, ifaces), a mismatch this seam can
-- manufacture by construction (see `CSlot`), and an unclamped `index < k` past the end
-- of a truncated list marks APPENDED slots declared — the unsafe direction.  UNWITNESSED
-- (instrumented over a full compiler build and a two-module probe; it never fired), so
-- the clamp is defensive, not measured — it is one token and it fails closed.
--
-- The qual arm is `qualConstraintDecl`, shared with `qualConstraintFor` and
-- `declaredCrossModuleObls`.  A qual KEY hit whose ids payload MISSES, and no qual key at
-- all with the name still an import, are one case, the `hasImportDefiner` test below: a
-- `qualConstraintKey` hit IS a `currentImportDefinersRef` hit (same ref, same lookup), and
-- both yield the empty `CDeclared`.
export
declaredConstraintFor : ModuleCtx -> String -> CDeclared
declaredConstraintFor mctx name = match qualConstraintDecl mctx name
  Some d => d
  -- #739: source-exact fallback.  An EXPLICITLY-imported name (present in
  -- currentImportDefinersRef) whose (import-source, name) qual entry is ABSENT is
  -- genuinely UNCONSTRAINED in its source module — every module's constrained fns ARE
  -- attributed into crossModuleFunConstraintsQualRef when it is processed, so a MISS for a
  -- known import means "no constraint", not "look elsewhere".  Do NOT fall back to the
  -- bare-name funConstraintsRef here: on the emit path that table is JOINTLY seeded across
  -- every module (aliasConstraintEntries), so a DIFFERENT module's same-named CONSTRAINED
  -- fn (`p.f : Display a => …`) would be misattributed to this unconstrained callee
  -- (`q.f`), and per-module tyvarCounter reset makes its constraint id collide with a fresh
  -- instantiation var → the call site records a phantom `Display Z` obligation and
  -- run/build OVER-REJECT a valid program (#739).  Mirrors the check-path
  -- declaredCrossModuleObls source-exact discipline (#673/#738).  Only names absent
  -- from currentImportDefinersRef (local, check-path, unconstrained prelude) still
  -- take the bare-name path (byte-identical when there is no collision).
  None =>
    if hasImportDefiner mctx name then
      CDeclared { cdSlots = [], cdPrefix = CDPLen 0, cdArgs = [] }
    else
      localDeclaredConstraintFor mctx name

-- the LOCAL / wildcard / re-export / check-path arm of `declaredConstraintFor`, named so
-- that a reader who has ALREADY established the binding is this module's own can take it
-- directly instead of re-entering the import-keyed dispatch above.
--
-- The vector table is `funPredicateSlotsRef`, projected by `predicateSlotArgs`.  Both halves come off ONE `stored`
-- resolution, which is the invariant `declaredConstraintFor`'s own header states.
localDeclaredConstraintFor : ModuleCtx -> String -> CDeclared
localDeclaredConstraintFor mctx name =
  let stored =
    optionOr
      []
      (lookupPredicateSlots name mctx.mcCells.funPredicateSlotsIdxRef.value)
  let slots = predicateSlotCSlots stored
  CDeclared {
    cdSlots = slots,
    cdPrefix = clampPrefix slots (funConstraintDeclaredFor mctx.mcCells name),
    cdArgs = predicateSlotArgs stored,
  }

-- Slot-parallel to `callSlotMonos`, and it must stay that way: both walk the same slot
-- list and drop a slot by the one rule `callSlotMono` states, so slot i of the result describes
-- slot i of [monos].
-- S-dict-arity-contract: each slot now arrives PAIRED with its own vector — the stored
-- signature vector of the declared slot.  A slot whose vector is empty — an
-- inferred/promoted fn — still yields the singleton `[m]`, the scalar
-- goal `routesOfMonosTop` already used.  A CROSS-module callee is no longer in that
-- LIST: S-xmod-vector-supply (#1868/#1867) gave it a real vector — see the `cdArgs`
-- arms of `declaredConstraintFor` (`grep -n 'cdArgs = predicateSlotArgs'`).
export
callArgVecsV : GraphCtx ->
  List (CSlot, List Mono) ->
  List (Int, Mono) ->
  List (List Mono)
callArgVecsV gctx slots0 subst = go slots0
  where
    go [] = []
    go ((s, v) :: rest) = match callSlotMono subst (s, v)
      Some m => substArgVec gctx subst m v :: go rest
      None => go rest

-- STRUCTURAL, not top-level-only.  The stored vector is in the SIGNATURE's
-- instantiation vars; the call's [subst] maps the scheme's quantified ids to THIS
-- call's monos.  A vector argument like `List b` therefore has to have its INTERIOR
-- tyvar rewritten too, which is what `substMono` does and a top-level id lookup does
-- not: leave `List b` as a stale signature var and `matchTyMonos` fails against every
-- `impl Ix Int (List Char)`-shaped head, the candidate set comes back EMPTY, and the
-- route silently degrades to the bare head tag — i.e. first-declared-wins, the very bug
-- this closes, at a different shape.  F-3c cannot catch that class either:
-- `pickMostSpecificEntry []` returns None, not the ambiguity arm.  Regression:
-- test/dict_fixtures/s3-nary-sig-constraint-structured-arg.mdk, graded on its
-- value by diff_compiler_dict_semantics_test.mdk and on its order-freedom by
-- diff_compiler_dict_semantics_permute.sh (no _swapped file needed).
substArgVec : GraphCtx -> List (Int, Mono) -> Mono -> List Mono -> List Mono
substArgVec _gctx _ m [] = [m]
substArgVec gctx subst _ v = map (substMono gctx subst [] []) v

export
callSlotMonos : List (CSlot, List Mono) -> List (Int, Mono) -> List Mono
callSlotMonos slots subst = filterMap (callSlotMono subst) slots

-- The lead type of a slot at a call: what the call instantiates its variable to, or, for
-- a predicate over no type variable (`csId` 0), its first argument.  None for a slot
-- whose variable the call does not instantiate.
callSlotMono : List (Int, Mono) -> (CSlot, List Mono) -> Option Mono
callSlotMono _ (CSlot { csId = 0, ... }, args) = List.head args
callSlotMono subst (slot, _) = lookupAssocI slot.csId subst

export
checkAdmittedOccObls : ModuleCtx -> Unit -> Unit
checkAdmittedOccObls mctx _ =
  let env = mctx.mcCells.bodyImplEnvRef.value
  each
    (o => checkAdmittedOccObl mctx env o)
    (reverseL mctx.mcCells.admittedOccObls.value)

checkAdmittedOccObl : ModuleCtx -> ImplEnv -> (String, Mono, Option Loc) -> Unit
checkAdmittedOccObl mctx env (name, mono, loc) =
  let ifs = methodAdmittedHere mctx name
  match admittedSelection (siteFor mctx) env name mono
    Selects _ _ _ => ()
    Undecided => pushAmbiguousMethod mctx name ifs loc
    Unroutable sel => pushUnroutableAdmitted mctx name ifs sel loc
    SelectsNothing =>
      let at = admittedReceiverMono mctx name ifs mono
      let recv = option "this receiver" ppMono at
      let wanted = joinWith " or " (map (ir => ir.irName) ifs)
      recordOncePerBinding
        mctx
        (TcDiag
          TNoImpl
          1
          (orElseLoc loc mctx.mcLoc)
          "no impl of \{wanted} for \{recv}; write an impl of one of them for it"
          None
          None
          (TcClash (frozenClash (MissingImpl wanted (toList at)))))

-- The receiver named in the no-impl reject: the first admitted declaration's own
-- receiver argument.
admittedReceiverMono : ModuleCtx ->
  String ->
  List IfaceRef ->
  Mono ->
  Option Mono
admittedReceiverMono _mctx _ [] _ = None
admittedReceiverMono mctx name (ir :: _) mono = do
  k <- lookupIdxById ir name mctx.mcCells.methodDispatchIdxByIdRef.value
  nthFunDomain k mono

-- True iff [name]'s interface (in methodEntryHere) takes exactly ONE type
-- parameter -- the receiver-directed case the per-receiver IMPORTER rule (Fork 1) is
-- scoped to.  When two or more declarations are admitted it answers over the whole
-- set (every admitted interface takes one), never by the absence of a single winner:
-- `False` would skip the cardinality decision the admitted-set check makes.
--
-- It counts interface TYPE PARAMS, not method params (SHADOW-SEMANTICS.md S8, #54): a
-- two-PARAM method of a one-typaram interface (`comb : a -> a -> Int`, cell d7) passes.
singleTyparamIfaceMethod : ModuleCtx -> String -> Bool
singleTyparamIfaceMethod mctx name = match methodEntryHere mctx name
  Some (_, typarams, _, _) => listLen typarams == 1
  None => match methodAdmittedHere mctx name
    [] => False
    ifs =>
      allList
        (r => match r.mrEntry
          (_, typarams, _, _) => listLen typarams == 1)
        (filterList
          (r =>
            let key = ifaceSortKey (methodRowIface r)
            anyList (ir => ifaceSortKey ir == key) ifs)
          (methodVisibleHere mctx name))

-- The standalone value a bare name denotes in [env], for a name that is also the method of a
-- single-typaram interface; `None` for any other name.
export
standaloneValueBinding : TcEnv -> String -> Option ValueScheme
standaloneValueBinding env name
  | singleTyparamIfaceMethod env.teDyn.dcModule name =
    lookupStandaloneValue env name
  | otherwise = None

-- the standalone's dict ROUTE slots for this call: its declared constraint ids mapped
-- through the call's instantiation subst.  They are the slots as the declaration's
-- registration made them, which `dictArityOf` sizes the definition's leading dict params
-- from, so call and definition agree slot for slot.  [args] comes from the same
-- `declaredConstraintFor` entry as [slots].  Empty on the plain `check` path
-- (funConstraintsRef is empty there) — check stamps no routes, so that is correct;
-- recordStandaloneSigObligations is what gives `check` its reject direction.
export
shadowStandaloneDictSlots : GraphCtx ->
  List CSlot ->
  List (List Mono) ->
  List (Int, Mono) ->
  ShadowDicts
shadowStandaloneDictSlots gctx slots args subst =
  if isEmptyL slots then
    emptyShadowDicts
  else
    let expandedV = zipSlotVecs slots args
    let expanded = map fst expandedV
    -- the ROUTE half stays a SPELLING, exactly as `inferDictAtFound`'s `pushDictApp`
    -- does — route words, not identities (see `dispHeadTab`).
    -- [sdArgVecs] is `callArgVecsV` over the SAME expansion against the SAME subst, so it
    -- is slot-parallel to [sdMonos] by construction (that function's own header states
    -- the invariant and the shared drop rule that preserves it).
    ShadowDicts {
      sdMonos = callSlotMonos expandedV subst,
      sdIfaces = map (sl => sl.csIface) expanded,
      sdArgVecs = callArgVecsV gctx expandedV subst,
    }

-- The admitted declarations are the only candidates, and the occurrence decides none of
-- them (`admittedSelection`).  The interface list is sorted, so the message does not
-- encode import order.
pushAmbiguousMethod : ModuleCtx -> String -> List IfaceRef -> Option Loc -> Unit
pushAmbiguousMethod mctx name ifs loc =
  pushTypeErrorHelpFixAt
    mctx
    TAmbiguousMethod
    loc
    "`\{name}` is ambiguous here: \{joinWith " and " (map shadowIfaceLabel ifs)} each declare a method `\{name}`, and this use does not decide which one it means; bring only one of those interfaces into scope"
    ambiguousShadowHelp
    None

-- The admitted set's one selecting declaration [sel] has method-level constraints,
-- which an admitted-set occurrence records no dictionaries for (`routableSelection`).
-- Same code and help as `pushAmbiguousMethod`: the ambiguity of the spelling is
-- what withholds those dictionaries.
pushUnroutableAdmitted : ModuleCtx ->
  String ->
  List IfaceRef ->
  IfaceRef ->
  Option Loc ->
  Unit
pushUnroutableAdmitted mctx name ifs sel loc =
  pushTypeErrorHelpFixAt
    mctx
    TAmbiguousMethod
    loc
    "`\{name}` names a method of more than one interface here (\{joinWith " and " (map shadowIfaceLabel ifs)}); the one this use selects, `\{sel.irName}.\{name}`, has method-level constraints, and a use of a name that more than one interface declares cannot supply their dictionaries; bring only one of those interfaces into scope"
    ambiguousShadowHelp
    None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "funConstraintDeclaredFor" false) (mem "AdmittedAnswer" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "EvCell" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "MethodTrackedInstantiation" false) (mem "ModuleCtx" false) (mem "ShadowDicts" true) (mem "TcEnv" true) (mem "ValueScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "nthFunDomain" false) (mem "substMono" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousShadowHelp" false) (mem "shadowIfaceLabel" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyShadowDicts" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "hasImportDefiner" false) (mem "lookupIdxById" false) (mem "lookupStandaloneValue" false) (mem "methodRowIface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "recordOncePerBinding" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "ifaceSortKey" false) (mem "methodAdmittedHere" false) (mem "methodEntryHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "clampPrefix" false) (mem "predicateSlotArgs" false) (mem "predicateSlotCSlots" false) (mem "qualConstraintDecl" false) (mem "zipSlotVecs" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "lookupPredicateSlots" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "admittedSelection" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true) (mem "Loc" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "lookupAssocI" false) (mem "ppMono" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseName ("list")))
(DUse false (UseAlias ("list") "List"))
(DTypeSig true "methodCellOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyCon "EvCell"))))
(DFunDef false "methodCellOf" ((PVar "gctx") (PVar "ev")) (EMatch (EApp (EApp (EVar "methodCellLookup") (EVar "gctx")) (EVar "ev")) (arm (PCon "Ok" (PVar "c")) () (EVar "c")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))))
(DTypeSig true "methodCellLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EvCell")))))
(DFunDef false "methodCellLookup" ((PVar "gctx") (PCon "EvId" (PVar "m") (PVar "n"))) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoLet false false (PVar "i") (EBinOp "-" (EVar "n") (EFieldAccess (EVar "g") "evBase"))) (DoLet false false (PVar "arr") (EFieldAccess (EFieldAccess (EVar "g") "evCells") "value")) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " is from an earlier graph")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " was never minted")))) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (EVar "c"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " was never minted")))))))))))
(DTypeSig true "declaredRowsAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodTrackedInstantiation") (TyFun (TyCon "CDeclared") (TyCon "CDeclared")))))
(DFunDef false "declaredRowsAt" ((PVar "gctx") (PVar "inst") (PVar "dc")) (EBlock (DoLet false false (PVar "esub") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst")) (DoLet false false (PVar "asub") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "esub")) (EApp (EVar "isEmptyL") (EVar "asub"))) (EVar "dc") (ERecordCreate "CDeclared" ((fa "cdSlots" (EFieldAccess (EVar "dc") "cdSlots")) (fa "cdPrefix" (EFieldAccess (EVar "dc") "cdPrefix")) (fa "cdArgs" (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EListLit)) (EVar "esub")) (EVar "asub")))) (EFieldAccess (EVar "dc") "cdArgs")))))))))
(DTypeSig true "declaredEffectsAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodTrackedInstantiation") (TyFun (TyApp (TyCon "Option") (TyCon "CDeclared")) (TyApp (TyCon "Option") (TyCon "CDeclared"))))))
(DFunDef false "declaredEffectsAt" ((PVar "gctx") (PVar "inst") (PVar "declared")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "declaredRowsAt") (EVar "gctx")) (EVar "inst"))) (EVar "declared")))
(DTypeSig true "declaredConstraintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "CDeclared"))))
(DFunDef false "declaredConstraintFor" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PVar "d")) () (EVar "d")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "hasImportDefiner") (EVar "mctx")) (EVar "name")) (ERecordCreate "CDeclared" ((fa "cdSlots" (EListLit)) (fa "cdPrefix" (EApp (EVar "CDPLen") (ELit (LInt 0)))) (fa "cdArgs" (EListLit)))) (EApp (EApp (EVar "localDeclaredConstraintFor") (EVar "mctx")) (EVar "name"))))))
(DTypeSig false "localDeclaredConstraintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "CDeclared"))))
(DFunDef false "localDeclaredConstraintFor" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "stored") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EVar "funConstraintDeclaredFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "name")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "callArgVecsV" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "callArgVecsV" ((PVar "gctx") (PVar "slots0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "s") (PVar "v")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "callSlotMono") (EVar "subst")) (ETuple (EVar "s") (EVar "v"))) (arm (PCon "Some" (PVar "m")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "substArgVec") (EVar "gctx")) (EVar "subst")) (EVar "m")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "slots0"))))
(DTypeSig false "substArgVec" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substArgVec" ((PVar "_gctx") PWild (PVar "m") (PList)) (EListLit (EVar "m")))
(DFunDef false "substArgVec" ((PVar "gctx") (PVar "subst") PWild (PVar "v")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EListLit)) (EListLit))) (EVar "v")))
(DTypeSig true "callSlotMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "callSlotMonos" ((PVar "slots") (PVar "subst")) (EApp (EApp (EVar "filterMap") (EApp (EVar "callSlotMono") (EVar "subst"))) (EVar "slots")))
(DTypeSig false "callSlotMono" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "callSlotMono" (PWild (PTuple (PRec "CSlot" ((rf "csId" (PLit (LInt 0)))) true) (PVar "args"))) (EApp (EVar "List.head") (EVar "args")))
(DFunDef false "callSlotMono" ((PVar "subst") (PTuple (PVar "slot") PWild)) (EApp (EApp (EVar "lookupAssocI") (EFieldAccess (EVar "slot") "csId")) (EVar "subst")))
(DTypeSig true "checkAdmittedOccObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "checkAdmittedOccObls" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkAdmittedOccObl") (EVar "mctx")) (EVar "env")) (EVar "o")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "admittedOccObls") "value"))))))
(DTypeSig false "checkAdmittedOccObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))
(DFunDef false "checkAdmittedOccObl" ((PVar "mctx") (PVar "env") (PTuple (PVar "name") (PVar "mono") (PVar "loc"))) (EBlock (DoLet false false (PVar "ifs") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "admittedSelection") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "env")) (EVar "name")) (EVar "mono")) (arm (PCon "Selects" PWild PWild PWild) () (ELit LUnit)) (arm (PCon "Undecided") () (EApp (EApp (EApp (EApp (EVar "pushAmbiguousMethod") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "loc"))) (arm (PCon "Unroutable" (PVar "sel")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushUnroutableAdmitted") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "sel")) (EVar "loc"))) (arm (PCon "SelectsNothing") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EApp (EApp (EVar "admittedReceiverMono") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "mono"))) (DoLet false false (PVar "recv") (EApp (EApp (EApp (EVar "option") (ELit (LString "this receiver"))) (EVar "ppMono")) (EVar "at"))) (DoLet false false (PVar "wanted") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EApp (EApp (EVar "map") (ELam ((PVar "ir")) (EFieldAccess (EVar "ir") "irName"))) (EVar "ifs")))) (DoExpr (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "recv"))) (ELit (LString "; write an impl of one of them for it")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EVar "wanted")) (EApp (EVar "toList") (EVar "at"))))))))))))))
(DTypeSig false "admittedReceiverMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "admittedReceiverMono" ((PVar "_mctx") PWild (PList) PWild) (EVar "None"))
(DFunDef false "admittedReceiverMono" ((PVar "mctx") (PVar "name") (PCons (PVar "ir") PWild) (PVar "mono")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "lookupIdxById") (EVar "ir")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef") "value"))) (ELam ((PVar "k")) (EApp (EApp (EVar "nthFunDomain") (EVar "k")) (EVar "mono")))))
(DTypeSig false "singleTyparamIfaceMethod" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "singleTyparamIfaceMethod" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PTuple PWild (PVar "typarams") PWild PWild)) () (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1)))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name")) (arm (PList) () (EVar "False")) (arm (PVar "ifs") () (EApp (EApp (EVar "allList") (ELam ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "mrEntry") (arm (PTuple PWild (PVar "typarams") PWild PWild) () (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ifaceSortKey") (EApp (EVar "methodRowIface") (EVar "r")))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "ir")) (EBinOp "==" (EApp (EVar "ifaceSortKey") (EVar "ir")) (EVar "key")))) (EVar "ifs")))))) (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "name")))))))))
(DTypeSig true "standaloneValueBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "standaloneValueBinding" ((PVar "env") (PVar "name")) (EIf (EApp (EApp (EVar "singleTyparamIfaceMethod") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EApp (EApp (EVar "lookupStandaloneValue") (EVar "env")) (EVar "name")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "shadowStandaloneDictSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "ShadowDicts"))))))
(DFunDef false "shadowStandaloneDictSlots" ((PVar "gctx") (PVar "slots") (PVar "args") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (EVar "emptyShadowDicts") (EBlock (DoLet false false (PVar "expandedV") (EApp (EApp (EVar "zipSlotVecs") (EVar "slots")) (EVar "args"))) (DoLet false false (PVar "expanded") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "expandedV"))) (DoExpr (ERecordCreate "ShadowDicts" ((fa "sdMonos" (EApp (EApp (EVar "callSlotMonos") (EVar "expandedV")) (EVar "subst"))) (fa "sdIfaces" (EApp (EApp (EVar "map") (ELam ((PVar "sl")) (EFieldAccess (EVar "sl") "csIface"))) (EVar "expanded"))) (fa "sdArgVecs" (EApp (EApp (EApp (EVar "callArgVecsV") (EVar "gctx")) (EVar "expandedV")) (EVar "subst")))))))))
(DTypeSig false "pushAmbiguousMethod" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "pushAmbiguousMethod" ((PVar "mctx") (PVar "name") (PVar "ifs") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousMethod")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is ambiguous here: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (EVar "shadowIfaceLabel")) (EVar "ifs"))))) (ELit (LString " each declare a method `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, and this use does not decide which one it means; bring only one of those interfaces into scope")))) (EVar "ambiguousShadowHelp")) (EVar "None")))
(DTypeSig false "pushUnroutableAdmitted" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "pushUnroutableAdmitted" ((PVar "mctx") (PVar "name") (PVar "ifs") (PVar "sel") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousMethod")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` names a method of more than one interface here ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (EVar "shadowIfaceLabel")) (EVar "ifs"))))) (ELit (LString "); the one this use selects, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sel") "irName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, has method-level constraints, and a use of a name that more than one interface declares cannot supply their dictionaries; bring only one of those interfaces into scope")))) (EVar "ambiguousShadowHelp")) (EVar "None")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "funConstraintDeclaredFor" false) (mem "AdmittedAnswer" true) (mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "EvCell" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "MethodTrackedInstantiation" false) (mem "ModuleCtx" false) (mem "ShadowDicts" true) (mem "TcEnv" true) (mem "ValueScheme" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "nthFunDomain" false) (mem "substMono" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambiguousShadowHelp" false) (mem "shadowIfaceLabel" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyShadowDicts" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "hasImportDefiner" false) (mem "lookupIdxById" false) (mem "lookupStandaloneValue" false) (mem "methodRowIface" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true) (mem "Clash" true) (mem "TcDiag" true) (mem "frozenClash" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "recordOncePerBinding" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "ifaceSortKey" false) (mem "methodAdmittedHere" false) (mem "methodEntryHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "clampPrefix" false) (mem "predicateSlotArgs" false) (mem "predicateSlotCSlots" false) (mem "qualConstraintDecl" false) (mem "zipSlotVecs" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "lookupPredicateSlots" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "admittedSelection" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true) (mem "Loc" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "lookupAssocI" false) (mem "ppMono" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinWith" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseName ("list")))
(DUse false (UseAlias ("list") "List"))
(DTypeSig true "methodCellOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyCon "EvCell"))))
(DFunDef false "methodCellOf" ((PVar "gctx") (PVar "ev")) (EMatch (EApp (EApp (EVar "methodCellLookup") (EVar "gctx")) (EVar "ev")) (arm (PCon "Ok" (PVar "c")) () (EVar "c")) (arm (PCon "Err" (PVar "message")) () (EApp (EVar "panic") (EVar "message")))))
(DTypeSig true "methodCellLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "EvCell")))))
(DFunDef false "methodCellLookup" ((PVar "gctx") (PCon "EvId" (PVar "m") (PVar "n"))) (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "gctx") "graphRun")) (DoLet false false (PVar "i") (EBinOp "-" (EVar "n") (EFieldAccess (EVar "g") "evBase"))) (DoLet false false (PVar "arr") (EFieldAccess (EFieldAccess (EVar "g") "evCells") "value")) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " is from an earlier graph")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " was never minted")))) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (EVar "c"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method cell ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " was never minted")))))))))))
(DTypeSig true "declaredRowsAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodTrackedInstantiation") (TyFun (TyCon "CDeclared") (TyCon "CDeclared")))))
(DFunDef false "declaredRowsAt" ((PVar "gctx") (PVar "inst") (PVar "dc")) (EBlock (DoLet false false (PVar "esub") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst")) (DoLet false false (PVar "asub") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst")) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "esub")) (EApp (EVar "isEmptyL") (EVar "asub"))) (EVar "dc") (ERecordCreate "CDeclared" ((fa "cdSlots" (EFieldAccess (EVar "dc") "cdSlots")) (fa "cdPrefix" (EFieldAccess (EVar "dc") "cdPrefix")) (fa "cdArgs" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EListLit)) (EVar "esub")) (EVar "asub")))) (EFieldAccess (EVar "dc") "cdArgs")))))))))
(DTypeSig true "declaredEffectsAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MethodTrackedInstantiation") (TyFun (TyApp (TyCon "Option") (TyCon "CDeclared")) (TyApp (TyCon "Option") (TyCon "CDeclared"))))))
(DFunDef false "declaredEffectsAt" ((PVar "gctx") (PVar "inst") (PVar "declared")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "declaredRowsAt") (EVar "gctx")) (EVar "inst"))) (EVar "declared")))
(DTypeSig true "declaredConstraintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "CDeclared"))))
(DFunDef false "declaredConstraintFor" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PVar "d")) () (EVar "d")) (arm (PCon "None") () (EIf (EApp (EApp (EVar "hasImportDefiner") (EVar "mctx")) (EVar "name")) (ERecordCreate "CDeclared" ((fa "cdSlots" (EListLit)) (fa "cdPrefix" (EApp (EVar "CDPLen") (ELit (LInt 0)))) (fa "cdArgs" (EListLit)))) (EApp (EApp (EVar "localDeclaredConstraintFor") (EVar "mctx")) (EVar "name"))))))
(DTypeSig false "localDeclaredConstraintFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "CDeclared"))))
(DFunDef false "localDeclaredConstraintFor" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "stored") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value")))) (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EVar "funConstraintDeclaredFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "name")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "callArgVecsV" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "callArgVecsV" ((PVar "gctx") (PVar "slots0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "s") (PVar "v")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "callSlotMono") (EVar "subst")) (ETuple (EVar "s") (EVar "v"))) (arm (PCon "Some" (PVar "m")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "substArgVec") (EVar "gctx")) (EVar "subst")) (EVar "m")) (EVar "v")) (EApp (EVar "go") (EVar "rest")))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "slots0"))))
(DTypeSig false "substArgVec" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substArgVec" ((PVar "_gctx") PWild (PVar "m") (PList)) (EListLit (EVar "m")))
(DFunDef false "substArgVec" ((PVar "gctx") (PVar "subst") PWild (PVar "v")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "substMono") (EVar "gctx")) (EVar "subst")) (EListLit)) (EListLit))) (EVar "v")))
(DTypeSig true "callSlotMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "callSlotMonos" ((PVar "slots") (PVar "subst")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "callSlotMono") (EVar "subst"))) (EVar "slots")))
(DTypeSig false "callSlotMono" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyFun (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "callSlotMono" (PWild (PTuple (PRec "CSlot" ((rf "csId" (PLit (LInt 0)))) true) (PVar "args"))) (EApp (EVar "List.head") (EVar "args")))
(DFunDef false "callSlotMono" ((PVar "subst") (PTuple (PVar "slot") PWild)) (EApp (EApp (EVar "lookupAssocI") (EFieldAccess (EVar "slot") "csId")) (EVar "subst")))
(DTypeSig true "checkAdmittedOccObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "checkAdmittedOccObls" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EVar "checkAdmittedOccObl") (EVar "mctx")) (EVar "env")) (EVar "o")))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "admittedOccObls") "value"))))))
(DTypeSig false "checkAdmittedOccObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyTuple (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Unit")))))
(DFunDef false "checkAdmittedOccObl" ((PVar "mctx") (PVar "env") (PTuple (PVar "name") (PVar "mono") (PVar "loc"))) (EBlock (DoLet false false (PVar "ifs") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "admittedSelection") (EApp (EVar "siteFor") (EVar "mctx"))) (EVar "env")) (EVar "name")) (EVar "mono")) (arm (PCon "Selects" PWild PWild PWild) () (ELit LUnit)) (arm (PCon "Undecided") () (EApp (EApp (EApp (EApp (EVar "pushAmbiguousMethod") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "loc"))) (arm (PCon "Unroutable" (PVar "sel")) () (EApp (EApp (EApp (EApp (EApp (EVar "pushUnroutableAdmitted") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "sel")) (EVar "loc"))) (arm (PCon "SelectsNothing") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EApp (EApp (EVar "admittedReceiverMono") (EVar "mctx")) (EVar "name")) (EVar "ifs")) (EVar "mono"))) (DoLet false false (PVar "recv") (EApp (EApp (EApp (EVar "option") (ELit (LString "this receiver"))) (EVar "ppMono")) (EVar "at"))) (DoLet false false (PVar "wanted") (EApp (EApp (EVar "joinWith") (ELit (LString " or "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "ir")) (EFieldAccess (EVar "ir") "irName"))) (EVar "ifs")))) (DoExpr (EApp (EApp (EVar "recordOncePerBinding") (EVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "TNoImpl")) (ELit (LInt 1))) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "recv"))) (ELit (LString "; write an impl of one of them for it")))) (EVar "None")) (EVar "None")) (EApp (EVar "TcClash") (EApp (EVar "frozenClash") (EApp (EApp (EVar "MissingImpl") (EVar "wanted")) (EApp (EMethodRef "toList") (EVar "at"))))))))))))))
(DTypeSig false "admittedReceiverMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Mono")))))))
(DFunDef false "admittedReceiverMono" ((PVar "_mctx") PWild (PList) PWild) (EVar "None"))
(DFunDef false "admittedReceiverMono" ((PVar "mctx") (PVar "name") (PCons (PVar "ir") PWild) (PVar "mono")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "lookupIdxById") (EVar "ir")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef") "value"))) (ELam ((PVar "k")) (EApp (EApp (EVar "nthFunDomain") (EVar "k")) (EVar "mono")))))
(DTypeSig false "singleTyparamIfaceMethod" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "singleTyparamIfaceMethod" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PTuple PWild (PVar "typarams") PWild PWild)) () (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1)))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name")) (arm (PList) () (EVar "False")) (arm (PVar "ifs") () (EApp (EApp (EVar "allList") (ELam ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "mrEntry") (arm (PTuple PWild (PVar "typarams") PWild PWild) () (EBinOp "==" (EApp (EVar "listLen") (EVar "typarams")) (ELit (LInt 1))))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "ifaceSortKey") (EApp (EVar "methodRowIface") (EVar "r")))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "ir")) (EBinOp "==" (EApp (EVar "ifaceSortKey") (EVar "ir")) (EVar "key")))) (EVar "ifs")))))) (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "name")))))))))
(DTypeSig true "standaloneValueBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "standaloneValueBinding" ((PVar "env") (PVar "name")) (EIf (EApp (EApp (EVar "singleTyparamIfaceMethod") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EApp (EApp (EVar "lookupStandaloneValue") (EVar "env")) (EVar "name")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "shadowStandaloneDictSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyCon "ShadowDicts"))))))
(DFunDef false "shadowStandaloneDictSlots" ((PVar "gctx") (PVar "slots") (PVar "args") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EVar "slots")) (EVar "emptyShadowDicts") (EBlock (DoLet false false (PVar "expandedV") (EApp (EApp (EVar "zipSlotVecs") (EVar "slots")) (EVar "args"))) (DoLet false false (PVar "expanded") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "expandedV"))) (DoExpr (ERecordCreate "ShadowDicts" ((fa "sdMonos" (EApp (EApp (EVar "callSlotMonos") (EVar "expandedV")) (EVar "subst"))) (fa "sdIfaces" (EApp (EApp (EMethodRef "map") (ELam ((PVar "sl")) (EFieldAccess (EVar "sl") "csIface"))) (EVar "expanded"))) (fa "sdArgVecs" (EApp (EApp (EApp (EVar "callArgVecsV") (EVar "gctx")) (EVar "expandedV")) (EVar "subst")))))))))
(DTypeSig false "pushAmbiguousMethod" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "pushAmbiguousMethod" ((PVar "mctx") (PVar "name") (PVar "ifs") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousMethod")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` is ambiguous here: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (EVar "shadowIfaceLabel")) (EVar "ifs"))))) (ELit (LString " each declare a method `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, and this use does not decide which one it means; bring only one of those interfaces into scope")))) (EVar "ambiguousShadowHelp")) (EVar "None")))
(DTypeSig false "pushUnroutableAdmitted" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "pushUnroutableAdmitted" ((PVar "mctx") (PVar "name") (PVar "ifs") (PVar "sel") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousMethod")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` names a method of more than one interface here ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (EVar "shadowIfaceLabel")) (EVar "ifs"))))) (ELit (LString "); the one this use selects, `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "sel") "irName"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`, has method-level constraints, and a use of a name that more than one interface declares cannot supply their dictionaries; bring only one of those interfaces into scope")))) (EVar "ambiguousShadowHelp")) (EVar "None")))
