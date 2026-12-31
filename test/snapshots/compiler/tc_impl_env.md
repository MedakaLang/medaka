# META
source_lines=732
stages=DESUGAR,MARK
# SOURCE
-- `ImplEnv` (`IE`), the impls of the graph: a row per impl, built once, the scope a module
-- reads it through, and the candidate rows for an interface, a head or a method.  Which
-- candidate a goal takes is `tc_solve_entail`'s.
--
-- Spec: DICT section 8 (I5, identity-keyed tables).
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{GraphCtx(..)}
import types.tc_class_env.{
  ceRowOfIface, ceRowTyparams, ceRowRequired, ceLookupAt, ceRowMethodNames
}
import types.tc_decl_envs.{
  ClassEnv(..), DeclEnvModule(..), DeclEnvs(..), ImplAcc(..), ImplEnv(..),
  ImplRow(..), ImplScope(..), ImplUniverse(..), InstRef(..)
}
import types.tc_state.{emptyImplEnv}
import types.tc_mono.{entryHeadMatches, headTyconTy}
import types.tc_env.{ifaceTabKey, oblIfaceKeys}
import frontend.ast.{
  ImplSource, implIfaceLoc, Decl(..), ImplMethod(..), Loc(..), Ns(..),
  Require(..), TabKey(..), Ty(..), sameTyConHead
}
import types.repr.{IfaceRef(..), Mono(..)}
import support.ordmap.{
  omKeys,
  omLookup,
  omMapValues,
  OrdMap,
}
import map as ScopeMap
import list.{
  filterMap,
  partition,
}
import support.util.{
  allList,
  anyList,
  contains,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  reverseL,
}
import types.registry.{
  HeadKey(..), headKeyTag, mregAddK, mregAppendAll, mregLookupK, RegKey,
  regKeyNTab, regKeyOfTab
}

-- ═══ THE `IE` REGISTRY — IE-BLOCK-BEGIN ════════════════════════════
-- `test/registry_keying_ratchet.sh` reads the text between the two banner lines of this
-- block and fails when there is none, so they keep their wording.
--
-- `IE` is one registry answering "what impls exist".  It
-- is built once, for the whole graph, inside `buildDeclEnvs`, and read through a
-- scope: a module's env admits the rows of the module, the prelude and the module's
-- transitive imports (DICT-SEMANTICS §8 I5; `ieScopedFor`, `scopeRows`).  The
-- name tables keep the ordinal prefix of `declEnvVisibleAt`; no `IE` read uses it.
--
-- The rows are keyed by the identity of the impl, and no key component may be a method
-- name: that ratchet refuses one.  Two interfaces may share a method name, so a table
-- keyed by it would answer with the first match.  A method name is payload only.
--
-- The obligation universe — the table `checkCallObligationsU` asks
-- "does an impl exist for this goal", i.e. the table behind every `No impl of X
-- for Y` on the multi-module path — is a view of the module's scoped `IE`
-- (`ieUniverse`); no separate accumulator holds it.

export
instRefMid : InstRef -> String
instRefMid (InstRef m _ _) = m

export
instRefSeq : InstRef -> Int
instRefSeq (InstRef _ _ s) = s

export
ieRowOrd : ImplRow -> Int
ieRowOrd (ImplRow o _ _ _ _ _ _) = o

export
ieRowInst : ImplRow -> InstRef
ieRowInst (ImplRow _ i _ _ _ _ _) = i

export
ieRowTriple : ImplRow -> (IfaceRef, List Ty, List Require)
ieRowTriple (ImplRow _ _ ir tys reqs _ _) = (ir, tys, reqs)

export
ieRowIface : ImplRow -> IfaceRef
ieRowIface (ImplRow _ _ ir _ _ _ _) = ir

-- The impl's methods, written and synthesized: they decide `Supplied` against
-- `InheritedDefault` for each slot.
export
ieRowMethodNames : ImplRow -> List String
ieRowMethodNames (ImplRow _ _ _ _ _ ms _) = ms

-- The span of the interface name the impl writes: none for a derived impl.
export
ieRowLoc : ImplRow -> Option Loc
ieRowLoc (ImplRow _ _ _ _ _ _ source) = implIfaceLoc source

-- `ieRows` is built newest-first and reversed once here.
export
implAccFinish : ImplAcc -> ImplEnv
implAccFinish ia =
  let env = ia.iaEnv
  ieSeatRows (reverseL env.ieRows) env

-- [env] with [rows], in build order, as its population.
ieSeatRows : List ImplRow -> ImplEnv -> ImplEnv
ieSeatRows rows env = ImplEnv { env |
  ieRows = rows,
  ieRequiring = filterList (r => isNonEmptyL (ieRowRequires r)) rows,
  ieOwned = fold fileOwned ScopeMap.empty (reverseL rows),
}

-- [r] ahead of the rows its module already has: [owned] is filled from the last row.
fileOwned : ScopeMap.Map Int (List ImplRow) ->
  ImplRow ->
  ScopeMap.Map Int (List ImplRow)
fileOwned owned r =
  let ord = ieRowOrd r
  ScopeMap.insert ord (r :: optionOr [] (ScopeMap.get ord owned)) owned

export
ieRowRequires : ImplRow -> List Require
ieRowRequires (ImplRow _ _ _ _ reqs _ _) = reqs

-- Files the impls of [mods] against [ce], which holds the interfaces of [mods] and of
-- the modules before them.
export
buildImplEnvGo : ClassEnv -> List DeclEnvModule -> ImplAcc -> ImplAcc
buildImplEnvGo ce mods ia0 = go mods ia0
  where
    go [] ia = ia
    go (m :: rest) ia =
      let rows = implRowsOf m.demId m.demOrd ia.iaSeq (implDeclFacts m.demDecls)
      let (wrong, filed) = partition (ieRowWrongCount ce) rows
      let env = ieAddRows filed ia.iaEnv
      go rest ImplAcc {
        iaEnv =
          if isEmptyL wrong then
            env
          else
            { env | ieWrongCount = wrong ++ env.ieWrongCount },
        iaSeq = ia.iaSeq + listLen rows,
      }

-- Whether [r] gives its interface another number of types than it has parameters.
ieRowWrongCount : ClassEnv -> ImplRow -> Bool
ieRowWrongCount ce r = match ceRowOfIface ce (ieRowIface r)
  Some row => listLen (ieRowTys r) /= listLen (ceRowTyparams row)
  None => False

-- What one impl declaration gives its row (`implRowsOf`).
data ImplFacts = ImplFacts {
  iface : IfaceRef,
  tys : List Ty,
  reqs : List Require,
  methods : List String,
  source : ImplSource,
}

-- The method-name list is also the post-selection route-word collision witness:
-- rowRouteKey whether any method this exact row implements is
-- shared by another row at the same head.  It deliberately does not add inherited
-- cross-module defaults, whose RDict routing is a separate backend contract.
--
-- The head is taken as the decl holds it, already in alias normal form
-- (`stampGraphDecls`); normalising here as well would give the engines, which
-- read the same `DImpl`, a different head from the one selection chose.
implDeclFacts : List Decl -> List ImplFacts
implDeclFacts prog = flatMap implDeclFact prog

implDeclFact : Decl -> List ImplFacts
implDeclFact (DAttrib _ d) = implDeclFact d
implDeclFact (DImpl { iface, tys, reqs, methods, implOrigin, implSource, ... }) = [
  ImplFacts {
    iface = IfaceRef { irName = iface, irOrigin = implOrigin },
    tys = tys,
    reqs = reqs,
    methods = map implMethodNameTc methods,
    source = implSource,
  },
]
implDeclFact _ = []

implRowsOf : String -> Int -> Int -> List ImplFacts -> List ImplRow
implRowsOf mid ord seq0 xs0 = go seq0 xs0
  where
    go _ [] = []
    go seq ((ImplFacts iface tys reqs ms source) :: rest) =
      ImplRow ord (InstRef mid ord seq) iface tys reqs ms source
        :: go (seq + 1) rest

-- Files [rows], in declaration order, in `ieRows` and the index buckets.  `ieRows` is
-- left newest first; `implAccFinish` reverses it once.
ieAddRows : List ImplRow -> ImplEnv -> ImplEnv
ieAddRows [] env = env
ieAddRows rows env =
  let own = ieIndexRows rows
  ImplEnv { env |
    ieRows = reverseL rows ++ env.ieRows,
    ieConcrete = mregAppendAll env.ieConcrete own.ieConcrete,
    ieHeadless = mregAppendAll env.ieHeadless own.ieHeadless,
    ieByHead = mregAppendAll env.ieByHead own.ieByHead,
    ieRequiringByHead =
      mregAppendAll env.ieRequiringByHead own.ieRequiringByHead,
  }

-- The index insert: the identity key plus
-- the bare compatibility leg (`oblIfaceKeys`), concrete head → the `[ifk, hd]`
-- bucket + the tag set, headless → the iface's headless bucket.  Within one bucket
-- the FORWARD declaration order is semantic; `ieIndexRows` keeps it.
--
-- ONCE PER `oblIfaceKeys` ELEMENT, i.e. twice per row for every origin-bearing
-- interface.  ONLY interface-keyed indexes belong here; anything else DOUBLE-FILES.
-- The once-per-row seam is `ieFileRow` — read its header before adding a bucket.
-- The index of [rows], in declaration order: an env whose buckets hold them and
-- whose `ieRows` is empty.  Each bucket takes its rows by prepending, the last row
-- first.
ieIndexRows : List ImplRow -> ImplEnv
ieIndexRows rows = go (reverseL rows) emptyImplEnv
  where
    go [] env = env
    go (r :: rest) env = go rest (ieFileRow r env)

-- ── filing one row ────────────────────────────────────────────────────────
-- Every index that takes a row once is filed here.  `ieInsertRowAt` runs once for each
-- key of `oblIfaceKeys`, which is twice for a row whose interface has an origin, so an
-- index filed there that is not keyed by the interface would hold such a row twice.
--
-- An index added here must also be named in `ieAddRows`, which merges each index.
ieFileRow : ImplRow -> ImplEnv -> ImplEnv
ieFileRow (r@(ImplRow _ _ ir _ _ _ _)) env =
  ieInsertRowKeys (oblIfaceKeys ir) r (ieFileRowByHead r env)

-- The HEAD-keyed, interface-BLIND index: every row filed under its receiver head's
-- bucket, or the headless bucket for a fully-general `impl C a`.  It
-- holds the whole graph's rows and is scoped at the read (`ieHeadRows`).
--
-- It is an index because the method-keyed selection is the checker's hottest selector:
-- a scan of `ieRows` for each goal cost `check-self` 17%.
--
-- Every bucket ascends by `instRefSeq`, which `mergeByDeclOrder` needs:
-- `buildImplEnvGo` threads one whole-graph `seq` across modules in ordinal order,
-- `ieIndexRows` keeps each module's order and `mregAppendAll` puts it after the
-- earlier modules'.  It holds after every `ieAddRows`, not only once the build is
-- finished.
ieFileRowByHead : ImplRow -> ImplEnv -> ImplEnv
ieFileRowByHead (r@(ImplRow _ _ _ tys reqs _ _)) env =
  let key = headBucketKey (univReceiverTag tys)
  ImplEnv { env |
    ieByHead = mregAddK key r env.ieByHead,
    ieRequiringByHead =
      if implRowHasReqs reqs then
        mregAddK key r env.ieRequiringByHead
      else
        env.ieRequiringByHead,
  }

-- THE `IE` HEAD-bucket read accessor.  Goal side and impl side project through the SAME `headBucketKey`,
-- so a lookup cannot silently miss the bucket its rows were filed under (which is
-- what `dispHeadTab`'s derivation is about).  Returns the rows ASCENDING by
-- `instRefSeq` — see `ieFileRowByHead`; a consumer feeding `mergeByDeclOrder` depends
-- on that and must not re-order them.
--
-- The rows are scoped to the env's module (`scopeRows`); a reader never sees a row
-- outside the scope by going through this accessor.
ieHeadRows : Option HeadKey -> ImplEnv -> List ImplRow
ieHeadRows hd env =
  scopeRows env.ieScope (mregLookupK (headBucketKey hd) env.ieByHead)

-- The rows of `ieHeadRows hd env` that are impls of [iface], in the same order.  A scan of
-- the head's bucket costs less than a lookup under the interface and the head until the
-- bucket is long, as `Int`'s is when a program gives it an impl of each of many
-- interfaces: past `headScanLimit` rows the interface's own bucket at the head, where
-- `ieInsertRowAt` files each row of the spelling once, is read in its place.
export
ieIfaceHeadRows : ImplEnv -> Option HeadKey -> IfaceRef -> List ImplRow
ieIfaceHeadRows env hd iface =
  let bucket = mregLookupK (headBucketKey hd) env.ieByHead
  match ieScanIface env.ieScope iface headScanLimit bucket
    Some rows => rows
    None =>
      filterList
        (r => ieRowOfIface iface r && ieInScope env.ieScope (ieRowOrd r))
        (ieSpelledHeadRows iface.irName hd env)

headScanLimit : Int
headScanLimit = 128

-- The rows of [iface] in [scope], or `None` when there are more than [limit] to scan.
ieScanIface : ImplScope ->
  IfaceRef ->
  Int ->
  List ImplRow ->
  Option (List ImplRow)
ieScanIface scope iface limit rows = go limit rows []
  where
    go _ [] acc = Some (reverseL acc)
    go 0 _ _ = None
    go left (r :: rest) acc
      | ieRowOfIface iface r && ieInScope scope (ieRowOrd r) =
        go (left - 1) rest (r :: acc)
      | otherwise = go (left - 1) rest acc

-- Every row under the head [hd] whose interface is spelled [name], in declaration order,
-- in or out of the env's scope.
ieSpelledHeadRows : String -> Option HeadKey -> ImplEnv -> List ImplRow
ieSpelledHeadRows name (Some hk) env =
  mregLookupK (regKeyNTab [TkBare NsIface name, dispHeadTab hk]) env.ieConcrete
ieSpelledHeadRows name None env =
  mregLookupK (regKeyOfTab (TkBare NsIface name)) env.ieHeadless

-- ── instance scope (DICT-SEMANTICS §8 I5) ─────────────────────────────────────
-- The impls that may answer a goal arising in module `m` are those declared in
-- `m`, the prelude and the modules `m` imports, transitively.  An `ImplEnv` carries
-- the scope of the module it is read for, and every row read below applies it, so
-- a reader cannot see a row outside its scope by choosing a different accessor.
-- The whole-graph env `buildDeclEnvs` builds is `ScopeAll`: it serves the sweeps
-- that are about the program, not about one module (`globalCoherenceConflict`,
-- the disposition table).

-- Whether [scope] admits a row declared at module ordinal [o].  The prelude is
-- ordinal 0 and declares most rows a goal meets, so it is tested before the set.
ieInScope : ImplScope -> Int -> Bool
ieInScope ScopeAll _ = True
ieInScope (ScopeReach reach) o = o == 0 || ScopeMap.has o reach

-- [rows] less those [scope] does not admit.  When it admits them all, the usual
-- case, the result is [rows] itself and nothing is allocated: these reads sit on
-- the selector's path, once per goal.
export
scopeRows : ImplScope -> List ImplRow -> List ImplRow
scopeRows ScopeAll rows = rows
scopeRows scope rows =
  if allList (r => ieInScope scope (ieRowOrd r)) rows then
    rows
  else
    filterList (r => ieInScope scope (ieRowOrd r)) rows

-- Each module's scope: the ordinals [ords] gives the modules of its [reach] row,
-- itself among them, with the prelude.
export
implScopesOf : OrdMap Int -> OrdMap (OrdMap Unit) -> OrdMap ImplScope
implScopesOf ords reach = omMapValues (scopeOfReach ords) reach

scopeOfReach : OrdMap Int -> OrdMap Unit -> ImplScope
scopeOfReach ords row =
  ScopeReach
    (ScopeMap.fromList
      ((0, ())
        :: filterMap (m => map (o => (o, ())) (omLookup m ords)) (omKeys row)))

-- A module the envelope does not know reaches only the prelude, so its goals are
-- rejected rather than answered from the whole graph.
ieScopeFor : String -> DeclEnvs -> ImplScope
ieScopeFor mid envs =
  optionOr
    (ScopeReach (ScopeMap.fromList [(0, ())]))
    (omLookup mid envs.deScopes)

-- Whether module [mid] reaches the module of ordinal [o]: itself, the prelude or
-- a transitive import.  The question `ieScopedFor` answers for impl rows, for a
-- reader of interface or method rows.
export
reachesOrd : String -> DeclEnvs -> Int -> Bool
reachesOrd mid envs o = ieInScope (ieScopeFor mid envs) o

-- [env] as module [mid] reads it.  One record copy: the rows and buckets are shared
-- with the whole-graph env, never rebuilt per module.
export
ieScopedFor : String -> DeclEnvs -> ImplEnv -> ImplEnv
ieScopedFor mid envs env = ImplEnv { env | ieScope = ieScopeFor mid envs }

ieInsertRowKeys : List TabKey -> ImplRow -> ImplEnv -> ImplEnv
ieInsertRowKeys keys r env = fold (acc ifk => ieInsertRowAt ifk r acc) env keys

ieInsertRowAt : TabKey -> ImplRow -> ImplEnv -> ImplEnv
ieInsertRowAt ifk (r@(ImplRow _ _ _ tys _ _ _)) env = match univReceiverTag tys
  Some hk =>
    -- The only writer into the two interface-keyed buckets.
    ImplEnv { env |
      ieConcrete = mregAddK (regKeyNTab [ifk, dispHeadTab hk]) r env.ieConcrete,
    }
  None => ImplEnv { env |
    ieHeadless = mregAddK (regKeyOfTab ifk) r env.ieHeadless,
  }

-- The obligation universe of [env]: its two interface-keyed buckets under its
-- scope.  A view, not a table: nothing is built, so the obligation check and the
-- selector cannot disagree about which impls exist, and seating a module costs no
-- per-module fold over the rows (which `diff_compiler_perf_scaling.sh`'s modules
-- shape grades).  `checkBodyImpl` binds it once per module for the end-of-body
-- obligation check and the residual reducer.
export
ieUniverse : ImplEnv -> ImplUniverse
ieUniverse env = ImplUniverse env.ieScope env.ieConcrete env.ieHeadless

-- The POPULATION reads: every row [env]'s scope admits, and one module's own rows.
-- The declaration-time checks take them (`checkSuperImpls` asks whether a super's
-- impl exists among the rows the declaring module can see; coherence pairs a
-- module's own rows), and so do the goals whose lead position is a variable, which
-- no head bucket indexes.  `ieRowsAll` is O(rows): bind it once per check, not per
-- (impl x super).
--
-- They read `ieRows` and never the buckets of `ieConcrete` and `ieHeadless`: a row is filed
-- under both keys of `oblIfaceKeys`, so a walk over the buckets sees it twice, and in the
-- bare bucket pairs impls of two interfaces that only share a spelling.
export
ieRowsAll : ImplEnv -> List ImplRow
ieRowsAll env = scopeRows env.ieScope env.ieRows

-- The rows of `ieRowsAll` with a `requires`.
export
ieRowsRequiring : ImplEnv -> List ImplRow
ieRowsRequiring env = scopeRows env.ieScope env.ieRequiring

-- `ieRowOrd r == cur`, NOT `declEnvVisibleAt cur (ieRowOrd r)`.  The latter is the
-- ordinal PREFIX — every earlier module too — which is a different set and the wrong
-- one for a per-module sweep.
export
ieRowsOwnedBy : Int -> ImplEnv -> List ImplRow
ieRowsOwnedBy cur env = optionOr [] (ScopeMap.get cur env.ieOwned)

-- ═══ IE-BLOCK-END ═════════════════════════════════════════════════

-- Whether a row of one head bucket has the goal's head.  Both sides go through `dispHeadTab`,
-- the projection `ieFileRowByHead` files the buckets by: comparing `HeadKey`s structurally
-- would be stronger than the bucket and answer False where the two origins differ, as
-- they may (`dispHeadTab` says why).  The call would then go to a standalone of the same
-- name (`test/shadow_fixtures/i11_importer_extern_receiver`).
--
-- Two headless sides are equal: every entry of the headless bucket carries `None`.
headTabEq : Option HeadKey -> Option TabKey -> Bool
headTabEq hd goal = headTabOf hd == goal

-- the goal-side projection, hoisted out of the scans: Medaka is strict, so
-- projecting inside the per-entry arm would rebuild the same `TabKey` once per
-- entry in the bucket.
headTabOf : Option HeadKey -> Option TabKey
headTabOf hd = map dispHeadTab hd

-- Does this row's interface match the declaration the querying module admits?
--
-- `None` is a module scope that admits no declaration of the name, for which
-- `docs/spec/SHADOW-SEMANTICS.md` S2-DECL gives this query no instruction: every row passes,
-- since `False` would turn a dispatched occurrence into a standalone one.  Two or more
-- admitted declarations arrive as `Some []` (`methodAdmissionHere`) and admit no row.
--
-- The comparison is by identity (`ieRowIfaceMatches`) and not by spelling: a false hit lets
-- the impl of a declaration the module cannot name answer, silently, where a false miss
-- only falls through to the standalone.
ieRowAdmittedBy : IfaceRef -> Option (List IfaceRef) -> Bool
ieRowAdmittedBy _ None = True
ieRowAdmittedBy ir (Some ifaces) = anyList (ieRowIfaceMatches ir) ifaces

-- Only impls with a `requires` count (`ieRequiringByHead`): counting the others would stop
-- the reduction to `compare` for a context-free impl that defines the method directly.
export
ieDefinesReqMethodAt : ImplEnv -> String -> Option HeadKey -> Bool
ieDefinesReqMethodAt env method hd =
  -- goal-side key projected ONCE, here — see `headTabOf` (Medaka is strict).
  ieDefinesReqMethodAtGo
    env.ieScope
    (mregLookupK (headBucketKey hd) env.ieRequiringByHead)
    method
    (headTabOf hd)

ieDefinesReqMethodAtGo : ImplScope ->
  List ImplRow ->
  String ->
  Option TabKey ->
  Bool
ieDefinesReqMethodAtGo scope xs0 method goal = go xs0
  where
    go [] = False
    go ((ImplRow ord _ _ tys _ ms _) :: rest)
      | contains method ms
        && headTabEq (univReceiverTag tys) goal
        && ieInScope scope ord = True
      | otherwise = go rest

-- Whether an impl carries a context: the `match reqs [] => []` test, as a predicate over an `IE` row.
implRowHasReqs : List Require -> Bool
implRowHasReqs [] = False
implRowHasReqs _ = True

-- ── instance-`requires` impl-dict routing (Phase 83/84 single-level) ────────
-- `implMethodNameTc` and its callers route through the module-scoped `IE`
-- (`ieSelectRowByIface`); a headless impl's own `requires` is discharged the
-- same way, through `ieSelectRowByIface` with the iface known.
export
implMethodNameTc : ImplMethod -> String
implMethodNameTc (ImplMethod n _ _) = n

-- The key of the head bucket an impl row is filed under (`ieFileRowByHead`) and a goal
-- looks in.  A row with no head constructor has the empty identity block and every head
-- contributes exactly one `TabKey`, so no head can spell the headless bucket's key:
-- `candidatesUnder` never merges that bucket with itself.  A reserved name would not do.
-- `__none__` lexes as a type variable, so `impl Q __none__ where …` can write
-- `noneHeadTag`, which is only the head tag of arg-tag dispatch and symbol naming.
headBucketKey : Option HeadKey -> RegKey
headBucketKey None = headlessBucketKey
headBucketKey (Some hk) = regKeyOfTab (dispHeadTab hk)

-- The key of the bucket holding the fully-general (`impl C a`) entries.
headlessBucketKey : RegKey
headlessBucketKey = regKeyNTab []

-- Stable merge of two row lists, each ascending by `instRefSeq`; a tie keeps the
-- left operand's row first.
--
-- A merge and not `++`: `pickMostSpecificEntry` falls back to the first row when the
-- matching rows have no least one.  That program is rejected
-- (`T-AMBIGUOUS-INSTANCE`), but the choice still decides which route the rejected
-- compile stamps.  `++` would put the head's rows before the headless ones wherever
-- the source declares them; the merge keeps declaration order, which
-- test/diff_compiler_dict_semantics_permute_test.mdk permutes and compares.
--
-- Both operands are `ieHeadRows` buckets, which are appended to in build order, and
-- `instRefSeq` counts over the whole graph in that order, so they are ascending.
mergeByDeclOrder : List ImplRow -> List ImplRow -> List ImplRow
mergeByDeclOrder [] ys = ys
mergeByDeclOrder xs [] = xs
mergeByDeclOrder (x :: xs) (y :: ys)
  | ieRowSeq x <= ieRowSeq y = x :: mergeByDeclOrder xs (y :: ys)
  | otherwise = y :: mergeByDeclOrder (x :: xs) ys

ieRowSeq : ImplRow -> Int
ieRowSeq (ImplRow _ inst _ _ _ _ _) = instRefSeq inst

-- `entryHeadMatches` against a row's head vector.  A row with no head type matches
-- nothing.
ieRowHeadMatches : List Ty -> List Mono -> Bool
ieRowHeadMatches (tys@(headTy :: _)) goals = entryHeadMatches headTy tys goals
ieRowHeadMatches [] _ = False

-- The filter is `sameTyConHead` (`frontend/ast.mdk`), the acceptance-direction rule:
-- the names agree, and the origins do not conflict, which they do only when both are
-- identities and they differ.  A query whose interface carries no identity therefore
-- matches by name.  It is not `ifaceIdMatches`, the lookup-direction rule, under which
-- absence never matches and such a query would find no row.
--
-- A row whose interface carried `OriginBuiltin` would conflict with every
-- origin-bearing query.  None does: `fillIfaceOccOrigin` asks the scope in the
-- interface namespace, whose answers are declarations stamped `OriginModule`.
--
-- Coherence compares the interfaces of two impls by it too: it decides whether to
-- reject a program, so an impl whose `implOrigin` is still `OriginUnresolved`
-- must conflict by name.
export
ieRowIfaceMatches : IfaceRef -> IfaceRef -> Bool
ieRowIfaceMatches ir iface =
  sameTyConHead ir.irName ir.irOrigin iface.irName iface.irOrigin

-- The METHOD-keyed candidate scan.  Same
-- method-name membership test, same head match, same order.
--
-- A row must also belong to an interface the occurrence can denote ([admitted], from
-- `methodAdmissionHere`; `ieRowAdmittedBy` tests it).  Two interfaces may share a method
-- name, and ranking their impls against each other would let the order of the `impl`
-- blocks pick a body: DICT-SEMANTICS §6 C1 is a condition on the instances of one class.
--
-- `None` says that this module's scope decides nothing for [name], and every row passes.
-- Two or more declarations are `Some []`, which admits no row.
--
-- This narrows what the scan asks, never which modules' instances may answer: the
-- env's scope decides that (`DICT-SEMANTICS.md` §8 I5), and `ieHeadRows … env`
-- applies it.
ieRowsForMethod : GraphCtx ->
  List ImplRow ->
  String ->
  Option (List IfaceRef) ->
  List Mono ->
  List ImplRow
ieRowsForMethod gctx rows name admitted goals =
  filterList
    ((r@(ImplRow _ _ ir tys _ ms _)) =>
      ieRowAdmittedBy ir admitted
        && ieRowHeadMatches tys goals
        && ieRowAnswersMethod gctx r ms name admitted)
    rows

-- Does [r] answer [name]: does a call of [name] at this instance reach a body?  It
-- does for every method the impl supplies ([ms]), and for every method its
-- interface declares with a default the impl does not override — the slot the
-- disposition table publishes as `InheritedDefault` and lowering specializes for
-- this instance, so the call site owes that body the instance's `requires`
-- dictionaries exactly as it owes a supplied method them.  The inherited half is
-- read only when the occurrence's interface is known ([admitted]): without it the
-- scan cannot tell a default of the occurrence's interface from a same-spelled
-- method of another one.
ieRowAnswersMethod : GraphCtx ->
  ImplRow ->
  List String ->
  String ->
  Option (List IfaceRef) ->
  Bool
ieRowAnswersMethod _gctx _ ms name None = contains name ms
ieRowAnswersMethod gctx r ms name (Some _) =
  contains name ms || ieRowInheritsDefault gctx r name

-- [name] is a defaulted method of [r]'s interface, as the impl's own module sees
-- that interface (the disposition producer's lookup, `dispositionRowsOfImpl`).  A
-- miss — an envelope with no interface registry — answers False, the supplied-only
-- reading.
ieRowInheritsDefault : GraphCtx -> ImplRow -> String -> Bool
ieRowInheritsDefault gctx r name =
  let (iface, _, _) = ieRowTriple r
  match (ceLookupAt
    (regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName))
    (ieRowOrd r)
    gctx.declEnvsRef.value.deIfaces)
    None => False
    Some ceRow =>
      contains name (ceRowMethodNames ceRow)
        && not (contains name (ceRowRequired ceRow))

-- The head-plus-headless union, on `IE`: the goal head's own bucket merged with the
-- headless one, since a fully-general `impl C a` matches every goal but heads at
-- none.  Each bucket is filtered before the merge.  With no headless match, the usual
-- case, `mergeByDeclOrder` returns the left list itself.
--
-- The interface-keyed form asks the interface, never the method names, so a specific
-- impl that inherits the method as a default is still a candidate.
export
ieCandidatesForIface : ImplEnv ->
  Option HeadKey ->
  IfaceRef ->
  List Mono ->
  List ImplRow
ieCandidatesForIface env hd iface goals = candidatesUnder hd (h =>
  filterList
    (r => ieRowHeadMatches (ieRowTys r) goals)
    (ieIfaceHeadRows env h iface))

-- The matching rows filed under the head [hd] and those filed under none, in
-- declaration order; for a goal with no head, the latter alone.
candidatesUnder : Option HeadKey ->
  (Option HeadKey -> List ImplRow) ->
  List ImplRow
candidatesUnder None rowsUnder = rowsUnder None
candidatesUnder hd rowsUnder = mergeByDeclOrder (rowsUnder hd) (rowsUnder None)

export
ieCandidatesForMethod : GraphCtx ->
  ImplEnv ->
  Option HeadKey ->
  String ->
  Option (List IfaceRef) ->
  List Mono ->
  List ImplRow
ieCandidatesForMethod gctx env hd name admitted goals =
  -- One admitted interface has its own rows at the head: a head such as `Int` has an
  -- impl of every interface the graph gives it.
  let rowsAt h = match admitted
    Some [iface] => ieIfaceHeadRows env h iface
    _ => ieHeadRows h env
  candidatesUnder hd (h => ieRowsForMethod gctx (rowsAt h) name admitted goals)

-- The three parts of a selected row that the router and the element-route legs — head pattern, FULL head vector, and the
-- impl's OWN `requires` ([] for a no-requires specific impl).  Kept as one
-- projection so the three consumers cannot drift in what they read off a row.
-- `None` on a `tys = []` row, which no goal selects (`ieRowHeadMatches`).
export
ieRowHeadTriple : Option ImplRow -> Option (Ty, List Ty, List Require)
ieRowHeadTriple None = None
ieRowHeadTriple (Some (ImplRow _ _ _ (tys@(headTy :: _)) reqs _ _)) =
  Some (headTy, tys, reqs)
ieRowHeadTriple (Some _) = None

-- The head component of every dispatch key is bare (spelling-keyed), not
-- identity-keyed, because the GOAL side cannot match an identity there: a
-- `Mono.TCon`'s origin field is a carrier every comparison (`unifyN`
-- included) ignores, so two modules' same-named types unify regardless of
-- which mint supplied the origin, and which origin survives a unify is an
-- artifact of link direction rather than a function of the type. Supply
-- closes for the extern population (`externSchemes` stamps the catalog's
-- signatures under the drive's prelude rung); the flat/loader-less driver's own
-- user-module declarations remain unstamped (#1115, open) because that
-- driver has no loader-derived module id and an invented one would be made
-- permanent by `stampTyHead`'s immunity rule.
--
-- The `ImplUniverse`/obligation channel (`ieUniverse` / `univConcreteBucket`)
-- is keyed by identity (#1446).
--
-- The rigid arm (`headKeyTag (HkRigid n) = n`) is keyed deliberately too: a
-- rigid may legally be spelled `__tupleN__` (`Mono.TRigid`'s naming rule)
-- and must still land in the tuple head's bucket.
--
-- This function is the ledger for every dispatch decision taken on a head's
-- spelling, not only for keys built from one: a retest that compares heads
-- without going through it silently strengthens from spelling-equality to
-- identity-equality and reroutes calls whose receiver came from an
-- unstamped extern signature (`headTabEq`).  Enrolment rule: if a site's answer
-- would change when the head half becomes an identity, it goes through this function.
-- See `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` § "9.4 Data shape, key,
-- and identity" for the full derivation.
export
dispHeadTab : HeadKey -> TabKey
dispHeadTab hk = TkBare NsType (headKeyTag hk)

-- the receiver-position head tycon tag of an impl's head types (None for a headless
-- receiver or an empty head list) — the SAME tag `headTyconMono` computes for a
-- dispatch mono, so an impl and the args it matches land under the same key.
univReceiverTag : List Ty -> Option HeadKey
univReceiverTag (headTy :: _) = headTyconTy headTy
univReceiverTag [] = None

export
ieRowOfIface : IfaceRef -> ImplRow -> Bool
ieRowOfIface iface (ImplRow _ _ ir _ _ _ _) = ieRowIfaceMatches ir iface

export
ieRowTys : ImplRow -> List Ty
ieRowTys (ImplRow _ _ _ tys _ _ _) = tys

-- does ANY impl of [iface] head at [hk], or head at nothing at all?  The existence twin
-- of `ieCandidatesForIface`, and it reads the same two buckets in the same order for the
-- same reason: a fully-general `impl C a` matches every goal but heads at none, so the
-- headless bucket is part of candidacy at every head.
export
ieHeadCandidateExists : ImplEnv -> IfaceRef -> HeadKey -> Bool
ieHeadCandidateExists env iface hk =
  isNonEmptyL (ieIfaceHeadRows env (Some hk) iface)
    || isNonEmptyL (ieIfaceHeadRows env None iface)
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowOfIface" false) (mem "ceRowTyparams" false) (mem "ceRowRequired" false) (mem "ceLookupAt" false) (mem "ceRowMethodNames" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyImplEnv" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "entryHeadMatches" false) (mem "headTyconTy" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "oblIfaceKeys" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "implIfaceLoc" false) (mem "Decl" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "Ns" true) (mem "Require" true) (mem "TabKey" true) (mem "Ty" true) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregAddK" false) (mem "mregAppendAll" false) (mem "mregLookupK" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false))))
(DTypeSig true "instRefMid" (TyFun (TyCon "InstRef") (TyCon "String")))
(DFunDef false "instRefMid" ((PCon "InstRef" (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig true "instRefSeq" (TyFun (TyCon "InstRef") (TyCon "Int")))
(DFunDef false "instRefSeq" ((PCon "InstRef" PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig true "ieRowOrd" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "ieRowOrd" ((PCon "ImplRow" (PVar "o") PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ieRowInst" (TyFun (TyCon "ImplRow") (TyCon "InstRef")))
(DFunDef false "ieRowInst" ((PCon "ImplRow" PWild (PVar "i") PWild PWild PWild PWild PWild)) (EVar "i"))
(DTypeSig true "ieRowTriple" (TyFun (TyCon "ImplRow") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "ieRowTriple" ((PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") (PVar "reqs") PWild PWild)) (ETuple (EVar "ir") (EVar "tys") (EVar "reqs")))
(DTypeSig true "ieRowIface" (TyFun (TyCon "ImplRow") (TyCon "IfaceRef")))
(DFunDef false "ieRowIface" ((PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ieRowMethodNames" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ieRowMethodNames" ((PCon "ImplRow" PWild PWild PWild PWild PWild (PVar "ms") PWild)) (EVar "ms"))
(DTypeSig true "ieRowLoc" (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ieRowLoc" ((PCon "ImplRow" PWild PWild PWild PWild PWild PWild (PVar "source"))) (EApp (EVar "implIfaceLoc") (EVar "source")))
(DTypeSig true "implAccFinish" (TyFun (TyCon "ImplAcc") (TyCon "ImplEnv")))
(DFunDef false "implAccFinish" ((PVar "ia")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EVar "ia") "iaEnv")) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ieRows"))) (EVar "env")))))
(DTypeSig false "ieSeatRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieSeatRows" ((PVar "rows") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EVar "rows")) (fa "ieRequiring" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EApp (EVar "ieRowRequires") (EVar "r"))))) (EVar "rows"))) (fa "ieOwned" (EApp (EApp (EApp (EVar "fold") (EVar "fileOwned")) (EVar "ScopeMap.empty")) (EApp (EVar "reverseL") (EVar "rows")))))))
(DTypeSig false "fileOwned" (TyFun (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyFun (TyCon "ImplRow") (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "fileOwned" ((PVar "owned") (PVar "r")) (EBlock (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ScopeMap.insert") (EVar "ord")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "ord")) (EVar "owned"))))) (EVar "owned")))))
(DTypeSig true "ieRowRequires" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "ieRowRequires" ((PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild)) (EVar "reqs"))
(DTypeSig true "buildImplEnvGo" (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ImplAcc") (TyCon "ImplAcc")))))
(DFunDef false "buildImplEnvGo" ((PVar "ce") (PVar "mods") (PVar "ia0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "ia")) (EVar "ia")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "ia")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "ia") "iaSeq")) (EApp (EVar "implDeclFacts") (EFieldAccess (EVar "m") "demDecls")))) (DoLet false false (PTuple (PVar "wrong") (PVar "filed")) (EApp (EApp (EVar "partition") (EApp (EVar "ieRowWrongCount") (EVar "ce"))) (EVar "rows"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "ieAddRows") (EVar "filed")) (EFieldAccess (EVar "ia") "iaEnv"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ERecordCreate "ImplAcc" ((fa "iaEnv" (EIf (EApp (EVar "isEmptyL") (EVar "wrong")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "ieWrongCount" (EBinOp "++" (EVar "wrong") (EFieldAccess (EVar "env") "ieWrongCount"))))))) (fa "iaSeq" (EBinOp "+" (EFieldAccess (EVar "ia") "iaSeq") (EApp (EVar "listLen") (EVar "rows")))))))))))) (EApp (EApp (EVar "go") (EVar "mods")) (EVar "ia0"))))
(DTypeSig false "ieRowWrongCount" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowWrongCount" ((PVar "ce") (PVar "r")) (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EApp (EVar "ieRowIface") (EVar "r"))) (arm (PCon "Some" (PVar "row")) () (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "r"))) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row"))))) (arm (PCon "None") () (EVar "False"))))
(DData Private "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "tys" (TyApp (TyCon "List") (TyCon "Ty"))) (field "reqs" (TyApp (TyCon "List") (TyCon "Require"))) (field "methods" (TyApp (TyCon "List") (TyCon "String"))) (field "source" (TyCon "ImplSource"))))) ())
(DTypeSig false "implDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImplFacts"))))
(DFunDef false "implDeclFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "implDeclFact")) (EVar "prog")))
(DTypeSig false "implDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImplFacts"))))
(DFunDef false "implDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclFact") (EVar "d")))
(DFunDef false "implDeclFact" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EListLit (ERecordCreate "ImplFacts" ((fa "iface" (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin"))))) (fa "tys" (EVar "tys")) (fa "reqs" (EVar "reqs")) (fa "methods" (EApp (EApp (EVar "map") (EVar "implMethodNameTc")) (EVar "methods"))) (fa "source" (EVar "implSource"))))))
(DFunDef false "implDeclFact" (PWild) (EListLit))
(DTypeSig false "implRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplFacts")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "implRowsOf" ((PVar "mid") (PVar "ord") (PVar "seq0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seq") (PCons (PCon "ImplFacts" (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "ms") (PVar "source")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplRow") (EVar "ord")) (EApp (EApp (EApp (EVar "InstRef") (EVar "mid")) (EVar "ord")) (EVar "seq"))) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "ms")) (EVar "source")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "seq") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seq0")) (EVar "xs0"))))
(DTypeSig false "ieAddRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ieAddRows" ((PVar "rows") (PVar "env")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ieIndexRows") (EVar "rows"))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EBinOp "++" (EApp (EVar "reverseL") (EVar "rows")) (EFieldAccess (EVar "env") "ieRows"))) (fa "ieConcrete" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "own") "ieConcrete"))) (fa "ieHeadless" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieHeadless")) (EFieldAccess (EVar "own") "ieHeadless"))) (fa "ieByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieByHead")) (EFieldAccess (EVar "own") "ieByHead"))) (fa "ieRequiringByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "own") "ieRequiringByHead"))))))))
(DTypeSig false "ieIndexRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "ImplEnv")))
(DFunDef false "ieIndexRows" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ieFileRow") (EVar "r")) (EVar "env")))))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "emptyImplEnv"))))
(DTypeSig false "ieFileRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRow" ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EApp (EVar "oblIfaceKeys") (EVar "ir"))) (EVar "r")) (EApp (EApp (EVar "ieFileRowByHead") (EVar "r")) (EVar "env"))))
(DTypeSig false "ieFileRowByHead" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRowByHead" ((PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "headBucketKey") (EApp (EVar "univReceiverTag") (EVar "tys")))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieByHead" (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieByHead"))) (fa "ieRequiringByHead" (EIf (EApp (EVar "implRowHasReqs") (EVar "reqs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "env") "ieRequiringByHead"))))))))
(DTypeSig false "ieHeadRows" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "ieHeadRows" ((PVar "hd") (PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))))
(DTypeSig true "ieIfaceHeadRows" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "ieIfaceHeadRows" ((PVar "env") (PVar "hd") (PVar "iface")) (EBlock (DoLet false false (PVar "bucket") (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieScanIface") (EFieldAccess (EVar "env") "ieScope")) (EVar "iface")) (EVar "headScanLimit")) (EVar "bucket")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EApp (EVar "ieInScope") (EFieldAccess (EVar "env") "ieScope")) (EApp (EVar "ieRowOrd") (EVar "r")))))) (EApp (EApp (EApp (EVar "ieSpelledHeadRows") (EFieldAccess (EVar "iface") "irName")) (EVar "hd")) (EVar "env"))))))))
(DTypeSig false "headScanLimit" (TyCon "Int"))
(DFunDef false "headScanLimit" () (ELit (LInt 128)))
(DTypeSig false "ieScanIface" (TyFun (TyCon "ImplScope") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplRow"))))))))
(DFunDef false "ieScanIface" ((PVar "scope") (PVar "iface") (PVar "limit") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc")))) (clause ((PLit (LInt 0)) PWild PWild) (EVar "None")) (clause ((PVar "left") (PCons (PVar "r") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r")))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "limit")) (EVar "rows")) (EListLit))))
(DTypeSig false "ieSpelledHeadRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "ieSpelledHeadRows" ((PVar "name") (PCon "Some" (PVar "hk")) (PVar "env")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EVar "name")) (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EFieldAccess (EVar "env") "ieConcrete")))
(DFunDef false "ieSpelledHeadRows" ((PVar "name") (PCon "None") (PVar "env")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EVar "name")))) (EFieldAccess (EVar "env") "ieHeadless")))
(DTypeSig false "ieInScope" (TyFun (TyCon "ImplScope") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ieInScope" ((PCon "ScopeAll") PWild) (EVar "True"))
(DFunDef false "ieInScope" ((PCon "ScopeReach" (PVar "reach")) (PVar "o")) (EBinOp "||" (EBinOp "==" (EVar "o") (ELit (LInt 0))) (EApp (EApp (EVar "ScopeMap.has") (EVar "o")) (EVar "reach"))))
(DTypeSig true "scopeRows" (TyFun (TyCon "ImplScope") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "scopeRows" ((PCon "ScopeAll") (PVar "rows")) (EVar "rows"))
(DFunDef false "scopeRows" ((PVar "scope") (PVar "rows")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r"))))) (EVar "rows")) (EVar "rows") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r"))))) (EVar "rows"))))
(DTypeSig true "implScopesOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyCon "ImplScope")))))
(DFunDef false "implScopesOf" ((PVar "ords") (PVar "reach")) (EApp (EApp (EVar "omMapValues") (EApp (EVar "scopeOfReach") (EVar "ords"))) (EVar "reach")))
(DTypeSig false "scopeOfReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "ImplScope"))))
(DFunDef false "scopeOfReach" ((PVar "ords") (PVar "row")) (EApp (EVar "ScopeReach") (EApp (EVar "ScopeMap.fromList") (EBinOp "::" (ETuple (ELit (LInt 0)) (ELit LUnit)) (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "o")) (ETuple (EVar "o") (ELit LUnit)))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "ords"))))) (EApp (EVar "omKeys") (EVar "row")))))))
(DTypeSig false "ieScopeFor" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "ImplScope"))))
(DFunDef false "ieScopeFor" ((PVar "mid") (PVar "envs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "ScopeReach") (EApp (EVar "ScopeMap.fromList") (EListLit (ETuple (ELit (LInt 0)) (ELit LUnit)))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deScopes"))))
(DTypeSig true "reachesOrd" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reachesOrd" ((PVar "mid") (PVar "envs") (PVar "o")) (EApp (EApp (EVar "ieInScope") (EApp (EApp (EVar "ieScopeFor") (EVar "mid")) (EVar "envs"))) (EVar "o")))
(DTypeSig true "ieScopedFor" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieScopedFor" ((PVar "mid") (PVar "envs") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieScope" (EApp (EApp (EVar "ieScopeFor") (EVar "mid")) (EVar "envs"))))))
(DTypeSig false "ieInsertRowKeys" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieInsertRowKeys" ((PVar "keys") (PVar "r") (PVar "env")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ifk")) (EApp (EApp (EApp (EVar "ieInsertRowAt") (EVar "ifk")) (EVar "r")) (EVar "acc")))) (EVar "env")) (EVar "keys")))
(DTypeSig false "ieInsertRowAt" (TyFun (TyCon "TabKey") (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieInsertRowAt" ((PVar "ifk") (PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (PVar "env")) (EMatch (EApp (EVar "univReceiverTag") (EVar "tys")) (arm (PCon "Some" (PVar "hk")) () (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieConcrete" (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyNTab") (EListLit (EVar "ifk") (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EVar "r")) (EFieldAccess (EVar "env") "ieConcrete")))))) (arm (PCon "None") () (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieHeadless" (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyOfTab") (EVar "ifk"))) (EVar "r")) (EFieldAccess (EVar "env") "ieHeadless"))))))))
(DTypeSig true "ieUniverse" (TyFun (TyCon "ImplEnv") (TyCon "ImplUniverse")))
(DFunDef false "ieUniverse" ((PVar "env")) (EApp (EApp (EApp (EVar "ImplUniverse") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "env") "ieHeadless")))
(DTypeSig true "ieRowsAll" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "ieRowsAll" ((PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieRows")))
(DTypeSig true "ieRowsRequiring" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "ieRowsRequiring" ((PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieRequiring")))
(DTypeSig true "ieRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "ieRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "cur")) (EFieldAccess (EVar "env") "ieOwned"))))
(DTypeSig false "headTabEq" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "headTabEq" ((PVar "hd") (PVar "goal")) (EBinOp "==" (EApp (EVar "headTabOf") (EVar "hd")) (EVar "goal")))
(DTypeSig false "headTabOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headTabOf" ((PVar "hd")) (EApp (EApp (EVar "map") (EVar "dispHeadTab")) (EVar "hd")))
(DTypeSig false "ieRowAdmittedBy" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool"))))
(DFunDef false "ieRowAdmittedBy" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "ieRowAdmittedBy" ((PVar "ir") (PCon "Some" (PVar "ifaces"))) (EApp (EApp (EVar "anyList") (EApp (EVar "ieRowIfaceMatches") (EVar "ir"))) (EVar "ifaces")))
(DTypeSig true "ieDefinesReqMethodAt" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "Bool")))))
(DFunDef false "ieDefinesReqMethodAt" ((PVar "env") (PVar "method") (PVar "hd")) (EApp (EApp (EApp (EApp (EVar "ieDefinesReqMethodAtGo") (EFieldAccess (EVar "env") "ieScope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieRequiringByHead"))) (EVar "method")) (EApp (EVar "headTabOf") (EVar "hd"))))
(DTypeSig false "ieDefinesReqMethodAtGo" (TyFun (TyCon "ImplScope") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))))
(DFunDef false "ieDefinesReqMethodAtGo" ((PVar "scope") (PVar "xs0") (PVar "method") (PVar "goal")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "ImplRow" (PVar "ord") PWild PWild (PVar "tys") PWild (PVar "ms") PWild) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "method")) (EVar "ms")) (EApp (EApp (EVar "headTabEq") (EApp (EVar "univReceiverTag") (EVar "tys"))) (EVar "goal"))) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EVar "ord"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "implRowHasReqs" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Bool")))
(DFunDef false "implRowHasReqs" ((PList)) (EVar "False"))
(DFunDef false "implRowHasReqs" (PWild) (EVar "True"))
(DTypeSig true "implMethodNameTc" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameTc" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "RegKey")))
(DFunDef false "headBucketKey" ((PCon "None")) (EVar "headlessBucketKey"))
(DFunDef false "headBucketKey" ((PCon "Some" (PVar "hk"))) (EApp (EVar "regKeyOfTab") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig false "headlessBucketKey" (TyCon "RegKey"))
(DFunDef false "headlessBucketKey" () (EApp (EVar "regKeyNTab") (EListLit)))
(DTypeSig false "mergeByDeclOrder" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "mergeByDeclOrder" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeByDeclOrder" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeByDeclOrder" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "ieRowSeq") (EVar "x")) (EApp (EVar "ieRowSeq") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeByDeclOrder") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeByDeclOrder") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ieRowSeq" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "ieRowSeq" ((PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (EApp (EVar "instRefSeq") (EVar "inst")))
(DTypeSig false "ieRowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ieRowHeadMatches" ((PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "goals")) (EApp (EApp (EApp (EVar "entryHeadMatches") (EVar "headTy")) (EVar "tys")) (EVar "goals")))
(DFunDef false "ieRowHeadMatches" ((PList) PWild) (EVar "False"))
(DTypeSig true "ieRowIfaceMatches" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ieRowIfaceMatches" ((PVar "ir") (PVar "iface")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")))
(DTypeSig false "ieRowsForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))))
(DFunDef false "ieRowsForMethod" ((PVar "gctx") (PVar "rows") (PVar "name") (PVar "admitted") (PVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted")) (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))))) (EVar "rows")))
(DTypeSig false "ieRowAnswersMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieRowAnswersMethod" ((PVar "_gctx") PWild (PVar "ms") (PVar "name") (PCon "None")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")))
(DFunDef false "ieRowAnswersMethod" ((PVar "gctx") (PVar "r") (PVar "ms") (PVar "name") (PCon "Some" PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")) (EApp (EApp (EApp (EVar "ieRowInheritsDefault") (EVar "gctx")) (EVar "r")) (EVar "name"))))
(DTypeSig false "ieRowInheritsDefault" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ieRowInheritsDefault" ((PVar "gctx") (PVar "r") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "iface") PWild PWild) (EApp (EVar "ieRowTriple") (EVar "r"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "r"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "ceRow")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowMethodNames") (EVar "ceRow"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowRequired") (EVar "ceRow"))))))))))
(DTypeSig true "ieCandidatesForIface" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "ieCandidatesForIface" ((PVar "env") (PVar "hd") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieRowHeadMatches") (EApp (EVar "ieRowTys") (EVar "r"))) (EVar "goals")))) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))))))
(DTypeSig false "candidatesUnder" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "candidatesUnder" ((PCon "None") (PVar "rowsUnder")) (EApp (EVar "rowsUnder") (EVar "None")))
(DFunDef false "candidatesUnder" ((PVar "hd") (PVar "rowsUnder")) (EApp (EApp (EVar "mergeByDeclOrder") (EApp (EVar "rowsUnder") (EVar "hd"))) (EApp (EVar "rowsUnder") (EVar "None"))))
(DTypeSig true "ieCandidatesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))))
(DFunDef false "ieCandidatesForMethod" ((PVar "gctx") (PVar "env") (PVar "hd") (PVar "name") (PVar "admitted") (PVar "goals")) (EBlock (DoLet false true (PVar "rowsAt") (ELam ((PVar "h")) (EMatch (EVar "admitted") (arm (PCon "Some" (PList (PVar "iface"))) () (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (arm PWild () (EApp (EApp (EVar "ieHeadRows") (EVar "h")) (EVar "env")))))) (DoExpr (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowsForMethod") (EVar "gctx")) (EApp (EVar "rowsAt") (EVar "h"))) (EVar "name")) (EVar "admitted")) (EVar "goals")))))))
(DTypeSig true "ieRowHeadTriple" (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require"))))))
(DFunDef false "ieRowHeadTriple" ((PCon "None")) (EVar "None"))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" (PCon "ImplRow" PWild PWild PWild (PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "reqs") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "headTy") (EVar "tys") (EVar "reqs"))))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" PWild)) (EVar "None"))
(DTypeSig true "dispHeadTab" (TyFun (TyCon "HeadKey") (TyCon "TabKey")))
(DFunDef false "dispHeadTab" ((PVar "hk")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EApp (EVar "headKeyTag") (EVar "hk"))))
(DTypeSig false "univReceiverTag" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "univReceiverTag" ((PCons (PVar "headTy") PWild)) (EApp (EVar "headTyconTy") (EVar "headTy")))
(DFunDef false "univReceiverTag" ((PList)) (EVar "None"))
(DTypeSig true "ieRowOfIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowOfIface" ((PVar "iface") (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "ir")) (EVar "iface")))
(DTypeSig true "ieRowTys" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "ieRowTys" ((PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (EVar "tys"))
(DTypeSig true "ieHeadCandidateExists" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "HeadKey") (TyCon "Bool")))))
(DFunDef false "ieHeadCandidateExists" ((PVar "env") (PVar "iface") (PVar "hk")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))))
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceRowOfIface" false) (mem "ceRowTyparams" false) (mem "ceRowRequired" false) (mem "ceLookupAt" false) (mem "ceRowMethodNames" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyImplEnv" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "entryHeadMatches" false) (mem "headTyconTy" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "oblIfaceKeys" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "implIfaceLoc" false) (mem "Decl" true) (mem "ImplMethod" true) (mem "Loc" true) (mem "Ns" true) (mem "Require" true) (mem "TabKey" true) (mem "Ty" true) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "partition" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "reverseL" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregAddK" false) (mem "mregAppendAll" false) (mem "mregLookupK" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false))))
(DTypeSig true "instRefMid" (TyFun (TyCon "InstRef") (TyCon "String")))
(DFunDef false "instRefMid" ((PCon "InstRef" (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig true "instRefSeq" (TyFun (TyCon "InstRef") (TyCon "Int")))
(DFunDef false "instRefSeq" ((PCon "InstRef" PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig true "ieRowOrd" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "ieRowOrd" ((PCon "ImplRow" (PVar "o") PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ieRowInst" (TyFun (TyCon "ImplRow") (TyCon "InstRef")))
(DFunDef false "ieRowInst" ((PCon "ImplRow" PWild (PVar "i") PWild PWild PWild PWild PWild)) (EVar "i"))
(DTypeSig true "ieRowTriple" (TyFun (TyCon "ImplRow") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")))))
(DFunDef false "ieRowTriple" ((PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") (PVar "reqs") PWild PWild)) (ETuple (EVar "ir") (EVar "tys") (EVar "reqs")))
(DTypeSig true "ieRowIface" (TyFun (TyCon "ImplRow") (TyCon "IfaceRef")))
(DFunDef false "ieRowIface" ((PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ieRowMethodNames" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ieRowMethodNames" ((PCon "ImplRow" PWild PWild PWild PWild PWild (PVar "ms") PWild)) (EVar "ms"))
(DTypeSig true "ieRowLoc" (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ieRowLoc" ((PCon "ImplRow" PWild PWild PWild PWild PWild PWild (PVar "source"))) (EApp (EVar "implIfaceLoc") (EVar "source")))
(DTypeSig true "implAccFinish" (TyFun (TyCon "ImplAcc") (TyCon "ImplEnv")))
(DFunDef false "implAccFinish" ((PVar "ia")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EVar "ia") "iaEnv")) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ieRows"))) (EVar "env")))))
(DTypeSig false "ieSeatRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieSeatRows" ((PVar "rows") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EVar "rows")) (fa "ieRequiring" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EApp (EVar "ieRowRequires") (EVar "r"))))) (EVar "rows"))) (fa "ieOwned" (EApp (EApp (EApp (EMethodRef "fold") (EVar "fileOwned")) (EVar "ScopeMap.empty")) (EApp (EVar "reverseL") (EVar "rows")))))))
(DTypeSig false "fileOwned" (TyFun (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyFun (TyCon "ImplRow") (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "fileOwned" ((PVar "owned") (PVar "r")) (EBlock (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ScopeMap.insert") (EVar "ord")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "ord")) (EVar "owned"))))) (EVar "owned")))))
(DTypeSig true "ieRowRequires" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "ieRowRequires" ((PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild)) (EVar "reqs"))
(DTypeSig true "buildImplEnvGo" (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ImplAcc") (TyCon "ImplAcc")))))
(DFunDef false "buildImplEnvGo" ((PVar "ce") (PVar "mods") (PVar "ia0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "ia")) (EVar "ia")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "ia")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "ia") "iaSeq")) (EApp (EVar "implDeclFacts") (EFieldAccess (EVar "m") "demDecls")))) (DoLet false false (PTuple (PVar "wrong") (PVar "filed")) (EApp (EApp (EVar "partition") (EApp (EVar "ieRowWrongCount") (EVar "ce"))) (EVar "rows"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "ieAddRows") (EVar "filed")) (EFieldAccess (EVar "ia") "iaEnv"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ERecordCreate "ImplAcc" ((fa "iaEnv" (EIf (EApp (EVar "isEmptyL") (EVar "wrong")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "ieWrongCount" (EBinOp "++" (EVar "wrong") (EFieldAccess (EVar "env") "ieWrongCount"))))))) (fa "iaSeq" (EBinOp "+" (EFieldAccess (EVar "ia") "iaSeq") (EApp (EVar "listLen") (EVar "rows")))))))))))) (EApp (EApp (EVar "go") (EVar "mods")) (EVar "ia0"))))
(DTypeSig false "ieRowWrongCount" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowWrongCount" ((PVar "ce") (PVar "r")) (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EApp (EVar "ieRowIface") (EVar "r"))) (arm (PCon "Some" (PVar "row")) () (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "r"))) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row"))))) (arm (PCon "None") () (EVar "False"))))
(DData Private "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "tys" (TyApp (TyCon "List") (TyCon "Ty"))) (field "reqs" (TyApp (TyCon "List") (TyCon "Require"))) (field "methods" (TyApp (TyCon "List") (TyCon "String"))) (field "source" (TyCon "ImplSource"))))) ())
(DTypeSig false "implDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImplFacts"))))
(DFunDef false "implDeclFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "implDeclFact")) (EVar "prog")))
(DTypeSig false "implDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImplFacts"))))
(DFunDef false "implDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclFact") (EVar "d")))
(DFunDef false "implDeclFact" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EListLit (ERecordCreate "ImplFacts" ((fa "iface" (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin"))))) (fa "tys" (EVar "tys")) (fa "reqs" (EVar "reqs")) (fa "methods" (EApp (EApp (EMethodRef "map") (EVar "implMethodNameTc")) (EVar "methods"))) (fa "source" (EVar "implSource"))))))
(DFunDef false "implDeclFact" (PWild) (EListLit))
(DTypeSig false "implRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplFacts")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "implRowsOf" ((PVar "mid") (PVar "ord") (PVar "seq0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seq") (PCons (PCon "ImplFacts" (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "ms") (PVar "source")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplRow") (EVar "ord")) (EApp (EApp (EApp (EVar "InstRef") (EVar "mid")) (EVar "ord")) (EVar "seq"))) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "ms")) (EVar "source")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "seq") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seq0")) (EVar "xs0"))))
(DTypeSig false "ieAddRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ieAddRows" ((PVar "rows") (PVar "env")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ieIndexRows") (EVar "rows"))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EBinOp "++" (EApp (EVar "reverseL") (EVar "rows")) (EFieldAccess (EVar "env") "ieRows"))) (fa "ieConcrete" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "own") "ieConcrete"))) (fa "ieHeadless" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieHeadless")) (EFieldAccess (EVar "own") "ieHeadless"))) (fa "ieByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieByHead")) (EFieldAccess (EVar "own") "ieByHead"))) (fa "ieRequiringByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "own") "ieRequiringByHead"))))))))
(DTypeSig false "ieIndexRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "ImplEnv")))
(DFunDef false "ieIndexRows" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ieFileRow") (EVar "r")) (EVar "env")))))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "emptyImplEnv"))))
(DTypeSig false "ieFileRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRow" ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EApp (EVar "oblIfaceKeys") (EVar "ir"))) (EVar "r")) (EApp (EApp (EVar "ieFileRowByHead") (EVar "r")) (EVar "env"))))
(DTypeSig false "ieFileRowByHead" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRowByHead" ((PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "headBucketKey") (EApp (EVar "univReceiverTag") (EVar "tys")))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieByHead" (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieByHead"))) (fa "ieRequiringByHead" (EIf (EApp (EVar "implRowHasReqs") (EVar "reqs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "env") "ieRequiringByHead"))))))))
(DTypeSig false "ieHeadRows" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "ieHeadRows" ((PVar "hd") (PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))))
(DTypeSig true "ieIfaceHeadRows" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "ieIfaceHeadRows" ((PVar "env") (PVar "hd") (PVar "iface")) (EBlock (DoLet false false (PVar "bucket") (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "ieScanIface") (EFieldAccess (EVar "env") "ieScope")) (EVar "iface")) (EVar "headScanLimit")) (EVar "bucket")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EApp (EVar "ieInScope") (EFieldAccess (EVar "env") "ieScope")) (EApp (EVar "ieRowOrd") (EVar "r")))))) (EApp (EApp (EApp (EVar "ieSpelledHeadRows") (EFieldAccess (EVar "iface") "irName")) (EVar "hd")) (EVar "env"))))))))
(DTypeSig false "headScanLimit" (TyCon "Int"))
(DFunDef false "headScanLimit" () (ELit (LInt 128)))
(DTypeSig false "ieScanIface" (TyFun (TyCon "ImplScope") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplRow"))))))))
(DFunDef false "ieScanIface" ((PVar "scope") (PVar "iface") (PVar "limit") (PVar "rows")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "Some") (EApp (EVar "reverseL") (EVar "acc")))) (clause ((PLit (LInt 0)) PWild PWild) (EVar "None")) (clause ((PVar "left") (PCons (PVar "r") (PVar "rest")) (PVar "acc")) (EIf (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r")))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "r") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "limit")) (EVar "rows")) (EListLit))))
(DTypeSig false "ieSpelledHeadRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "ieSpelledHeadRows" ((PVar "name") (PCon "Some" (PVar "hk")) (PVar "env")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EVar "name")) (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EFieldAccess (EVar "env") "ieConcrete")))
(DFunDef false "ieSpelledHeadRows" ((PVar "name") (PCon "None") (PVar "env")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EVar "name")))) (EFieldAccess (EVar "env") "ieHeadless")))
(DTypeSig false "ieInScope" (TyFun (TyCon "ImplScope") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "ieInScope" ((PCon "ScopeAll") PWild) (EVar "True"))
(DFunDef false "ieInScope" ((PCon "ScopeReach" (PVar "reach")) (PVar "o")) (EBinOp "||" (EBinOp "==" (EVar "o") (ELit (LInt 0))) (EApp (EApp (EVar "ScopeMap.has") (EVar "o")) (EVar "reach"))))
(DTypeSig true "scopeRows" (TyFun (TyCon "ImplScope") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "scopeRows" ((PCon "ScopeAll") (PVar "rows")) (EVar "rows"))
(DFunDef false "scopeRows" ((PVar "scope") (PVar "rows")) (EIf (EApp (EApp (EVar "allList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r"))))) (EVar "rows")) (EVar "rows") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EApp (EVar "ieRowOrd") (EVar "r"))))) (EVar "rows"))))
(DTypeSig true "implScopesOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyCon "ImplScope")))))
(DFunDef false "implScopesOf" ((PVar "ords") (PVar "reach")) (EApp (EApp (EVar "omMapValues") (EApp (EVar "scopeOfReach") (EVar "ords"))) (EVar "reach")))
(DTypeSig false "scopeOfReach" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "ImplScope"))))
(DFunDef false "scopeOfReach" ((PVar "ords") (PVar "row")) (EApp (EVar "ScopeReach") (EApp (EVar "ScopeMap.fromList") (EBinOp "::" (ETuple (ELit (LInt 0)) (ELit LUnit)) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "o")) (ETuple (EVar "o") (ELit LUnit)))) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "ords"))))) (EApp (EVar "omKeys") (EVar "row")))))))
(DTypeSig false "ieScopeFor" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "ImplScope"))))
(DFunDef false "ieScopeFor" ((PVar "mid") (PVar "envs")) (EApp (EApp (EVar "optionOr") (EApp (EVar "ScopeReach") (EApp (EVar "ScopeMap.fromList") (EListLit (ETuple (ELit (LInt 0)) (ELit LUnit)))))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deScopes"))))
(DTypeSig true "reachesOrd" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "reachesOrd" ((PVar "mid") (PVar "envs") (PVar "o")) (EApp (EApp (EVar "ieInScope") (EApp (EApp (EVar "ieScopeFor") (EVar "mid")) (EVar "envs"))) (EVar "o")))
(DTypeSig true "ieScopedFor" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieScopedFor" ((PVar "mid") (PVar "envs") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieScope" (EApp (EApp (EVar "ieScopeFor") (EVar "mid")) (EVar "envs"))))))
(DTypeSig false "ieInsertRowKeys" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieInsertRowKeys" ((PVar "keys") (PVar "r") (PVar "env")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ifk")) (EApp (EApp (EApp (EVar "ieInsertRowAt") (EVar "ifk")) (EVar "r")) (EVar "acc")))) (EVar "env")) (EVar "keys")))
(DTypeSig false "ieInsertRowAt" (TyFun (TyCon "TabKey") (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv")))))
(DFunDef false "ieInsertRowAt" ((PVar "ifk") (PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (PVar "env")) (EMatch (EApp (EVar "univReceiverTag") (EVar "tys")) (arm (PCon "Some" (PVar "hk")) () (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieConcrete" (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyNTab") (EListLit (EVar "ifk") (EApp (EVar "dispHeadTab") (EVar "hk"))))) (EVar "r")) (EFieldAccess (EVar "env") "ieConcrete")))))) (arm (PCon "None") () (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieHeadless" (EApp (EApp (EApp (EVar "mregAddK") (EApp (EVar "regKeyOfTab") (EVar "ifk"))) (EVar "r")) (EFieldAccess (EVar "env") "ieHeadless"))))))))
(DTypeSig true "ieUniverse" (TyFun (TyCon "ImplEnv") (TyCon "ImplUniverse")))
(DFunDef false "ieUniverse" ((PVar "env")) (EApp (EApp (EApp (EVar "ImplUniverse") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "env") "ieHeadless")))
(DTypeSig true "ieRowsAll" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "ieRowsAll" ((PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieRows")))
(DTypeSig true "ieRowsRequiring" (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow"))))
(DFunDef false "ieRowsRequiring" ((PVar "env")) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieRequiring")))
(DTypeSig true "ieRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "ieRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "cur")) (EFieldAccess (EVar "env") "ieOwned"))))
(DTypeSig false "headTabEq" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "headTabEq" ((PVar "hd") (PVar "goal")) (EBinOp "==" (EApp (EVar "headTabOf") (EVar "hd")) (EVar "goal")))
(DTypeSig false "headTabOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headTabOf" ((PVar "hd")) (EApp (EApp (EMethodRef "map") (EVar "dispHeadTab")) (EVar "hd")))
(DTypeSig false "ieRowAdmittedBy" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool"))))
(DFunDef false "ieRowAdmittedBy" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "ieRowAdmittedBy" ((PVar "ir") (PCon "Some" (PVar "ifaces"))) (EApp (EApp (EVar "anyList") (EApp (EVar "ieRowIfaceMatches") (EVar "ir"))) (EVar "ifaces")))
(DTypeSig true "ieDefinesReqMethodAt" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "Bool")))))
(DFunDef false "ieDefinesReqMethodAt" ((PVar "env") (PVar "method") (PVar "hd")) (EApp (EApp (EApp (EApp (EVar "ieDefinesReqMethodAtGo") (EFieldAccess (EVar "env") "ieScope")) (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieRequiringByHead"))) (EVar "method")) (EApp (EVar "headTabOf") (EVar "hd"))))
(DTypeSig false "ieDefinesReqMethodAtGo" (TyFun (TyCon "ImplScope") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))))
(DFunDef false "ieDefinesReqMethodAtGo" ((PVar "scope") (PVar "xs0") (PVar "method") (PVar "goal")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "ImplRow" (PVar "ord") PWild PWild (PVar "tys") PWild (PVar "ms") PWild) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "method")) (EVar "ms")) (EApp (EApp (EVar "headTabEq") (EApp (EVar "univReceiverTag") (EVar "tys"))) (EVar "goal"))) (EApp (EApp (EVar "ieInScope") (EVar "scope")) (EVar "ord"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "implRowHasReqs" (TyFun (TyApp (TyCon "List") (TyCon "Require")) (TyCon "Bool")))
(DFunDef false "implRowHasReqs" ((PList)) (EVar "False"))
(DFunDef false "implRowHasReqs" (PWild) (EVar "True"))
(DTypeSig true "implMethodNameTc" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameTc" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "RegKey")))
(DFunDef false "headBucketKey" ((PCon "None")) (EVar "headlessBucketKey"))
(DFunDef false "headBucketKey" ((PCon "Some" (PVar "hk"))) (EApp (EVar "regKeyOfTab") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig false "headlessBucketKey" (TyCon "RegKey"))
(DFunDef false "headlessBucketKey" () (EApp (EVar "regKeyNTab") (EListLit)))
(DTypeSig false "mergeByDeclOrder" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "mergeByDeclOrder" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeByDeclOrder" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeByDeclOrder" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "ieRowSeq") (EVar "x")) (EApp (EVar "ieRowSeq") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeByDeclOrder") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeByDeclOrder") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ieRowSeq" (TyFun (TyCon "ImplRow") (TyCon "Int")))
(DFunDef false "ieRowSeq" ((PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (EApp (EVar "instRefSeq") (EVar "inst")))
(DTypeSig false "ieRowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ieRowHeadMatches" ((PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "goals")) (EApp (EApp (EApp (EVar "entryHeadMatches") (EVar "headTy")) (EVar "tys")) (EVar "goals")))
(DFunDef false "ieRowHeadMatches" ((PList) PWild) (EVar "False"))
(DTypeSig true "ieRowIfaceMatches" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ieRowIfaceMatches" ((PVar "ir") (PVar "iface")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")))
(DTypeSig false "ieRowsForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))))
(DFunDef false "ieRowsForMethod" ((PVar "gctx") (PVar "rows") (PVar "name") (PVar "admitted") (PVar "goals")) (EApp (EApp (EVar "filterList") (ELam ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted")) (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))))) (EVar "rows")))
(DTypeSig false "ieRowAnswersMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieRowAnswersMethod" ((PVar "_gctx") PWild (PVar "ms") (PVar "name") (PCon "None")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")))
(DFunDef false "ieRowAnswersMethod" ((PVar "gctx") (PVar "r") (PVar "ms") (PVar "name") (PCon "Some" PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")) (EApp (EApp (EApp (EVar "ieRowInheritsDefault") (EVar "gctx")) (EVar "r")) (EVar "name"))))
(DTypeSig false "ieRowInheritsDefault" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ieRowInheritsDefault" ((PVar "gctx") (PVar "r") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "iface") PWild PWild) (EApp (EVar "ieRowTriple") (EVar "r"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "r"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "ceRow")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowMethodNames") (EVar "ceRow"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowRequired") (EVar "ceRow"))))))))))
(DTypeSig true "ieCandidatesForIface" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "ieCandidatesForIface" ((PVar "env") (PVar "hd") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "ieRowHeadMatches") (EApp (EVar "ieRowTys") (EVar "r"))) (EVar "goals")))) (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))))))
(DTypeSig false "candidatesUnder" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyApp (TyCon "List") (TyCon "ImplRow")))))
(DFunDef false "candidatesUnder" ((PCon "None") (PVar "rowsUnder")) (EApp (EVar "rowsUnder") (EVar "None")))
(DFunDef false "candidatesUnder" ((PVar "hd") (PVar "rowsUnder")) (EApp (EApp (EVar "mergeByDeclOrder") (EApp (EVar "rowsUnder") (EVar "hd"))) (EApp (EVar "rowsUnder") (EVar "None"))))
(DTypeSig true "ieCandidatesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "ImplRow")))))))))
(DFunDef false "ieCandidatesForMethod" ((PVar "gctx") (PVar "env") (PVar "hd") (PVar "name") (PVar "admitted") (PVar "goals")) (EBlock (DoLet false true (PVar "rowsAt") (ELam ((PVar "h")) (EMatch (EVar "admitted") (arm (PCon "Some" (PList (PVar "iface"))) () (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (arm PWild () (EApp (EApp (EVar "ieHeadRows") (EVar "h")) (EVar "env")))))) (DoExpr (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowsForMethod") (EVar "gctx")) (EApp (EVar "rowsAt") (EVar "h"))) (EVar "name")) (EVar "admitted")) (EVar "goals")))))))
(DTypeSig true "ieRowHeadTriple" (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require"))))))
(DFunDef false "ieRowHeadTriple" ((PCon "None")) (EVar "None"))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" (PCon "ImplRow" PWild PWild PWild (PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "reqs") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "headTy") (EVar "tys") (EVar "reqs"))))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" PWild)) (EVar "None"))
(DTypeSig true "dispHeadTab" (TyFun (TyCon "HeadKey") (TyCon "TabKey")))
(DFunDef false "dispHeadTab" ((PVar "hk")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EApp (EVar "headKeyTag") (EVar "hk"))))
(DTypeSig false "univReceiverTag" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "univReceiverTag" ((PCons (PVar "headTy") PWild)) (EApp (EVar "headTyconTy") (EVar "headTy")))
(DFunDef false "univReceiverTag" ((PList)) (EVar "None"))
(DTypeSig true "ieRowOfIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowOfIface" ((PVar "iface") (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "ir")) (EVar "iface")))
(DTypeSig true "ieRowTys" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "ieRowTys" ((PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (EVar "tys"))
(DTypeSig true "ieHeadCandidateExists" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "HeadKey") (TyCon "Bool")))))
(DFunDef false "ieHeadCandidateExists" ((PVar "env") (PVar "iface") (PVar "hk")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))))
