# META
source_lines=641
stages=DESUGAR,MARK
# SOURCE
-- tc_scheme: type schemes at both ends: the quantification of a type at a binding boundary
-- (`generalizeBindingDeclared`, `quantifiesNothing`) and the instantiation of a scheme at a use
-- (`instantiate`, `instantiateMethodTracked`, `instantiateValueTracked`), with the context the
-- use owes: the recorded constraints of an imported callee (`qualConstraintDecl`,
-- `declaredCrossModuleObls`) and the obligations an instance of them poses
-- (`recordSchemeCallObligations`).
--
-- Spec: HM-CORE section 3, section 4 (owed, #2555); EFFECTS section 5 (a use's forcing row and
-- authorities); DICT section 4 (the goals a use poses).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.

import types.tc_goals.{
  MethodInstantiationSubst(..), MethodTrackedInstantiation(..), Predicate(..),
  Provenance(..)
}
import types.tc_types.{DynCtx, GraphCtx, ModuleCtx}
import types.tc_slots.{
  CDeclared(..), CDeclaredPrefix(..), CSlot(..), PredicateSlot,
  PredicateSlotArgs(..)
}
import types.tc_recording.{performEffect, recordObl}
import types.tc_mono.{
  authCellsIn, authRowCells, dedupI, effectRoots, qualifierAuthIds, substAuth,
  substMono, substMonos, substOblArgs, substRow, xmodOblArgId
}
import types.tc_unify_authority.{wantAuthorityFrom}
import types.tc_slot_tables.{QualTable, qualRowsAt}
import types.tc_vars.{
  closeVariables, freeEffvars, freeGenVars, freshAuthvar, freshAuthvarRanged,
  freshInferenceEffvar, freshVar, isPoisoned, refusedVar, rowFreeEffvars
}
import types.tc_deferred.{defaultDeferredPatLitsIn}
import list.{head, findMap}
import map as IdMap
import map.{Map}
import support.ordmap.{omHasKey, omLookup}
import support.util.{isEmptyL, listLen, minI, preludeModuleId}
import types.effect_authority.{
  Authority(..), Authvar, authTop, authVars, authvarBinder, authvarDomain,
  authvarId, authvarIsPattern, authvarLevel, linkAuthvar, withoutBound
}
import types.effect_domain.{Param(..)}
import types.effect_rows.{EffRow, Effvar, pureRow}
import types.repr.{AuthResidual(..), Mono(..), Scheme(..), VecObl(..)}

-- Quantify a mono for DISPLAY (the LSP hover fallback, `mapLocalSchemes`):
-- no defaulting, since the cells are shared with schemes already published
-- and a default written here would rewrite them after the fact.
export
generalize : ModuleCtx -> Mono -> Scheme
generalize mctx t = quantifyFree mctx [] pureRow t

-- [declared] are the authority cells a written signature binds, rigid through
-- the body and published as written, and those a goal of the binding's context
-- names (`suppliedByContext`); neither is defaulted.  [residual] are the
-- obligations the binding's scope kept over its own quantified authorities.
export
generalizeBindingDeclared : DynCtx ->
  Map Int Unit ->
  List AuthResidual ->
  EffRow ->
  Mono ->
  Scheme
generalizeBindingDeclared dyn declared residual force t =
  defaultDeferredPatLitsIn dyn dyn.dcModule.mcCells.currentLevel.value t
  defaultSourcelessAuthorities dyn.dcModule declared force t
  let scheme = quantifyFree dyn.dcModule residual force t
  closeVariables dyn.dcModule force t
  scheme

-- Whether generalizing [t] at the current level would quantify nothing: no type,
-- row or authority variable of it is the binding's own.
export
quantifiesNothing : ModuleCtx -> Mono -> Bool
quantifiesNothing mctx t =
  isEmptyL (freeGenVars mctx.mcCells.currentLevel.value t)
    && isEmptyL (freeEffvars mctx t)
    && isEmptyL (freeAuthvars mctx t)

quantifyFree : ModuleCtx -> List AuthResidual -> EffRow -> Mono -> Scheme
quantifyFree mctx residual force t =
  Forall
    (dedupI (freeGenVars mctx.mcCells.currentLevel.value t))
    (dedupI (freeEffvars mctx t ++ rowFreeEffvars mctx force))
    (dedupI (freeAuthvars mctx t ++ rowFreeAuthvars mctx force))
    residual
    force
    t

export
instantiate : ModuleCtx -> Scheme -> Mono
instantiate mctx (Forall ids evars avars residual _ t) =
  substMono
    mctx.mcGraph
    (freshSubst mctx ids)
    (freshEffSubst mctx evars)
    (freshAuthSubstFor mctx avars residual t pureRow)
    t

-- Like `freshAuthSubstFor`, returning the cells minted for the ids recorded
-- as existential; those are made rigid here.
export
freshAuthSubstOpening : ModuleCtx ->
  List Int ->
  Mono ->
  (List (Int, Authority), List (Ref Authvar))
freshAuthSubstOpening _mctx [] _ = ([], [])
freshAuthSubstOpening mctx ids body =
  freshAuthSubstOpeningIn mctx ids (authCellsIn body Map.empty)

-- The same, given the scheme's cells already collected (a record's binder
-- cells sit in its fields, not in its result).
export
freshAuthSubstOpeningIn : ModuleCtx ->
  List Int ->
  Map Int (Ref Authvar) ->
  (List (Int, Authority), List (Ref Authvar))
freshAuthSubstOpeningIn _mctx [] _ = ([], [])
freshAuthSubstOpeningIn mctx ids cells =
  let pairs =
    map
      (id =>
        let cell = freshInferenceAuthvar mctx id (IdMap.get id cells)
        (
          id,
          cell,
          IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value,
        ))
      ids
  let opened =
    flatMap ((_, cell, isOpen) => if isOpen then [cell] else []) pairs
  mctx.mcCells.rigidAuthvarsRef :=
    fold
      (m cell => IdMap.insert (authvarId cell) () m)
      mctx.mcCells.rigidAuthvarsRef.value
      opened
  mctx.mcCells.openedAuthvarsRef :=
    fold
      (m cell => IdMap.insert (authvarId cell) () m)
      mctx.mcCells.openedAuthvarsRef.value
      opened
  (map ((id, cell, _) => (id, AVar cell)) pairs, opened)

export
freshSubst : ModuleCtx -> List Int -> List (Int, Mono)
freshSubst _mctx [] = []
freshSubst mctx (id :: rest) =
  let v = if isPoisoned mctx id then refusedVar mctx else freshVar mctx ()
  (id, v) :: freshSubst mctx rest

export
freshEffSubst : ModuleCtx -> List Int -> List (Int, Ref Effvar)
freshEffSubst _mctx [] = []
freshEffSubst mctx (id :: rest) =
  let cell = freshInferenceEffvar mctx ()
  (id, cell) :: freshEffSubst mctx rest

-- A record's row parameters, freshened for one use.  Each is a slot of the
-- record's own type [result], so they are read off it.
export
freshRecordRows : ModuleCtx -> Mono -> List (Int, Ref Effvar)
freshRecordRows mctx result =
  freshEffSubst mctx (IdMap.keys (effectRoots result Map.empty))

-- A use freshens each quantified authority to a flexible variable of the
-- current scope.  The fresh cell copies the binder's domain and name from the
-- scheme's own cell, found by id in the scheme body, forcing row and relations.
freshAuthSubstFor : ModuleCtx ->
  List Int ->
  List AuthResidual ->
  Mono ->
  EffRow ->
  List (Int, Authority)
freshAuthSubstFor _mctx [] _ _ _ = []
freshAuthSubstFor mctx ids residual body force =
  let related =
    residual
      |> flatMap (r => authVars r.arLower ++ authVars r.arUpper)
      |> map (cell => (authvarId cell, cell))
      |> Map.fromList
  let cells = authCellsIn body (authRowCells force related)
  map
    (id => (id, AVar (freshInferenceAuthvar mctx id (IdMap.get id cells))))
    ids

-- An instantiation's authority choice belongs to the current scope, at the
-- current level, like an instantiated row tail.  The fresh cell keeps the
-- binder's range: a pattern-ranging binder instantiates to a pattern-ranging
-- variable, or an exact element could reach it.  A quantified id with no
-- cell in the scheme is dead (nothing it would substitute remains), except
-- one minted pattern-ranging (`patternAuthIdsRef`): losing its source would
-- lose its range, so that is an internal error rather than a default.  A
-- constructor's existential binder is the one pattern-ranging id that may
-- have no cell: its cells are the fields', so one no field mentions is
-- phantom, and as dead as an ordinary phantom binder.
export
freshInferenceAuthvar : ModuleCtx -> Int -> Option (Ref Authvar) -> Ref Authvar
freshInferenceAuthvar mctx _ (Some source) =
  freshAuthvarRanged
    mctx
    (authvarDomain source)
    (authvarIsPattern source)
    (map withoutBound (authvarBinder source))
freshInferenceAuthvar mctx id None =
  if IdMap.has id mctx.mcGraph.graphRun.patternAuthIdsRef.value
    && not (IdMap.has id mctx.mcGraph.graphRun.ctorExistentialsRef.value) then
    panic
      "internal error: the pattern-ranging authority variable #\{intToString id} has no cell in the scheme that quantifies it, so its range would be lost at instantiation"
  else
    freshAuthvar mctx PUnit None

-- free generalizable authority variables: deeper than the current scope
freeAuthvars : ModuleCtx -> Mono -> List Int
freeAuthvars mctx t =
  generalizableAuthvars mctx (IdMap.values (authCellsIn t Map.empty))

rowFreeAuthvars : ModuleCtx -> EffRow -> List Int
rowFreeAuthvars mctx row =
  generalizableAuthvars mctx (IdMap.values (authRowCells row Map.empty))

generalizableAuthvars : ModuleCtx -> List (Ref Authvar) -> List Int
generalizableAuthvars mctx cells =
  flatMap
    (cell =>
      if authvarLevel cell > mctx.mcCells.currentLevel.value then
        [authvarId cell]
      else
        [])
    cells

-- An authority variable is quantified only where the published type gives a
-- caller a way to supply it: a qualified argument slot, or a goal the scheme
-- carries, whose instance supplies it ([declared]).  A variable that
-- occurs only in rows has no source, so publication takes the domain's top
-- for it rather than claiming an authority nothing determines.
defaultSourcelessAuthorities : ModuleCtx ->
  Map Int Unit ->
  EffRow ->
  Mono ->
  Unit
defaultSourcelessAuthorities mctx declared force t =
  let sources = qualifierAuthIds t declared
  let candidates = IdMap.values (authCellsIn t (authRowCells force Map.empty))
  fold
    (_ cell =>
      if authvarLevel cell > mctx.mcCells.currentLevel.value
        && not (IdMap.has (authvarId cell) sources) then
        linkAuthvar cell (authTop (authvarDomain cell)))
    ()
    candidates

-- Two projections of the slots a signature records: each slot's interface with its lead
-- bound id (0 when it binds none), and the argument vectors up to the first unknown one.
export
predicateSlotCSlots : List PredicateSlot -> List CSlot
predicateSlotCSlots slots = map predicateSlotCSlot slots

predicateSlotCSlot : PredicateSlot -> CSlot
predicateSlotCSlot slot = CSlot {
  csIface = slot.psIface,
  csId = match slot.psBoundIds
    id :: _ => id
    [] => 0,
}

export
predicateSlotArgs : List PredicateSlot -> List (List Mono)
predicateSlotArgs [] = []
predicateSlotArgs (slot :: rest) = match slot.psArgs
  PSArgsUnknown => []
  PSArgsKnown args => args :: predicateSlotArgs rest

-- THE qual-entry resolution: a cross-module constrained callee's whole recorded
-- constraint fact — slots, declared prefix, and argument vectors — from ONE
-- `(definer module, exported name)` decision.  `None` ⇒ not an explicitly-imported name,
-- or that name owns no qual ids entry.
export
qualConstraintDecl : ModuleCtx -> String -> Option CDeclared
qualConstraintDecl mctx name = do
  (src, origin) <- qualConstraintKey mctx name
  slots <- qualPredicateSlots mctx.mcGraph src origin
  Some (qualDeclOf mctx.mcGraph src origin slots)

-- The predicate slots recorded for the function [origin] of module [src], a key
-- `qualConstraintKey` formed.  `None` means that function is unconstrained, and its
-- callers then pass no dictionary.  A prelude function whose signature has a context
-- must therefore have a row: its absence is a missing record, never an answer.
export
qualPredicateSlots : GraphCtx -> String -> String -> Option (List PredicateSlot)
qualPredicateSlots gctx src origin =
  match (lookupQualPayload
    src
    origin
    gctx.crossRun.crossModuleFunPredicateSlotsQualRef.value)
    Some slots => Some slots
    None =>
      if src == preludeModuleId && isPreludeDictName gctx origin then
        panic
          "internal error: the prelude function '\{origin}' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary"
      else
        None

isPreludeDictName : GraphCtx -> String -> Bool
isPreludeDictName gctx n = match gctx.markSetsRef.value
  Some ms => omHasKey n ms.msPreludeDictNames
  None => False

qualDeclOf : GraphCtx -> String -> String -> List PredicateSlot -> CDeclared
qualDeclOf gctx src origin stored =
  let slots = predicateSlotCSlots stored
  CDeclared {
    cdSlots = slots,
    cdPrefix =
      clampPrefix
        slots
        (lookupQualPayload
          src
          origin
          gctx.crossRun.crossModuleFunConstraintDeclaredQualRef.value),
    -- An absent row is `[]`, which `zipSlotVecs` reads as "no vector recoverable" for
    -- every slot: a callee registered with ids and no arguments, or an inferred one for
    -- which `registerInferredFor` recovered none.
    cdArgs = predicateSlotArgs stored,
  }

-- the (import-source module, ORIGINAL exported name) key a cross-module callee's qual
-- entries live under; `None` ⇒ a name `importDefinersOf` gives no row.
--
-- #739 fix follow-up: an aliased import's surface name is resolved to its ORIGINAL
-- exported name before keying the qual tables (they are attributed under the defining
-- name).  A plain import / non-alias defaults to the name itself.  Without this,
-- `{set as hmSet}` of a constrained `hash_map.set` misses (qual has `(hash_map, set)`,
-- not `(hash_map, hmSet)`), the slot lookup comes back empty and `inferDictAtFound`
-- DROPS the Hash dict → `no matching impl for dispatch` at run/build.
--
-- Factored out by U1b (#1482) so `qualConstraintFor` (slots) and
-- `qualConstraintIds` (ids only) cannot drift on WHICH entry they resolve to.  Two
-- readers of one table that re-derive the key independently is the shape this seam
-- already pays for elsewhere; there is one derivation.
export
qualConstraintKey : ModuleCtx -> String -> Option (String, String)
qualConstraintKey mctx name =
  map
    (src => (
      src,
      optionOr name (omLookup name mctx.mcCells.currentImportOriginsRef.value),
    ))
    (omLookup name mctx.mcCells.currentImportDefinersRef.value)

-- first-match lookup in a `(definer module, exported name)`-keyed qual table.
export
lookupQualPayload : String -> String -> QualTable a -> Option a
lookupQualPayload src name t = head (qualRowsAt src name t)

-- A recorded count, held to the slots it counts in.  An absent one stays `CDPUnknown`,
-- because `CDPLen 0` is a count that an entry can hold.
export
clampPrefix : List CSlot -> Option CDeclaredPrefix -> CDeclaredPrefix
clampPrefix _ None = CDPUnknown
clampPrefix _ (Some CDPUnknown) = CDPUnknown
clampPrefix slots (Some (CDPLen k)) = CDPLen (minI k (listLen slots))

-- instantiate a scheme, returning both the mono and the instantiation's
-- substitution, so a caller can recover specific quantified variables and pose
-- the scheme's context at this instance
export
instantiateTracked : ModuleCtx -> Scheme -> (Mono, MethodInstantiationSubst)
instantiateTracked mctx scheme =
  let inst = instantiateMethodTracked mctx scheme
  (inst.mtiBody, inst.mtiSubstitution)

export
instantiateMethodTracked : ModuleCtx -> Scheme -> MethodTrackedInstantiation
instantiateMethodTracked mctx (Forall ids evars avars residual force body) =
  let typeSubst = freshSubst mctx ids
  let effectSubst = freshEffSubst mctx evars
  let authSubst = freshAuthSubstFor mctx avars residual body force
  MethodTrackedInstantiation {
    mtiBody = substMono mctx.mcGraph typeSubst effectSubst authSubst body,
    mtiForce = substRow mctx.mcGraph effectSubst authSubst force,
    mtiResidual =
      map
        (r => AuthResidual {
          arLower = substAuth authSubst r.arLower,
          arUpper = substAuth authSubst r.arUpper,
          arExact = r.arExact,
        })
        residual,
    mtiSubstitution = MethodInstantiationSubst {
      misTypeSubst = typeSubst,
      misEffectSubst = effectSubst,
      misAuthSubst = authSubst,
    },
  }

-- Only term occurrences incur the forcing row and the scheme's residual
-- obligations, which become obligations of the using scope. Type probes,
-- constructor patterns and dictionary elaboration use effect-neutral
-- instantiation.
export
forceInstantiation : ModuleCtx -> String -> MethodTrackedInstantiation -> Mono
forceInstantiation mctx name inst =
  performEffect mctx mctx.mcCells.curEffect inst.mtiForce
  fold
    (_ r =>
      wantAuthorityFrom mctx (Some name) None r.arExact r.arLower r.arUpper)
    ()
    inst.mtiResidual
  inst.mtiBody

export
instantiateValueTracked : ModuleCtx ->
  String ->
  Scheme ->
  MethodTrackedInstantiation
instantiateValueTracked mctx name scheme =
  let inst = instantiateMethodTracked mctx scheme
  let _ = forceInstantiation mctx name inst
  mctx.mcGraph.graphRun.grants.gsLastInst := Some (
    scheme,
    inst.mtiSubstitution.misAuthSubst,
    inst.mtiSubstitution.misEffectSubst,
  )
  inst

-- pair each declared slot with the argument vector its signature recorded.  The vector
-- list is a PREFIX (the kept constraint args), so a slot past its end, or with an empty vector at its position, gets `[]`, which every consumer
-- reads as "no vector recoverable".
export
zipSlotVecs : List CSlot -> List (List Mono) -> List (CSlot, List Mono)
zipSlotVecs [] _ = []
zipSlotVecs (s :: rest) [] = (s, []) :: zipSlotVecs rest []
zipSlotVecs (s :: rest) (v :: vs) = (s, v) :: zipSlotVecs rest vs

export
instantiateLegacyVarTracked : ModuleCtx ->
  String ->
  Int ->
  Scheme ->
  MethodTrackedInstantiation
instantiateLegacyVarTracked mctx x id s =
  match lookupSchemeObls x id mctx.mcCells.schemeObligationsRef.value
    Some obs =>
      let inst = instantiateValueTracked mctx x s
      recordSchemeCallObligations mctx id obs inst.mtiSubstitution
      inst
    -- #673: schemeObligationsRef is a PER-MODULE ref (reset per module), so a CROSS-MODULE
    -- constrained binding used as a plain EVar has NO entry here.  For a PRELUDE binding
    -- (`println : Display a => …`, the #673 repro) the plain-`instantiate` fallback silently
    -- DROPPED its call obligation, so `check` false-greened on `println (Foo 1)` / a 6-tuple
    -- with no Display while `run`/`build` (dict elaboration is a separate net) rejected.
    None => match declaredCrossModuleObls mctx x
      Some obs =>
        let inst = instantiateValueTracked mctx x s
        recordSchemeCallObligations mctx id obs inst.mtiSubstitution
        inst
      None => instantiateValueTracked mctx x s

-- #673: the declared call obligations of a CROSS-MODULE constrained binding [x] used as a
-- plain EVar, in schemeObligations shape (`(iface, quantified-var-id VECTOR)` list) so the
-- caller records them exactly like the same-module `Some obs` branch.  TWO source-EXACT
-- lookups, NEVER a name-only whole-table scan (both correctness- and perf-unsound, #673 rework):
--
--   (1) qualConstraintFor x — a USER import resolves through currentImportDefinersRef to the
--       ACTUAL owning module's (src, name) qual entry, so a same-named import from a DIFFERENT
--       module (foo's constrained `bar` vs baz's unconstrained `bar`, where `x` resolves to
--       baz) can never be misattributed.  It also gates on the cheap currentImportDefinersRef
--       membership, so only a genuine import pays a scan — not every unconstrained/local var.
--   (2) coreSchemeObligationsRef — core's OWN captured schemeObligationsRef (snapshotted right
--       after the core pass, before the first module's `freshModuleCtx`).  It answers a
--       prelude name (1) has no row for: `importDefinersOf` gives a row to each constrained
--       prelude function the module's scope binds, and to none where a graph has no mark sets.
--   (3) #1114/#845 — crossModuleSchemeOblsQualRef, the (module, name)-attributed
--       snapshot of every USER module's own schemeObligationsRef.  Lookups (1) and (2)
--       between them cover only DECLARED contexts (funPredicateSlotsRef, whose inferred
--       half is `dictEligibleSetRef`-gated and empty on the check path) and CORE.  An
--       UNSIGNATURED constrained export of a user module — `export f x = go x where go
--       n = n + 1`, whose `Num a =>` is inferred, not written — is in NEITHER, so its
--       obligation was dropped at every importing call site and `check` false-greened
--       on `f "abc"` (`run` panicked `unknown op '+'`; `build` exited 0 and the binary
--       SEGFAULTED).  Per DICT-SEMANTICS §4.2 D6(a) a declared and an inferred context
--       defer identically — §4 `(gen)`/`(gen-sig)` put both on the SCHEME — so the
--       cross-module use site must read the store that holds the scheme context, which
--       is exactly what the same-module use site reads one branch up.
--
-- ORDER: (1) then (3) then (2).  (1) stays first, so every SIGNED callee resolves exactly
-- as it did.  (3) precedes (2) because (3) is IMPORT-SCOPED and (2) is a program-global
-- bare-NAME table.  The disjointness does not come from `currentImportDefinersRef`
-- (that is (1)'s gate; (3) reads `importedSchemeOblsRef`): (3)'s table is rebuilt per module
-- from THIS module's own `DUse` decls, and no module writes a `DUse` for the implicit
-- prelude, so no arm of `importedSchemeOblEntries` ever emits one.  The populations are therefore
-- disjoint by construction, and the one case where both could answer — a user module exporting a
-- name core also defines — is exactly the case where the import-scoped answer is the right one.
declaredCrossModuleObls : ModuleCtx -> String -> Option (List VecObl)
declaredCrossModuleObls mctx x = match qualConstraintDecl mctx x
  -- (1) needs the entry's vectors and not its slots alone: a slot without its vector is an
  -- obligation of one argument, and `Ix a Bool =>` would be checked as `Ix Int`.
  Some d => Some (vecOblsOfSlotVecs (zipSlotVecs d.cdSlots d.cdArgs))
  None => match qualSchemeOblsFor mctx x
    Some obs => Some obs
    None => omLookup x mctx.mcGraph.crossRun.coreSchemeObligationsRef.value

-- #1114 (#845): lookup (3) of declaredCrossModuleObls — the SCHEME context of a
-- cross-module callee, keyed by the LOCAL spelling this module writes.  The table is
-- `importedSchemeOblsRef`, rebuilt per module from THIS module's own `DUse` decls (see
-- `importedSchemeOblEntries`), so a hit is already source-exact: an entry exists only
-- because one of this module's imports names the module that defines it.
--
-- SPELLING-complete on purpose, and that is the whole reason this is a per-module
-- table rather than another `currentImportDefinersRef` gate.  `importDefinersOf` is
-- populated only from `UseGroup` (`importedBindings` answers `None` for `UseWild` and
-- `Some []` for `UseAlias`), so anything gated on it is a rule about ONE of the three
-- import spellings.  Measured on the pre-fix binary, all three cross-module spellings
-- dropped the obligation for an unsignatured constrained callee, and `import m.*` /
-- `import m as A` dropped it for a SIGNATURED one too — so gating this lookup the same
-- way would have drained exactly one cell of a 2x3 matrix and left the rule
-- spelling-matched, which is the shape #674/#1070 warn about.  Keying by the local
-- spelling covers all three arms with one rule and no per-spelling branch at the
-- READ site.
qualSchemeOblsFor : ModuleCtx -> String -> Option (List VecObl)
qualSchemeOblsFor mctx name =
  omLookup name mctx.mcCells.importedSchemeOblsRef.value

-- lift each already-paired dict slot, WITH its recorded predicate argument vector, to a
-- vector obligation, skipping slots with no interface.
--
-- The pairing of interfaces with ids happens once, in the slot pairing, so this function
-- cannot be handed a mispaired input.
--
-- The vector is the point (#1868/#1867): emitting `voArgs = []` unconditionally — the
-- "shattered per-tyvar dict slots" reading of the function-constraints table — would make
-- `substVecOblArgs` instantiate through `substMonos o.voIds`, i.e. ONE argument per
-- slot.  For a binary predicate that is not a weaker obligation, it is a DIFFERENT one:
-- `Ix a Bool` re-checked as `Ix Int`.  An empty vector still means exactly what it meant
-- (`voArgs = []` ⇒ the historical ids-only path), so a slot past the args prefix — a
-- module with no args row — is byte-identically unchanged.
vecOblsOfSlotVecs : List (CSlot, List Mono) -> List VecObl
vecOblsOfSlotVecs slotVecs =
  filterMap
    ((s, v) => if s.csIface.irName == "" then None else Some (xmodVecObl s v))
    slotVecs

-- ONE cross-module slot's obligation.  The admission rule is `declaredOblMixed`'S,
-- Deliberately and argument-FOR-ARGUMENT — this is the same fact for an IMPORTED callee
-- that that function records for a same-module one, and a channel that admitted a wider
-- argument class on one side of a module boundary than the other would be a new
-- divergence, not a fix.  Exactly two classes carry:
--   * a BARE tyvar — `substOblArgs` maps it through the call's instantiation subst, and
--     an id that subst does not carry skips the whole predicate (fails CLOSED, as the
--     ids-only path always did);
--   * a GROUND argument — no tyvars anywhere, so the signature's mono IS the call's mono.
-- #1937 adds a THIRD class, in lockstep with the same widening on the two same-module
-- channels (`declaredOblMixed`, `residualMixedPred`) — the header's own argument is why
-- it could not land on one side alone:
--   * a STRUCTURED argument mentioning a tyvar (`Ix a (List b)`) — `substOblArgs` now
--     recurses through `TApp`/`TFun` and substitutes at every tyvar LEAF, so the
--     importer's goal is the instantiated `Ix Int (List Bool)` rather than the defining
--     signature's cell carried across the boundary.  A leaf id the subst does not carry
--     still skips the whole predicate, exactly as the bare class does.
-- A slot past the args prefix still falls back to `voArgs = []`, today's per-tyvar goal.
-- [voIds] holds the deferred-on ids IN ORDER, per `VecObl`'s invariant — NOT `[s.csId]`,
-- which is only the LEAD one and would understate a `Ix a b =>` vector.
xmodVecObl : CSlot -> List Mono -> VecObl
xmodVecObl s v
  | s.csId == 0 = VecObl { voIface = s.csIface, voIds = [], voArgs = v }
  | isEmptyL v || isEmptyL (flatMap xmodOblArgId v) =
    VecObl { voIface = s.csIface, voIds = [s.csId], voArgs = [] }
  | otherwise =
    VecObl { voIface = s.csIface, voIds = flatMap xmodOblArgId v, voArgs = v }

-- map each (iface, scheme-var-id VECTOR) through the instantiation subst to this
-- call's monos, pushing ONE joint obligation per predicate onto the call channel
-- (`Windowed UObligation`).  [originId] is the occurrence's own #837 binding
-- id (threaded from instantiateVarTrackedWithSubst's [id] — the binding this re-instantiation
-- was deferred by; 0 = anchorless), stored on the record so a later increment (I2) can
-- read it without a second migration.  If ANY id is absent from the subst (shouldn't
-- happen for a quantified var) the whole predicate is skipped — a partial vector would
-- be a different predicate (#607).  [subst] is the whole instantiation: the goal's
-- rows and authorities are this use's, as its types are.
export
recordSchemeCallObligations : ModuleCtx ->
  Int ->
  List VecObl ->
  MethodInstantiationSubst ->
  Unit
recordSchemeCallObligations mctx originId xs0 subst = go xs0
  where
    go [] = ()
    go (o :: rest) = match substVecOblArgs mctx.mcGraph o subst
      Some monos =>
        -- `schemeObligationsRef` and its cross-module mirrors
        -- store `VecObl`, whose interface half is an identity-carrying `IfaceRef`, so this
        -- site never records `OriginUnresolved`.
        recordObl
          mctx
          Predicate {
            iface = o.voIface,
            args = monos,
          }
          originId
          PSchemeReinst
          mctx.mcLoc
        go rest
      None => go rest

-- #1161: this predicate's goal at THIS call's instantiation.  An ids-only entry
-- (`voArgs == []`) takes the historical `substMonos` path unchanged; a vector-carrying
-- entry maps its tyvar LEAVES through [subst] and keeps everything else as written.
-- `None` (an unmapped quantified id) still skips the whole predicate: a partial vector
-- is a different predicate (#607).
substVecOblArgs : GraphCtx ->
  VecObl ->
  MethodInstantiationSubst ->
  Option (List Mono)
substVecOblArgs gctx o subst
  | isEmptyL o.voArgs = substMonos o.voIds subst.misTypeSubst
  | otherwise = substOblArgs gctx o.voIds o.voArgs subst

-- #837: (name, id)-keyed lookup over schemeObligationsRef.  id /= 0 keys the
-- occurrence's binding EXACTLY; id == 0 falls to the bare-name scan (today's path).
export
lookupSchemeObls : String ->
  Int ->
  List ((String, Int), List VecObl) ->
  Option (List VecObl)
lookupSchemeObls x 0 table = lookupSchemeOblsByName x table
lookupSchemeObls x id table0 = go table0
  where
    go [] = None
    go (((n2, i2), v) :: rest)
      | i2 == id && n2 == x = Some v
      | otherwise = go rest

-- name-only scan (first match) — the bare-name fallback.
lookupSchemeOblsByName : String ->
  List ((String, Int), List VecObl) ->
  Option (List VecObl)
lookupSchemeOblsByName x rows =
  findMap (((n2, _), v) => if n2 == x then Some v else None) rows
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "Predicate" true) (mem "Provenance" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlot" false) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false) (mem "recordObl" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authRowCells" false) (mem "dedupI" false) (mem "effectRoots" false) (mem "qualifierAuthIds" false) (mem "substAuth" false) (mem "substMono" false) (mem "substMonos" false) (mem "substOblArgs" false) (mem "substRow" false) (mem "xmodOblArgId" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthorityFrom" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "QualTable" false) (mem "qualRowsAt" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "closeVariables" false) (mem "freeEffvars" false) (mem "freeGenVars" false) (mem "freshAuthvar" false) (mem "freshAuthvarRanged" false) (mem "freshInferenceEffvar" false) (mem "freshVar" false) (mem "isPoisoned" false) (mem "refusedVar" false) (mem "rowFreeEffvars" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "defaultDeferredPatLitsIn" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "findMap" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "minI" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" false) (mem "authTop" false) (mem "authVars" false) (mem "authvarBinder" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "linkAuthvar" false) (mem "withoutBound" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "Effvar" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DTypeSig true "generalize" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Scheme"))))
(DFunDef false "generalize" ((PVar "mctx") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EVar "mctx")) (EListLit)) (EVar "pureRow")) (EVar "t")))
(DTypeSig true "generalizeBindingDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "generalizeBindingDeclared" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "defaultDeferredPatLitsIn") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defaultSourcelessAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "residual")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "closeVariables") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "force")) (EVar "t"))) (DoExpr (EVar "scheme"))))
(DTypeSig true "quantifiesNothing" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "quantifiesNothing" ((PVar "mctx") (PVar "t")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")))))
(DTypeSig false "quantifyFree" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))
(DFunDef false "quantifyFree" ((PVar "mctx") (PVar "residual") (PVar "force") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "force"))))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeAuthvars") (EVar "mctx")) (EVar "force"))))) (EVar "residual")) (EVar "force")) (EVar "t")))
(DTypeSig true "instantiate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiate" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "t")) (EVar "pureRow"))) (EVar "t")))
(DTypeSig true "freshAuthSubstOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpening" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpening" ((PVar "mctx") (PVar "ids") (PVar "body")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "ids")) (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "Map.empty"))))
(DTypeSig true "freshAuthSubstOpeningIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "mctx") (PVar "ids") (PVar "cells")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (EVar "id") (EVar "cell") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))))))) (EVar "ids"))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "cell") (PVar "isOpen"))) (EIf (EVar "isOpen") (EListLit (EVar "cell")) (EListLit)))) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (ETuple (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "id") (PVar "cell") PWild)) (ETuple (EVar "id") (EApp (EVar "AVar") (EVar "cell"))))) (EVar "pairs")) (EVar "opened")))))
(DTypeSig true "freshSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))
(DFunDef false "freshSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "id")) (EApp (EVar "refusedVar") (EVar "mctx")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "v")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshEffSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "cell")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshRecordRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshRecordRows" ((PVar "mctx") (PVar "result")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "result")) (EVar "Map.empty")))))
(DTypeSig false "freshAuthSubstFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))))))
(DFunDef false "freshAuthSubstFor" ((PVar "_mctx") (PList) PWild PWild PWild) (EListLit))
(DFunDef false "freshAuthSubstFor" ((PVar "mctx") (PVar "ids") (PVar "residual") (PVar "body") (PVar "force")) (EBlock (DoLet false false (PVar "related") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "residual") (EApp (EVar "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arUpper")))))) (EApp (EVar "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "cell"))))) (EVar "Map.fromList"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "related")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells"))))))) (EVar "ids")))))
(DTypeSig true "freshInferenceAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") PWild (PCon "Some" (PVar "source"))) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "source"))) (EApp (EVar "authvarIsPattern") (EVar "source"))) (EApp (EApp (EVar "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "source")))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") (PVar "id") (PCon "None")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the pattern-ranging authority variable #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString " has no cell in the scheme that quantifies it, so its range would be lost at instantiation")))) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EVar "None"))))
(DTypeSig false "freeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeAuthvars" ((PVar "mctx") (PVar "t")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty")))))
(DTypeSig false "rowFreeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeAuthvars" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authRowCells") (EVar "row")) (EVar "Map.empty")))))
(DTypeSig false "generalizableAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableAuthvars" ((PVar "mctx") (PVar "cells")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EVar "cells")))
(DTypeSig false "defaultSourcelessAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "defaultSourcelessAuthorities" ((PVar "mctx") (PVar "declared") (PVar "force") (PVar "t")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "qualifierAuthIds") (EVar "t")) (EVar "declared"))) (DoLet false false (PVar "candidates") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "sources")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (ELit LUnit)))) (ELit LUnit)) (EVar "candidates")))))
(DTypeSig true "predicateSlotCSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "CSlot"))))
(DFunDef false "predicateSlotCSlots" ((PVar "slots")) (EApp (EApp (EVar "map") (EVar "predicateSlotCSlot")) (EVar "slots")))
(DTypeSig false "predicateSlotCSlot" (TyFun (TyCon "PredicateSlot") (TyCon "CSlot")))
(DFunDef false "predicateSlotCSlot" ((PVar "slot")) (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "slot") "psIface")) (fa "csId" (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EVar "id")) (arm (PList) () (ELit (LInt 0))))))))
(DTypeSig true "predicateSlotArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotArgs" ((PList)) (EListLit))
(DFunDef false "predicateSlotArgs" ((PCons (PVar "slot") (PVar "rest"))) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EBinOp "::" (EVar "args") (EApp (EVar "predicateSlotArgs") (EVar "rest"))))))
(DTypeSig true "qualConstraintDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "qualConstraintDecl" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "src") (PVar "origin")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "qualPredicateSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin"))) (ELam ((PVar "slots")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "qualDeclOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin")) (EVar "slots"))))))))))
(DTypeSig true "qualPredicateSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "qualPredicateSlots" ((PVar "gctx") (PVar "src") (PVar "origin")) (EMatch (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "Some") (EVar "slots"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "src") (EVar "preludeModuleId")) (EApp (EApp (EVar "isPreludeDictName") (EVar "gctx")) (EVar "origin"))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the prelude function '")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary")))) (EVar "None")))))
(DTypeSig false "isPreludeDictName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeDictName" ((PVar "gctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "ms") "msPreludeDictNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualDeclOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "CDeclared"))))))
(DFunDef false "qualDeclOf" ((PVar "gctx") (PVar "src") (PVar "origin") (PVar "stored")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "qualConstraintKey" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualConstraintKey" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ETuple (EVar "src") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "lookupQualPayload" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "lookupQualPayload" ((PVar "src") (PVar "name") (PVar "t")) (EApp (EVar "head") (EApp (EApp (EApp (EVar "qualRowsAt") (EVar "src")) (EVar "name")) (EVar "t"))))
(DTypeSig true "clampPrefix" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")) (TyCon "CDeclaredPrefix"))))
(DFunDef false "clampPrefix" (PWild (PCon "None")) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" (PWild (PCon "Some" (PCon "CDPUnknown"))) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" ((PVar "slots") (PCon "Some" (PCon "CDPLen" (PVar "k")))) (EApp (EVar "CDPLen") (EApp (EApp (EVar "minI") (EVar "k")) (EApp (EVar "listLen") (EVar "slots")))))
(DTypeSig true "instantiateTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyTuple (TyCon "Mono") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "instantiateTracked" ((PVar "mctx") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EVar "inst") "mtiSubstitution")))))
(DTypeSig true "instantiateMethodTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "instantiateMethodTracked" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "typeSubst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (DoLet false false (PVar "effectSubst") (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (DoLet false false (PVar "authSubst") (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "body")) (EVar "force"))) (DoExpr (ERecordCreate "MethodTrackedInstantiation" ((fa "mtiBody" (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typeSubst")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "body"))) (fa "mtiForce" (EApp (EApp (EApp (EApp (EVar "substRow") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "force"))) (fa "mtiResidual" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arLower"))) (fa "arUpper" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arUpper"))) (fa "arExact" (EFieldAccess (EVar "r") "arExact")))))) (EVar "residual"))) (fa "mtiSubstitution" (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EVar "typeSubst")) (fa "misEffectSubst" (EVar "effectSubst")) (fa "misAuthSubst" (EVar "authSubst"))))))))))
(DTypeSig true "forceInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "MethodTrackedInstantiation") (TyCon "Mono")))))
(DFunDef false "forceInstantiation" ((PVar "mctx") (PVar "name") (PVar "inst")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "curEffect")) (EFieldAccess (EVar "inst") "mtiForce"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EApp (EVar "Some") (EVar "name"))) (EVar "None")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))) (ELit LUnit)) (EFieldAccess (EVar "inst") "mtiResidual"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody"))))
(DTypeSig true "instantiateValueTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation")))))
(DFunDef false "instantiateValueTracked" ((PVar "mctx") (PVar "name") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "forceInstantiation") (EVar "mctx")) (EVar "name")) (EVar "inst"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsLastInst")) (EApp (EVar "Some") (ETuple (EVar "scheme") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "zipSlotVecs" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "zipSlotVecs" ((PList) PWild) (EListLit))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PList)) (EBinOp "::" (ETuple (EVar "s") (EListLit)) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EListLit))))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "s") (EVar "v")) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EVar "vs"))))
(DTypeSig true "instantiateLegacyVarTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))))
(DFunDef false "instantiateLegacyVarTracked" ((PVar "mctx") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "x")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "declaredCrossModuleObls") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s")))))))
(DTypeSig false "declaredCrossModuleObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "declaredCrossModuleObls" ((PVar "mctx") (PVar "x")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Some") (EApp (EVar "vecOblsOfSlotVecs") (EApp (EApp (EVar "zipSlotVecs") (EFieldAccess (EVar "d") "cdSlots")) (EFieldAccess (EVar "d") "cdArgs"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "qualSchemeOblsFor") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EApp (EVar "Some") (EVar "obs"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")))))))
(DTypeSig false "qualSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "qualSchemeOblsFor" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))
(DTypeSig false "vecOblsOfSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "vecOblsOfSlotVecs" ((PVar "slotVecs")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "s") (PVar "v"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "s") "csIface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "xmodVecObl") (EVar "s")) (EVar "v")))))) (EVar "slotVecs")))
(DTypeSig false "xmodVecObl" (TyFun (TyCon "CSlot") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "xmodVecObl" ((PVar "s") (PVar "v")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "csId") (ELit (LInt 0))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit)) (fa "voArgs" (EVar "v")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "v")) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "flatMap") (EVar "xmodOblArgId")) (EVar "v")))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit (EFieldAccess (EVar "s") "csId"))) (fa "voArgs" (EListLit)))) (EIf (EVar "otherwise") (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EApp (EApp (EVar "flatMap") (EVar "xmodOblArgId")) (EVar "v"))) (fa "voArgs" (EVar "v")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "recordSchemeCallObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "MethodInstantiationSubst") (TyCon "Unit"))))))
(DFunDef false "recordSchemeCallObligations" ((PVar "mctx") (PVar "originId") (PVar "xs0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "substVecOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "subst")) (arm (PCon "Some" (PVar "monos")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordObl") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "o") "voIface")) (fa "args" (EVar "monos"))))) (EVar "originId")) (EVar "PSchemeReinst")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "substVecOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "VecObl") (TyFun (TyCon "MethodInstantiationSubst") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substVecOblArgs" ((PVar "gctx") (PVar "o") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "substMonos") (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "substOblArgs") (EVar "gctx")) (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "o") "voArgs")) (EVar "subst")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lookupSchemeObls" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PLit (LInt 0)) (PVar "table")) (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "table")))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PVar "id") (PVar "table0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "n2") (PVar "i2")) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i2") (EVar "id")) (EBinOp "==" (EVar "n2") (EVar "x"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table0"))))
(DTypeSig false "lookupSchemeOblsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "lookupSchemeOblsByName" ((PVar "x") (PVar "rows")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PTuple (PVar "n2") PWild) (PVar "v"))) (EIf (EBinOp "==" (EVar "n2") (EVar "x")) (EApp (EVar "Some") (EVar "v")) (EVar "None")))) (EVar "rows")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "Predicate" true) (mem "Provenance" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" false) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlot" false) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false) (mem "recordObl" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "authRowCells" false) (mem "dedupI" false) (mem "effectRoots" false) (mem "qualifierAuthIds" false) (mem "substAuth" false) (mem "substMono" false) (mem "substMonos" false) (mem "substOblArgs" false) (mem "substRow" false) (mem "xmodOblArgId" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthorityFrom" false))))
(DUse false (UseGroup ("types" "tc_slot_tables") ((mem "QualTable" false) (mem "qualRowsAt" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "closeVariables" false) (mem "freeEffvars" false) (mem "freeGenVars" false) (mem "freshAuthvar" false) (mem "freshAuthvarRanged" false) (mem "freshInferenceEffvar" false) (mem "freshVar" false) (mem "isPoisoned" false) (mem "refusedVar" false) (mem "rowFreeEffvars" false))))
(DUse false (UseGroup ("types" "tc_deferred") ((mem "defaultDeferredPatLitsIn" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "findMap" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "listLen" false) (mem "minI" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" false) (mem "authTop" false) (mem "authVars" false) (mem "authvarBinder" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "linkAuthvar" false) (mem "withoutBound" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false) (mem "Effvar" false) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DTypeSig true "generalize" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Scheme"))))
(DFunDef false "generalize" ((PVar "mctx") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EVar "mctx")) (EListLit)) (EVar "pureRow")) (EVar "t")))
(DTypeSig true "generalizeBindingDeclared" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme")))))))
(DFunDef false "generalizeBindingDeclared" ((PVar "dyn") (PVar "declared") (PVar "residual") (PVar "force") (PVar "t")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "defaultDeferredPatLitsIn") (EVar "dyn")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "currentLevel") "value")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defaultSourcelessAuthorities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "declared")) (EVar "force")) (EVar "t"))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EVar "quantifyFree") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "residual")) (EVar "force")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "closeVariables") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "force")) (EVar "t"))) (DoExpr (EVar "scheme"))))
(DTypeSig true "quantifiesNothing" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "quantifiesNothing" ((PVar "mctx") (PVar "t")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t"))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")))) (EApp (EVar "isEmptyL") (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")))))
(DTypeSig false "quantifyFree" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))
(DFunDef false "quantifyFree" ((PVar "mctx") (PVar "residual") (PVar "force") (PVar "t")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EVar "dedupI") (EApp (EApp (EVar "freeGenVars") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "t")))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "force"))))) (EApp (EVar "dedupI") (EBinOp "++" (EApp (EApp (EVar "freeAuthvars") (EVar "mctx")) (EVar "t")) (EApp (EApp (EVar "rowFreeAuthvars") (EVar "mctx")) (EVar "force"))))) (EVar "residual")) (EVar "force")) (EVar "t")))
(DTypeSig true "instantiate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Mono"))))
(DFunDef false "instantiate" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "t")) (EVar "pureRow"))) (EVar "t")))
(DTypeSig true "freshAuthSubstOpening" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpening" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpening" ((PVar "mctx") (PVar "ids") (PVar "body")) (EApp (EApp (EApp (EVar "freshAuthSubstOpeningIn") (EVar "mctx")) (EVar "ids")) (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EVar "Map.empty"))))
(DTypeSig true "freshAuthSubstOpeningIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "_mctx") (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "freshAuthSubstOpeningIn" ((PVar "mctx") (PVar "ids") (PVar "cells")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells")))) (DoExpr (ETuple (EVar "id") (EVar "cell") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value"))))))) (EVar "ids"))) (DoLet false false (PVar "opened") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "cell") (PVar "isOpen"))) (EIf (EVar "isOpen") (EListLit (EVar "cell")) (EListLit)))) (EVar "pairs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "cell")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EVar "opened")))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "id") (PVar "cell") PWild)) (ETuple (EVar "id") (EApp (EVar "AVar") (EVar "cell"))))) (EVar "pairs")) (EVar "opened")))))
(DTypeSig true "freshSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))))))
(DFunDef false "freshSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EVar "id")) (EApp (EVar "refusedVar") (EVar "mctx")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "v")) (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshEffSubst" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffSubst" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "freshEffSubst" ((PVar "mctx") (PCons (PVar "id") (PVar "rest"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EBinOp "::" (ETuple (EVar "id") (EVar "cell")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "rest"))))))
(DTypeSig true "freshRecordRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshRecordRows" ((PVar "mctx") (PVar "result")) (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EApp (EVar "IdMap.keys") (EApp (EApp (EVar "effectRoots") (EVar "result")) (EVar "Map.empty")))))
(DTypeSig false "freshAuthSubstFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyFun (TyCon "Mono") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))))))
(DFunDef false "freshAuthSubstFor" ((PVar "_mctx") (PList) PWild PWild PWild) (EListLit))
(DFunDef false "freshAuthSubstFor" ((PVar "mctx") (PVar "ids") (PVar "residual") (PVar "body") (PVar "force")) (EBlock (DoLet false false (PVar "related") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "residual") (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EBinOp "++" (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arLower")) (EApp (EVar "authVars") (EFieldAccess (EVar "r") "arUpper")))))) (EApp (EMethodRef "map") (ELam ((PVar "cell")) (ETuple (EApp (EVar "authvarId") (EVar "cell")) (EVar "cell"))))) (EVar "Map.fromList"))) (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "related")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (ETuple (EVar "id") (EApp (EVar "AVar") (EApp (EApp (EApp (EVar "freshInferenceAuthvar") (EVar "mctx")) (EVar "id")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "cells"))))))) (EVar "ids")))))
(DTypeSig true "freshInferenceAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") PWild (PCon "Some" (PVar "source"))) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "source"))) (EApp (EVar "authvarIsPattern") (EVar "source"))) (EApp (EApp (EMethodRef "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "source")))))
(DFunDef false "freshInferenceAuthvar" ((PVar "mctx") (PVar "id") (PCon "None")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "ctorExistentialsRef") "value")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the pattern-ranging authority variable #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "id")))) (ELit (LString " has no cell in the scheme that quantifies it, so its range would be lost at instantiation")))) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EVar "None"))))
(DTypeSig false "freeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeAuthvars" ((PVar "mctx") (PVar "t")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "Map.empty")))))
(DTypeSig false "rowFreeAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeAuthvars" ((PVar "mctx") (PVar "row")) (EApp (EApp (EVar "generalizableAuthvars") (EVar "mctx")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authRowCells") (EVar "row")) (EVar "Map.empty")))))
(DTypeSig false "generalizableAuthvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableAuthvars" ((PVar "mctx") (PVar "cells")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "cell")) (EIf (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EApp (EVar "authvarId") (EVar "cell"))) (EListLit)))) (EVar "cells")))
(DTypeSig false "defaultSourcelessAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "defaultSourcelessAuthorities" ((PVar "mctx") (PVar "declared") (PVar "force") (PVar "t")) (EBlock (DoLet false false (PVar "sources") (EApp (EApp (EVar "qualifierAuthIds") (EVar "t")) (EVar "declared"))) (DoLet false false (PVar "candidates") (EApp (EVar "IdMap.values") (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "authvarLevel") (EVar "cell")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "sources")))) (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "cell")))) (ELit LUnit)))) (ELit LUnit)) (EVar "candidates")))))
(DTypeSig true "predicateSlotCSlots" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyCon "CSlot"))))
(DFunDef false "predicateSlotCSlots" ((PVar "slots")) (EApp (EApp (EMethodRef "map") (EVar "predicateSlotCSlot")) (EVar "slots")))
(DTypeSig false "predicateSlotCSlot" (TyFun (TyCon "PredicateSlot") (TyCon "CSlot")))
(DFunDef false "predicateSlotCSlot" ((PVar "slot")) (ERecordCreate "CSlot" ((fa "csIface" (EFieldAccess (EVar "slot") "psIface")) (fa "csId" (EMatch (EFieldAccess (EVar "slot") "psBoundIds") (arm (PCons (PVar "id") PWild) () (EVar "id")) (arm (PList) () (ELit (LInt 0))))))))
(DTypeSig true "predicateSlotArgs" (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "predicateSlotArgs" ((PList)) (EListLit))
(DFunDef false "predicateSlotArgs" ((PCons (PVar "slot") (PVar "rest"))) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsUnknown") () (EListLit)) (arm (PCon "PSArgsKnown" (PVar "args")) () (EBinOp "::" (EVar "args") (EApp (EVar "predicateSlotArgs") (EVar "rest"))))))
(DTypeSig true "qualConstraintDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "qualConstraintDecl" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "qualConstraintKey") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "src") (PVar "origin")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "qualPredicateSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin"))) (ELam ((PVar "slots")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "qualDeclOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "src")) (EVar "origin")) (EVar "slots"))))))))))
(DTypeSig true "qualPredicateSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "qualPredicateSlots" ((PVar "gctx") (PVar "src") (PVar "origin")) (EMatch (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunPredicateSlotsQualRef") "value")) (arm (PCon "Some" (PVar "slots")) () (EApp (EVar "Some") (EVar "slots"))) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp "==" (EVar "src") (EVar "preludeModuleId")) (EApp (EApp (EVar "isPreludeDictName") (EVar "gctx")) (EVar "origin"))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "internal error: the prelude function '")) (EApp (EVar "$core.display") (EVar "origin"))) (ELit (LString "' has a constrained signature and no recorded constraint row, so a call to it would lose its dictionary")))) (EVar "None")))))
(DTypeSig false "isPreludeDictName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPreludeDictName" ((PVar "gctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "ms") "msPreludeDictNames"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "qualDeclOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "CDeclared"))))))
(DFunDef false "qualDeclOf" ((PVar "gctx") (PVar "src") (PVar "origin") (PVar "stored")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "predicateSlotCSlots") (EVar "stored"))) (DoExpr (ERecordCreate "CDeclared" ((fa "cdSlots" (EVar "slots")) (fa "cdPrefix" (EApp (EApp (EVar "clampPrefix") (EVar "slots")) (EApp (EApp (EApp (EVar "lookupQualPayload") (EVar "src")) (EVar "origin")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "crossModuleFunConstraintDeclaredQualRef") "value")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "stored"))))))))
(DTypeSig true "qualConstraintKey" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "qualConstraintKey" ((PVar "mctx") (PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ETuple (EVar "src") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportOriginsRef") "value")))))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "lookupQualPayload" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "QualTable") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "lookupQualPayload" ((PVar "src") (PVar "name") (PVar "t")) (EApp (EVar "head") (EApp (EApp (EApp (EVar "qualRowsAt") (EVar "src")) (EVar "name")) (EVar "t"))))
(DTypeSig true "clampPrefix" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "Option") (TyCon "CDeclaredPrefix")) (TyCon "CDeclaredPrefix"))))
(DFunDef false "clampPrefix" (PWild (PCon "None")) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" (PWild (PCon "Some" (PCon "CDPUnknown"))) (EVar "CDPUnknown"))
(DFunDef false "clampPrefix" ((PVar "slots") (PCon "Some" (PCon "CDPLen" (PVar "k")))) (EApp (EVar "CDPLen") (EApp (EApp (EVar "minI") (EVar "k")) (EApp (EVar "listLen") (EVar "slots")))))
(DTypeSig true "instantiateTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyTuple (TyCon "Mono") (TyCon "MethodInstantiationSubst")))))
(DFunDef false "instantiateTracked" ((PVar "mctx") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoExpr (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EVar "inst") "mtiSubstitution")))))
(DTypeSig true "instantiateMethodTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))
(DFunDef false "instantiateMethodTracked" ((PVar "mctx") (PCon "Forall" (PVar "ids") (PVar "evars") (PVar "avars") (PVar "residual") (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "typeSubst") (EApp (EApp (EVar "freshSubst") (EVar "mctx")) (EVar "ids"))) (DoLet false false (PVar "effectSubst") (EApp (EApp (EVar "freshEffSubst") (EVar "mctx")) (EVar "evars"))) (DoLet false false (PVar "authSubst") (EApp (EApp (EApp (EApp (EApp (EVar "freshAuthSubstFor") (EVar "mctx")) (EVar "avars")) (EVar "residual")) (EVar "body")) (EVar "force"))) (DoExpr (ERecordCreate "MethodTrackedInstantiation" ((fa "mtiBody" (EApp (EApp (EApp (EApp (EApp (EVar "substMono") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typeSubst")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "body"))) (fa "mtiForce" (EApp (EApp (EApp (EApp (EVar "substRow") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "effectSubst")) (EVar "authSubst")) (EVar "force"))) (fa "mtiResidual" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ERecordCreate "AuthResidual" ((fa "arLower" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arLower"))) (fa "arUpper" (EApp (EApp (EVar "substAuth") (EVar "authSubst")) (EFieldAccess (EVar "r") "arUpper"))) (fa "arExact" (EFieldAccess (EVar "r") "arExact")))))) (EVar "residual"))) (fa "mtiSubstitution" (ERecordCreate "MethodInstantiationSubst" ((fa "misTypeSubst" (EVar "typeSubst")) (fa "misEffectSubst" (EVar "effectSubst")) (fa "misAuthSubst" (EVar "authSubst"))))))))))
(DTypeSig true "forceInstantiation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "MethodTrackedInstantiation") (TyCon "Mono")))))
(DFunDef false "forceInstantiation" ((PVar "mctx") (PVar "name") (PVar "inst")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "curEffect")) (EFieldAccess (EVar "inst") "mtiForce"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EApp (EVar "Some") (EVar "name"))) (EVar "None")) (EFieldAccess (EVar "r") "arExact")) (EFieldAccess (EVar "r") "arLower")) (EFieldAccess (EVar "r") "arUpper")))) (ELit LUnit)) (EFieldAccess (EVar "inst") "mtiResidual"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody"))))
(DTypeSig true "instantiateValueTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation")))))
(DFunDef false "instantiateValueTracked" ((PVar "mctx") (PVar "name") (PVar "scheme")) (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EVar "instantiateMethodTracked") (EVar "mctx")) (EVar "scheme"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "forceInstantiation") (EVar "mctx")) (EVar "name")) (EVar "inst"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsLastInst")) (EApp (EVar "Some") (ETuple (EVar "scheme") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misAuthSubst") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misEffectSubst"))))) (DoExpr (EVar "inst"))))
(DTypeSig true "zipSlotVecs" (TyFun (TyApp (TyCon "List") (TyCon "CSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "zipSlotVecs" ((PList) PWild) (EListLit))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PList)) (EBinOp "::" (ETuple (EVar "s") (EListLit)) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EListLit))))
(DFunDef false "zipSlotVecs" ((PCons (PVar "s") (PVar "rest")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "s") (EVar "v")) (EApp (EApp (EVar "zipSlotVecs") (EVar "rest")) (EVar "vs"))))
(DTypeSig true "instantiateLegacyVarTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "MethodTrackedInstantiation"))))))
(DFunDef false "instantiateLegacyVarTracked" ((PVar "mctx") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "lookupSchemeObls") (EVar "x")) (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "schemeObligationsRef") "value")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "declaredCrossModuleObls") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeCallObligations") (EVar "mctx")) (EVar "id")) (EVar "obs")) (EFieldAccess (EVar "inst") "mtiSubstitution"))) (DoExpr (EVar "inst")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "instantiateValueTracked") (EVar "mctx")) (EVar "x")) (EVar "s")))))))
(DTypeSig false "declaredCrossModuleObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "declaredCrossModuleObls" ((PVar "mctx") (PVar "x")) (EMatch (EApp (EApp (EVar "qualConstraintDecl") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "d")) () (EApp (EVar "Some") (EApp (EVar "vecOblsOfSlotVecs") (EApp (EApp (EVar "zipSlotVecs") (EFieldAccess (EVar "d") "cdSlots")) (EFieldAccess (EVar "d") "cdArgs"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "qualSchemeOblsFor") (EVar "mctx")) (EVar "x")) (arm (PCon "Some" (PVar "obs")) () (EApp (EVar "Some") (EVar "obs"))) (arm (PCon "None") () (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "coreSchemeObligationsRef") "value")))))))
(DTypeSig false "qualSchemeOblsFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "qualSchemeOblsFor" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "importedSchemeOblsRef") "value")))
(DTypeSig false "vecOblsOfSlotVecs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CSlot") (TyApp (TyCon "List") (TyCon "Mono")))) (TyApp (TyCon "List") (TyCon "VecObl"))))
(DFunDef false "vecOblsOfSlotVecs" ((PVar "slotVecs")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "s") (PVar "v"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "s") "csIface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "xmodVecObl") (EVar "s")) (EVar "v")))))) (EVar "slotVecs")))
(DTypeSig false "xmodVecObl" (TyFun (TyCon "CSlot") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "xmodVecObl" ((PVar "s") (PVar "v")) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "csId") (ELit (LInt 0))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit)) (fa "voArgs" (EVar "v")))) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "v")) (EApp (EVar "isEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "xmodOblArgId")) (EVar "v")))) (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EListLit (EFieldAccess (EVar "s") "csId"))) (fa "voArgs" (EListLit)))) (EIf (EVar "otherwise") (ERecordCreate "VecObl" ((fa "voIface" (EFieldAccess (EVar "s") "csIface")) (fa "voIds" (EApp (EApp (EDictApp "flatMap") (EVar "xmodOblArgId")) (EVar "v"))) (fa "voArgs" (EVar "v")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "recordSchemeCallObligations" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "MethodInstantiationSubst") (TyCon "Unit"))))))
(DFunDef false "recordSchemeCallObligations" ((PVar "mctx") (PVar "originId") (PVar "xs0") (PVar "subst")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "o") (PVar "rest"))) (EMatch (EApp (EApp (EApp (EVar "substVecOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "subst")) (arm (PCon "Some" (PVar "monos")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordObl") (EVar "mctx")) (ERecordCreate "Predicate" ((fa "iface" (EFieldAccess (EVar "o") "voIface")) (fa "args" (EVar "monos"))))) (EVar "originId")) (EVar "PSchemeReinst")) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "substVecOblArgs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "VecObl") (TyFun (TyCon "MethodInstantiationSubst") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "substVecOblArgs" ((PVar "gctx") (PVar "o") (PVar "subst")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "o") "voArgs")) (EApp (EApp (EVar "substMonos") (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "subst") "misTypeSubst")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "substOblArgs") (EVar "gctx")) (EFieldAccess (EVar "o") "voIds")) (EFieldAccess (EVar "o") "voArgs")) (EVar "subst")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lookupSchemeObls" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PLit (LInt 0)) (PVar "table")) (EApp (EApp (EVar "lookupSchemeOblsByName") (EVar "x")) (EVar "table")))
(DFunDef false "lookupSchemeObls" ((PVar "x") (PVar "id") (PVar "table0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "n2") (PVar "i2")) (PVar "v")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "i2") (EVar "id")) (EBinOp "==" (EVar "n2") (EVar "x"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "table0"))))
(DTypeSig false "lookupSchemeOblsByName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "lookupSchemeOblsByName" ((PVar "x") (PVar "rows")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PTuple (PVar "n2") PWild) (PVar "v"))) (EIf (EBinOp "==" (EVar "n2") (EVar "x")) (EApp (EVar "Some") (EVar "v")) (EVar "None")))) (EVar "rows")))
