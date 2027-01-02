# META
source_lines=706
stages=DESUGAR,MARK
# SOURCE
-- tc_decls_variance: polarity and variance of declared types and interfaces: occurrence polarity,
-- polarity joins and the `DeclEnvs` polarity fixpoint, with its dependency order, key index
-- (`tabKeyIndex*`) and public-entry filter, and the recording of a declaration's parameter polarities; it also holds the
-- AST payload accessors it is the lowest caller of (`variantPayload`, `payloadAstTypes`,
-- `fieldTyOf`).
--
-- Spec: EFFECTS section 6.4 (inferred variance, invariant indices), section 6.8 (covariant joins),
-- section 5 (the covariant-position check), section 6.9 (the goals an instance serves); HM-CORE section 3 (owed, #2555: unification
-- parameterized on the declaration environment's variance).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_decls_kinds`, `tc_decls_types`,
-- `tc_decls`, `tc_foreign`, `tc_solve_givens`, `tc_solve_entail`, `tc_solve`, `tc_solve_check`,
-- `tc_shadow`, `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_goals.{Predicate(..)}
import types.tc_types.{ModuleCtx}
import types.tc_param_kinds.{padAnns}
import types.tc_decl_envs.{
  Polarity(..), DeclEnvModule, PolarityIndex, PolarityTable
}
import types.tc_slot_variance.{builtinPolarities, polarityAt, polMul}
import types.tc_mono.{tyAppSpine}
import types.tc_env.{declEnvVisibleTo, ifaceTabKey, tyTabKey}
import types.tc_held.{Windowed(..)}
import frontend.visibility.{declExportsIn, nsTypes}
import frontend.ast.{
  ConPayload(..),
  Constraint(..),
  DataVis(..),
  Decl(..),
  EffAtomTy(..),
  Field(..),
  IfaceMethod(..),
  KindAnn(..),
  Super(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  Variant(..),
  tabKeyEq,
  tabKeyName,
}
import support.ordmap.{
  omEmpty, omFromNames, omHasKey, omInsert, omLookup, OrdMap
}
import support.util.{
  anyList, filterList, isEmptyL, listLen, orElseOpt, reverseL, zipL
}
import list.{indexed, sortOn}
import types.invocation_basis.{
  extendPolarityTable,
  indexPolarities,
  indexPolarity,
  paramPolaritiesByName,
  pushPolarityEntries,
}
import support.scc.{tarjanSCCs}

-- ── the VARIANCE seed chain (#1098, #1121) ────────────────────
-- `declEnvSeedChain`'s kind half, one table over: the same ordinal-ascending
-- walk, the same `declEnvVisibleTo`-routed row projection, the same "row [m]'s
-- seed is every row strictly earlier than [m]" stamping under [m]'s module id.
-- Read back by `declEnvSeedDataUniverse` in exactly one `omLookup`.
--
-- Without this, the fix is single-FILE-only and silently so.  `Holder`/`Taker`
-- declared in an imported module and exported ABSTRACTLY never reach the
-- importer's `registerVariants` (`publicDataDecls` drops `VisAbstract`), so the
-- importer's per-run table has no row for them, `paramPolaritiesOf` misses, and
-- `unifyN`'s gate abstains — the widening is rejected in a one-file program and
-- accepted through a module boundary.  Measured on this slice's own fixtures:
-- with the single-file rows of `test/effect_polarity_fixtures/` (do not trust a
-- count here, derive it: `ls -d test/effect_polarity_fixtures/*/ | wc -l`)
-- flipping to REJECT, `write-opaque-export` and `contra-opaque-export` stayed
-- ACCEPT until this chain existed.
--
-- The state is a PAIR -- (accumulator, per-module seed table) -- rather than the
-- table alone, so the chain can be resumed from a prefix instead of restarted.
-- See `DeclEnvAcc`.
export
declEnvPolarityChain : List DeclEnvModule ->
  (PolarityTable, OrdMap PolarityTable) ->
  (PolarityTable, OrdMap PolarityTable)
declEnvPolarityChain [] s = s
declEnvPolarityChain (m :: rest) (before, pm) =
  let entries = declEnvRowPolarityEntries (m.demOrd + 1) m (snd before)
  declEnvPolarityChain rest (
    extendPolarityTable entries before,
    omInsert m.demId before pm,
  )

-- The polarity entries of row [m] a reader at ordinal [cur] may see — the exact
-- peer of `declEnvRowKindEntries`, composed from the same two predicates rather
-- than an open-coded `<=`, and using the same `kindPublicDataDecl` projection
-- for the cross-module arm (a param's VARIANCE travels with an abstract export
-- for the same reason its KIND does — #804/#1028: the importer can write the
-- type even though it cannot see the constructors).  [tab] is what has been
-- accumulated so far, threaded so a wrapper composes with what it wraps.
--
-- THE FIXPOINT'S input set is not its export set.  It runs over the WHOLE row: a PUBLIC
-- wrapper over a PRIVATE write/contra-bearing declaration must compose against that
-- declaration's real polarity.  With `data Inner a = MkInner (Ref a)` (private) under
-- `export data Outer a = MkOuter (Inner a)`, a pre-filtered input would leave `Inner`
-- unread, so the verdict on `Outer` through a module boundary would differ from the
-- identical one-file program's (#2112).  Visibility is a filter on what a row EXPORTS, not on
-- what its own variance computation may SEE — the private decl is part of the public
-- wrapper's meaning whether or not anyone can name it.  So the publicity filter applies
-- to the fixpoint's OUTPUT.  (Filtering the output still matters: a private key is
-- unnameable from outside, so publishing its row would be dead weight in a table every
-- later row composes against.)
declEnvRowPolarityEntries : Int ->
  DeclEnvModule ->
  PolarityIndex ->
  List (TabKey, List Polarity)
declEnvRowPolarityEntries cur m tab
  | declEnvVisibleTo cur m.demOrd False =
    declEnvPolarityEntriesFix tab m.demDecls
  | declEnvVisibleTo cur m.demOrd True =
    polarityEntriesPublicOnly
      m.demDecls
      (declEnvPolarityEntriesFix tab m.demDecls)
  | otherwise = []

-- The OUTPUT half of that split: keep only the entries whose declaration
-- this row actually exports (`polarityPublicKeys`).
polarityEntriesPublicOnly : List Decl ->
  List (TabKey, List Polarity) ->
  List (TabKey, List Polarity)
polarityEntriesPublicOnly decls entries =
  let keys = polarityPublicKeys decls
  let index = tabKeyIndex keys
  filterList (e => tabKeyIndexHas index (fst e)) entries

-- The keys of [decls] that leave the module: `declExportsIn nsTypes`, `DAttrib` unwrapped,
-- and every interface's.  An importer that cannot name an interface still poses goals on it,
-- through the context of a function it imports.
polarityPublicKeys : List Decl -> List TabKey
polarityPublicKeys decls = flatMap publicPolarityKeys decls

publicPolarityKeys : Decl -> List TabKey
publicPolarityKeys (DAttrib _ d) = publicPolarityKeys d
publicPolarityKeys (d@(DInterface { name = _, ... })) = declPolarityKeys [d]
publicPolarityKeys d
  | declExportsIn nsTypes d = declPolarityKeys [d]
  | otherwise = []

-- Membership index over a `TabKey` list, bucketed by the bare name: the probe
-- reads the name already stored in the key (no rendering, no allocation), and
-- `tabKeyEq` decides inside the bucket, so `tabKeyIndexHas (tabKeyIndex ks) k`
-- answers exactly "some `k2` in `ks` has `tabKeyEq k2 k`".
tabKeyIndex : List TabKey -> OrdMap (List TabKey)
tabKeyIndex keys = tabKeyIndexGo keys omEmpty

tabKeyIndexGo : List TabKey -> OrdMap (List TabKey) -> OrdMap (List TabKey)
tabKeyIndexGo [] index = index
tabKeyIndexGo (k :: rest) index =
  let name = tabKeyName k
  let bucket = match omLookup name index
    Some b => b
    None => []
  tabKeyIndexGo rest (omInsert name (k :: bucket) index)

tabKeyIndexHas : OrdMap (List TabKey) -> TabKey -> Bool
tabKeyIndexHas index key = match omLookup (tabKeyName key) index
  None => False
  Some bucket => anyList (k => tabKeyEq k key) bucket

-- ── S0-3: the TRANSITIVE FIXPOINT the single fold above cannot reach ──────
-- `declEnvPolarityEntries` (below) is ONE in-order pass, so a wrapper declared
-- ABOVE the type it wraps composes against no row for that type.  `data Outer a = MkOuter (Inner a)` written before `data Inner a =
-- MkInner (a -> Int)` was ACCEPTED for a widening the very same program with
-- the two `data` lines SWAPPED correctly rejected — a live, single-file,
-- both-engine-agreeing false accept of the #1098/#1121 laundering shape D-2
-- (#1119) exists to close, reachable by reordering two declarations.  Both the
-- write-channel (`Ref`) and the contravariant-domain shapes reproduced it.
--
-- The fix: every declaration in [ds] starts at "no occurrence yet" (`PPhantom`), the
-- bottom of the order `PPhantom` < {`PCo`, `PContra`} < `PInv`, and a
-- declaration is computed again whenever a row it reads has moved
-- (`settlePolarities`), until none moves.
--
-- Sign composition (`polMul`) and the join (`polJoin`) are monotone in that
-- order, and `PPhantom` absorbs under composition, so from the bottom every
-- round can only move an entry UP a lattice of height three: the iteration
-- converges, and to the least fixpoint, in whatever order the rows are computed.  `data A x = MkA (B x -> Int)` over
-- `data B y = MkB (y -> Int)` reads `x` as `PPhantom` on round one (B's slot
-- has no occurrence yet) and `PCo` on round two: two flips, the correct
-- answer, with no round in between that said otherwise.  Starting a
-- not-yet-computed type at the lenient `PCo` instead is what made the old
-- iteration non-monotone, and its cap at `listLen ds + 1` rounds left a flip
-- cycle through several types (`T4 y = TA (y -> Unit) | TB (T1 (y -> Unit))`
-- under T1..T3) reading an invariant slot as covariant (#3512).  The cap
-- below is a bound the monotone iteration cannot reach; were it reached, every
-- entry is published invariant rather than guessed.
export
declEnvPolarityEntriesFix : PolarityIndex ->
  List Decl ->
  List (TabKey, List Polarity)
declEnvPolarityEntriesFix base ds =
  let ordered = polarityDependencyOrder ds
  let first = declEnvPolarityEntries base ordered
  let bottom = map (e => (fst e, map (_ => PPhantom) (snd e))) first
  let height = 3 * fold (n e => n + listLen (snd e)) 0 first + 3
  let start = indexPolarities bottom base
  let settled = settlePolarities (polarityReaders ordered) height start ordered
  map
    (key => (
      key,
      match settled
        Some index => optionOr [] (paramPolaritiesByName index key)
        None => map (_ => PInv) (optionOr [] (paramPolaritiesByName start key)),
    ))
    (declPolarityKeys ds)

-- The declarations of [ds] that carry a polarity row, reordered so a
-- declaration comes after the types it names (a cycle keeps its members
-- together): what no cycle reaches has its final row after one sweep.
polarityDependencyOrder : List Decl -> List Decl
polarityDependencyOrder ds =
  let named = filterList (d => isSome (polarityDeclInfo d)) ds
  let names = map (d => fst (polarityDeclNames d)) named
  let known = omFromNames names omEmpty
  let adj =
    fold
      (acc d =>
        let (head, used) = polarityDeclNames d
        omInsert
          head
          (filterList (n => omHasKey n known) used
            ++ optionOr [] (omLookup head acc))
          acc)
      omEmpty
      named
  let buckets =
    fold
      (acc d =>
        let n = fst (polarityDeclNames d)
        omInsert n (d :: optionOr [] (omLookup n acc)) acc)
      omEmpty
      (reverseL named)
  flatMap
    (n => optionOr [] (omLookup n buckets))
    (flatMap (scc => scc) (tarjanSCCs names adj))

-- The name a declaration's polarity row is for, and the names of the types and
-- interfaces the row is read from.
polarityDeclInfo : Decl -> Option (String, List String)
polarityDeclInfo (DAttrib _ d) = polarityDeclInfo d
polarityDeclInfo (DData { dataName = n, dataCtors = vs }) = Some (
  n,
  polarityTysNames (flatMap (v => payloadAstTypes (variantPayload v)) vs),
)
polarityDeclInfo (DNewtype { newtypeName = n, newtypeFieldTy = fty }) =
  Some (n, polarityTysNames [fty])
polarityDeclInfo (DTypeAlias { tyAliasName = n, tyAliasRhs = rhs }) =
  Some (n, polarityTysNames [rhs])
polarityDeclInfo (DInterface { name = n, supers, methods, ... }) = Some (
  n,
  map (s => s.superHead) supers ++ polarityTysNames (map methodType methods),
)
polarityDeclInfo _ = None

polarityDeclNames : Decl -> (String, List String)
polarityDeclNames d = optionOr ("", []) (polarityDeclInfo d)

methodType : IfaceMethod -> Ty
methodType (IfaceMethod _ ty _ _) = ty

polarityTysNames : List Ty -> List String
polarityTysNames tys = fold (acc t => polarityTyConNames t acc) [] tys

-- Every type constructor and interface name written in [t], prepended onto
-- [acc].  It must list every name whose polarities `typeOccurrences` reads:
-- `settlePolarities` computes a declaration again only when a name listed here
-- moves, so a name left out leaves a row too lenient.  An effect row's contents
-- read no polarities and are skipped.
polarityTyConNames : Ty -> List String -> List String
polarityTyConNames (TyCon { tyConName = n }) acc = n :: acc
polarityTyConNames (TyApp a b) acc =
  polarityTyConNames a (polarityTyConNames b acc)
polarityTyConNames (TyFun a b) acc =
  polarityTyConNames a (polarityTyConNames b acc)
polarityTyConNames (TyTuple ts) acc =
  fold (a t => polarityTyConNames t a) acc ts
polarityTyConNames (TyEffect _ _ t) acc = polarityTyConNames t acc
polarityTyConNames (TyConstrained cs t) acc =
  map (c => c.constraintHead) cs
    ++ fold
      (a c => fold (b arg => polarityTyConNames arg b) a c.constraintArgs)
      (polarityTyConNames t acc)
      cs
polarityTyConNames (TyNamed _ t _) acc = polarityTyConNames t acc
polarityTyConNames (TyQual t _ _) acc = polarityTyConNames t acc
polarityTyConNames (TyVar _ | TyRow _ _ _ | TyAuth _ _) acc = acc

-- The declarations that read the row of each name, by the order of [ordered].
polarityReaders : List Decl -> OrdMap (List (Int, Decl))
polarityReaders ordered =
  fold
    (acc (at, d) =>
      fold
        (acc2 n => omInsert n ((at, d) :: optionOr [] (omLookup n acc2)) acc2)
        acc
        (snd (polarityDeclNames d)))
    omEmpty
    (indexed ordered)

-- [index] with the rows of [due] computed again, and those of whatever reads a
-- row that moved, until none moves.  None when more than [fuel] rows moved.
-- A cycle whose members' rows are all known but one costs a row a step, where
-- a sweep over every declaration at each step is quadratic in the cycle.
settlePolarities : OrdMap (List (Int, Decl)) ->
  Int ->
  PolarityIndex ->
  List Decl ->
  Option PolarityIndex
settlePolarities readers fuel0 index0 due0 = go fuel0 index0 due0
  where
    go fuel index due =
      let (next, moved) = fold sweep (index, []) due
      let left = fuel - listLen moved
      if isEmptyL moved then
        Some next
      else if left < 0 then
        None
      else
        go left next (readersOf moved)
    sweep (index, moved) d =
      fold
        ((ix, names) entry =>
          let known = optionOr [] (paramPolaritiesByName ix (fst entry))
          if polaritiesEq known (snd entry) then
            (ix, names)
          else
            (indexPolarity ix entry, tabKeyName (fst entry) :: names))
        (index, moved)
        (declEnvPolarityEntries index [d])
    readersOf names =
      map
        snd
        (distinct
          (sortOn fst (flatMap (n => optionOr [] (omLookup n readers)) names)))
    distinct ((a, d) :: (b, e) :: rest) =
      if a == b then
        distinct ((b, e) :: rest)
      else
        (a, d) :: distinct ((b, e) :: rest)
    distinct rest = rest

polaritiesEq : List Polarity -> List Polarity -> Bool
polaritiesEq [] [] = True
polaritiesEq (q1 :: r1) (q2 :: r2) = polarityEq q1 q2 && polaritiesEq r1 r2
polaritiesEq _ _ = False

polarityEq : Polarity -> Polarity -> Bool
polarityEq PCo PCo = True
polarityEq PContra PContra = True
polarityEq PInv PInv = True
polarityEq PPhantom PPhantom = True
polarityEq _ _ = False

-- The population half, with the `DAttrib` unwrap of the kinds
-- (`tc_param_kinds.kindHeadOf`).  It is a FOLD, not a `map`: each decl's entry is
-- prepended to the table the NEXT decl composes against, so a wrapper declared
-- after the type it wraps sees it.  A wrapper declared BEFORE finds no
-- row in one pass, so `declEnvPolarityEntriesFix` above, its only caller, iterates it to
-- a fixpoint and declaration ORDER is not observable.
declEnvPolarityEntries : PolarityIndex ->
  List Decl ->
  List (TabKey, List Polarity)
declEnvPolarityEntries _ [] = []
declEnvPolarityEntries tab ((DAttrib _ d) :: rest) =
  declEnvPolarityEntries tab (d :: rest)
declEnvPolarityEntries tab ((DData { dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataOrigin = o, dataExtern = ext }) :: rest) =
  let entry = (tyTabKey o n, dataParamPolarities tab ext ps ks vs)
  entry :: declEnvPolarityEntries (indexPolarity tab entry) rest
declEnvPolarityEntries tab ((DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeCtor = con, newtypeFieldTy = fty, newtypeOrigin = o }) :: rest) =
  let entry =
    (tyTabKey o n, inferParamPolarities tab ps ks [Variant con (ConPos [fty])])
  entry :: declEnvPolarityEntries (indexPolarity tab entry) rest
-- #2108: A type alias is transparent, so it must carry the channel it names.
-- Falling through to the catch-all below left `type Cell a = Ref a` with no row
-- at all, so in `data Box a = MkBox (Cell a)`
-- the whole write channel vanished behind one line of surface sugar: the
-- widening `Box (Unit -> <> Unit)` ⇝ `Box (Unit -> <Stdout> Unit)` was ACCEPTED
-- (and `callBox : Unit -> Unit` printed through the cell) where the alias-free
-- `data Box a = MkBox (Ref a)` correctly rejected it.  Aliases are expanded by
-- `fromAstType*` LATER than this table is built, so the expansion has to happen
-- here: the RHS is exactly the alias's one "field", read against the same [tab]
-- every other arm composes against, which is the alias expanded to whatever
-- depth the fixpoint has already resolved (an alias over an alias settles on a
-- later round, like any other wrapper).
--
-- The entry is recorded under the ALIAS's own key, not its RHS head's, so an
-- occurrence `Cell a` resolves through `typeOccurrences`' `TyApp` spine arm
-- against `tyTabKey tyAliasOrigin "Cell"` — the same decl-borne identity
-- `DData`/`DNewtype` use, so a same-named alias in another module cannot answer
-- for this one.
declEnvPolarityEntries tab ((DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs, tyAliasOrigin = o }) :: rest) =
  let entry =
    (tyTabKey o n, inferParamPolarities tab ps ks [Variant n (ConPos [rhs])])
  entry :: declEnvPolarityEntries (indexPolarity tab entry) rest
-- An interface is the record of its methods and of its superinterfaces'
-- records, which is what an instance's dictionary holds.  Its parameter's
-- polarity says at which types a dictionary may be used beside the one it was
-- built at (EFFECTS-SEMANTICS §6.9, `goalsAsServed`).  A default body adds
-- nothing: it is held to its method's type.
declEnvPolarityEntries tab ((DInterface { name = n, typarams = ps, typaramKinds = ks, supers, methods, ifaceOrigin = o, ... }) :: rest) =
  let superOccurrences =
    flatMap
      (s =>
        ifaceOccurrences
          tab
          PCo
          s.superOrigin
          s.superHead
          (map TyVar s.superParams))
      supers
  let methodOccurrences =
    flatMap (m => typeOccurrences tab PCo (methodType m)) methods
  let entry = (
    ifaceTabKey o n,
    paramPolaritiesFrom ps ks (superOccurrences ++ methodOccurrences),
  )
  entry :: declEnvPolarityEntries (indexPolarity tab entry) rest
declEnvPolarityEntries tab (_ :: rest) = declEnvPolarityEntries tab rest

-- Per-parameter variance, inferred from constructor field occurrences.  Mirrors
-- the kind pass's shape: one pass over `payloadAstTypes`, positional result.
--
-- A `TyApp` spine composes the occurrence's own polarity with the HEAD type's
-- recorded polarity at that slot, so `data Cell a = MkCell (Ref a)` needs `Ref`'s
-- row to be visible.  Under `declEnvPolarityEntriesFix`, the one driver of this read,
-- no head declared in the same scope misses: every declaration is seeded at
-- `PPhantom`, so a self or forward reference reads "no occurrence yet", the join's
-- unit, and the self-recursive `List` comes out `PCo` by convergence.  A head that
-- misses in every scope has no variance to read and is invariant (`polarityAtOr`).
-- That miss is the unregistered-*TyCon*-head one, and is
-- not the abstract-HEAD arm (#2107).  The two were one sentence until #2107
-- separated them: a head that is a type *parameter* (`data W f a = MkW (f a)`)
-- can never become registered by iterating, because its polarity is not a fact
-- about this declaration at all — it depends on what `f` is instantiated to at
-- each use.  See that arm's own note in `typeOccurrences` below.
-- The table it composes against is an argument, not a module record's, and that is
-- load-bearing: `declEnvPolarityChain` runs this over the WHOLE import graph
-- while building the cross-module seed, at a point where the per-run ref holds
-- nothing yet.  Reading the ref here would have made cross-module transitivity
-- silently lenient while the single-file path tightened — the split
-- `[WT-multi-module-check]` names.
inferParamPolarities : PolarityIndex ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List Polarity
inferParamPolarities tab params anns variants =
  let fieldTys = flatMap (v => payloadAstTypes (variantPayload v)) variants
  let occurrences =
    if isEmptyL params then [] else flatMap (typeOccurrences tab PCo) fieldTys
  paramPolaritiesFrom params anns occurrences

-- The polarity of each of [params], given every occurrence of a variable in
-- what its declaration holds.
paramPolaritiesFrom : List String ->
  List (Option KindAnn) ->
  List (String, (Polarity, List EffAtomTy)) ->
  List Polarity
paramPolaritiesFrom params anns found =
  let occurrences = occurrencePolarities found
  map
    (pk => match snd pk
      -- An authority index is invariant by kind (§6.4), whatever its
      -- occurrences: a qualifier or an atom is not a type position this
      -- walk could read a variance off.
      Some (KindAuthority _ _ _ _) => PInv
      _ => joinPolarities (optionOr [] (omLookup (fst pk) occurrences)))
    (zipL params (padAnns params anns))

-- A data declaration's parameter polarities.  An `extern data` has no
-- constructor fields to read them from: its values are built and consumed by
-- externs this walk never sees, so a parameter with no occurrence here is not
-- phantom, it is unread, and every parameter is held invariant
-- (EFFECTS-SEMANTICS §6.8: an unknown parameter requires equality).
dataParamPolarities : PolarityIndex ->
  Bool ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List Polarity
dataParamPolarities tab isExtern params anns variants =
  if isExtern then
    map (_ => PInv) params
  else
    inferParamPolarities tab params anns variants

export
variantPayload : Variant -> ConPayload
variantPayload (Variant _ payload) = payload

-- The polarities of the occurrences of each variable, in the order they occur.
occurrencePolarities : List (String, (Polarity, List EffAtomTy)) ->
  OrdMap (List Polarity)
occurrencePolarities found =
  fold
    (acc (n, (pol, _)) => omInsert n (pol :: optionOr [] (omLookup n acc)) acc)
    omEmpty
    (reverseL found)

-- The occurrences of [p] among `typeOccurrences`.
export
paramOccurrences : PolarityIndex ->
  String ->
  Polarity ->
  Ty ->
  List (Polarity, List EffAtomTy)
paramOccurrences tab p pol t =
  filterMap
    ((n, occurrence) => if n == p then Some occurrence else None)
    (typeOccurrences tab pol t)

-- Every occurrence of a type or row variable inside [t] with its name, each reported at
-- the polarity [pol] the surrounding context gives it, with the atoms written beside it:
-- those of the row whose tail it is, none for an occurrence that is no tail.  `TyFun`'s
-- domain flips (mirroring `argPerformableOccs`' flip convention), and so does a context, whose
-- dictionaries the value takes as arguments; `TyEffect` and `TyTuple` pass the context through.  An `Effect` parameter occurs
-- where it is a row's tail: `(Unit -> <e> a) -> b` takes `e` and `Unit -> <e> a` performs
-- it.
typeOccurrences : PolarityIndex ->
  Polarity ->
  Ty ->
  List (String, (Polarity, List EffAtomTy))
typeOccurrences tab pol0 x0 = go pol0 x0
  where
    go pol (TyVar n) = [(n, (pol, []))]
    go _ (TyCon { tyConName = _ }) = []
    go pol (TyFun a b) = go (polMul pol PContra) a ++ go pol b
    go pol (TyTuple ts) = flatMap (typeOccurrences tab pol) ts
    go pol (TyEffect labels tails t) = tailOccs pol labels tails ++ go pol t
    go pol (TyConstrained cs t) =
      flatMap
          (c =>
            ifaceOccurrences
              tab
              (polMul pol PContra)
              c.constraintOrigin
              c.constraintHead
              c.constraintArgs)
          cs
        ++ go pol t
    go pol (TyRow labels tails _) = tailOccs pol labels tails
    go _ (TyAuth _ _) = []
    go pol (TyNamed _ t _) = go pol t
    go pol (TyQual t _ _) = go pol t
    go pol (TyApp a b) = match tyAppSpine (TyApp a b)
      -- OCCURRENCE MINT: same record pattern as
      -- `argPerformableOccs`' spine arm, for the same reason — the head's name and
      -- its acquired identity must be read off one pattern so they cannot drift.
      (TyCon { tyConName = n, tyConOrigin = o }, args) =>
        typeOccurrencesArgs
          tab
          pol
          (orElseOpt
            (paramPolaritiesByName tab (tyTabKey o n))
            (builtinPolarities (tyTabKey o n)))
          0
          args
      -- ── #2107: ABSTRACT HEAD ⇒ INVARIANT, not the head's recorded row ───────
      -- An abstract head — a type PARAMETER of this very declaration, as `f` is in
      -- `data W f a = MkW (f a)` — records nothing anywhere, and unlike an
      -- unregistered `TyCon` head it never will: `f`'s slot polarity is not a
      -- property of `W` at all, it is whatever the head gets INSTANTIATED to at
      -- each use.  `W Ref` needs `PInv`; `W List` would be sound at `PCo`.  The
      -- declaration cannot tell them apart, so it takes the sound side and reports
      -- every occurrence reached through such a head as `PInv`.
      --
      -- THIS IS A deliberate, measured acceptance narrowing — the one place in
      -- this function that can reject a program a less conservative verdict accepts.  It is
      -- the same trade `paramVarianceGuard`'s own "this does narrow acceptance
      -- In the sound direction too" note already documents: equality is the only
      -- symmetric sound rule available without direction, and here invariance is
      -- the only sound verdict available without knowing `f`.  Cost, measured:
      -- `data W f a = MkW (f a)` at `f := List` (immutable, covariant) can no
      -- longer widen a closed effect row at `a`, though doing so would be sound.
      -- Benefit: at `f := Ref` it no longer LAUNDERS one (#2107 — a `Unit -> Unit`
      -- reader of a cell someone wrote a `<Stdout>` closure into, silently).
      -- Recovering the sound half needs a DEPENDENT polarity (`f`'s slot resolved
      -- against the mono argument actually applied at that index, at
      -- `paramVarianceGuard`) — a new `Polarity` constructor and a resolution step,
      -- not a change to this arm.
      --
      -- The count is preserved rather than fabricated: `map` over the occurrences
      -- the two sides actually report, so a parameter that does not occur here
      -- still contributes nothing.
      _ =>
        map
          ((n, (q, labels)) => (n, (polMul PInv q, labels)))
          (go pol a ++ go pol b)
    tailOccs pol labels tails = map (n => (n, (pol, labels))) tails

-- The occurrences in the arguments of an interface, whose dictionary stands at [pol].
ifaceOccurrences : PolarityIndex ->
  Polarity ->
  TyConOrigin ->
  String ->
  List Ty ->
  List (String, (Polarity, List EffAtomTy))
ifaceOccurrences tab pol origin iface args =
  typeOccurrencesArgs
    tab
    pol
    (paramPolaritiesByName tab (ifaceTabKey origin iface))
    0
    args

typeOccurrencesArgs : PolarityIndex ->
  Polarity ->
  Option (List Polarity) ->
  Int ->
  List Ty ->
  List (String, (Polarity, List EffAtomTy))
typeOccurrencesArgs tab pol headPols i0 xs0 = go i0 xs0
  where
    go _ [] = []
    go i (t :: rest) =
      typeOccurrences tab (polMul pol (polarityAtOr headPols i)) t
        ++ go (i + 1) rest

-- No occurrence at all is `PPhantom`, the join's unit.  It is published as it is,
-- so that a type in a later module composes with it as one in this module does.
joinPolarities : List Polarity -> Polarity
joinPolarities [] = PPhantom
joinPolarities (q :: rest) = joinPolaritiesGo q rest

joinPolaritiesGo : Polarity -> List Polarity -> Polarity
joinPolaritiesGo acc [] = acc
joinPolaritiesGo PInv _ = PInv
joinPolaritiesGo acc (q :: rest) = joinPolaritiesGo (polJoin acc q) rest

polJoin : Polarity -> Polarity -> Polarity
polJoin PPhantom q = q
polJoin q PPhantom = q
polJoin PCo PCo = PCo
polJoin PContra PContra = PContra
polJoin _ _ = PInv

-- A head with no row has an unknown variance, which requires equality
-- (EFFECTS-SEMANTICS §6.8); a covariant default would let a write or contravariant
-- channel through.
polarityAtOr : Option (List Polarity) -> Int -> Polarity
polarityAtOr None _ = PInv
polarityAtOr (Some pols) i = polarityAt pols i

export
payloadAstTypes : ConPayload -> List Ty
payloadAstTypes (ConPos tys) = tys
payloadAstTypes (ConNamed fields _) = map fieldTyOf fields

fieldTyOf : Field -> Ty
fieldTyOf (Field _ ty) = ty

-- Prepends, so the seed layers over
-- whatever the universe/import ladder already put in the ref rather than
-- replacing it.
-- #2112: the fixpoint runs over [allDs]; only the keys declared in [ds] are
-- kept.  When the two lists are the same list nothing is filtered.
--
-- A declaration the table ALREADY answers for is not recomputed.  The
-- cross-module chain (`declEnvRowPolarityEntries`) computed an imported
-- public wrapper's row over its OWN module, private siblings included; here
-- those siblings are out of sight (filtered from the universe), so a recompute
-- could only be more lenient, and in-round it would shadow the chain's row
-- for every own declaration composing against it.  The universe is
-- authoritative for what it holds; this seed adds only what it does not.
export
seedParamPolarityFixpointScoped : ModuleCtx -> List Decl -> List Decl -> Unit
seedParamPolarityFixpointScoped mctx ds allDs =
  let curIndex = mctx.mcCells.dataParamPolarityIdxRef.value
  let fresh = filterList (d => not (declHasPolarityEntry curIndex d)) allDs
  let full = declEnvPolarityEntriesFix curIndex fresh
  let keyIndex = tabKeyIndex (declPolarityKeys ds)
  let kept = filterList (e => tabKeyIndexHas keyIndex (fst e)) full
  pushPolarityEntries mctx kept

declHasPolarityEntry : OrdMap (List (TabKey, List Polarity)) -> Decl -> Bool
declHasPolarityEntry index d = match declPolarityKeys [d]
  [] => False
  k :: _ =>
    anyList
      (e => tabKeyEq (fst e) k)
      (optionOr [] (omLookup (tabKeyName k) index))

-- every key `declEnvPolarityEntries` would record for [ds], public or not —
-- the input-side counterpart of `polarityPublicKeys`.
declPolarityKeys : List Decl -> List TabKey
declPolarityKeys [] = []
declPolarityKeys ((DAttrib _ d) :: rest) = declPolarityKeys (d :: rest)
declPolarityKeys ((DData { dataName = n, dataOrigin = o }) :: rest) =
  tyTabKey o n :: declPolarityKeys rest
declPolarityKeys ((DNewtype { newtypeName = n, newtypeOrigin = o }) :: rest) =
  tyTabKey o n :: declPolarityKeys rest
declPolarityKeys ((DTypeAlias { tyAliasName = n, tyAliasOrigin = o }) :: rest) =
  tyTabKey o n :: declPolarityKeys rest
declPolarityKeys ((DInterface { name = n, ifaceOrigin = o, ... }) :: rest) =
  ifaceTabKey o n :: declPolarityKeys rest
declPolarityKeys (_ :: rest) = declPolarityKeys rest
# DESUGAR
(DUse false (UseGroup ("types" "tc_goals") ((mem "Predicate" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "padAnns" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true) (mem "DeclEnvModule" false) (mem "PolarityIndex" false) (mem "PolarityTable" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "builtinPolarities" false) (mem "polarityAt" false) (mem "polMul" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declEnvVisibleTo" false) (mem "ifaceTabKey" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "Windowed" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declExportsIn" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Variant" true) (mem "tabKeyEq" false) (mem "tabKeyName" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "sortOn" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "extendPolarityTable" false) (mem "indexPolarities" false) (mem "indexPolarity" false) (mem "paramPolaritiesByName" false) (mem "pushPolarityEntries" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DTypeSig true "declEnvPolarityChain" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))))))
(DFunDef false "declEnvPolarityChain" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "declEnvPolarityChain" ((PCons (PVar "m") (PVar "rest")) (PTuple (PVar "before") (PVar "pm"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "declEnvRowPolarityEntries") (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m")) (EApp (EVar "snd") (EVar "before")))) (DoExpr (EApp (EApp (EVar "declEnvPolarityChain") (EVar "rest")) (ETuple (EApp (EApp (EVar "extendPolarityTable") (EVar "entries")) (EVar "before")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "before")) (EVar "pm")))))))
(DTypeSig false "declEnvRowPolarityEntries" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "PolarityIndex") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))))
(DFunDef false "declEnvRowPolarityEntries" ((PVar "cur") (PVar "m") (PVar "tab")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "tab")) (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EApp (EApp (EVar "polarityEntriesPublicOnly") (EFieldAccess (EVar "m") "demDecls")) (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "tab")) (EFieldAccess (EVar "m") "demDecls"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "polarityEntriesPublicOnly" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "polarityEntriesPublicOnly" ((PVar "decls") (PVar "entries")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "polarityPublicKeys") (EVar "decls"))) (DoLet false false (PVar "index") (EApp (EVar "tabKeyIndex") (EVar "keys"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyIndexHas") (EVar "index")) (EApp (EVar "fst") (EVar "e"))))) (EVar "entries")))))
(DTypeSig false "polarityPublicKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "polarityPublicKeys" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "publicPolarityKeys")) (EVar "decls")))
(DTypeSig false "publicPolarityKeys" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "publicPolarityKeys" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "publicPolarityKeys") (EVar "d")))
(DFunDef false "publicPolarityKeys" ((PAs "d" (PRec "DInterface" ((rf "name" PWild)) true))) (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))))
(DFunDef false "publicPolarityKeys" ((PVar "d")) (EIf (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")) (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tabKeyIndex" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey")))))
(DFunDef false "tabKeyIndex" ((PVar "keys")) (EApp (EApp (EVar "tabKeyIndexGo") (EVar "keys")) (EVar "omEmpty")))
(DTypeSig false "tabKeyIndexGo" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))))))
(DFunDef false "tabKeyIndexGo" ((PList) (PVar "index")) (EVar "index"))
(DFunDef false "tabKeyIndexGo" ((PCons (PVar "k") (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "tabKeyName") (EVar "k"))) (DoLet false false (PVar "bucket") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "index")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "tabKeyIndexGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "k") (EVar "bucket"))) (EVar "index"))))))
(DTypeSig false "tabKeyIndexHas" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))) (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "tabKeyIndexHas" ((PVar "index") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "key"))) (EVar "index")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "bucket")))))
(DTypeSig true "declEnvPolarityEntriesFix" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "declEnvPolarityEntriesFix" ((PVar "base") (PVar "ds")) (EBlock (DoLet false false (PVar "ordered") (EApp (EVar "polarityDependencyOrder") (EVar "ds"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "base")) (EVar "ordered"))) (DoLet false false (PVar "bottom") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "PPhantom"))) (EApp (EVar "snd") (EVar "e")))))) (EVar "first"))) (DoLet false false (PVar "height") (EBinOp "+" (EBinOp "*" (ELit (LInt 3)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "e")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EApp (EVar "snd") (EVar "e")))))) (ELit (LInt 0))) (EVar "first"))) (ELit (LInt 3)))) (DoLet false false (PVar "start") (EApp (EApp (EVar "indexPolarities") (EVar "bottom")) (EVar "base"))) (DoLet false false (PVar "settled") (EApp (EApp (EApp (EApp (EVar "settlePolarities") (EApp (EVar "polarityReaders") (EVar "ordered"))) (EVar "height")) (EVar "start")) (EVar "ordered"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EMatch (EVar "settled") (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "index")) (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam (PWild) (EVar "PInv"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "start")) (EVar "key"))))))))) (EApp (EVar "declPolarityKeys") (EVar "ds"))))))
(DTypeSig false "polarityDependencyOrder" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "polarityDependencyOrder" ((PVar "ds")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "isSome") (EApp (EVar "polarityDeclInfo") (EVar "d"))))) (EVar "ds"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "polarityDeclNames") (EVar "d"))))) (EVar "named"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "adj") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "head") (PVar "used")) (EApp (EVar "polarityDeclNames") (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "known")))) (EVar "used")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "named"))) (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "fst") (EApp (EVar "polarityDeclNames") (EVar "d")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "named")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "buckets"))))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "scc")) (EVar "scc"))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "adj")))))))
(DTypeSig false "polarityDeclInfo" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "polarityDeclInfo" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "polarityDeclInfo") (EVar "d")))
(DFunDef false "polarityDeclInfo" ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "vs"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeFieldTy" (PVar "fty"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EListLit (EVar "fty"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EListLit (EVar "rhs"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DInterface" ((rf "name" (PVar "n")) (rf "supers" None) (rf "methods" None)) true)) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "superHead"))) (EVar "supers")) (EApp (EVar "polarityTysNames") (EApp (EApp (EVar "map") (EVar "methodType")) (EVar "methods")))))))
(DFunDef false "polarityDeclInfo" (PWild) (EVar "None"))
(DTypeSig false "polarityDeclNames" (TyFun (TyCon "Decl") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "polarityDeclNames" ((PVar "d")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EListLit))) (EApp (EVar "polarityDeclInfo") (EVar "d"))))
(DTypeSig false "methodType" (TyFun (TyCon "IfaceMethod") (TyCon "Ty")))
(DFunDef false "methodType" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EVar "ty"))
(DTypeSig false "polarityTysNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "polarityTysNames" ((PVar "tys")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))) (EListLit)) (EVar "tys")))
(DTypeSig false "polarityTyConNames" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "polarityTyConNames" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "a")) (EApp (EApp (EVar "polarityTyConNames") (EVar "b")) (EVar "acc"))))
(DFunDef false "polarityTyConNames" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "a")) (EApp (EApp (EVar "polarityTyConNames") (EVar "b")) (EVar "acc"))))
(DFunDef false "polarityTyConNames" ((PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "t")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "a")))) (EVar "acc")) (EVar "ts")))
(DFunDef false "polarityTyConNames" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "c")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "b") (PVar "arg")) (EApp (EApp (EVar "polarityTyConNames") (EVar "arg")) (EVar "b")))) (EVar "a")) (EFieldAccess (EVar "c") "constraintArgs")))) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc"))) (EVar "cs"))))
(DFunDef false "polarityTyConNames" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "polarityReaders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Decl"))))))
(DFunDef false "polarityReaders" ((PVar "ordered")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "at") (PVar "d"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (ETuple (EVar "at") (EVar "d")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "snd") (EApp (EVar "polarityDeclNames") (EVar "d")))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "ordered"))))
(DTypeSig false "settlePolarities" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "PolarityIndex")))))))
(DFunDef false "settlePolarities" ((PVar "readers") (PVar "fuel0") (PVar "index0") (PVar "due0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "index") (PVar "due")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "moved")) (EApp (EApp (EApp (EVar "fold") (EVar "sweep")) (ETuple (EVar "index") (EListLit))) (EVar "due"))) (DoLet false false (PVar "left") (EBinOp "-" (EVar "fuel") (EApp (EVar "listLen") (EVar "moved")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "moved")) (EApp (EVar "Some") (EVar "next")) (EIf (EBinOp "<" (EVar "left") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "left")) (EVar "next")) (EApp (EVar "readersOf") (EVar "moved"))))))))) (lgb "sweep" (clause ((PTuple (PVar "index") (PVar "moved")) (PVar "d")) (EApp (EApp (EApp (EVar "fold") (ELam ((PTuple (PVar "ix") (PVar "names")) (PVar "entry")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "ix")) (EApp (EVar "fst") (EVar "entry"))))) (DoExpr (EIf (EApp (EApp (EVar "polaritiesEq") (EVar "known")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EVar "ix") (EVar "names")) (ETuple (EApp (EApp (EVar "indexPolarity") (EVar "ix")) (EVar "entry")) (EBinOp "::" (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "entry"))) (EVar "names")))))))) (ETuple (EVar "index") (EVar "moved"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "index")) (EListLit (EVar "d")))))) (lgb "readersOf" (clause ((PVar "names")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "distinct") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "readers"))))) (EVar "names"))))))) (lgb "distinct" (clause ((PCons (PTuple (PVar "a") (PVar "d")) (PCons (PTuple (PVar "b") (PVar "e")) (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "distinct") (EBinOp "::" (ETuple (EVar "b") (EVar "e")) (EVar "rest"))) (EBinOp "::" (ETuple (EVar "a") (EVar "d")) (EApp (EVar "distinct") (EBinOp "::" (ETuple (EVar "b") (EVar "e")) (EVar "rest")))))) (clause ((PVar "rest")) (EVar "rest")))) (EApp (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "index0")) (EVar "due0"))))
(DTypeSig false "polaritiesEq" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Bool"))))
(DFunDef false "polaritiesEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "polaritiesEq" ((PCons (PVar "q1") (PVar "r1")) (PCons (PVar "q2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "polarityEq") (EVar "q1")) (EVar "q2")) (EApp (EApp (EVar "polaritiesEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "polaritiesEq" (PWild PWild) (EVar "False"))
(DTypeSig false "polarityEq" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Bool"))))
(DFunDef false "polarityEq" ((PCon "PCo") (PCon "PCo")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PContra") (PCon "PContra")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PInv") (PCon "PInv")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PPhantom") (PCon "PPhantom")) (EVar "True"))
(DFunDef false "polarityEq" (PWild PWild) (EVar "False"))
(DTypeSig false "declEnvPolarityEntries" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "declEnvPolarityEntries" (PWild (PList)) (EListLit))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "tab")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o")) (rf "dataExtern" (PVar "ext"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "dataParamPolarities") (EVar "tab")) (EVar "ext")) (EVar "ps")) (EVar "ks")) (EVar "vs")))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "ps")) (EVar "ks")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "ps")) (EVar "ks")) (EListLit (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EVar "ConPos") (EListLit (EVar "rhs")))))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "typarams" (PVar "ps")) (rf "typaramKinds" (PVar "ks")) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" (PVar "o"))) true) (PVar "rest"))) (EBlock (DoLet false false (PVar "superOccurrences") (EApp (EApp (EVar "flatMap") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceOccurrences") (EVar "tab")) (EVar "PCo")) (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")) (EApp (EApp (EVar "map") (EVar "TyVar")) (EFieldAccess (EVar "s") "superParams"))))) (EVar "supers"))) (DoLet false false (PVar "methodOccurrences") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "PCo")) (EApp (EVar "methodType") (EVar "m"))))) (EVar "methods"))) (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "paramPolaritiesFrom") (EVar "ps")) (EVar "ks")) (EBinOp "++" (EVar "superOccurrences") (EVar "methodOccurrences"))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "tab")) (EVar "rest")))
(DTypeSig false "inferParamPolarities" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "inferParamPolarities" ((PVar "tab") (PVar "params") (PVar "anns") (PVar "variants")) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants"))) (DoLet false false (PVar "occurrences") (EIf (EApp (EVar "isEmptyL") (EVar "params")) (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "PCo"))) (EVar "fieldTys")))) (DoExpr (EApp (EApp (EApp (EVar "paramPolaritiesFrom") (EVar "params")) (EVar "anns")) (EVar "occurrences")))))
(DTypeSig false "paramPolaritiesFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))) (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesFrom" ((PVar "params") (PVar "anns") (PVar "found")) (EBlock (DoLet false false (PVar "occurrences") (EApp (EVar "occurrencePolarities") (EVar "found"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "pk")) (EMatch (EApp (EVar "snd") (EVar "pk")) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EVar "PInv")) (arm PWild () (EApp (EVar "joinPolarities") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "fst") (EVar "pk"))) (EVar "occurrences")))))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))))
(DTypeSig false "dataParamPolarities" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Polarity"))))))))
(DFunDef false "dataParamPolarities" ((PVar "tab") (PVar "isExtern") (PVar "params") (PVar "anns") (PVar "variants")) (EIf (EVar "isExtern") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "PInv"))) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "params")) (EVar "anns")) (EVar "variants"))))
(DTypeSig true "variantPayload" (TyFun (TyCon "Variant") (TyCon "ConPayload")))
(DFunDef false "variantPayload" ((PCon "Variant" PWild (PVar "payload"))) (EVar "payload"))
(DTypeSig false "occurrencePolarities" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "occurrencePolarities" ((PVar "found")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "n") (PTuple (PVar "pol") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "pol") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "found"))))
(DTypeSig true "paramOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "String") (TyFun (TyCon "Polarity") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))
(DFunDef false "paramOccurrences" ((PVar "tab") (PVar "p") (PVar "pol") (PVar "t")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "n") (PVar "occurrence"))) (EIf (EBinOp "==" (EVar "n") (EVar "p")) (EApp (EVar "Some") (EVar "occurrence")) (EVar "None")))) (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "pol")) (EVar "t"))))
(DTypeSig false "typeOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))
(DFunDef false "typeOccurrences" ((PVar "tab") (PVar "pol0") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "pol") (PCon "TyVar" (PVar "n"))) (EListLit (ETuple (EVar "n") (ETuple (EVar "pol") (EListLit))))) (clause (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit)) (clause ((PVar "pol") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "pol")) (EVar "PContra"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "b")))) (clause ((PVar "pol") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "pol"))) (EVar "ts"))) (clause ((PVar "pol") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "tailOccs") (EVar "pol")) (EVar "labels")) (EVar "tails")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t")))) (clause ((PVar "pol") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceOccurrences") (EVar "tab")) (EApp (EApp (EVar "polMul") (EVar "pol")) (EVar "PContra"))) (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintArgs")))) (EVar "cs")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t")))) (clause ((PVar "pol") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EApp (EApp (EApp (EVar "tailOccs") (EVar "pol")) (EVar "labels")) (EVar "tails"))) (clause (PWild (PCon "TyAuth" PWild PWild)) (EListLit)) (clause ((PVar "pol") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t"))) (clause ((PVar "pol") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t"))) (clause ((PVar "pol") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeOccurrencesArgs") (EVar "tab")) (EVar "pol")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "paramPolaritiesByName") (EVar "tab")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EApp (EVar "builtinPolarities") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (ELit (LInt 0))) (EVar "args"))) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "q") (PVar "labels")))) (ETuple (EVar "n") (ETuple (EApp (EApp (EVar "polMul") (EVar "PInv")) (EVar "q")) (EVar "labels"))))) (EBinOp "++" (EApp (EApp (EVar "go") (EVar "pol")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "b")))))))) (lgb "tailOccs" (clause ((PVar "pol") (PVar "labels") (PVar "tails")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "pol") (EVar "labels"))))) (EVar "tails"))))) (EApp (EApp (EVar "go") (EVar "pol0")) (EVar "x0"))))
(DTypeSig false "ifaceOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))))
(DFunDef false "ifaceOccurrences" ((PVar "tab") (PVar "pol") (PVar "origin") (PVar "iface") (PVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "typeOccurrencesArgs") (EVar "tab")) (EVar "pol")) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "tab")) (EApp (EApp (EVar "ifaceTabKey") (EVar "origin")) (EVar "iface")))) (ELit (LInt 0))) (EVar "args")))
(DTypeSig false "typeOccurrencesArgs" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))))
(DFunDef false "typeOccurrencesArgs" ((PVar "tab") (PVar "pol") (PVar "headPols") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EApp (EApp (EVar "polMul") (EVar "pol")) (EApp (EApp (EVar "polarityAtOr") (EVar "headPols")) (EVar "i")))) (EVar "t")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "joinPolarities" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Polarity")))
(DFunDef false "joinPolarities" ((PList)) (EVar "PPhantom"))
(DFunDef false "joinPolarities" ((PCons (PVar "q") (PVar "rest"))) (EApp (EApp (EVar "joinPolaritiesGo") (EVar "q")) (EVar "rest")))
(DTypeSig false "joinPolaritiesGo" (TyFun (TyCon "Polarity") (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Polarity"))))
(DFunDef false "joinPolaritiesGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinPolaritiesGo" ((PCon "PInv") PWild) (EVar "PInv"))
(DFunDef false "joinPolaritiesGo" ((PVar "acc") (PCons (PVar "q") (PVar "rest"))) (EApp (EApp (EVar "joinPolaritiesGo") (EApp (EApp (EVar "polJoin") (EVar "acc")) (EVar "q"))) (EVar "rest")))
(DTypeSig false "polJoin" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Polarity"))))
(DFunDef false "polJoin" ((PCon "PPhantom") (PVar "q")) (EVar "q"))
(DFunDef false "polJoin" ((PVar "q") (PCon "PPhantom")) (EVar "q"))
(DFunDef false "polJoin" ((PCon "PCo") (PCon "PCo")) (EVar "PCo"))
(DFunDef false "polJoin" ((PCon "PContra") (PCon "PContra")) (EVar "PContra"))
(DFunDef false "polJoin" (PWild PWild) (EVar "PInv"))
(DTypeSig false "polarityAtOr" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAtOr" ((PCon "None") PWild) (EVar "PInv"))
(DFunDef false "polarityAtOr" ((PCon "Some" (PVar "pols")) (PVar "i")) (EApp (EApp (EVar "polarityAt") (EVar "pols")) (EVar "i")))
(DTypeSig true "payloadAstTypes" (TyFun (TyCon "ConPayload") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "payloadAstTypes" ((PCon "ConPos" (PVar "tys"))) (EVar "tys"))
(DFunDef false "payloadAstTypes" ((PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EVar "map") (EVar "fieldTyOf")) (EVar "fields")))
(DTypeSig false "fieldTyOf" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTyOf" ((PCon "Field" PWild (PVar "ty"))) (EVar "ty"))
(DTypeSig true "seedParamPolarityFixpointScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "seedParamPolarityFixpointScoped" ((PVar "mctx") (PVar "ds") (PVar "allDs")) (EBlock (DoLet false false (PVar "curIndex") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "declHasPolarityEntry") (EVar "curIndex")) (EVar "d"))))) (EVar "allDs"))) (DoLet false false (PVar "full") (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "curIndex")) (EVar "fresh"))) (DoLet false false (PVar "keyIndex") (EApp (EVar "tabKeyIndex") (EApp (EVar "declPolarityKeys") (EVar "ds")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyIndexHas") (EVar "keyIndex")) (EApp (EVar "fst") (EVar "e"))))) (EVar "full"))) (DoExpr (EApp (EApp (EVar "pushPolarityEntries") (EVar "mctx")) (EVar "kept")))))
(DTypeSig false "declHasPolarityEntry" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declHasPolarityEntry" ((PVar "index") (PVar "d")) (EMatch (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "k") PWild) () (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "fst") (EVar "e"))) (EVar "k")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "k"))) (EVar "index")))))))
(DTypeSig false "declPolarityKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "declPolarityKeys" ((PList)) (EListLit))
(DFunDef false "declPolarityKeys" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declPolarityKeys") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "ifaceOrigin" (PVar "o"))) true) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons PWild (PVar "rest"))) (EApp (EVar "declPolarityKeys") (EVar "rest")))
# MARK
(DUse false (UseGroup ("types" "tc_goals") ((mem "Predicate" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "padAnns" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true) (mem "DeclEnvModule" false) (mem "PolarityIndex" false) (mem "PolarityTable" false))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "builtinPolarities" false) (mem "polarityAt" false) (mem "polMul" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declEnvVisibleTo" false) (mem "ifaceTabKey" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "Windowed" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "declExportsIn" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Variant" true) (mem "tabKeyEq" false) (mem "tabKeyName" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "sortOn" false))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "extendPolarityTable" false) (mem "indexPolarities" false) (mem "indexPolarity" false) (mem "paramPolaritiesByName" false) (mem "pushPolarityEntries" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DTypeSig true "declEnvPolarityChain" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))))))
(DFunDef false "declEnvPolarityChain" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "declEnvPolarityChain" ((PCons (PVar "m") (PVar "rest")) (PTuple (PVar "before") (PVar "pm"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EVar "declEnvRowPolarityEntries") (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m")) (EApp (EVar "snd") (EVar "before")))) (DoExpr (EApp (EApp (EVar "declEnvPolarityChain") (EVar "rest")) (ETuple (EApp (EApp (EVar "extendPolarityTable") (EVar "entries")) (EVar "before")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "before")) (EVar "pm")))))))
(DTypeSig false "declEnvRowPolarityEntries" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "PolarityIndex") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))))
(DFunDef false "declEnvRowPolarityEntries" ((PVar "cur") (PVar "m") (PVar "tab")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "tab")) (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EApp (EApp (EVar "polarityEntriesPublicOnly") (EFieldAccess (EVar "m") "demDecls")) (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "tab")) (EFieldAccess (EVar "m") "demDecls"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "polarityEntriesPublicOnly" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "polarityEntriesPublicOnly" ((PVar "decls") (PVar "entries")) (EBlock (DoLet false false (PVar "keys") (EApp (EVar "polarityPublicKeys") (EVar "decls"))) (DoLet false false (PVar "index") (EApp (EVar "tabKeyIndex") (EVar "keys"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyIndexHas") (EMethodRef "index")) (EApp (EVar "fst") (EVar "e"))))) (EVar "entries")))))
(DTypeSig false "polarityPublicKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "polarityPublicKeys" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "publicPolarityKeys")) (EVar "decls")))
(DTypeSig false "publicPolarityKeys" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "publicPolarityKeys" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "publicPolarityKeys") (EVar "d")))
(DFunDef false "publicPolarityKeys" ((PAs "d" (PRec "DInterface" ((rf "name" PWild)) true))) (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))))
(DFunDef false "publicPolarityKeys" ((PVar "d")) (EIf (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")) (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tabKeyIndex" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey")))))
(DFunDef false "tabKeyIndex" ((PVar "keys")) (EApp (EApp (EVar "tabKeyIndexGo") (EVar "keys")) (EVar "omEmpty")))
(DTypeSig false "tabKeyIndexGo" (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))))))
(DFunDef false "tabKeyIndexGo" ((PList) (PVar "index")) (EMethodRef "index"))
(DFunDef false "tabKeyIndexGo" ((PCons (PVar "k") (PVar "rest")) (PVar "index")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "tabKeyName") (EVar "k"))) (DoLet false false (PVar "bucket") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EMethodRef "index")) (arm (PCon "Some" (PVar "b")) () (EVar "b")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "tabKeyIndexGo") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "k") (EVar "bucket"))) (EMethodRef "index"))))))
(DTypeSig false "tabKeyIndexHas" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TabKey"))) (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "tabKeyIndexHas" ((PVar "index") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "key"))) (EMethodRef "index")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "bucket")) () (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "bucket")))))
(DTypeSig true "declEnvPolarityEntriesFix" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "declEnvPolarityEntriesFix" ((PVar "base") (PVar "ds")) (EBlock (DoLet false false (PVar "ordered") (EApp (EVar "polarityDependencyOrder") (EVar "ds"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "base")) (EVar "ordered"))) (DoLet false false (PVar "bottom") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "PPhantom"))) (EApp (EVar "snd") (EVar "e")))))) (EVar "first"))) (DoLet false false (PVar "height") (EBinOp "+" (EBinOp "*" (ELit (LInt 3)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "e")) (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EApp (EVar "snd") (EVar "e")))))) (ELit (LInt 0))) (EVar "first"))) (ELit (LInt 3)))) (DoLet false false (PVar "start") (EApp (EApp (EVar "indexPolarities") (EVar "bottom")) (EVar "base"))) (DoLet false false (PVar "settled") (EApp (EApp (EApp (EApp (EVar "settlePolarities") (EApp (EVar "polarityReaders") (EVar "ordered"))) (EVar "height")) (EVar "start")) (EVar "ordered"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "key")) (ETuple (EVar "key") (EMatch (EVar "settled") (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EMethodRef "index")) (EVar "key")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "PInv"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "start")) (EVar "key"))))))))) (EApp (EVar "declPolarityKeys") (EVar "ds"))))))
(DTypeSig false "polarityDependencyOrder" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "polarityDependencyOrder" ((PVar "ds")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "isSome") (EApp (EVar "polarityDeclInfo") (EVar "d"))))) (EVar "ds"))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "polarityDeclNames") (EVar "d"))))) (EVar "named"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "adj") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EBlock (DoLet false false (PTuple (PVar "head") (PVar "used")) (EApp (EVar "polarityDeclNames") (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "head")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "known")))) (EVar "used")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "head")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "named"))) (DoLet false false (PVar "buckets") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "fst") (EApp (EVar "polarityDeclNames") (EVar "d")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "named")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "buckets"))))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "scc")) (EVar "scc"))) (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "adj")))))))
(DTypeSig false "polarityDeclInfo" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "polarityDeclInfo" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "polarityDeclInfo") (EVar "d")))
(DFunDef false "polarityDeclInfo" ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "vs"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeFieldTy" (PVar "fty"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EListLit (EVar "fty"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "polarityTysNames") (EListLit (EVar "rhs"))))))
(DFunDef false "polarityDeclInfo" ((PRec "DInterface" ((rf "name" (PVar "n")) (rf "supers" None) (rf "methods" None)) true)) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "superHead"))) (EVar "supers")) (EApp (EVar "polarityTysNames") (EApp (EApp (EMethodRef "map") (EVar "methodType")) (EVar "methods")))))))
(DFunDef false "polarityDeclInfo" (PWild) (EVar "None"))
(DTypeSig false "polarityDeclNames" (TyFun (TyCon "Decl") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "polarityDeclNames" ((PVar "d")) (EApp (EApp (EVar "optionOr") (ETuple (ELit (LString "")) (EListLit))) (EApp (EVar "polarityDeclInfo") (EVar "d"))))
(DTypeSig false "methodType" (TyFun (TyCon "IfaceMethod") (TyCon "Ty")))
(DFunDef false "methodType" ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EVar "ty"))
(DTypeSig false "polarityTysNames" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "polarityTysNames" ((PVar "tys")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))) (EListLit)) (EVar "tys")))
(DTypeSig false "polarityTyConNames" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "polarityTyConNames" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false) (PVar "acc")) (EBinOp "::" (EVar "n") (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyApp" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "a")) (EApp (EApp (EVar "polarityTyConNames") (EVar "b")) (EVar "acc"))))
(DFunDef false "polarityTyConNames" ((PCon "TyFun" (PVar "a") (PVar "b")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "a")) (EApp (EApp (EVar "polarityTyConNames") (EVar "b")) (EVar "acc"))))
(DFunDef false "polarityTyConNames" ((PCon "TyTuple" (PVar "ts")) (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "t")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "a")))) (EVar "acc")) (EVar "ts")))
(DFunDef false "polarityTyConNames" ((PCon "TyEffect" PWild PWild (PVar "t")) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyConstrained" (PVar "cs") (PVar "t")) (PVar "acc")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "c")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "b") (PVar "arg")) (EApp (EApp (EVar "polarityTyConNames") (EVar "arg")) (EVar "b")))) (EVar "a")) (EFieldAccess (EVar "c") "constraintArgs")))) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc"))) (EVar "cs"))))
(DFunDef false "polarityTyConNames" ((PCon "TyNamed" PWild (PVar "t") PWild) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((PCon "TyQual" (PVar "t") PWild PWild) (PVar "acc")) (EApp (EApp (EVar "polarityTyConNames") (EVar "t")) (EVar "acc")))
(DFunDef false "polarityTyConNames" ((POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)) (PVar "acc")) (EVar "acc"))
(DTypeSig false "polarityReaders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Decl"))))))
(DFunDef false "polarityReaders" ((PVar "ordered")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "at") (PVar "d"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (ETuple (EVar "at") (EVar "d")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EApp (EVar "snd") (EApp (EVar "polarityDeclNames") (EVar "d")))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "ordered"))))
(DTypeSig false "settlePolarities" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Decl")))) (TyFun (TyCon "Int") (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "PolarityIndex")))))))
(DFunDef false "settlePolarities" ((PVar "readers") (PVar "fuel0") (PVar "index0") (PVar "due0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "index") (PVar "due")) (EBlock (DoLet false false (PTuple (PVar "next") (PVar "moved")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "sweep")) (ETuple (EMethodRef "index") (EListLit))) (EVar "due"))) (DoLet false false (PVar "left") (EBinOp "-" (EVar "fuel") (EApp (EVar "listLen") (EVar "moved")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "moved")) (EApp (EVar "Some") (EVar "next")) (EIf (EBinOp "<" (EVar "left") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EVar "left")) (EVar "next")) (EApp (EVar "readersOf") (EVar "moved"))))))))) (lgb "sweep" (clause ((PTuple (PVar "index") (PVar "moved")) (PVar "d")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PTuple (PVar "ix") (PVar "names")) (PVar "entry")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "ix")) (EApp (EVar "fst") (EVar "entry"))))) (DoExpr (EIf (EApp (EApp (EVar "polaritiesEq") (EVar "known")) (EApp (EVar "snd") (EVar "entry"))) (ETuple (EVar "ix") (EVar "names")) (ETuple (EApp (EApp (EVar "indexPolarity") (EVar "ix")) (EVar "entry")) (EBinOp "::" (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "entry"))) (EVar "names")))))))) (ETuple (EMethodRef "index") (EVar "moved"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EMethodRef "index")) (EListLit (EVar "d")))))) (lgb "readersOf" (clause ((PVar "names")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "distinct") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "readers"))))) (EVar "names"))))))) (lgb "distinct" (clause ((PCons (PTuple (PVar "a") (PVar "d")) (PCons (PTuple (PVar "b") (PVar "e")) (PVar "rest")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EVar "distinct") (EBinOp "::" (ETuple (EVar "b") (EVar "e")) (EVar "rest"))) (EBinOp "::" (ETuple (EVar "a") (EVar "d")) (EApp (EVar "distinct") (EBinOp "::" (ETuple (EVar "b") (EVar "e")) (EVar "rest")))))) (clause ((PVar "rest")) (EVar "rest")))) (EApp (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "index0")) (EVar "due0"))))
(DTypeSig false "polaritiesEq" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Bool"))))
(DFunDef false "polaritiesEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "polaritiesEq" ((PCons (PVar "q1") (PVar "r1")) (PCons (PVar "q2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "polarityEq") (EVar "q1")) (EVar "q2")) (EApp (EApp (EVar "polaritiesEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "polaritiesEq" (PWild PWild) (EVar "False"))
(DTypeSig false "polarityEq" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Bool"))))
(DFunDef false "polarityEq" ((PCon "PCo") (PCon "PCo")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PContra") (PCon "PContra")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PInv") (PCon "PInv")) (EVar "True"))
(DFunDef false "polarityEq" ((PCon "PPhantom") (PCon "PPhantom")) (EVar "True"))
(DFunDef false "polarityEq" (PWild PWild) (EVar "False"))
(DTypeSig false "declEnvPolarityEntries" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "declEnvPolarityEntries" (PWild (PList)) (EListLit))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "tab")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o")) (rf "dataExtern" (PVar "ext"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "dataParamPolarities") (EVar "tab")) (EVar "ext")) (EVar "ps")) (EVar "ks")) (EVar "vs")))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "ps")) (EVar "ks")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "ps")) (EVar "ks")) (EListLit (EApp (EApp (EVar "Variant") (EVar "n")) (EApp (EVar "ConPos") (EListLit (EVar "rhs")))))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "typarams" (PVar "ps")) (rf "typaramKinds" (PVar "ks")) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" (PVar "o"))) true) (PVar "rest"))) (EBlock (DoLet false false (PVar "superOccurrences") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceOccurrences") (EVar "tab")) (EVar "PCo")) (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")) (EApp (EApp (EMethodRef "map") (EVar "TyVar")) (EFieldAccess (EVar "s") "superParams"))))) (EVar "supers"))) (DoLet false false (PVar "methodOccurrences") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "PCo")) (EApp (EVar "methodType") (EVar "m"))))) (EVar "methods"))) (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "paramPolaritiesFrom") (EVar "ps")) (EVar "ks")) (EBinOp "++" (EVar "superOccurrences") (EVar "methodOccurrences"))))) (DoExpr (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "declEnvPolarityEntries") (EApp (EApp (EVar "indexPolarity") (EVar "tab")) (EVar "entry"))) (EVar "rest"))))))
(DFunDef false "declEnvPolarityEntries" ((PVar "tab") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "declEnvPolarityEntries") (EVar "tab")) (EVar "rest")))
(DTypeSig false "inferParamPolarities" (TyFun (TyCon "PolarityIndex") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "inferParamPolarities" ((PVar "tab") (PVar "params") (PVar "anns") (PVar "variants")) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants"))) (DoLet false false (PVar "occurrences") (EIf (EApp (EVar "isEmptyL") (EVar "params")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "PCo"))) (EVar "fieldTys")))) (DoExpr (EApp (EApp (EApp (EVar "paramPolaritiesFrom") (EVar "params")) (EVar "anns")) (EVar "occurrences")))))
(DTypeSig false "paramPolaritiesFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))) (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DFunDef false "paramPolaritiesFrom" ((PVar "params") (PVar "anns") (PVar "found")) (EBlock (DoLet false false (PVar "occurrences") (EApp (EVar "occurrencePolarities") (EVar "found"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "pk")) (EMatch (EApp (EVar "snd") (EVar "pk")) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EVar "PInv")) (arm PWild () (EApp (EVar "joinPolarities") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "fst") (EVar "pk"))) (EVar "occurrences")))))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))))
(DTypeSig false "dataParamPolarities" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "Polarity"))))))))
(DFunDef false "dataParamPolarities" ((PVar "tab") (PVar "isExtern") (PVar "params") (PVar "anns") (PVar "variants")) (EIf (EVar "isExtern") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "PInv"))) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "inferParamPolarities") (EVar "tab")) (EVar "params")) (EVar "anns")) (EVar "variants"))))
(DTypeSig true "variantPayload" (TyFun (TyCon "Variant") (TyCon "ConPayload")))
(DFunDef false "variantPayload" ((PCon "Variant" PWild (PVar "payload"))) (EVar "payload"))
(DTypeSig false "occurrencePolarities" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Polarity")))))
(DFunDef false "occurrencePolarities" ((PVar "found")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "n") (PTuple (PVar "pol") PWild))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "pol") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverseL") (EVar "found"))))
(DTypeSig true "paramOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "String") (TyFun (TyCon "Polarity") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))
(DFunDef false "paramOccurrences" ((PVar "tab") (PVar "p") (PVar "pol") (PVar "t")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "n") (PVar "occurrence"))) (EIf (EBinOp "==" (EVar "n") (EVar "p")) (EApp (EVar "Some") (EVar "occurrence")) (EVar "None")))) (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "pol")) (EVar "t"))))
(DTypeSig false "typeOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))
(DFunDef false "typeOccurrences" ((PVar "tab") (PVar "pol0") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "pol") (PCon "TyVar" (PVar "n"))) (EListLit (ETuple (EVar "n") (ETuple (EVar "pol") (EListLit))))) (clause (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit)) (clause ((PVar "pol") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "go") (EApp (EApp (EVar "polMul") (EVar "pol")) (EVar "PContra"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "b")))) (clause ((PVar "pol") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EVar "pol"))) (EVar "ts"))) (clause ((PVar "pol") (PCon "TyEffect" (PVar "labels") (PVar "tails") (PVar "t"))) (EBinOp "++" (EApp (EApp (EApp (EVar "tailOccs") (EVar "pol")) (EVar "labels")) (EVar "tails")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t")))) (clause ((PVar "pol") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EApp (EVar "ifaceOccurrences") (EVar "tab")) (EApp (EApp (EVar "polMul") (EVar "pol")) (EVar "PContra"))) (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintArgs")))) (EVar "cs")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t")))) (clause ((PVar "pol") (PCon "TyRow" (PVar "labels") (PVar "tails") PWild)) (EApp (EApp (EApp (EVar "tailOccs") (EVar "pol")) (EVar "labels")) (EVar "tails"))) (clause (PWild (PCon "TyAuth" PWild PWild)) (EListLit)) (clause ((PVar "pol") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t"))) (clause ((PVar "pol") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "t"))) (clause ((PVar "pol") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "typeOccurrencesArgs") (EVar "tab")) (EVar "pol")) (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "paramPolaritiesByName") (EVar "tab")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EApp (EVar "builtinPolarities") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (ELit (LInt 0))) (EVar "args"))) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "q") (PVar "labels")))) (ETuple (EVar "n") (ETuple (EApp (EApp (EVar "polMul") (EVar "PInv")) (EVar "q")) (EVar "labels"))))) (EBinOp "++" (EApp (EApp (EVar "go") (EVar "pol")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "pol")) (EVar "b")))))))) (lgb "tailOccs" (clause ((PVar "pol") (PVar "labels") (PVar "tails")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "pol") (EVar "labels"))))) (EVar "tails"))))) (EApp (EApp (EVar "go") (EVar "pol0")) (EVar "x0"))))
(DTypeSig false "ifaceOccurrences" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))))
(DFunDef false "ifaceOccurrences" ((PVar "tab") (PVar "pol") (PVar "origin") (PVar "iface") (PVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "typeOccurrencesArgs") (EVar "tab")) (EVar "pol")) (EApp (EApp (EVar "paramPolaritiesByName") (EVar "tab")) (EApp (EApp (EVar "ifaceTabKey") (EVar "origin")) (EVar "iface")))) (ELit (LInt 0))) (EVar "args")))
(DTypeSig false "typeOccurrencesArgs" (TyFun (TyCon "PolarityIndex") (TyFun (TyCon "Polarity") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))))))))
(DFunDef false "typeOccurrencesArgs" ((PVar "tab") (PVar "pol") (PVar "headPols") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "t") (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "typeOccurrences") (EVar "tab")) (EApp (EApp (EVar "polMul") (EVar "pol")) (EApp (EApp (EVar "polarityAtOr") (EVar "headPols")) (EVar "i")))) (EVar "t")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "joinPolarities" (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Polarity")))
(DFunDef false "joinPolarities" ((PList)) (EVar "PPhantom"))
(DFunDef false "joinPolarities" ((PCons (PVar "q") (PVar "rest"))) (EApp (EApp (EVar "joinPolaritiesGo") (EVar "q")) (EVar "rest")))
(DTypeSig false "joinPolaritiesGo" (TyFun (TyCon "Polarity") (TyFun (TyApp (TyCon "List") (TyCon "Polarity")) (TyCon "Polarity"))))
(DFunDef false "joinPolaritiesGo" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "joinPolaritiesGo" ((PCon "PInv") PWild) (EVar "PInv"))
(DFunDef false "joinPolaritiesGo" ((PVar "acc") (PCons (PVar "q") (PVar "rest"))) (EApp (EApp (EVar "joinPolaritiesGo") (EApp (EApp (EVar "polJoin") (EVar "acc")) (EVar "q"))) (EVar "rest")))
(DTypeSig false "polJoin" (TyFun (TyCon "Polarity") (TyFun (TyCon "Polarity") (TyCon "Polarity"))))
(DFunDef false "polJoin" ((PCon "PPhantom") (PVar "q")) (EVar "q"))
(DFunDef false "polJoin" ((PVar "q") (PCon "PPhantom")) (EVar "q"))
(DFunDef false "polJoin" ((PCon "PCo") (PCon "PCo")) (EVar "PCo"))
(DFunDef false "polJoin" ((PCon "PContra") (PCon "PContra")) (EVar "PContra"))
(DFunDef false "polJoin" (PWild PWild) (EVar "PInv"))
(DTypeSig false "polarityAtOr" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Int") (TyCon "Polarity"))))
(DFunDef false "polarityAtOr" ((PCon "None") PWild) (EVar "PInv"))
(DFunDef false "polarityAtOr" ((PCon "Some" (PVar "pols")) (PVar "i")) (EApp (EApp (EVar "polarityAt") (EVar "pols")) (EVar "i")))
(DTypeSig true "payloadAstTypes" (TyFun (TyCon "ConPayload") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "payloadAstTypes" ((PCon "ConPos" (PVar "tys"))) (EVar "tys"))
(DFunDef false "payloadAstTypes" ((PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EMethodRef "map") (EVar "fieldTyOf")) (EVar "fields")))
(DTypeSig false "fieldTyOf" (TyFun (TyCon "Field") (TyCon "Ty")))
(DFunDef false "fieldTyOf" ((PCon "Field" PWild (PVar "ty"))) (EVar "ty"))
(DTypeSig true "seedParamPolarityFixpointScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "seedParamPolarityFixpointScoped" ((PVar "mctx") (PVar "ds") (PVar "allDs")) (EBlock (DoLet false false (PVar "curIndex") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamPolarityIdxRef") "value")) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "declHasPolarityEntry") (EVar "curIndex")) (EVar "d"))))) (EVar "allDs"))) (DoLet false false (PVar "full") (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "curIndex")) (EVar "fresh"))) (DoLet false false (PVar "keyIndex") (EApp (EVar "tabKeyIndex") (EApp (EVar "declPolarityKeys") (EVar "ds")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyIndexHas") (EVar "keyIndex")) (EApp (EVar "fst") (EVar "e"))))) (EVar "full"))) (DoExpr (EApp (EApp (EVar "pushPolarityEntries") (EVar "mctx")) (EVar "kept")))))
(DTypeSig false "declHasPolarityEntry" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declHasPolarityEntry" ((PVar "index") (PVar "d")) (EMatch (EApp (EVar "declPolarityKeys") (EListLit (EVar "d"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "k") PWild) () (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "fst") (EVar "e"))) (EVar "k")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "k"))) (EMethodRef "index")))))))
(DTypeSig false "declPolarityKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "declPolarityKeys" ((PList)) (EListLit))
(DFunDef false "declPolarityKeys" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "declPolarityKeys") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "ifaceOrigin" (PVar "o"))) true) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")) (EApp (EVar "declPolarityKeys") (EVar "rest"))))
(DFunDef false "declPolarityKeys" ((PCons PWild (PVar "rest"))) (EApp (EVar "declPolarityKeys") (EVar "rest")))
