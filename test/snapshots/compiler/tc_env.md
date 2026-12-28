# META
source_lines=4744
stages=DESUGAR,MARK
# SOURCE
-- tc_env: construction of `ImplEnv`, `ClassEnv`, `MethodEnv` and lookup in every declaration
-- envelope (`DataEnv`, `DeclEnvs`: accessors, visibility, the reach/import index and the import
-- site it finds (`importLocFor`), the export and definer tables; their construction from
-- declarations is `tc_decls`), the identity keys (including the built-in classes' spellings and
-- references, `builtinClassName`, `builtinIfaceRef`), the imported-binding rows
-- (`importedBindings`), the alias table's two ordinal projections
-- (`aliasUniverseAt`, `aliasOwnAt`), and the term environment (`TcEnv` extension and lookup);
-- which names an import makes visible is `tc_scope`.
--
-- Spec: DICT section 8 (identity-keyed tables).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_diag`, `tc_scope`,
-- `tc_unify`, `tc_decls_variance`, `tc_decls_types`, `tc_decls`, `tc_foreign`, `tc_solve_givens`,
-- `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_mono.{
  argMentions, entryHeadMatches, headTyconTy, matchTyMonos, nthTy, schemeIds,
  tyAppSpine, tyVarNames
}
import types.tc_state.{
  builtinCtors,
  emptyClassEnv,
  emptyDataEnv,
  emptyDeclEnvSeedAcc,
  emptyImplEnv,
  emptyMethodEnv,
}
import frontend.ast.{
  methodLevelConstraints, ImplSource, implIfaceLoc, Constraint(..), DataVis(..),
  BinderId, Decl(..), Expr(..), FunClause(..), Ident(..), IfaceMethod(..),
  ImplMethod(..), KindAnn(..), LetBind(..), Loc(..), Ns(..), Pat(..),
  Require(..), Super(..), TabKey(..), Ty(..), TyConOrigin(..), UseMember(..),
  UsePath(..), Variant(..), identOriginFold, identOriginOf, lookupTab,
  mapTyFull, mkIdent, orElseLoc, sameTyConHead, tabKeyEq, tabKeyName, tabKeyOf,
  tyConBuiltin, variantFieldTys, useMemberLocal, useMemberOrigin
}
import types.repr.{IfaceRef(..), Mono(..), Scheme(..), normalize, tupleTagArity}
import types.effect_param_decode.{domainTop}
import types.effect_domain.{Param(..)}
import types.effect_rows.{EffLabel(..), labelKey}
import types.effect_infer.{AlphaBinder(..)}
import types.tc_types.{
  AliasTable(..),
  CeRow(..),
  ClassEnv(..),
  DeclEnvAcc(..),
  DeclEnvModule(..),
  DeclEnvs(..),
  EnvBinding(..),
  GraphCtx(..),
  ImplAcc(..),
  ImplEnv(..),
  ImplRow(..),
  ImplScope(..),
  ImplUniverse(..),
  InstRef(..),
  KeyEntry(..),
  Kind(..),
  MethodEnv(..),
  MethodPredicateSlot(..),
  MethodRow(..),
  MethodSchemeRow(..),
  ModuleCtx(..),
  RecordInfo(..),
  TcEnv(..),
  ValueScheme(..),
  AliasDecl,
  CDeclared,
  BuiltinClass(..),
  dynFor,
  MethodEntry,
}
import frontend.visibility.{
  ExportView(..),
  carriedPaths,
  carriedRows,
  carriedUnder,
  directUnder,
  isWildPath,
  namesWritten,
  settledNames,
  nsIfaceMethods,
  nsValues,
  plainUsePaths,
  subjectOf,
  viewFor,
  useModId,
  pubUsePaths,
  declExportsIn,
  declExportsCtors,
  nsInterfaces,
  nsTypes,
}
import support.name_index.{niFromPairs, niLookup}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omFromPairs,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omMapValues,
  omSize,
  OrdMap,
}
import map as ScopeMap
import list.{
  drop,
  filterMap,
  findMap,
  get,
  last,
  mapWithIndex,
  partition,
  somes,
  take,
}
import support.util.{
  allList,
  anyList,
  contains,
  dedup,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  reverseL,
  selfBinding,
  zipL,
  preludeModuleId,
}
import types.registry.{
  HeadKey(..), headKeyTag, mregAddK, mregAppendAll, mregLookupK, regInsertK,
  Registry, RegKey, regKeyNTab, regKeyOfTab, regKeyRender, regLookupK,
  SpellingPop, spInsert, spLookup
}
import types.route_key.{implRouteKeyWord}
import types.solver_contract.{GoalOrigin(..)}

-- ── A-3.2b residual (#1512): the alias universe, sourced from stage K ──────
--
-- A row is read at two conditions, the ordinal one through the one predicate
-- (`declEnvVisibleAt`) and the own-row exclusion.  A reader's own aliases, public and
-- private, reach the working table by `registerAllData`, so its row here would
-- register each a second time.
--
-- Publicity is not a condition.  The table is read by declaration identity
-- (`tyTabKey`), so a row answers only an occurrence resolve stamped with that
-- declaration, and which occurrences may name a private alias is resolve's question.
-- A reader meets the identity of an alias it cannot name through the right-hand side
-- of one it can (`type Pair = …`, `export type Pub = Pair`), and a test sibling names
-- its subject's private aliases outright; either way the alias means its expansion.
--
-- Cyclic aliases are kept: `rejectCyclicAliases` deletes them from the per-run table
-- only, and each reading module finds the cycle again through its own call, reporting it
-- when it can name the alias (`reportsAlias`).
-- `test/diff_compiler_check_cli_modules.sh` requires the report to name both the
-- declaring module and the importer.
--
-- This materialises a list per module where `declEnvRowVisible` allocates nothing.
-- A graph with many aliases would want a per-ordinal index.
export
aliasUniverseAt : Int ->
  List (TabKey, AliasDecl) ->
  List (TabKey, (List String, Ty))
aliasUniverseAt _ [] = []
aliasUniverseAt cur ((key, ad) :: rest)
  | aliasVisibleTo cur ad =
    (key, (ad.adParams, ad.adRhs)) :: aliasUniverseAt cur rest
  | otherwise = aliasUniverseAt cur rest

aliasVisibleTo : Int -> AliasDecl -> Bool
aliasVisibleTo cur ad = declEnvVisibleAt cur ad.adOrd && ad.adOrd /= cur

-- The current module's aliases arrive in front of its imported alias universe in
-- `checkBodyImpl`.  `DataEnv.deAliases` is already reverse declaration order, so
-- this filter preserves the exact first-match lookup order without rebuilding a
-- second registry.
export
aliasOwnAt : Int -> List (TabKey, AliasDecl) -> List (TabKey, (List String, Ty))
aliasOwnAt _ [] = []
aliasOwnAt cur ((key, ad) :: rest)
  | ad.adOrd == cur = (key, (ad.adParams, ad.adRhs)) :: aliasOwnAt cur rest
  | otherwise = aliasOwnAt cur rest

-- The graph's interface-row index (`meIfaceExports`); `omEmpty` before a driver
-- built `DeclEnvs`, which `nameableIfaceMethodSet` and its peers read as "no index".
export
ifaceExportsIndex : GraphCtx -> Unit -> OrdMap (List (String, List String))
ifaceExportsIndex gctx _ = gctx.declEnvsRef.value.deMethods.meIfaceExports

-- Recursive contracts precede body generalization. Their predicate templates
-- belong to the same allocation as their scheme, not the final definition's ids.
export
bindingDeclared : TcEnv -> String -> Option CDeclared
bindingDeclared env name = do
  binding <- lookupBinding env name
  binding.ebValue.vsDeclared

-- The type parameters and direct supers of one interface, by identity.
export
superLookup : GraphCtx -> IfaceRef -> Option (List String, List Super)
superLookup gctx ir =
  let key = regKeyOfTab (ifaceTabKey ir.irOrigin ir.irName)
  map
    (row => (ceRowTyparams row, ceRowSupers row))
    (ceLookupGraph key gctx.declEnvsRef.value.deIfaces)

export
keyEntryIface : KeyEntry -> String
keyEntryIface (KeyEntry _ _ _ _ ifn _ _ _) = ifn

-- #1675: the `deAmbigValues` peer of `graphPubDefiners`.  A driver that never built an
-- envelope (Flat / loader-less) reads the empty map and answers `[]`, so the ambiguity
-- check FAILS OPEN there — the same discipline `memberDefinerRow`'s fallback takes for
-- an absent graph, and the reason a single-file program can never trip this diagnostic.
export
graphAmbigValues : GraphCtx -> String -> List (String, List String)
graphAmbigValues gctx mid =
  match omLookup mid gctx.declEnvsRef.value.deAmbigValues
    None => []
    Some rows => rows

-- ── RefinementDomain interface (design §2.1): dtop/dsub/djoin/dmeet/drender ──
-- Stage 1: only ⊤ params (PUnit / PPrefix None) ever occur; the STRUCTURE is
-- what Stage 2's Prefix analysis plugs into.  A label's domain is fixed by its
-- declaration; dtopFor picks the ⊤ of the label's domain (all PUnit in Stage 1).
-- ⊤ parameter for a label's domain (design §2.1): consults the registry;
-- labels with no Prefix entry are atomic ⇒ PUnit.
export
dtopFor : GraphCtx -> EffLabel -> Param
dtopFor gctx label =
  domainTop (omLookup (labelKey label) gctx.effectDomainIndex.value)

-- A pattern-ranging binder needs a domain whose patterns are more than its
-- top and bottom: a Prefix domain, or a Product whose primary axis is one.
-- In a Set domain every element is exact, so the only pattern is the top.
export
domainHasPatterns : Param -> Bool
domainHasPatterns (PPrefix _) = True
domainHasPatterns (PPath _) = True
domainHasPatterns (PProgram _) = True
domainHasPatterns (PProduct ((_, axis) :: _)) = domainHasPatterns axis
domainHasPatterns _ = False

-- Whether a binder written with [pat] on label [l] ranges over patterns. A
-- `*` on a label with no patterns is refused where it is written; the binder
-- then ranges over the whole domain, as it would without it.
export
rangedOver : GraphCtx -> EffLabel -> Bool -> Bool
rangedOver gctx l pat = pat && domainHasPatterns (dtopFor gctx l)

-- ── the TYPE-namespace table key, and the MISS POLICY ────────
-- The ONE place a key for `aliasTableRef` / `dataParamKindsRef` is minted, on
-- both the write side and the read side.  `o` is always the `TyConOrigin` the
-- `Ty.TyCon` being registered or elaborated carries — never ambient state (see
-- `registerVariants`' note: `registerAllData` runs over OTHER modules'
-- decls, so a "current module" id would attribute every imported type to the
-- importer).
--
-- ── What changed, and what drains ─────────────────────────────────────────
-- Both tables are grown per-module across the WHOLE import graph and used to
-- be read by BARE NAME, so `lookupAssoc`'s first-match over a prepend meant
-- the module that registered last won for every importer, regardless of which
-- module's type was actually in scope at the use site.  Three tracked defects
-- were that one sentence: #1069 (a written row erased to its wrapped type,
-- silently, exit 0), #1090 (the same table rejecting a VALID signature with
-- T-EFFECT-KIND-MISMATCH — same collision, opposite symptom, selected by the
-- row's SPELLING at the use site, not by arity) and #1070's alias row (`v : T`
-- resolving to the wrong module's `Float`, wrong VALUE at run time, all three
-- engines agreeing).
--
-- ── MISS POLICY: a miss stays a silent `appFallback`.  Derivation ─────────
-- Every path that reaches `appFallback` (or the equivalent abstention at the
-- other readers) after this change, enumerated:
--   1. A BUILTIN HEAD.  `Int`/`Float`/`String`/`Char`/`Bool`/`Unit`/`List`/
--      `Ref`/`Array` and the tuple heads have NO declaration anywhere (checked
--      tree-wide, not assumed: no `data`/`newtype`/`type` declares any of those
--      names in `stdlib/`, `compiler/` or `sqlite/`), so they have no row in
--      either table and never had one.  This is the case the pre-existing
--      comment on `checkGradedImplHead` already names ("a builtin like `Int`,
--      whose kinds this compiler records nowhere").  It is COMMON and CORRECT.
--   2. an alias head looked up in `dataParamKindsRef` — an alias lives in the
--      other table, and its saturation is already policed by T-ALIAS-ARITY.
--   3. an arity mismatch (`listLen kinds /= listLen args`) — a guard the hot
--      readers apply AFTER the lookup; unchanged by this unit.
--   4. A name with no declaration at all, in a program resolve has already
--      rejected — errors accumulate here rather than exiting, so typecheck
--      still runs over the broken tree.
--   5. new with this unit: a head whose identity names a module that declares
--      no such type, while some OTHER module in the graph does.  That is
--      exactly #1069/#1090/#1070, and abstaining is the FIX, not a residual.
-- So "miss ⇒ hard diagnostic" is not available: case 1 alone would reject
-- every `x : List Int` ever written, and nothing at the read site can tell
-- case 1 from case 5 — the compiler records no kinds for builtins, which is
-- the very reason case 1 exists.  Cases 2–4 are equally legitimate.  A miss
-- therefore keeps doing what it does today.
-- Note what this does NOT say: the drains above do not come from the miss
-- policy, they come from the KEY.  Under bare-name keying #1069's lookup HIT
-- the wrong module's row; under identity keying it hits its own row.  Case 5
-- is the residue (a genuinely absent type), not the mechanism.
--
-- `TkBare` is not a fallback the graph path can reach. `tabKeyEq`
-- (`types/registry.mdk`) never equates a `TkIdent` with a `TkBare`, in either
-- direction, so an identity-bearing lookup can neither hit a bare row nor be hit by one
-- — re-creating the bug "with extra steps" is structurally excluded rather than avoided
-- by care.  What makes that safe rather than a new silent hole is that the two halves
-- cannot mix within one run: an occurrence acquires identity from the resolved graph's
-- module scope (`name_scope`, read through `ScopeAnswers`), whose every layer is
-- derived from declarations that the SAME pass stamps (own / imported / prelude), plus
-- a builtin layer whose names have no declarations (case 1 above).  So
-- "identity-bearing occurrence, unstamped declaration" has no producer.
export
tyTabKey : TyConOrigin -> String -> TabKey
tyTabKey o n = tabKeyOf NsType o n

-- ── the INTERFACE-namespace table key ────────────────────────
-- `tyTabKey`'s peer for the `NsIface` namespace, and the ONE place a key in that
-- namespace is minted — on both the write side and the read side.
-- No other per-interface table uses this key: the only
-- consumer is stage K's `CE` — `ceRowKey`/`ceLookupAt`, and through
-- it `ceRequiredAt` (impl completeness), `ceSlotKindsAt` (graded impl heads) and
-- `ifaceDfsCycleOneSuper`'s superinterface edge.
--
-- ── The two sides, and WHY they meet ──────────────────────────────────────
-- The WRITE side always passes a `DInterface`'s `ifaceOrigin`: the DECLARATION
-- layer, stamped by `stampDeclOrigins mid` (`frontend/resolve.mdk`) with the
-- module that declared it.  The READ side always passes a `DImpl`'s
-- `implOrigin`: the OCCURRENCE layer, stamped by `stampTyOrigins` from the module
-- scope's interface namespace (`name_scope.namespaceBinding`), which maps an
-- interface NAME to the module that DECLARED it (own rung, import rung).
-- So both sides name the DECLARING module and the two meet — that agreement,
-- not the miss policy, is what makes this key work.  It is the same
-- per-population stamping-agreement argument A-2.3 wrote onto `tyTabKey`,
-- one namespace over; both layers are produced by `stampOneModule`
-- (`resolve.mdk`), in one function, so they cannot drift apart.
-- ── MISS POLICY: a miss ABSTAINS.  Derivation ─────────────────────────────
-- Both readers already abstain on a miss and this unit does not change that:
--   * `implCompletenessMsgsOfMap`'s `None` arm is `[]` with the pre-existing
--     comment "unknown interface (reported elsewhere) → skip".  An `impl` of
--     an interface that is genuinely not in scope is reported by RESOLVE
--     (`R-*`), so a second complaint here would be a worse-worded duplicate.
--   * `checkGradedImplTys`' `_ =>` arm is `()`, and its own doc-comment
--     already names the legitimate miss (a NON-graded interface, which
--     records an all-`KType` row and is filtered by `kindIsIndex`).
-- "Miss ⇒ hard diagnostic" is therefore not available for either, and it is
-- not a residual: with an identity key the ONLY new miss is "this impl's
-- interface resolved to a module that declares no such interface", which
-- cannot happen for an accepted program — resolve rejects the impl first.
--
export
ifaceTabKey : TyConOrigin -> String -> TabKey
ifaceTabKey o n = tabKeyOf NsIface o n

-- Build the envelope from the prelude + the loader's dependency-first module list.
-- Must run AFTER the driver's `stampGraphTyOrigins`, for the same reason
-- `meExports` must: identity lives on the decls, so an envelope built
-- from the unstamped tree would carry a different one.  The one call site
-- (`graphPreamble`) sits after the driver's stamp.  The prelude row is passed in
-- separately so the fold can be RESUMED from it -- see `buildDeclEnvs` below and
-- `DeclEnvAcc`.

export
emptyDeclEnvAcc : DeclEnvAcc
emptyDeclEnvAcc = DeclEnvAcc {
  daOrdIndex = omEmpty,
  daDefiners = omEmpty,
  daAmbig = omEmpty,
  daData = emptyDataEnv,
  daImpls = emptyImplAcc,
  daIfaces = emptyClassEnv,
  daMethods = emptyMethodEnv,
  daSeeds = emptyDeclEnvSeedAcc,
  daPolarity = (([], omEmpty), omEmpty),
  daOwnerModules = omEmpty,
}

-- the only way to build A ROW.  A-3.2b (#1512) added `demPubDecls`, which is a
-- MEMO of `demDecls` and must never disagree with it; a record literal at a second
-- site is exactly how the two would come to.  Every construction — the graph builder
-- above and the `CE`/`IE` doctest probes below — goes through here.
--
-- `demPubDecls` is the publicity conjunct of `declEnvVisibleTo`, evaluated ONCE per
-- module rather than per decl at every read.  It is a MEMO, not a filtered
-- population: `demDecls` still holds the row's decls unfiltered, which is what the
-- ruling's "K is the whole graph, visibility is a predicate at the READ" requires —
-- the two projections sit side by side and `declEnvRowVisible` picks between them.
--
-- `demKindEntries` is the SAME discipline for the THIRD projection A-3.2b slice 2
-- needed (see `kindPublicDataDecl`): a memo of the row's kind-public entries, not a
-- filtered population.  It is entries rather than decls because the read side wants
-- `(TabKey, List Kind)` pairs and the kind inference is pure — computing it here runs
-- it once per decl for the whole run instead of once per (decl, reading module).
-- They are the entries against no imported head: a reader that sees an imported
-- head with a constructor parameter recomputes them (`declEnvRowKindEntries`).
export
declEnvModule : GraphCtx -> Int -> String -> List Decl -> DeclEnvModule
declEnvModule gctx k mid decls = DeclEnvModule {
  demOrd = k,
  demId = mid,
  demDecls = decls,
  demPubDecls = publicDataDecls decls,
  demKindEntries = declKindEntriesPublicIn gctx [] decls,
  demSiblingOrd = None,
}

-- Whether the reader at ordinal [cur] is row [m]'s test sibling, which sees the row
-- as the row's own module does (`docs/design/TEST-SIBLING-ACCESS-DESIGN.md` §3.1).
-- The ordinal conjunct still holds: a sibling imports its subject, so it comes later.
export
declEnvSiblingSees : Int -> DeclEnvModule -> Bool
declEnvSiblingSees cur m =
  m.demSiblingOrd == Some cur && declEnvVisibleAt cur m.demOrd

-- The graph's decls in ordinal order.  `++` is associative, so this is the same
-- LIST VALUE the two drivers built as `coreDecls ++ flatMap snd modules` — that
-- equality is what makes replacing their inline concats byte-identical.
export
declEnvDeclsOf : List DeclEnvModule -> List Decl
declEnvDeclsOf [] = []
declEnvDeclsOf (m :: rest) = m.demDecls ++ declEnvDeclsOf rest

-- the ordinal filter for the **NAME/DECLARATION** axis: the alias table, the ctor
-- overlay pool, the field-owner multimap and the data param-kind table (plus
-- `CE`'s two lookups) read it.  Instance candidacy does not: it is the import
-- closure carried by the env's scope (`ieScope`), not an ordinal.
--
-- `docs/spec/DICT-SEMANTICS.md` keeps the two axes apart by name: *"I5 does NOT
-- extend that price to NAMES … I5's subject is `match(IE, C τ̄)`."*  One of the
-- four tables is a NARROWING (the paragraph on `declEnvVisibleTo` below records it
-- MEASURED on this tree), and §5 R2's two enumerated exceptions are both
-- widenings, so an instance-candidacy licence cannot be applied to them.  Route a
-- new ordinal test through the predicate that matches its SUBJECT, never an
-- open-coded `<=`.  Widening any reader of this predicate is a separate unit with
-- its own fixtures; it is not a side effect of anything.
export
declEnvVisibleAt : Int -> Int -> Bool
declEnvVisibleAt cur entryOrd = entryOrd <= cur

-- The ordinal of [mid], or `0 - 1` when the envelope holds no row for it.
-- FAIL-CLOSED deliberately: at `-1` `declEnvVisibleAt` rejects every entry, so a
-- reader arriving with an unknown module id LOSES declarations and produces a
-- reject (loud), instead of gaining the whole graph early and producing a silent
-- accept.  `buildDeclEnvs` gives the prelude and every module a row, so the miss
-- is unreachable from a drive.
--
-- "FAIL-CLOSED" IS A claim about the reader, not about this function, and since
-- There are readers of the opposite polarity.  The argument above holds
-- for a reader that CONSUMES declarations to build something — losing them shrinks a
-- universe and the missing entry is reported.  It INVERTS for a reader that consumes
-- declarations to CHECK them: at `cur = -1`, `ceRowsVisibleAt`/`ceRowsOwnedBy` return
-- `[]` and `ceLookupAt` misses everything, so W1 acyclicity, phantom-method rejection
-- and the graded impl-head kind check all have nothing to iterate and become SILENT
-- ACCEPTS.  Same `-1`, opposite severity direction.
--
-- The checking readers are guarded, at the module's entry rather than one by one:
-- `checkBodyImpl` pushes `T-INTERNAL-ORDINAL` before any module-keyed read, and
-- `runFinalChecks` pushes it again at the tail (the two collapse to one report).  The
-- ids come from the very list `buildDeclEnvs` indexed, so no driver reaches the miss
-- today; a new checking reader keyed on a module id runs inside that guard only if it
-- is reached from `checkBodyImpl`, and a reader outside it must add its own.  The
-- remedy is at the READER (abstain loudly / fail the pass), not here — a sentinel that
-- means "everything" would break the consuming readers symmetrically.
export
declEnvsOrdOf : String -> DeclEnvs -> Int
declEnvsOrdOf mid envs = ordOfIndex mid envs.deOrdIndex

-- `declEnvsOrdOf` over the ordinal index alone (`DeclEnvs.deOrdIndex`, or a
-- drive's `doOrdIndex`).
export
ordOfIndex : String -> OrdMap Int -> Int
ordOfIndex mid index = match omLookup mid index
  Some k => k
  None => 0 - 1

-- There is deliberately no whole-ROW accessor ("the graph as [mid] may see it"):
-- Each reader builds its own visibility path, so a
-- general one would be dead code kept alive only by an `export`.  Its absence also
-- keeps the reader set of `declEnvVisibleAt` entirely LIVE, which any reasoning
-- about that predicate relies on.
-- Do NOT re-add: the live shape is a predicate applied at the READ
-- (`declEnvVisibleTo` / `declEnvRowVisible` below), not a pre-filtered row list.

-- the second visibility predicate — A-3.2b (#1512), the interim rule RATIFIED by
-- the repo owner on that issue for K's declaration environments.  `DataEnv` keeps its
-- unfiltered whole-graph population (K is the whole graph, that is the point) and
-- visibility is applied HERE, at the READ, never open-coded at a read site — exactly
-- the discipline `declEnvVisibleAt` already imposes for the ordinal axis.
--
-- the two conjuncts must stay separable, and that is the whole reason this is one
-- function taking `entryIsPublic` rather than a widened `declEnvVisibleAt`:
--   * the ORDINAL conjunct reads `declEnvVisibleAt`, so it is LIVE: the name axis
--     keeps its ordinal body while instance candidacy is the env's scope.  The
--     MEASURED paragraph two down is why — this reader's own narrowing keeps the
--     two axes apart.  A unit that widens the name axis owns that delta with its
--     own fixtures.
--   * the PUBLICITY conjunct is NOT transitional either — it is the language's
--     export semantics, and under the target it MIGRATES TO R (§3 row L7), it does
--     not vanish.
-- The factoring is still what keeps the two answerable separately, and that is now
-- a permanent property rather than a deletion-safety measure: the two
-- `declEnvRowVisible` arms below read "own row ⇒ every decl, any other row ⇒ its
-- public projection", which is what R inherits, and neither conjunct can be widened
-- by editing the other.
--
-- WHY A predicate is needed at all (MEASURED on this tree, not argued): an unfiltered
-- whole-graph population used as the field-owner source turns a program that compiles
-- into `T-AMBIGUOUS-FIELD`, because a PRIVATE record in an unrelated module starts
-- voting in `resolveFieldByOwners`' ambiguity test.  That is a silent acceptance
-- NARROWING — false rejects on legal programs — and §5 R2's two enumerated exceptions
-- are both WIDENINGS carried by a could-not-pass-before fixture.  A narrowing cannot
-- meet that bar.
export
declEnvVisibleTo : Int -> Int -> Bool -> Bool
declEnvVisibleTo cur entryOrd entryIsPublic =
  declEnvVisibleAt cur entryOrd && (entryOrd == cur || entryIsPublic)

-- The decls of row [m] that a reader at ordinal [cur] may see — `declEnvVisibleTo`
-- applied at the only granularity at which its publicity conjunct is CONSTANT over a
-- row: the reader's own row (publicity irrelevant, every decl visible) versus any
-- earlier row (visible only in its public projection).  Both arms go through the
-- predicate; neither open-codes `<=` or a `pub` test.
--
-- ZERO ALLOCATION: both arms return a list the envelope already holds
-- (`demDecls` / the `demPubDecls` memo).  That is a measured perf contract, not
-- style: a walk over this result runs per importing module, so a filtered pool
-- materialised here would allocate O(modules x universe), which is what the perf
-- gate's modules shape grades.
export
declEnvRowVisible : Int -> DeclEnvModule -> List Decl
declEnvRowVisible cur m
  | declEnvVisibleTo cur m.demOrd False || declEnvSiblingSees cur m = m.demDecls
  | declEnvVisibleTo cur m.demOrd True = m.demPubDecls
  | otherwise = []

-- ── doctests ─────────────────────────────────────────────────────────────
-- Both conjuncts, each shown to be separately load-bearing: a LATER row is invisible
-- whatever its publicity (ordinal conjunct), and an EARLIER row is visible only
-- publicly while the reader's OWN row is visible privately (publicity conjunct).
-- > declEnvVisibleTo 1 2 True
-- False
-- > declEnvVisibleTo 1 0 False
-- False
-- > declEnvVisibleTo 1 0 True
-- True
-- > declEnvVisibleTo 1 1 False
-- True

-- the population half: `kindHeadOf` mirrors `registerData`/`registerVariants` ARM FOR
-- ARM.  `registerData` unwraps `DAttrib`, so this mirror unwraps with it.  Keeping the
-- mirror is the whole discipline here: the moment the two disagree, an attributed decl
-- means one thing where it is declared and another to an importer.  These are the
-- entries against no imported head (`declKindEntriesIn`).
export
declEnvKindEntries : GraphCtx -> List Decl -> List (TabKey, List Kind)
declEnvKindEntries gctx decls = declKindEntriesIn gctx [] decls

-- Reuse the largest completed direct dependency, then walk only the edges
-- outside its closure. Unioning every dependency can repeatedly copy two
-- large overlapping sets when the imports name successive levels of a chain.
export
declEnvImportClosure : OrdMap (List String) ->
  OrdMap (OrdMap Unit) ->
  String ->
  OrdMap Unit ->
  OrdMap Unit
declEnvImportClosure edges rows mid seed =
  let largest best dep =
    if omHasKey dep seed then
      best
    else match (omLookup dep rows, best)
      (Some known, Some (_, previous)) if ScopeMap.size known
        <= ScopeMap.size previous => best
      (Some known, _) => Some (dep, known)
      _ => best
  let initial = match fold largest None (declEnvDirectImports edges mid)
    Some (dep, known) => ScopeMap.union known (omInsert dep () seed)
    None => seed
  declEnvReachFrom edges [mid] initial

export
declEnvReachFrom : OrdMap (List String) ->
  List String ->
  OrdMap Unit ->
  OrdMap Unit
declEnvReachFrom _ [] seen = seen
declEnvReachFrom edges (mid :: rest) seen =
  let fresh =
    filterList (d => not (omHasKey d seen)) (declEnvDirectImports edges mid)
  declEnvReachFrom edges (fresh ++ rest) (declEnvMarkReached fresh seen)

declEnvMarkReached : List String -> OrdMap Unit -> OrdMap Unit
declEnvMarkReached [] seen = seen
declEnvMarkReached (d :: rest) seen =
  declEnvMarkReached rest (omInsert d () seen)

-- Whether module [from] reaches module [to] in [reach], the `deReach` table: itself,
-- the prelude or a transitive import.  A module with no row reaches nothing.
export
moduleReaches : OrdMap (OrdMap Unit) -> String -> String -> Bool
moduleReaches reach from to = match omLookup from reach
  Some row => omHasKey to row
  None => False

-- The module ids row [mid] imports directly.  `useModuleId` is the same path→id
-- mapping every other cross-module table in this file keys on, so a hit here is a hit
-- in `deOwnerModules`.
declEnvDirectImports : OrdMap (List String) -> String -> List String
declEnvDirectImports edges mid = optionOr [] (omLookup mid edges)

-- the blank line above is load-BEARING — do not close the gap.  A doctest's
-- EXPECTED OUTPUT runs to the end of the contiguous comment run, so without it
-- this banner is absorbed into A-3.2a's last doctest's expected value and that
-- doctest FAILS with `expected: True / actual: True` plus this text spliced in.
-- MEASURED when A-3.2a and A-3.4 first met in one tree: 13/14, and neither PR
-- could have seen it alone — no conflict marker, two adjacent comment blocks,
-- each correct in isolation.
-- ═══ THE `IE` REGISTRY — IE-BLOCK-BEGIN ════════════════════════════
-- the two banner lines bounding this block are read by A GATE.  Check 4
-- of `test/registry_keying_ratchet.sh` (which runs inside
-- `test/typecheck_compiler_source.sh`, inside the required soundness job)
-- extracts exactly the text between them and FAILS if the extraction is EMPTY —
-- so renaming or deleting either banner is loud, never a green that examined
-- nothing.  Do not reword them without editing that check.
--
-- what this is.  Stage K's `IE`: one registry answering "what impls exist".  It
-- is built once, for the whole graph, inside `buildDeclEnvs`, and read through a
-- scope: a module's env admits the rows of the module, the prelude and the module's
-- transitive imports (DICT-SEMANTICS §8 I5; `ieScopedFor`, `scopeRows`).  The
-- name tables keep the ordinal prefix of `declEnvVisibleAt`; no `IE` read uses it.
--
-- THE CONSTRAINT (§9.3), mechanically enforced by check 4 ABOVE.  `IE` is
-- keyed by IMPL IDENTITY.  An interface's default-method arm is a property of the
-- INTERFACE declaration (`CE`, A-3a) and the emit-side method/default *word*
-- namespace belongs to B-2 (#1113).  NO `IE` key component may be A METHOD NAME:
-- a `(method, tag)`-keyed default registry here would rebuild #1265 in the new
-- substrate, since that pair is exactly the key #1265 is the first-match over.
-- A method name enters an `IE` row only as PAYLOAD (the row's method list).
--
-- `IE` is read, and it decides acceptance: "the registry exists" and "the registry
-- answers" are the two halves the arc's progress metric separates.
-- The Module arm's obligation universe — the table `checkCallObligationsU` asks
-- "does an impl exist for this goal", i.e. the table behind every `No impl of X
-- for Y` on the multi-module path — is a view of the module's scoped `IE`
-- (`ieUniverse`); no separate accumulator holds it.
--
-- what is still not read: the row's `InstRef` and method list, both payload for
-- A-3.7 (coherence) and B-2. The standalone decl-list helpers still build their own
-- `buildImplUniverse` over its whole program — that shim retires at E-4, not here.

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

-- The impl's own explicit/synthesized method table (§1112 A-3's disposition
-- producer reads this to decide `Supplied` vs `InheritedDefault` per slot).
export
ieRowMethodNames : ImplRow -> List String
ieRowMethodNames (ImplRow _ _ _ _ _ ms _) = ms

-- The span of the interface name the impl writes: none for a derived impl.
export
ieRowLoc : ImplRow -> Option Loc
ieRowLoc (ImplRow _ _ _ _ _ _ source) = implIfaceLoc source

emptyImplAcc : ImplAcc
emptyImplAcc = ImplAcc {
  iaEnv = emptyImplEnv,
  iaSeq = 0,
}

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

ceRowOfIface : ClassEnv -> IfaceRef -> Option CeRow
ceRowOfIface ce iface =
  ceLookupGraph (regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName)) ce

-- LOCKSTEP WITH `implDeclsWithReqs` / `implDeclWithReqs`: same `DAttrib` unwrap,
-- same single-`DImpl` arm, same order.  The two are kept separate rather than one
-- being defined via the other because `implDeclsWithReqs` runs per module on the
-- hot Module path and `check` is GC-bound — deriving it from this 4-tuple form
-- would allocate a method-name list per impl on every compile.  The agreement is
-- not left to the comment: a divergence between these two walks is not a silent second
-- table, it is the obligation universe being wrong, which the differential gates grade
-- directly.
--
-- The method-name list is also the post-selection route-word collision witness:
-- rowRouteKey whether any method this exact row implements is
-- shared by another row at the same head.  It deliberately does not add inherited
-- cross-module defaults, whose RDict routing is a separate backend contract.
--
-- The head is taken as the decl holds it, already in alias normal form
-- (`stampGraphDecls`); normalising here as well would give the engines, which
-- read the same `DImpl`, a different head from the one selection chose.
implDeclFacts : List Decl ->
  List (IfaceRef, List Ty, List Require, List String, ImplSource)
implDeclFacts prog = flatMap implDeclFact prog

implDeclFact : Decl ->
  List (IfaceRef, List Ty, List Require, List String, ImplSource)
implDeclFact (DAttrib _ d) = implDeclFact d
implDeclFact (DImpl { iface, tys, reqs, methods, implOrigin, implSource, ... }) = [
  (
    IfaceRef { irName = iface, irOrigin = implOrigin },
    tys,
    reqs,
    map implMethodNameTc methods,
    implSource,
  ),
]
implDeclFact _ = []

implRowsOf : String ->
  Int ->
  Int ->
  List (IfaceRef, List Ty, List Require, List String, ImplSource) ->
  List ImplRow
implRowsOf mid ord seq0 xs0 = go seq0 xs0
  where
    go _ [] = []
    go seq ((iface, tys, reqs, ms, source) :: rest) =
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

-- ── ARCH B-2.1-a3 (Stage B sprint): the one once-PER-row filing seam ──────────
-- EVERY PER-row index goes here, and the reason is A CORRECTNESS CONSTRAINT,
-- NOT TIDINESS.  `ieInsertRowAt` below is entered ONCE PER `oblIfaceKeys`
-- ELEMENT — i.e. TWICE for every row whose interface carries an origin, which is
-- every row but an `OriginUnresolved` one (`oblIfaceKeys`: identity key + bare
-- compatibility leg).  An index keyed by anything OTHER than the interface, filed
-- there, DOUBLE-FILES: the bucket inflates, and every count, `min⊑` and
-- declaration-order merge taken over it is silently wrong.  That is why
-- `ieByHead` — keyed by HEAD, ACROSS interfaces — is filed here and not there.
-- The doctests at `ieHeadProbeEnv` assert exactly-once and are fail-capable in
-- that direction (a filing moved into `ieInsertRowAt` doubles their expected
-- lists).
--
-- Both paths, Module (`ieAddRows`) and Flat (`buildFlatImplEnv`), index through
-- `ieIndexRows`, so an index added here reaches both; `ieAddRows` also merges each
-- index it names.
ieFileRow : ImplRow -> ImplEnv -> ImplEnv
ieFileRow (r@(ImplRow _ _ ir _ _ _ _)) env =
  ieInsertRowKeys (oblIfaceKeys ir) r (ieFileRowByHead r env)

-- The HEAD-keyed, interface-BLIND index: every row filed under its receiver head's
-- bucket, or the headless bucket for a fully-general `impl C a`.  This is
-- `KeyBuckets`' OWN partition over
-- `IE`'s rows, and the key is minted by the SAME `headBucketKey` both tables now
-- share, so the two cannot drift in keying — only in population, which is the
-- whole point: `KeyBuckets` reaches its reader as a TOPOLOGICAL PREFIX
-- (a stamped per-prefix table), while this holds the whole graph's rows and is scoped
-- at the read (`ieHeadRows`).
--
-- why an index at all, measured: the method-keyed selection leg
-- is *the checker's
-- hottest selector*, and answering it graph-globally by SCANNING `ieRows` cost
-- `check-self` 21.5 s -> 25.1 s (+17%) — an O(rows) scan per goal, the exact
-- `List`-as-a-map shape `compiler/AGENTS.md` forbids (RUN-B-023,
-- which is why this bite exists and precedes the repoint).
--
-- ASCENDING BY `instRefSeq`, by construction, and that is load-BEARING.
-- `buildImplEnvGo` threads one whole-graph `seq` across modules in ordinal order,
-- `ieIndexRows` keeps each module's order and `mregAppendAll` puts it after the
-- earlier modules' — so every bucket is in graph-global forward declaration order.  That is `mergeByDeclIdx`'s documented ascending precondition,
-- which a per-prefix key-bucket table would violate (its numbering restarts at 0 per
-- module, so its indices duplicate and each module's slice is prepended), and it is
-- the property RUN-B-007's declaration-index ruling rests on.  It holds after every
-- `ieAddRows`, not only once the build is finished.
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
-- `instRefSeq` — see `ieFileRowByHead`; a consumer feeding `mergeByDeclIdx` depends
-- on that and must not re-order them.
--
-- The rows are scoped to the env's module (`scopeRows`); a reader never sees a row
-- outside the scope by going through this accessor.
export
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

-- An alias left in an impl's head is one applied to the wrong number of arguments:
-- `stampGraphDecls` expands every other.  The impl's own check reports it, and nothing
-- says which type its writer meant, so every other reader of the head takes any type at
-- that position (`openMalformedHead`).
export
markMalformedHeads : OrdMap (List (TabKey, AliasDecl)) -> ImplEnv -> ImplEnv
markMalformedHeads byName env = ImplEnv { env |
  ieMalformedHeads =
    omSize byName > 0
      && anyList
        (row => anyList (tyHoldsAlias byName) (ieRowTys row))
        env.ieRows,
}

tyHoldsAlias : OrdMap (List (TabKey, AliasDecl)) -> Ty -> Bool
tyHoldsAlias aliases ty =
  snd
    (mapTyFull
      (t => match t
        TyCon { tyConName = n, tyConOrigin = o } =>
          (t, isSome (tabNameLookup aliases (tyTabKey o n)))
        _ => (t, False))
      ty)

-- Whether an impl of [iface] whose head its own check rejects admits the goal [args].
export
malformedHeadReaches : ModuleCtx -> IfaceRef -> List Mono -> Bool
malformedHeadReaches mctx iface args =
  headsMayBeMalformed mctx
    && anyList
      ((owner, opened) =>
        ieRowIfaceMatches owner iface && isSome (matchTyMonos opened args))
      (malformedHeads mctx)

-- The heads and the `requires` of the impls in scope their own checks reject, opened
-- (`openedHead`), each with its interface.  A `requires` poses its goal wherever the
-- impl is used, over a type nothing can have an impl for.  A goal is reported once the
-- module's declarations are registered, so the answer to the first holds for every
-- later one.
malformedHeads : ModuleCtx -> List (IfaceRef, List Ty)
malformedHeads mctx = match mctx.mcCells.malformedHeadsRef.value
  Some heads => heads
  None =>
    let impls = mctx.mcCells.bodyImplEnvRef.value
    let openedOf (iface, tys) =
      map (opened => (iface, opened)) (openedHead mctx iface tys)
    let heads =
      filterMap
        openedOf
        (map (row => (ieRowIface row, ieRowTys row)) (ieRowsAll impls)
          ++ flatMap requiredHeads (ieRowsRequiring impls))
    mctx.mcCells.malformedHeadsRef := Some heads
    heads

requiredHeads : ImplRow -> List (IfaceRef, List Ty)
requiredHeads row =
  map
    (r => (
      IfaceRef { irName = r.requireHead, irOrigin = r.requireOrigin },
      r.requireArgs,
    ))
    (ieRowRequires row)

-- Whether the goal [args] of [iface] is one a wrong number of interface arguments
-- explains: the goal has another number than [iface] has parameters, as a refused
-- constraint poses it, or a head with another number agrees with it on the
-- arguments both have.
export
wrongCountReaches : ClassEnv -> ImplEnv -> IfaceRef -> List Mono -> Bool
wrongCountReaches ce env iface args =
  let agrees =
    tys =>
      let shared = min (listLen tys) (listLen args)
      isSome (matchTyMonos (take shared tys) (take shared args))
  match ceRowOfIface ce iface
    None => False
    Some row =>
      listLen args /= listLen (ceRowTyparams row)
        || anyList
          (r => ieRowOfIface iface r && agrees (ieRowTys r))
          (scopeRows env.ieScope env.ieWrongCount)

-- A constructor applied to the wrong arguments for its kinds is reported before any
-- goal is solved, and a misapplied alias is marked when the graph's impls are filed, so
-- with neither no head is judged.
headsMayBeMalformed : ModuleCtx -> Bool
headsMayBeMalformed mctx =
  mctx.mcGraph.typeErrorsSticky.value
    || mctx.mcCells.bodyImplEnvRef.value.ieMalformedHeads

-- The head [tys] of an impl of [iface] with any type at each position holding a
-- misapplied alias or a constructor that is not of the position's kind; `None` for a
-- head with neither.
export
openedHead : ModuleCtx -> IfaceRef -> List Ty -> Option (List Ty)
openedHead mctx iface tys
  | headsMayBeMalformed mctx =
    let slots = map Some (ifaceKindsHere mctx iface)
    match openHeadTys (headJudgeOf mctx) slots "0" tys
      (opened, True) => Some opened
      (_, False) => None
  | otherwise = None

-- [row]'s head as a reader other than the impl's own check takes it.
export
openMalformedHead : ModuleCtx -> ImplRow -> List Ty
openMalformedHead mctx row =
  match openedHead mctx (ieRowIface row) (ieRowTys row)
    Some opened => opened
    None => ieRowTys row

-- The kinds of [iface]'s parameters, none for an interface not known here.
ifaceKindsHere : ModuleCtx -> IfaceRef -> List Kind
ifaceKindsHere mctx iface =
  let envs = mctx.mcGraph.declEnvsRef.value
  let cur = declEnvsOrdOf mctx.mcCells.currentModuleRef.value envs
  optionOr [] (ceParamKindsAt cur envs.deIfaces iface.irOrigin iface.irName)

-- What an impl's head is judged with: the parameter kinds of a type constructor, and
-- whether a name is an alias.
data HeadJudge = HeadJudge {
  hjKinds : TyConOrigin -> String -> Option (List Kind),
  hjAlias : TyConOrigin -> String -> Bool,
}

headJudgeOf : ModuleCtx -> HeadJudge
headJudgeOf mctx = HeadJudge {
  hjKinds = headKindsIn mctx.mcCells.dataParamNameIndexRef.value,
  hjAlias =
    o n =>
      isSome
        (tabNameLookup
          mctx.mcGraph.declEnvsRef.value.deAliasesByName
          (tyTabKey o n)),
}

-- Whether a head whose parameters have kinds [params], applied to [nArgs] arguments, is
-- refused at a position of kind [want].  Neither unknown kind is judged.
kindMisfits : Option Kind -> Option (List Kind) -> Int -> Bool
kindMisfits _ None _ = False
kindMisfits want (Some params) nArgs =
  nArgs > listLen params
    || (match want
      Some k => kindClashes (kindOfParams (drop nArgs params)) k
      None => False)

-- [tys] at positions of kinds [wants], each refused occurrence, its arguments
-- included, replaced by a variable of its own, and whether there was one.  The
-- variable is named by its place, [at] and the argument positions below it: a digit
-- starts no name a program writes, and a dot would make it an alias's parameter
-- (`unplacedParam` in types/tc_diag_text).
openHeadTys : HeadJudge ->
  List (Option Kind) ->
  String ->
  List Ty ->
  (List Ty, Bool)
openHeadTys judge wants at tys =
  let opened =
    mapWithIndex
      (i t =>
        openHeadTy
          judge
          (optionOr None (get i wants))
          "\{at}/\{intToString i}"
          t)
      tys
  (map fst opened, anyList snd opened)

openHeadTy : HeadJudge -> Option Kind -> String -> Ty -> (Ty, Bool)
openHeadTy judge want at ty
  | option False takesTerm want && isPlainType ty = (TyVar at, True)
  | otherwise = openTypeHead judge want at ty

-- Whether a position of kind [k] takes a row or an authority, for which no plain type
-- stands (`rowArgOf`, `authArgOf` in types/tc_decls_types).
takesTerm : Kind -> Bool
takesTerm (KRow | KAuth _ _) = True
takesTerm (KType | KArrow _ _) = False

isPlainType : Ty -> Bool
isPlainType (TyCon {} | TyApp _ _ | TyFun _ _ | TyTuple _) = True
isPlainType _ = False

openTypeHead : HeadJudge -> Option Kind -> String -> Ty -> (Ty, Bool)
openTypeHead judge want at ty = match tyAppSpine ty
  (hd@(TyCon { tyConName = n, tyConOrigin = o }), args) =>
    let params = judge.hjKinds o n
    if judge.hjAlias o n || kindMisfits want params (listLen args) then
      (TyVar at, True)
    else
      openHeadArgs judge (map Some (optionOr [] params)) at hd args
  (TyFun a b, []) => match openHeadTys judge [Some KType, Some KType] at [a, b]
    ([a2, b2], found) => (TyFun a2 b2, found)
    _ => (ty, False)
  (TyTuple ts, []) =>
    let (opened, found) = openHeadTys judge (map (_ => Some KType) ts) at ts
    (TyTuple opened, found)
  (hd, args) => openHeadArgs judge [] at hd args

openHeadArgs : HeadJudge ->
  List (Option Kind) ->
  String ->
  Ty ->
  List Ty ->
  (Ty, Bool)
openHeadArgs judge wants at hd args =
  let (opened, found) = openHeadTys judge wants at args
  (fold (acc arg => TyApp acc arg) hd opened, found)

-- Whether the goal [args] of [iface] is over a type that is of no kind, as one taken
-- from a refused written type is.  Unification keeps kinds, so no other goal is.
export
goalIsIllKinded : ModuleCtx -> IfaceRef -> List Mono -> Bool
goalIsIllKinded mctx iface args =
  mctx.mcGraph.typeErrorsSticky.value
    && anyMisfit
      (headKindsIn mctx.mcCells.dataParamNameIndexRef.value)
      (map Some (ifaceKindsHere mctx iface))
      args

anyMisfit : (TyConOrigin -> String -> Option (List Kind)) ->
  List (Option Kind) ->
  List Mono ->
  Bool
anyMisfit kinds wants monos =
  anyList
    identity
    (mapWithIndex
      (i m => monoMisfits kinds (optionOr None (get i wants)) m)
      monos)

monoMisfits : (TyConOrigin -> String -> Option (List Kind)) ->
  Option Kind ->
  Mono ->
  Bool
monoMisfits kinds want mono = match monoAppSpine mono
  (TCon n o, args) =>
    let params = kinds o n
    kindMisfits want params (listLen args)
      || anyMisfit kinds (map Some (optionOr [] params)) args
  (TFun a _ b, []) => anyMisfit kinds [Some KType, Some KType] [a, b]
  (_, args) => anyMisfit kinds [] args

monoAppSpine : Mono -> (Mono, List Mono)
monoAppSpine mono = go [] mono
  where
    go args m = match normalize m
      TApp f x => go (x :: args) f
      hd => (hd, args)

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
ieInsertRowKeys [] _ env = env
ieInsertRowKeys (ifk :: rest) r env =
  ieInsertRowKeys rest r (ieInsertRowAt ifk r env)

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
-- READ `ieRows`.  never the buckets.  `ieConcrete`/`ieHeadless` already group rows
-- by (interface, head), so "iterate the buckets instead of the O(pairs) scan" is the
-- obvious optimization and it is a BUG: `ieFileRow` indexes every row under
-- `oblIfaceKeys`, which is TWO keys — the identity key AND the bare-spelling
-- compatibility leg — so a bucket walk sees every row TWICE and, in the bare bucket,
-- pairs impls of two DIFFERENT interfaces that merely share a spelling.  That
-- rebuilds #1438's false reject (the one `cohSameIface` was added to fix) inside the
-- new substrate, and double-reports every pair besides.  The collapse is asserted
-- live by this block's own doctests — the bare bucket reads 2, deliberately.  Only
-- `ieRows` is keyless, and only a keyless population can be scanned pairwise.
export
ieRowsAll : ImplEnv -> List ImplRow
ieRowsAll env = scopeRows env.ieScope env.ieRows

-- The rows of `ieRowsAll` with a `requires`.
export
ieRowsRequiring : ImplEnv -> List ImplRow
ieRowsRequiring env = scopeRows env.ieScope env.ieRequiring

-- `ieRowOrd r == cur`, NOT `declEnvVisibleAt cur (ieRowOrd r)`.  The latter is the
-- ordinal PREFIX — every earlier module too — which is a different set and the wrong
-- one for a per-module sweep; it would also hand `declEnvVisibleAt` another reader,
-- which A-3.6 (#1558) is counting.  `ceRowsOwnedBy` writes `== cur` for the identical
-- reason; keep the two spellings the same.
export
ieRowsOwnedBy : Int -> ImplEnv -> List ImplRow
ieRowsOwnedBy cur env = optionOr [] (ScopeMap.get cur env.ieOwned)

-- ═══ IE-BLOCK-END ═════════════════════════════════════════════════

-- ═══ THE `CE` REGISTRY — CE-BLOCK-BEGIN (its data declarations are in compiler/types/tc_types.mdk) ═══

ceRowKey : CeRow -> RegKey
ceRowKey (CeRow k _ _ _ _ _ _ _ _) = k

export
ceRowOrd : CeRow -> Int
ceRowOrd (CeRow _ o _ _ _ _ _ _ _) = o

export
ceRowIface : CeRow -> IfaceRef
ceRowIface (CeRow _ _ ir _ _ _ _ _ _) = ir

export
ceRowTyparams : CeRow -> List String
ceRowTyparams (CeRow _ _ _ tp _ _ _ _ _) = tp

export
ceRowMethods : CeRow -> List (String, Ty, List (String, List Kind))
ceRowMethods (CeRow _ _ _ _ ms _ _ _ _) = ms

export
ceRowSupers : CeRow -> List Super
ceRowSupers (CeRow _ _ _ _ _ sups _ _ _) = sups

export
ceRowParamKinds : CeRow -> List (List Kind)
ceRowParamKinds (CeRow _ _ _ _ _ _ pk _ _) = pk

export
ceRowRequired : CeRow -> List String
ceRowRequired (CeRow _ _ _ _ _ _ _ req _) = req

export
ceRowLoc : CeRow -> Option Loc
ceRowLoc (CeRow _ _ _ _ _ _ _ _ l) = l

export
classEnvFinish : ClassEnv -> ClassEnv
classEnvFinish env = ClassEnv { env | ceRows = reverseL env.ceRows }

-- [known] is the kind table the heads outside each module answer from, and
-- [knownIndex] its name index (`tabNameIndex`): extended by a module's own heads, it
-- need not be rebuilt over every head before it.
export
buildClassEnvGo : GraphCtx ->
  List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  List DeclEnvModule ->
  ClassEnv ->
  ClassEnv
buildClassEnvGo gctx known knownIndex xs0 env0 = go xs0 env0
  where
    go [] env = env
    go (m :: rest) env =
      let rows = match classEnvDeclFacts m.demDecls
        [] => []
        facts => classEnvModuleRows gctx known knownIndex m env facts
      go rest (ceAddRows rows env)

-- One module's interface rows, each built against the rows before it.  A
-- parameter's kind may follow from a head of the module or from another of
-- its interfaces (`ifaceParamKindsDecl`); where an interface names one
-- declared at or after it, the rows are built again against the last
-- round's until no kind changes.
classEnvModuleRows : GraphCtx ->
  List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  DeclEnvModule ->
  ClassEnv ->
  List (String, List String, List (Option KindAnn), List IfaceMethod, List Super, TyConOrigin, Option Loc) ->
  List CeRow
classEnvModuleRows gctx known knownIndex m env facts =
  let heads =
    headKindsIn (tabNameIndexOnto (ownKindEntries gctx known m) knownIndex)
  let readsIn =
    ce => KindReads {
      krSlots = heads,
      krHeads = heads,
      krIfaces = ceParamKindsAt m.demOrd ce,
    }
  let roundOf =
    rows => classEnvRowsOf gctx readsIn m.demOrd (ceAddRows rows env) facts
  let first = roundOf []
  if refersAhead facts then
    classEnvRowsFix roundOf (listLen facts) first
  else
    first

-- The kinds of [m]'s own heads.  Where every head is public and none reads
-- the heads before it, they are the memo of its public ones, solved as
-- `declEnvRowKindEntries` would solve them; with no heads before it, none
-- can be read.
ownKindEntries : GraphCtx ->
  List (TabKey, List Kind) ->
  DeclEnvModule ->
  List (TabKey, List Kind)
ownKindEntries gctx known m =
  if allList
      (d => isNone (kindHeadOf gctx True d) || kindPublicDataDecl d)
      m.demDecls
    && (isEmptyL known
      || not (anyList (e => anyList kindHasArrow (snd e)) known)
        && not (declKindsReadKnown gctx m.demDecls)) then
    m.demKindEntries
  else
    declKindEntriesIn gctx known m.demDecls

-- Whether an interface of [facts] names, in its `requires` or in a method's
-- constraint, one declared at or after it.
refersAhead : List (String, List String, List (Option KindAnn), List IfaceMethod, List Super, TyConOrigin, Option Loc) ->
  Bool
refersAhead facts = go 0 facts
  where
    -- Of two declarations of a name the last place stands: it is the one a reader of
    -- the name is before.
    places =
      niFromPairs (mapWithIndex (i (n, _, _, _, _, _, _) => (n, i)) facts)
    go _ [] = False
    go i ((_, _, _, methods, supers, _, _) :: rest) =
      let ahead h = option False (>= i) (niLookup h places)
      anyList (s => ahead s.superHead) supers
        || anyList
          ((IfaceMethod _ mty _ _) => anyList ahead (constraintHeadsIn mty))
          methods
        || go (i + 1) rest

classEnvRowsFix : (List CeRow -> List CeRow) -> Int -> List CeRow -> List CeRow
classEnvRowsFix roundOf fuel rows
  | fuel <= 0 || not (anyList ceRowHasConstructorParam rows) = rows
  | otherwise =
    let next = roundOf rows
    if sameCeRowKinds rows next then
      next
    else
      classEnvRowsFix roundOf (fuel - 1) next

ceRowHasConstructorParam : CeRow -> Bool
ceRowHasConstructorParam r =
  anyList (slots => kindHasArrow (kindOfParams slots)) (ceRowParamKinds r)

sameCeRowKinds : List CeRow -> List CeRow -> Bool
sameCeRowKinds (a :: as2) (b :: bs) =
  allList
      (pair => kindsEq (fst pair) (snd pair))
      (zipL (ceRowParamKinds a) (ceRowParamKinds b))
    && sameCeRowKinds as2 bs
sameCeRowKinds [] [] = True
sameCeRowKinds _ _ = False

-- Each parameter's kind of the interface [o]/[n] as a reader at ordinal [cur]
-- sees it, `None` for an interface it does not see.
export
ceParamKindsAt : Int -> ClassEnv -> TyConOrigin -> String -> Option (List Kind)
ceParamKindsAt cur ce o n =
  map
    (row => map kindOfParams (ceRowParamKinds row))
    (ceLookupAt (regKeyOfTab (ifaceTabKey o n)) cur ce)

-- One interface decl's raw facts: name, typarams, methods, supers, identity.
classEnvDeclFacts : List Decl ->
  List (String, List String, List (Option KindAnn), List IfaceMethod, List Super, TyConOrigin, Option Loc)
classEnvDeclFacts prog = flatMap classEnvDeclFact prog

classEnvDeclFact : Decl ->
  List (String, List String, List (Option KindAnn), List IfaceMethod, List Super, TyConOrigin, Option Loc)
classEnvDeclFact (DAttrib _ d) = classEnvDeclFact d
classEnvDeclFact (DInterface { name, typarams, typaramKinds, supers, methods, ifaceOrigin, ifaceNameLoc, ... }) =
  [(name, typarams, typaramKinds, methods, supers, ifaceOrigin, ifaceNameLoc)]
classEnvDeclFact _ = []

-- Each row read against [ce] with the rows before it added.
classEnvRowsOf : GraphCtx ->
  (ClassEnv -> KindReads) ->
  Int ->
  ClassEnv ->
  List (String, List String, List (Option KindAnn), List IfaceMethod, List Super, TyConOrigin, Option Loc) ->
  List CeRow
classEnvRowsOf gctx readsIn ord ce0 xs0 = go ce0 xs0
  where
    go _ [] = []
    go ce ((name, typarams, kinds, methods, supers, o, loc) :: rest) =
      let reads = readsIn ce
      let scope = declGradedScope gctx typarams kinds
      let row =
        CeRow
          (regKeyOfTab (ifaceTabKey o name))
          ord
          IfaceRef {
            irName = name,
            irOrigin = o,
          }
          typarams
          (map (ceMethodOf scope) methods)
          supers
          (map
            (pa =>
              ifaceParamKindsDecl gctx reads (snd pa) (fst pa) supers methods)
            (zipL typarams (padAnns typarams kinds)))
          (requiredMethodNames methods)
          loc
      row :: go (ceInsertRow row ce) rest

ceMethodOf : List (String, List Kind) ->
  IfaceMethod ->
  (String, Ty, List (String, List Kind))
ceMethodOf scope (IfaceMethod n ty _ _) = (n, ty, scope)

ceAddRows : List CeRow -> ClassEnv -> ClassEnv
ceAddRows [] env = env
ceAddRows (r :: rest) env = ceAddRows rest (ceInsertRow r env)

ceInsertRow : CeRow -> ClassEnv -> ClassEnv
ceInsertRow r env = ClassEnv { env |
  ceRows = r :: env.ceRows,
  ceByKey = regInsertK (ceRowKey r) r env.ceByKey,
}

-- THE ONE `CE` READ ACCESSOR — the ordinal-filtered lookup routed through
-- `declEnvVisibleAt`.  `IE` reads are scoped by the env's `ieScope`, not by the
-- ordinal, so `CE` and the name tables are what keep this predicate live.  Looks up by IDENTITY rather than collecting a
-- candidate set, per the shape argued at `ClassEnv` above.
--
-- This said "no caller today — construction only, per this unit's bar" while it was
-- #1519's. Production callers include `ceSlotKindsAt` (graded impl-head kinds),
-- `ifaceDfsCycleOneSuper` following a superinterface edge by identity, and
-- `ceMethodTyAt` checking impl bodies; `ceRowsVisibleAt`/`ceRowsOwnedBy` are its population peers on the
-- same ordinal predicate.  Anything reaching `ceByKey` directly instead of through
-- here would bypass `declEnvVisibleAt` and silently widen the `CE` axis — which
-- the name axis keeps on the ordinal; instance candidacy is the env's scope.
export
ceLookupAt : RegKey -> Int -> ClassEnv -> Option CeRow
ceLookupAt key cur env = do
  r <- regLookupK key env.ceByKey
  if declEnvVisibleAt cur (ceRowOrd r) then Some r else None

-- An interface named by a RESOLVED reference: the reference's origin was bound by
-- resolve at a site that could see the declaration, so no ordinal filter applies.
-- Reached from the superclass closure, whose seeds are resolved predicate
-- interfaces and whose edges are `Super` occurrences stamped by resolve.
ceLookupGraph : RegKey -> ClassEnv -> Option CeRow
ceLookupGraph key env = regLookupK key env.ceByKey

-- ── the ROW-SET reads, and why there are exactly two ─────────
-- `ceLookupAt` above answers "what does interface I mean here"; the two
-- relocated SCANS (W1 acyclicity, phantom methods) instead need a POPULATION,
-- and they need two DIFFERENT ones.  Both go through `declEnvVisibleAt` — the
-- name-axis ordinal predicate, per A-3.1's routing rule.  This used to end "so
-- A-3.6 still has a single body to delete"; A-3.6 (#1558) split the predicate
-- instead, and `CE` stayed on this one.  The routing rule is what survived and it
-- is why the split cost nothing here.
--
-- the two are not interchangeable, and picking the wrong one is a silent
-- widening rather than a loud one.  `ceRowsVisibleAt` is the reading module's
-- whole PREFIX (prelude + every earlier module + itself) — the population
-- `checkInterfaceCycles` needs.
-- `ceRowsOwnedBy` is the reading module ALONE — it reproduces what
-- `checkPhantomMethods` is handed today (`prog` on the Module arm, the
-- driver-staged USER decls on Flat).  Feeding the prefix to phantom-methods
-- would re-report every imported interface's phantom method once per importing
-- module; feeding own-only to the cycle scan would drop a cycle that closes
-- through an imported superinterface.
export
ceRowsVisibleAt : Int -> ClassEnv -> List CeRow
ceRowsVisibleAt cur env =
  filterList (r => declEnvVisibleAt cur (ceRowOrd r)) env.ceRows

export
ceRowsOwnedBy : Int -> ClassEnv -> List CeRow
ceRowsOwnedBy cur env = filterList (r => ceRowOrd r == cur) env.ceRows

-- Slot [i]'s declared kind signature for interface [key], at the reading
-- module's ordinal.  `ceRowParamKinds` is POSITIONAL with the interface's type parameters and
-- holds each parameter's resolved slot kinds (`ifaceParamKindsDecl`).  An
-- out-of-range slot ABSTAINS
-- (`None`): the wrong number of interface arguments is `reportIfaceArity`'s error.
export
ceSlotKindsAt : RegKey -> Int -> Int -> ClassEnv -> Option (List Kind)
ceSlotKindsAt key cur i env = do
  r <- ceLookupAt key cur env
  nthKindList i (ceRowParamKinds r)

-- Interface [key]'s REQUIRED-method names at the reading module's
-- ordinal — the one source of required-method names for impl completeness; no
-- registry lookup or bare first-match scan stands beside it.
--
-- it must go through `ceLookupAt`, NOT `regLookupK … env.ceByKey`.  A second
-- open-coded path to `ceByKey` would bypass `declEnvVisibleAt` and silently widen
-- the `CE` axis.  This said "perform A-3.6's widening early, and A-3.6 depends on
-- there being exactly ONE ordinal predicate to split".  A-3.6 (#1558) has landed and
-- split the predicate; `CE` was NOT the axis it flipped, so the hazard is now an
-- unlicensed widening with no unit behind it at all.  `ceLookupAt`'s own header
-- states the rule.
--
-- MISS POLICY, and it is the unit's primary hazard: `None` means "no interface of
-- that IDENTITY is visible here", and `implCompletenessMsgsOfMap`'s `None` arm is `[]`
-- — i.e. a miss produces NO diagnostic, a silent accept.  That is a severity
-- INCREASE relative to a wrong-but-loud answer, so the population equality this
-- lookup rests on is what the unit owes evidence for, not the key (which does not
-- move on the Module arm — see `CeRow`'s field paragraph).
export
ceRequiredAt : RegKey -> Int -> ClassEnv -> Option (List String)
ceRequiredAt key cur env = map ceRowRequired (ceLookupAt key cur env)

nthKindList : Int -> List (List Kind) -> Option (List Kind)
nthKindList _ [] = None
nthKindList i (k :: rest)
  | i == 0 = Some k
  | otherwise = nthKindList (i - 1) rest

export
ceRowMethodNames : CeRow -> List String
ceRowMethodNames r = map ceMethodName (ceRowMethods r)

ceMethodName : (String, Ty, List (String, List Kind)) -> String
ceMethodName (n, _, _) = n

-- One `DeclEnvAcc` step per module row.  A pure function of the row's decls and the
-- dependency rows already folded, so it may resume from the prelude prefix.
export
methodEnvGo : GraphCtx -> List DeclEnvModule -> MethodEnv -> MethodEnv
methodEnvGo _gctx [] env = env
methodEnvGo gctx (m :: rest) env =
  let ifaceRow = ifaceRowUnder ExportedView env.meIfaceExports m.demDecls
  let exportRow = methodRowUnder ExportedView env m.demDecls
  methodEnvGo gctx rest MethodEnv {
    meByName = methodRowsInto gctx m.demOrd m.demDecls env.meByName,
    meExports = omInsert m.demId exportRow env.meExports,
    meIfaceExports = omInsert m.demId ifaceRow env.meIfaceExports,
    meIfaceKeys =
      omInsert m.demId (ifaceKeyRow env.meIfaceKeys m.demDecls) env.meIfaceKeys,
    meCoreIfaceSet =
      if m.demId == preludeModuleId then
        namesToSet (flatMap snd ifaceRow) omEmpty
      else
        env.meCoreIfaceSet,
    meSubjectExports =
      if isSome m.demSiblingOrd then
        omInsert
          m.demId
          (methodRowUnder FullView env m.demDecls)
          env.meSubjectExports
      else
        env.meSubjectExports,
    meSubjectIfaceExports =
      if isSome m.demSiblingOrd then
        omInsert
          m.demId
          (ifaceRowUnder FullView env.meIfaceExports m.demDecls)
          env.meSubjectIfaceExports
      else
        env.meSubjectIfaceExports,
  }

-- The rows of a test subject's plain imports without the names it declares itself:
-- its own declaration hides them in its sibling as it does in the subject.
withoutOwnValues : List Decl -> List (String, a) -> List (String, a)
withoutOwnValues decls rows =
  let own =
    omFromNames
      (directUnder FullView nsValues decls
        ++ flatMap snd (directUnder FullView nsIfaceMethods decls))
      omEmpty
  filterList (r => not (omHasKey (fst r) own)) rows

-- The method identities [decls] carry to an importer that reads them under [view]:
-- the interfaces of their own that the view shows, their re-exports, and under the
-- full view what their plain imports bring.
methodRowUnder : ExportView -> MethodEnv -> List Decl -> List (String, Ident)
methodRowUnder view env decls =
  let settled = settledNames namesWritten (carriedPaths view decls)
  let carried = carriedUnder settled fst (reexportedMethodIdentsOf env)
  let imported = match view
    ExportedView => []
    FullView => withoutOwnValues decls (carried (plainUsePaths decls))
  declMethodIdentsUnder view decls
    ++ unsettledReexports view (carried (pubUsePaths decls)) decls
    ++ imported

-- The method identities [carried] [decls] re-export, less those spelled like a value it declares
-- under [view]: its own value settles the name, so no importer of the module reads the
-- method by it (`docs/spec/SHADOW-SEMANTICS.md` L10(a); `ownSettled` in
-- `compiler/frontend/visibility.mdk` states the rule for the export surface).
unsettledReexports : ExportView ->
  List (String, Ident) ->
  List Decl ->
  List (String, Ident)
unsettledReexports _ [] _ = []
unsettledReexports view carried decls =
  let own = omFromNames (directUnder view nsValues decls) omEmpty
  filterList (r => not (omHasKey (fst r) own)) carried

-- The interfaces an importer of [decls] reads by name, each with its declaration's
-- key: the public ones [decls] declares, then what it re-exports under a name it does
-- not declare.
ifaceKeyRow : OrdMap (List (String, RegKey)) ->
  List Decl ->
  List (String, RegKey)
ifaceKeyRow keys decls =
  let own = ownIfaceKeys decls
  let carriedFrom = carriedIfaceKeys keys
  match carriedRows fst (map fst << carriedFrom) carriedFrom (pubUsePaths decls)
    [] => own
    carried =>
      let declared = omFromNames (map fst own) omEmpty
      own ++ filterList (r => not (omHasKey (fst r) declared)) carried

ownIfaceKeys : List Decl -> List (String, RegKey)
ownIfaceKeys decls = match directUnder ExportedView nsInterfaces decls
  [] => []
  public_ =>
    let shown = omFromNames public_ omEmpty
    classEnvDeclFacts decls
      |> filterList ((n, _, _, _, _, _, _) => omHasKey n shown)
      |> map ((n, _, _, _, _, origin, _) => (
        n,
        regKeyOfTab (ifaceTabKey origin n),
      ))

carriedIfaceKeys : OrdMap (List (String, RegKey)) ->
  UsePath ->
  List (String, RegKey)
carriedIfaceKeys keys path =
  let src = optionOr [] (omLookup (useModId path) keys)
  match importedBindings path
    None => src
    Some bs =>
      let named = omFromNames (map fst bs) omEmpty
      filterList (r => omHasKey (fst r) named) src

-- `methodRowUnder` for the interface rows, out of the folded index [ifaces].
ifaceRowUnder : ExportView ->
  OrdMap (List (String, List String)) ->
  List Decl ->
  List (String, List String)
ifaceRowUnder view ifaces decls =
  directUnder view nsIfaceMethods decls
    ++ carriedIfaceRows ifaces (carriedPaths view decls)

methodRowsInto : GraphCtx ->
  Int ->
  List Decl ->
  OrdMap (List MethodRow) ->
  OrdMap (List MethodRow)
methodRowsInto gctx ord xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go ((DAttrib _ d) :: rest) acc = go rest (go [d] acc)
    go ((DInterface { name, typarams, typaramKinds, methods, ifaceOrigin, ... }) :: rest) acc =
      go
        rest
        (methodRowsOfIface
          ord
          IfaceRef { irName = name, irOrigin = ifaceOrigin }
          (regKeyOfTab (ifaceTabKey ifaceOrigin name))
          typarams
          (declGradedScope gctx typarams typaramKinds)
          methods
          acc)
    go (_ :: rest) acc = go rest acc

-- A declaration with no module id mints no `Ident` and contributes no row (honest
-- absence, §8 I6.3).  Upsert BY IDENTITY: two interfaces of one module declaring the
-- same method name share one `Ident` (resolve rejects that module with
-- `R-DUPLICATE-IFACE-METHOD`), and the later declaration replaces the earlier, so a
-- spelling's row list holds DISTINCT declarations only.
methodRowsOfIface : Int ->
  IfaceRef ->
  RegKey ->
  List String ->
  List (String, List Kind) ->
  List IfaceMethod ->
  OrdMap (List MethodRow) ->
  OrdMap (List MethodRow)
methodRowsOfIface ord iface key typarams scope xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go ((IfaceMethod mname mty _ _) :: rest) acc =
      let acc2 = match mkIdent NsMethod iface.irOrigin mname
        None => acc
        Some ident =>
          let row = MethodRow {
            mrIdent = ident,
            mrOrd = ord,
            mrIface = key,
            mrEntry = (iface, typarams, mty, scope),
          }
          omInsert
            mname
            (filterList
                (r => r.mrIdent /= ident)
                (optionOr [] (omLookup mname acc))
              ++ [row])
            acc
      go rest acc2

export
methodRowById : Ident -> List MethodRow -> Option MethodRow
methodRowById _ [] = None
methodRowById ident (r :: rest)
  | r.mrIdent == ident = Some r
  | otherwise = methodRowById ident rest

-- The witness predicates (`anyUsePathBinds` and below) take a declaration as an
-- `(Ident, MethodEntry)` pair.
export
methodRowCand : MethodRow -> (Ident, MethodEntry)
methodRowCand r = (r.mrIdent, r.mrEntry)

export
methodRowIface : MethodRow -> IfaceRef
methodRowIface r = match r.mrEntry
  (iface, _, _, _) => iface

-- The implicit prelude's declaration of [n], when it is one of [cs].
export
methodPreludeRow : String -> List MethodRow -> Option MethodRow
methodPreludeRow n cs = do
  ident <- mkIdent NsMethod (OriginModule "core") n
  methodRowById ident cs

-- The DISCRIMINATING (receiver) typaram(s) of an interface — its FIRST typaram.
-- A multi-param interface (`FromEntries c e`) dispatches on its head/receiver
-- param `c`; the trailing `e` is a phantom element param that may appear in
-- argument types (`List e`) WITHOUT making the method arg-position dispatched.
-- Classifying by ALL typarams mis-routes `fromEntries : List e -> c` to its `List`
-- argument (an arg-tag site that has no `List` impl) instead of return-position
-- dispatch on `c`.  Single-param interfaces are unaffected (`take 1` is identity).
export
dispatchTyparams : List String -> List String
dispatchTyparams [] = []
dispatchTyparams (p :: _) = [p]

-- tvs maps a declared type-parameter name to its tyvar
-- named effect-tail variables in a signature (`<IO | e>` → ["e"]); the same
-- source name must share one effvar across the whole signature, linking a HOF's
-- callback effect to its result effect
export
effTailNames : Ty -> List String
effTailNames (TyVar _) = []
effTailNames (TyCon { tyConName = _ }) = []
effTailNames (TyApp a b) = effTailNames a ++ effTailNames b
effTailNames (TyFun a b) = effTailNames a ++ effTailNames b
effTailNames (TyTuple ts) = flatMap effTailNames ts
effTailNames (TyEffect _ tail t) = tail ++ effTailNames t
effTailNames (TyConstrained _ t) = effTailNames t
-- A bare row atom (#997) carries its own tail var directly (no wrapped type
-- to recurse into) — same tail-var-sharing contract as `TyEffect`'s arm
-- above (see the `effect_param.mdk` regression guard for why this matters:
-- a KRow arg's tail var must resolve to the SAME shared effvar cell
-- wherever it recurs in a signature).
-- Deliberately NAME-based, matching the pre-existing `TyEffect` arm above
-- (NOT new to this arm — a `TyEffect` nested in a non-KRow argument slot,
-- e.g. `List (<e> T)`, has always had the identical property): this walker
-- has no kind context, so it cannot tell a row sitting in a genuinely
-- KRow-kinded slot from one sitting in a Type-kinded slot that merely LOOKS
-- like a row syntactically (`List <e>`, `List (<e> T)`). `undeterminedRetEffVars`
-- (below) is documented as needing a KIND-AWARE argument-carrier test for
-- exactly this reason and pairs this with the actually-kind-aware
-- `rowArgNames`; this arm's over-counting is a residual channel of the same
-- shape as that pre-existing gap, not a new one — see #784.
effTailNames (TyRow _ tail _) = tail
effTailNames (TyAuth _ _) = []
effTailNames (TyNamed _ t _) = effTailNames t
effTailNames (TyQual t _ _) = effTailNames t

export
lookupBinding : TcEnv -> String -> Option EnvBinding
lookupBinding env n = omLookup n env.teVars

export
lookupVar : TcEnv -> String -> Option Scheme
lookupVar env n = match omLookup n env.teVars
  Some binding => Some binding.ebValue.vsScheme
  None => lookupCtorIdent env None n

export
lookupMethodRow : TcEnv -> String -> Option MethodSchemeRow
lookupMethodRow env n = do
  binding <- lookupBinding env n
  binding.ebMethodRow

-- The scheme of the constructor an occurrence spelled [n] denotes, [origin]
-- being the declaring module resolve stamped on the occurrence.
export
lookupCtor : TcEnv -> TyConOrigin -> String -> Option Scheme
lookupCtor env origin n = lookupCtorIdent env (mkIdent NsCtor origin n) n

-- As `lookupCtor`, for an occurrence that carries the constructor's own identity.
export
lookupCtorIdent : TcEnv -> Option Ident -> String -> Option Scheme
lookupCtorIdent env ident n = spLookup ident n env.teCtors

export
extendVar : TcEnv -> String -> Scheme -> TcEnv
extendVar env n s =
  { env | teVars = omInsert n (ordinaryEnvBinding s) env.teVars }

export
extendVars : TcEnv -> List (String, Scheme) -> TcEnv
extendVars env vars =
  extendBindings env (map ((n, s) => (n, ordinaryEnvBinding s)) vars)

export
extendMethodRow : TcEnv -> String -> MethodSchemeRow -> TcEnv
extendMethodRow env n row =
  { env | teVars = omInsert n (methodEnvBinding row) env.teVars }

export
extendMethodRows : TcEnv -> List MethodSchemeRow -> TcEnv
extendMethodRows env [] = env
extendMethodRows env (row :: rest) =
  let env2 =
    if methodRowCanCarry row then
      extendMethodRow env row.msrName row
    else
      extendVar env row.msrName row.msrScheme
  extendMethodRows env2 rest

export
extendBindings : TcEnv -> List (String, EnvBinding) -> TcEnv
extendBindings env [] = env
extendBindings env bindings = { env |
  teVars = omFromPairs bindings env.teVars,
}

-- A selected standalone is a term binding, even when a method is also visible
-- under its spelling. Keep both descriptors in the lexical environment. A local
-- binder replaces the complete entry, so no hidden outer initializer survives.
export
lookupStandaloneValue : TcEnv -> String -> Option ValueScheme
lookupStandaloneValue env name = do
  binding <- lookupBinding env name
  binding.ebStandalone

-- #739: is [name] an imported or constrained prelude value (has a known source module)?  A miss in
-- the qual constraint table for such a name is authoritative ("unconstrained in its
-- source"), so `declaredConstraintFor` must NOT fall through to the source-blind bare-name
-- table for it.  A local name and an unconstrained prelude one are absent here.
export
hasImportDefiner : ModuleCtx -> String -> Bool
hasImportDefiner mctx name =
  isSome (omLookup name mctx.mcCells.currentImportDefinersRef.value)

export
bindingWithStandalone : EnvBinding -> ValueScheme -> EnvBinding
bindingWithStandalone binding source = EnvBinding {
  ebValue = binding.ebValue,
  ebMethodRow = binding.ebMethodRow,
  ebStandalone = Some source,
  ebBuiltBy = None,
}

export
extendTermBindings : TcEnv -> List (String, Scheme) -> TcEnv
extendTermBindings env [] = env
extendTermBindings env ((name, scheme) :: rest) =
  extendTermBindings
    (extendBindings env [
      (
        name,
        bindingWithStandalone
          (ordinaryEnvBinding scheme)
          (ordinaryValueScheme scheme),
      ),
    ])
    rest

-- #837 incr2: like extendVar/extendVars, but FLAG the introduced names local.
-- Route every genuine body-local binder (let/where/lambda/pattern/prop/do
-- binders) through these; the is-local flag then answers the two guard sites.
-- A local binder shadows the α-let entry of its name: the abstraction reads
-- a name by its binding, never by a spelling an outer let happens to share.
export
extendLocalVar : TcEnv -> String -> Scheme -> TcEnv
extendLocalVar env n s = extendLocalAs AParam env n s

extendLocalAs : AlphaBinder -> TcEnv -> String -> Scheme -> TcEnv
extendLocalAs binder env n s = { env |
  teVars = omInsert n (ordinaryEnvBinding s) env.teVars,
  teAlphaLets = (n, binder) :: env.teAlphaLets,
  teIsLocal = omInsert n True env.teIsLocal,
}

-- [env] with the local [n] bound to the value of [rhs].  A `let` of a value
-- does not see itself, so the abstraction reads [rhs] in the scope before it:
-- a name [rhs] shares with [n] is the binding [n] hides.
export
extendLocalLet : TcEnv -> String -> Scheme -> Expr -> TcEnv
extendLocalLet env n s rhs = extendLocalAs (ALet rhs) env n s

export
extendLocalVars : TcEnv -> List (String, Scheme) -> TcEnv
extendLocalVars env [] = env
extendLocalVars env ((n, s) :: rest) =
  extendLocalVars (extendLocalVar env n s) rest

-- [n], bound in [env] by the as-pattern binder of [built], holds a value the
-- constructor of [built] built.
export
builtBy : TcEnv -> (String, (BinderId, Ident)) -> TcEnv
builtBy env (n, built) = match omLookup n env.teVars
  Some binding => { env |
    teVars = omInsert n { binding | ebBuiltBy = Some built } env.teVars,
  }
  None => env

-- The constructor that built the value [n] holds and the as-pattern binder
-- that says so, where the binding of [n] in scope is that binder's.
export
lookupBuiltBy : TcEnv -> String -> Option (BinderId, Ident)
lookupBuiltBy env n = do
  binding <- omLookup n env.teVars
  binding.ebBuiltBy

-- #837 incr2: is `n` currently bound as a BODY-LOCAL binding?  Presence in the
-- is-local map means local (only `extendLocalVar[s]` insert, always True).
export
lookupLocalFlag : TcEnv -> String -> Bool
lookupLocalFlag env n = omHasKey n env.teIsLocal

-- [env] with the constructor [n] of the type [owner] that the module [origin]
-- declares.
export
addCtor : TcEnv -> TyConOrigin -> String -> String -> Scheme -> TcEnv
addCtor env origin owner n s =
  { env | teCtors = spInsert (mkIdent NsCtor origin n) n owner s env.teCtors }

-- An environment holding the constructors [cs] and nothing else, in the module [mctx].
export
withCtors : ModuleCtx -> SpellingPop Scheme -> TcEnv
withCtors mctx cs = TcEnv {
  teVars = omEmpty,
  teCtors = cs,
  teAlphaLets = [],
  teIsLocal = omEmpty,
  teDyn = dynFor mctx,
}

-- [n], already bound in [env], read by the abstraction as [rhs].  The entry
-- sits over the binding's own, so [rhs] does not read an outer definition of
-- the name: this is for a binding whose right-hand side sees itself, a
-- recursive `let` or a member of a group.
export
seedAlphaLets : TcEnv -> String -> Expr -> TcEnv
seedAlphaLets env n rhs =
  { env | teAlphaLets = (n, ALet rhs) :: env.teAlphaLets }

-- read the accumulated α-let scope (for the hole-fill site)
export
envAlphaLets : TcEnv -> List (String, AlphaBinder)
envAlphaLets env = env.teAlphaLets

-- #1386: `import m as A` puts `A.mth` in scope as a second SPELLING of the method
-- `mth`, and an occurrence written that way keeps it — `renameAliasedMethods` no
-- longer rewrites it, because rewriting erased the distinction that makes the
-- occurrence decidable (see `aliasQualifiedMethodEntries`); `import m.{mth as loc}`
-- puts `loc` in scope the same way.  The rows above are keyed by the method's OWN
-- declared name, so the spelling has to be resolved back to it before the row can
-- match.  Any other occurrence is its own origin.
export
originMethodName : ModuleCtx -> String -> String
originMethodName mctx name =
  optionOr name (niLookup name mctx.mcCells.aliasMethodOriginsRef.value)

-- One `methodIfaceHere`, not two.  Leg 1 (this reader) and Leg 3
-- (`ieImplExistsForHead`) both need "which declaration does this module admit for
-- [name]", and they must get it from the SAME read — S2-DECL (b) is precisely the rule
-- that both halves come from one declaration, so two near-duplicate readers of
-- `methodEntryHere` would be the defect wearing the fix's clothes.  The definition
-- lives with `MethodEnv`; this site consumes it.
--
-- `sameTyConHead`, not a bare `irName` compare: this is a LOOKUP, where a false HIT is a wrong dispatch index (silent
-- wrongness) and a false MISS routes the call site to the standalone instead of falling back
-- to a bare-name answer — see `:9088-9101` for why that is a routing change, not a
-- free miss.
export
lookupIdxById : IfaceRef ->
  String ->
  List ((IfaceRef, String), Int) ->
  Option Int
lookupIdxById iface n xs0 = go xs0
  where
    go [] = None
    go (((ir, mn), i) :: rest)
      | mn == n
        && sameTyConHead ir.irName ir.irOrigin iface.irName iface.irOrigin =
        Some i
      | otherwise = go rest

-- `ebMethodRow = Some` certifies this predicate.  Every environment producer either
-- calls `extendMethodRows`, or installs a row returned by `admittedRowFor`; both
-- gate on this function.  Keeping the certificate at the binding boundary avoids
-- rebuilding method identities and walking declared types at every occurrence.
export
methodRowCanCarry : MethodSchemeRow -> Bool
methodRowCanCarry row =
  isSome (identOriginOf row.msrIface.irOrigin)
    && not
      (anyArgMentions
        (dispatchTyparams row.msrTyparams)
        (methodArgs row.msrType))

-- The checked type of a name in scope, for the abstraction's variable rule.  A
-- name whose scheme quantifies has no one type: each use has its own, and the
-- scheme's variables are not a use's to unify.
export
envVarType : TcEnv -> String -> Option Mono
envVarType env x = do
  b <- lookupBinding env x
  match b.ebValue.vsScheme
    Forall [] [] [] _ _ ty => Some ty
    _ => None

-- The record declared latest under the spelling [name], for a reader with no
-- identity to ask by.
export
lookupRecordByName : ModuleCtx -> String -> Option RecordInfo
lookupRecordByName mctx name =
  spLookup None name mctx.mcCells.recordPopRef.value

-- The record a head spelled [name] names, [origin] being the declaring module
-- the stamp gave the constructor the head binds.  A bound constructor that is
-- not a record (a positional `R` beside an imported record type `R`) answers
-- nothing.
export
lookupHeadRecord : ModuleCtx -> String -> TyConOrigin -> Option RecordInfo
lookupHeadRecord mctx name origin =
  spLookup (mkIdent NsCtor origin name) name mctx.mcCells.recordPopRef.value

-- ── Declared kinds (EFFECTS-SEMANTICS §6.1–§6.3, §6.8) ──────────────────
-- A data / newtype / alias parameter is `Effect`-kinded (KRow) iff its head
-- DECLARES it so — `data Async (e : Effect) a`.  The inference rule this
-- replaces ("KRow iff the name appears in some field's effect tail") is
-- retired, per §6.3's surgical rule: an UNANNOTATED parameter may be inferred
-- at any kind that contains no `Effect`: `Type`, or an arrow over `Type`
-- (`declKindsIn`).  An unannotated parameter used as a row is a kind error,
-- reported by `checkDeclaredKinds` at the field that demands the kind; here it
-- is simply KType, so elaboration continues.
export
declParamKinds : GraphCtx -> List String -> List (Option KindAnn) -> List Kind
declParamKinds gctx params anns = map (kindOfAnn gctx) (padAnns params anns)

-- the annotation list is positional and the same length as the parameter
-- list; pad defensively so a short list never truncates the kinds.
export
padAnns : List String -> List (Option KindAnn) -> List (Option KindAnn)
padAnns [] _ = []
padAnns (_ :: ps) (a :: rest) = a :: padAnns ps rest
padAnns (_ :: ps) [] = None :: padAnns ps []

kindOfAnn : GraphCtx -> Option KindAnn -> Kind
kindOfAnn gctx (Some a) = kindAnnAtom gctx a
kindOfAnn _gctx None = KType

-- an INTERFACE parameter's slot kinds from its declared arrow kind: `Effect ->
-- Type -> Type` is `[KRow, KType]` (the final `Type` is the result, not a
-- slot).  An atomic annotation has no slots.
export
kindAnnSlots : GraphCtx -> KindAnn -> List Kind
kindAnnSlots gctx (KindArrow a b) = kindAnnAtom gctx a :: kindAnnSlots gctx b
kindAnnSlots _gctx _ = []

kindAnnAtom : GraphCtx -> KindAnn -> Kind
kindAnnAtom _gctx KindType = KType
kindAnnAtom _gctx KindEffect = KRow
kindAnnAtom gctx (KindAuthority l o pat _) =
  KAuth (EffLabel l o) (rangedOver gctx (EffLabel l o) pat)
kindAnnAtom gctx (KindArrow a b) =
  KArrow (kindAnnAtom gctx a) (kindAnnAtom gctx b)

-- ── Inferred parameter kinds (EFFECTS-SEMANTICS §6.3, §6.4) ─────────────
-- An unannotated parameter takes the first constructor kind its uses fix, in
-- written order: applied to arguments it is the arrow from their kinds to
-- `Type`, each argument's kind its own (a head's parameters it leaves
-- unapplied, a variable's kind, `Type` otherwise), and written bare where a
-- head's parameter (or an interface's) is a constructor it takes that
-- parameter's kind.  Any other use fixes nothing, so a parameter with no such
-- use is `Type`, a phantom included.  A use that disagrees with the kind is
-- the written type's error (`reportWrittenKinds`).

-- `k1 -> … -> kn -> Type` for a head whose parameters have kinds [ks].
export
kindOfParams : List Kind -> Kind
kindOfParams [] = KType
kindOfParams (k :: ks) = KArrow k (kindOfParams ks)

-- The parameter kinds `kindOfParams` builds an arrow from.
export
kindParams : Kind -> List Kind
kindParams (KArrow d r) = d :: kindParams r
kindParams _ = []

-- A kind of `Type` and arrows alone, the kinds inference may fix (§6.3).
export
kindTypeOnly : Kind -> Bool
kindTypeOnly KType = True
kindTypeOnly (KArrow d r) = kindTypeOnly d && kindTypeOnly r
kindTypeOnly (KRow | KAuth _ _) = False

-- Two `Authority` kinds agree only on one label and one `*` (§6.1).
export
kindEq : Kind -> Kind -> Bool
kindEq KType KType = True
kindEq KRow KRow = True
kindEq (KAuth l1 p1) (KAuth l2 p2) = labelKey l1 == labelKey l2 && p1 == p2
kindEq (KArrow d1 r1) (KArrow d2 r2) = kindEq d1 d2 && kindEq r1 r2
kindEq _ _ = False

-- Whether what has kind [got] is refused at a position of kind [want].  Only a
-- position of a kind of `Type` and arrows is judged, and what is there may not be a lone
-- row or authority, which the checks of those kinds judge.
export
kindClashes : Kind -> Kind -> Bool
kindClashes got want =
  (kindTypeOnly got || isNonEmptyL (kindParams got))
    && kindTypeOnly want
    && not (kindEq got want)

-- What judging a written type's kinds reads, each answer `None` for a name
-- not known: the parameter kinds of a head as positions that fix a variable
-- written there ([krSlots]), of a head written as an argument ([krHeads]),
-- and of an interface ([krIfaces]).  A judge of one type passes one head
-- table as both; inference of a declaration's own heads asks [krSlots] only
-- for heads that have a constructor parameter, the only ones whose positions
-- can fix a constructor kind.
public export data KindReads = KindReads {
  krSlots : TyConOrigin -> String -> Option (List Kind),
  krHeads : TyConOrigin -> String -> Option (List Kind),
  krIfaces : TyConOrigin -> String -> Option (List Kind),
}

-- The kind other than `Type` each variable occurrence of [ty] fixes, in
-- written order, an `Effect` or `Authority` one included, with [vars] the
-- kinds of variables known so far and [pos] the kind the position of [ty]
-- takes (`None` where it is unknown).  A variable applied to arguments has
-- the kind built from theirs (`argKindOf`), so `f Option` fixes
-- `f : (Type -> Type) -> Type`; and its arguments sit at the parameter kinds
-- its known kind gives (`varSlots`), so `f h` then fixes `h : Type -> Type`.
export
kindUses : KindReads ->
  List (String, Kind) ->
  Option Kind ->
  Ty ->
  List (String, Kind)
kindUses reads vars pos ty = match tyAppSpine ty
  (TyVar v, []) => match pos
    Some KType => []
    Some k => [(v, k)]
    None => []
  (TyVar v, args) =>
    (v, kindOfParams (map (argKindOf reads.krHeads vars) args))
      :: kindUsesAt reads vars (varSlots vars v) args
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    if anyList takesPosition args then
      kindUsesAt reads vars (optionOr [] (reads.krSlots o n)) args
    else
      flatMap (kindUses reads vars None) args
  (hd, []) => kindUsesIn reads vars pos hd
  (hd, args) =>
    kindUsesIn reads vars None hd ++ flatMap (kindUses reads vars None) args

-- The parameter kinds of [v]'s known kind, where it is over `Type` alone.
varSlots : List (String, Kind) -> String -> List Kind
varSlots vars v = match lookupAssoc v vars
  Some k if kindTypeOnly k => kindParams k
  _ => []

-- The kind of [ty] written as an argument: what a head or a variable of
-- constructor kind leaves unapplied, and `Type` for any other type.
argKindOf : (TyConOrigin -> String -> Option (List Kind)) ->
  List (String, Kind) ->
  Ty ->
  Kind
argKindOf heads vars ty = match tyAppSpine ty
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    leftUnapplied (optionOr [] (heads o n)) (listLen args)
  (TyVar v, args) => match lookupAssoc v vars
    Some k => leftUnapplied (kindParams k) (listLen args)
    None => KType
  _ => KType

-- The kind of a head of parameter kinds [params] applied to [n] arguments,
-- where that is an arrow over `Type` (`Type` otherwise).
leftUnapplied : List Kind -> Int -> Kind
leftUnapplied params n =
  let k = kindOfParams (drop n params)
  if n <= listLen params && kindTypeOnly k then k else KType

-- Only a variable written bare (under any wrapper `kindUsesIn` passes its
-- position through) takes its kind from its position, so a head whose
-- arguments hold none is not looked up.
takesPosition : Ty -> Bool
takesPosition (TyVar _) = True
takesPosition (TyEffect _ _ t) = takesPosition t
takesPosition (TyConstrained _ t) = takesPosition t
takesPosition (TyNamed _ t _) = takesPosition t
takesPosition (TyQual t _ _) = takesPosition t
takesPosition _ = False

-- The forms `tyAppSpine` leaves whole.  A row or an authority term writes no
-- type variable at a kind of `Type`'s family.
kindUsesIn : KindReads ->
  List (String, Kind) ->
  Option Kind ->
  Ty ->
  List (String, Kind)
kindUsesIn reads vars _ (TyFun a b) =
  kindUses reads vars (Some KType) a ++ kindUses reads vars (Some KType) b
kindUsesIn reads vars _ (TyTuple ts) =
  flatMap (kindUses reads vars (Some KType)) ts
kindUsesIn reads vars pos (TyEffect _ _ t) = kindUses reads vars pos t
kindUsesIn reads vars pos (TyConstrained cs t) =
  flatMap (constraintKindUses reads vars) cs ++ kindUses reads vars pos t
kindUsesIn reads vars pos (TyNamed _ t _) = kindUses reads vars pos t
kindUsesIn reads vars pos (TyQual t _ _) = kindUses reads vars pos t
kindUsesIn _ _ _ _ = []

constraintKindUses : KindReads ->
  List (String, Kind) ->
  Constraint ->
  List (String, Kind)
constraintKindUses reads vars (Constraint { constraintHead = n, constraintOrigin = o, constraintArgs = args }) =
  kindUsesAt reads vars (optionOr [] (reads.krIfaces o n)) args

-- Argument i at the i-th of [slots]; an argument past them is at no known kind.
kindUsesAt : KindReads ->
  List (String, Kind) ->
  List Kind ->
  List Ty ->
  List (String, Kind)
kindUsesAt reads vars xs0 xs1 = go xs0 xs1
  where
    go _ [] = []
    go (k :: ks) (a :: as2) = kindUses reads vars (Some k) a ++ go ks as2
    go [] (a :: as2) = kindUses reads vars None a ++ go [] as2

-- The kind of each variable [items] write, each item a type with the kind
-- its position takes: [declared] first, then a kind involving `Effect` or
-- `Authority` (left to the checks of those kinds), then every other use
-- joined (`kindJoin`), so the order of the uses decides nothing (§6.2: every
-- use must agree).  A variable passed as an argument of another gives that
-- one its kind and takes from it the kind of that parameter, so the uses are
-- read again until no kind changes; a chain of variables each passed to the
-- next bounds the rounds.  Only a passed variable of known kind or a
-- parameter of constructor kind has anything to carry.
export
varKindsOf : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  List (String, Kind)
varKindsOf reads declared items =
  let first = varKindsRound reads declared items declared
  if isNonEmptyL first
    && carriesKind first (flatMap (it => varArgNames (snd it)) items) then
    varKindsFix reads declared items (listLen first) first
  else
    first

-- Whether a variable passed to another, [passed], is of a kind [vars] know,
-- or a known kind takes a constructor, so another round can change a kind.
carriesKind : List (String, Kind) -> List String -> Bool
carriesKind vars passed =
  anyList (v => isSome (lookupAssoc v vars)) passed
    || isNonEmptyL passed && anyList (e => takesConstructor (snd e)) vars

takesConstructor : Kind -> Bool
takesConstructor k = anyList kindHasArrow (kindParams k)

varKindsFix : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  Int ->
  List (String, Kind) ->
  List (String, Kind)
varKindsFix reads declared items fuel0 cur0 = go fuel0 cur0
  where
    go fuel cur =
      let next = varKindsRound reads declared items cur
      if fuel <= 0 || sameVarKinds cur next then next else go (fuel - 1) next

varKindsRound : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  List (String, Kind) ->
  List (String, Kind)
varKindsRound reads declared items vars =
  let used = flatMap (it => kindUses reads vars (fst it) (snd it)) items
  declared
    ++ filterList (u => not (kindTypeOnly (snd u))) used
    ++ joinedKinds (filterList (u => kindTypeOnly (snd u)) used)

-- One entry per variable of [uses], its kinds joined, in first-use order.
joinedKinds : List (String, Kind) -> List (String, Kind)
joinedKinds [] = []
joinedKinds ((v, k) :: rest) =
  let (mine, others) = partition (u => fst u == v) rest
  (v, fold kindJoin k (map snd mine)) :: joinedKinds others

-- The kind over `Type` and arrows that both [a] and [b] agree with, `Type`
-- read as what a use leaves unknown: `f h` (`h` not yet known) and
-- `f Option` join to `(Type -> Type) -> Type`.  Uses that do not agree join
-- too, and the check then reports the one the joined kind rejects.
kindJoin : Kind -> Kind -> Kind
kindJoin (KArrow d1 r1) (KArrow d2 r2) =
  KArrow (kindJoin d1 d2) (kindJoin r1 r2)
kindJoin KType b = b
kindJoin (a@(KRow | KAuth _ _ | KArrow _ _)) _ = a

sameVarKinds : List (String, Kind) -> List (String, Kind) -> Bool
sameVarKinds ((a, ka) :: as2) ((b, kb) :: bs) =
  a == b && kindEq ka kb && sameVarKinds as2 bs
sameVarKinds [] [] = True
sameVarKinds _ _ = False

-- The variables [ty] passes as an argument of a variable, the only uses whose
-- kind feeds another's (`argKindOf`).
varArgNames : Ty -> List String
varArgNames ty = match tyAppSpine ty
  (TyVar _, args) => flatMap argHeadVar args ++ flatMap varArgNames args
  (_, []) => varArgNamesIn ty
  (hd, args) => varArgNamesIn hd ++ flatMap varArgNames args

argHeadVar : Ty -> List String
argHeadVar ty = match tyAppSpine ty
  (TyVar v, _) => [v]
  _ => []

varArgNamesIn : Ty -> List String
varArgNamesIn (TyFun a b) = varArgNames a ++ varArgNames b
varArgNamesIn (TyTuple ts) = flatMap varArgNames ts
varArgNamesIn (TyEffect _ _ t) = varArgNames t
varArgNamesIn (TyConstrained _ t) = varArgNames t
varArgNamesIn (TyNamed _ t _) = varArgNames t
varArgNamesIn (TyQual t _ _) = varArgNames t
varArgNamesIn _ = []

-- The interface of each constraint [ty] writes.
constraintHeadsIn : Ty -> List String
constraintHeadsIn (TyConstrained cs t) =
  map (c => c.constraintHead) cs ++ constraintHeadsIn t
constraintHeadsIn (TyApp a b) = constraintHeadsIn a ++ constraintHeadsIn b
constraintHeadsIn (TyFun a b) = constraintHeadsIn a ++ constraintHeadsIn b
constraintHeadsIn (TyTuple ts) = flatMap constraintHeadsIn ts
constraintHeadsIn (TyEffect _ _ t) = constraintHeadsIn t
constraintHeadsIn (TyNamed _ t _) = constraintHeadsIn t
constraintHeadsIn (TyQual t _ _) = constraintHeadsIn t
constraintHeadsIn (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

-- A constructor kind: an arrow over `Type`.
export
kindHasArrow : Kind -> Bool
kindHasArrow (KArrow d r) = kindTypeOnly (KArrow d r)
kindHasArrow _ = False

-- One kind-bearing head of a declaration list: its key, whether its kinds
-- leave the module (`kindPublicDataDecl`), its parameters with their declared
-- kinds (`None` where unannotated), and every type its body writes.
data KindHead =
  KindHead TabKey Bool (List String) (List (Option Kind)) (List Ty)

-- One entry per declaration of [ds], `None` for one that declares no head.
kindHeadsOf : GraphCtx -> List Decl -> List (Option KindHead)
kindHeadsOf gctx ds = map (d => kindHeadOf gctx (kindPublicDataDecl d) d) ds

-- mirrors `registerData` arm for arm, `DAttrib` unwrapped
kindHeadOf : GraphCtx -> Bool -> Decl -> Option KindHead
kindHeadOf gctx pub x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DData { dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataOrigin = o }) =
      Some
        (KindHead
          (tyTabKey o n)
          pub
          ps
          (declaredParamKinds gctx ps ks)
          (flatMap variantFieldTys vs))
    go (DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeFieldTy = fty, newtypeOrigin = o }) =
      Some
        (KindHead (tyTabKey o n) pub ps (declaredParamKinds gctx ps ks) [fty])
    go (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs, tyAliasOrigin = o }) =
      Some
        (KindHead (tyTabKey o n) pub ps (declaredParamKinds gctx ps ks) [rhs])
    go _ = None

declaredParamKinds : GraphCtx ->
  List String ->
  List (Option KindAnn) ->
  List (Option Kind)
declaredParamKinds gctx ps ks = map (map (kindAnnAtom gctx)) (padAnns ps ks)

-- The resolved parameter kinds of every head of [ds], one entry per
-- declaration (`None` for a declaration that declares no head).  [known]
-- answers for the heads outside [ds]; the heads of [ds] are iterated to a
-- fixpoint, so a head may pass a parameter on to one declared after it.
export
declKindsIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (Option (TabKey, List Kind))
declKindsIn gctx known ds = map (map snd) (declKindsSolved gctx known ds)

-- [declKindsIn]'s heads as a table.
export
declKindEntriesIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (TabKey, List Kind)
declKindEntriesIn gctx known ds = somes (declKindsIn gctx known ds)

-- The entries of the heads of [ds] whose kinds leave the module, solved over
-- all of [ds]: a public head may pass a parameter to a private one.
export
declKindEntriesPublicIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (TabKey, List Kind)
declKindEntriesPublicIn gctx known ds =
  filterMap
    (s => match s
      Some (True, entry) => Some entry
      _ => None)
    (declKindsSolved gctx known ds)

-- Only a head with a constructor parameter can fix another head's parameter
-- at its positions, so only those rows of [known] are indexed for that; the
-- whole of [known] is indexed only when a head is passed to a variable.
declKindsSolved : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (Option (Bool, (TabKey, List Kind)))
declKindsSolved gctx known ds =
  let heads = kindHeadsOf gctx ds
  let arrows =
    if anyList kindHeadInfers heads then
      filterList (e => anyList kindHasArrow (snd e)) known
    else
      []
  let others = if kindHeadsPassHeads heads then tabNameIndex known else omEmpty
  let start = map (map kindHeadStart) heads
  let solved = kindsFixpoint arrows others heads (listLen ds) start
  withPublicity heads solved

-- Whether the kinds of the heads of [ds] read the heads they are solved
-- against beyond those with a constructor parameter (`declKindsSolved`).
export
declKindsReadKnown : GraphCtx -> List Decl -> Bool
declKindsReadKnown gctx ds = kindHeadsPassHeads (kindHeadsOf gctx ds)

kindHeadsPassHeads : List (Option KindHead) -> Bool
kindHeadsPassHeads heads =
  anyList
    (h => match h
      Some (KindHead _ _ _ _ uses) => anyList passesHead uses
      None => False)
    heads

-- Whether [ty] passes a head to a variable (`f Option`), the one use whose
-- kind reads the head's own (`argKindOf`).
passesHead : Ty -> Bool
passesHead ty = match tyAppSpine ty
  (TyVar _, args) => anyList isHeadArg args || anyList passesHead args
  (_, []) => passesHeadIn ty
  (hd, args) => passesHeadIn hd || anyList passesHead args

isHeadArg : Ty -> Bool
isHeadArg ty = match tyAppSpine ty
  (TyCon { tyConName = _ }, _) => True
  _ => False

passesHeadIn : Ty -> Bool
passesHeadIn (TyFun a b) = passesHead a || passesHead b
passesHeadIn (TyTuple ts) = anyList passesHead ts
passesHeadIn (TyEffect _ _ t) = passesHead t
passesHeadIn (TyConstrained _ t) = passesHead t
passesHeadIn (TyNamed _ t _) = passesHead t
passesHeadIn (TyQual t _ _) = passesHead t
passesHeadIn _ = False

kindHeadStart : KindHead -> (TabKey, List Kind)
kindHeadStart (KindHead key _ _ declared _) =
  (key, map (optionOr KType) declared)

withPublicity : List (Option KindHead) ->
  List (Option (TabKey, List Kind)) ->
  List (Option (Bool, (TabKey, List Kind)))
withPublicity ((Some (KindHead _ pub _ _ _)) :: hs) ((Some e) :: es) =
  Some (pub, e) :: withPublicity hs es
withPublicity (_ :: hs) (_ :: es) = None :: withPublicity hs es
withPublicity _ _ = []

-- A round can carry a constructor kind one head further along a chain of
-- heads passing a parameter on, so one round per declaration bounds it.
kindsFixpoint : List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  List (Option KindHead) ->
  Int ->
  List (Option (TabKey, List Kind)) ->
  List (Option (TabKey, List Kind))
kindsFixpoint arrows others heads fuel0 cur0 = go fuel0 cur0
  where
    go fuel cur =
      let table = tabNameIndex (somes cur ++ arrows)
      let reads = KindReads {
        krSlots = headKindsIn table,
        krHeads =
          o n => match tabNameLookup table (tyTabKey o n)
            Some kinds => Some kinds
            None => headKindsIn others o n,
        krIfaces = _ _ => None,
      }
      let next = map (map (kindHeadRound reads)) heads
      if fuel <= 0 || sameKindRows cur next then next else go (fuel - 1) next

kindHeadInfers : Option KindHead -> Bool
kindHeadInfers None = False
kindHeadInfers (Some (KindHead _ _ _ declared _)) = anyList isNone declared

-- A head whose parameters are all declared has nothing to infer.
kindHeadRound : KindReads -> KindHead -> (TabKey, List Kind)
kindHeadRound reads (KindHead key _ ps declared uses) =
  if anyList isNone declared then
    (key, paramKindsFrom (kindEvidence reads ps declared uses) ps declared)
  else
    (key, paramKindsFrom [] ps declared)

-- The constructor kinds the uses of a head's parameters fix, its declared
-- kinds known.
kindEvidence : KindReads ->
  List String ->
  List (Option Kind) ->
  List Ty ->
  List (String, Kind)
kindEvidence reads ps declared uses =
  filterList
    (e => kindHasArrow (snd e))
    (varKindsOf
      reads
      (declaredPairs ps declared)
      (map (t => (Some KType, t)) uses))

declaredPairs : List String -> List (Option Kind) -> List (String, Kind)
declaredPairs (p :: ps) ((Some k) :: ds) = (p, k) :: declaredPairs ps ds
declaredPairs (_ :: ps) (None :: ds) = declaredPairs ps ds
declaredPairs _ _ = []

-- A head's parameter kinds from a name index (`tabNameIndex`), a builtin's
-- where the index has none.
export
headKindsIn : OrdMap (List (TabKey, List Kind)) ->
  TyConOrigin ->
  String ->
  Option (List Kind)
headKindsIn index o n = match tabNameLookup index (tyTabKey o n)
  Some kinds => Some kinds
  None => builtinParamKinds o n

-- A builtin head's parameter kinds: a tuple takes a `Type` per component,
-- `List`, `Ref` and `Array` take one, and every other primitive none.  A head
-- the language provides carries `OriginBuiltin`, and only such a head does.
export
builtinParamKinds : TyConOrigin -> String -> Option (List Kind)
builtinParamKinds OriginBuiltin n
  | contains n ["List", "Ref", "Array"] = Some [KType]
  | otherwise = match tupleTagArity n
    Some k => Some (map (_ => KType) [1..=k])
    None => Some []
builtinParamKinds _ _ = None

-- A table indexed by name, each bucket in table order, so a probe answers
-- what `lookupTab` over the whole table answers.
export
tabNameIndex : List (TabKey, v) -> OrdMap (List (TabKey, v))
tabNameIndex rows = tabNameIndexOnto rows omEmpty

-- The index of [rows] in front of the table [index] indexes.
export
tabNameIndexOnto : List (TabKey, v) ->
  OrdMap (List (TabKey, v)) ->
  OrdMap (List (TabKey, v))
tabNameIndexOnto rows index0 =
  fold
    (index row =>
      let name = tabKeyName (fst row)
      omInsert name (row :: optionOr [] (omLookup name index)) index)
    index0
    (reverseL rows)

export
tabNameLookup : OrdMap (List (TabKey, v)) -> TabKey -> Option v
tabNameLookup index key =
  lookupTab key (optionOr [] (omLookup (tabKeyName key) index))

export
aliasTable : List (TabKey, (List String, Ty)) -> AliasTable
aliasTable rows = AliasTable {
  atRows = rows,
  atByName = tabNameIndex rows,
  atRowLed = anyList rowLedAlias rows,
}

rowLedAlias : (TabKey, (List String, Ty)) -> Bool
rowLedAlias (_, (_, TyEffect _ _ _)) = True
rowLedAlias _ = False

-- [table] with [row] in front, which hides an earlier row of its key.
export
aliasTableWith : (TabKey, (List String, Ty)) -> AliasTable -> AliasTable
aliasTableWith row table = AliasTable {
  atRows = row :: table.atRows,
  atByName = tabNameIndexOnto [row] table.atByName,
  atRowLed = rowLedAlias row || table.atRowLed,
}

-- The parameters and right-hand side of the alias [key] names, if it names one.
export
aliasRow : AliasTable -> TabKey -> Option (List String, Ty)
aliasRow table key = tabNameLookup table.atByName key

-- The declared kinds of the data type [key] where it is written applied to
-- [args], no more of them than it has parameters.  A partial application
-- (`Lz <Stdout>` where a `Type -> Type` is wanted) has its arguments read at
-- their parameters' kinds as a saturated one has; every reader of a written
-- application asks here, so none reads a row or an authority slot the others
-- took for a type.
export
appliedKinds : OrdMap (List (TabKey, List Kind)) ->
  TabKey ->
  List a ->
  Option (List Kind)
appliedKinds index key args = match tabNameLookup index key
  Some kinds if listLen args <= listLen kinds => Some kinds
  _ => None

paramKindsFrom : List (String, Kind) ->
  List String ->
  List (Option Kind) ->
  List Kind
paramKindsFrom ev (_ :: ps) ((Some k) :: ds) = k :: paramKindsFrom ev ps ds
paramKindsFrom ev (p :: ps) (None :: ds) =
  optionOr KType (lookupAssoc p ev) :: paramKindsFrom ev ps ds
paramKindsFrom _ _ _ = []

sameKindRows : List (Option (TabKey, List Kind)) ->
  List (Option (TabKey, List Kind)) ->
  Bool
sameKindRows ((Some (_, a)) :: as2) ((Some (_, b)) :: bs) =
  kindsEq a b && sameKindRows as2 bs
sameKindRows (None :: as2) (None :: bs) = sameKindRows as2 bs
sameKindRows [] [] = True
sameKindRows _ _ = False

export
kindsEq : List Kind -> List Kind -> Bool
kindsEq (a :: as2) (b :: bs) = kindEq a b && kindsEq as2 bs
kindsEq [] [] = True
kindsEq _ _ = False

-- ── #822: interface type-parameter kinds (graded interfaces) ──────────────
-- EFFECTS-SEMANTICS §6 "Graded interfaces": an interface may abstract over a
-- ROW-INDEXED constructor (`f : Row -> Type -> Type`), so that its methods can
-- carry the grade in the type index (`gandThen : f e a -> (a -> <e> f e b) ->
-- f e b`, the graded-lite degenerate the spec admits today).  Data types already
-- have per-parameter kinds (dataParamKindsRef, inferred from a variant field's
-- effect tail by inferParamKinds); interfaces had NO kind source at all, so an
-- abstract head `f e a` elaborated to an opaque `TApp` in which `e` was a plain
-- TYPE variable — which is why the graded-lite signature was rejected outright
-- (T-EFFECT-ARG-UNCOVERED: `f e b` contributed no return-position occurrence).
--
-- Inference mirrors inferParamKinds one level up: slot i of typaram `p` is KRow
-- iff SOME application `p … a_i …` in a method signature puts a bare NAME at slot
-- i that the SAME signature also uses in an effect-tail position (`<e>`).  The
-- per-interface union matters: `gpure : a -> f e a` alone would infer slot 0 as
-- KType, and disagreeing slot kinds across two methods of one interface would
-- elaborate the same index to a row in one and a tyvar in the other.
--
-- No table stores the inference's result.  The inference above (`ifaceParamKindsOf`) has one
-- consumer, the evidence `checkDeclaredKinds` gives the author of an interface
-- whose parameter needed an annotation (`checkIfaceHeadKinds`).  The per-method
-- scope comes from the declared kinds (`declGradedScope`), and stage K's `CE` from
-- the declared kinds and the uses (`ifaceParamKindsDecl`).
export
anyKRow : List Kind -> Bool
anyKRow [] = False
anyKRow (KRow :: _) = True
anyKRow (_ :: rest) = anyKRow rest

-- Whether a slot of kind [k] is an index, an effect row or an authority.
export
kindIsIndex : Kind -> Bool
kindIsIndex (KRow | KAuth _ _) = True
kindIsIndex (KType | KArrow _ _) = False

-- ── the slot key shape ──────────
-- Stage K's `CE` keys a slot as an (identity, slot) pair: `ceRowKey` is
-- `regKeyOfTab (ifaceTabKey o name)` and the slot is supplied POSITIONALLY by
-- `ceRowParamKinds`, so there is no composite key to mint.  The derivation
-- below is why `declGradedScope` carries its scope as an argument.
--
-- ONE key shape: the interface's IDENTITY plus the slot ORDINAL
-- (`regKeyTabAt (ifaceTabKey o iface) i`).  It was the bare string
-- `"\{iface}@\{i}"` until this unit, which is #1257: an ordinary interface and a
-- graded one, same bare name, unrelated modules, one shared key.
-- the slot is an ordinal and stays one.  It is deliberately NOT spliced into the
-- identity's name field — `"Same@0"` is not the name of anything, and putting it
-- there re-creates a bare-string composite inside the very identity that exists to
-- remove one (see `RegKey`'s doc-comment in `types/registry.mdk`).
-- An earlier cut of #822 ALSO stored the bare typaram NAME, so that the
-- elaboration seams — which see a `TyVar h` spine head carrying no interface
-- context — could look it up.  That was an S0: `rowArgNames`/`fromAstTypeE` are the
-- GENERAL signature elaborators (sigToSchemeTvs, astTypeFreshTbl), not an
-- interface-method-only seam, so a program-global `f ↦ [KRow, KType]` was adopted by
-- every unrelated `f a b` in the program — a plain top-level signature
-- (`bad : f Int a -> f String a` type-checked, both arguments erased to `<>` by
-- rowArgOf's catch-all), every OTHER module through the data universe (which is not
-- import-scoped), and the prelude itself (arity-1 `[KRow]` collides with `Mappable`/
-- `Applicative`/`Thenable`/`Foldable`, turning one clean diagnostic into 45
-- mislocated ones).  Poisoning could not save it: an interface-local type-parameter
-- name is simply not a program-global key.  The scope now travels as an explicit
-- argument instead — see declGradedScope and rowArgNamesIn.
-- (`o` is the DECLARATION's identity — `DInterface.ifaceOrigin`, threaded from
-- `registerData`'s record pattern.  Same source, same reason, as
-- `recordParamKinds`' `dataOrigin`: it must not come from ambient state, because
-- `registerAllData` also runs over OTHER modules' decls.)
-- The scope derived straight from the declaration being elaborated, from the
-- kinds its parameters declare (`declaredSlotKinds`).  No name, no table, no
-- lookup — structurally unforgeable.
-- EFFECTS-SEMANTICS §6.3 / §6.8: the graded scope is now DECLARED — an
-- interface parameter is graded iff its head writes an arrow kind with an
-- `Effect` or an `Authority` in it (`(f : Effect -> Type -> Type)`).  The co-occurrence inference
-- (`ifaceParamKindsOf`) is retired as a SOURCE of kinds and survives only as
-- the evidence `checkDeclaredKinds` uses to tell the author which parameter
-- needed the annotation.  [anns] is positional with [typarams].
export
declGradedScope : GraphCtx ->
  List String ->
  List (Option KindAnn) ->
  List (String, List Kind)
declGradedScope gctx ps0 anns0 = go ps0 anns0
  where
    go [] _ = []
    go (p :: ps) [] = go (p :: ps) [None]
    go (p :: ps) (a :: anns) =
      declGradedScopeAdd p (declaredSlotKinds gctx a) (go ps anns)

-- The slot kinds a parameter's declared arrow kind gives it; none otherwise.
declaredSlotKinds : GraphCtx -> Option KindAnn -> List Kind
declaredSlotKinds gctx (Some (KindArrow a b)) =
  kindAnnSlots gctx (KindArrow a b)
declaredSlotKinds _gctx _ = []

-- An interface parameter's RESOLVED slot kinds (§6.3): the declared arrow
-- kind's slots where one is written; otherwise the slots of the constructor
-- kinds its uses fix, in the `requires` clauses and in the methods, joined
-- (`kindJoin`), each method's own variables on their own (`varKindsOf`).  An
-- unannotated parameter is never `Effect`-kinded, so only a use over `Type`
-- counts.
ifaceParamKindsDecl : GraphCtx ->
  KindReads ->
  Option KindAnn ->
  String ->
  List Super ->
  List IfaceMethod ->
  List Kind
ifaceParamKindsDecl gctx _ (Some (KindArrow a b)) _ _ _ =
  kindAnnSlots gctx (KindArrow a b)
ifaceParamKindsDecl _gctx reads _ p supers methods =
  let uses =
    flatMap (superParamKinds reads.krIfaces p) supers
      ++ flatMap (methodParamKind reads p) methods
  match filterList kindHasArrow uses
    k :: ks => kindParams (fold kindJoin k ks)
    [] => []

-- The kind one method's signature gives [p], if it gives one.
methodParamKind : KindReads -> String -> IfaceMethod -> List Kind
methodParamKind reads p (IfaceMethod _ mty _ _) =
  match lookupAssoc p (varKindsOf reads [] [(Some KType, mty)])
    Some k => [k]
    None => []

-- The kind `requires S … p …` gives [p]: the super's parameter kind at each
-- position [p] is passed.
superParamKinds : (TyConOrigin -> String -> Option (List Kind)) ->
  String ->
  Super ->
  List Kind
superParamKinds ifaces p (Super { superHead = n, superParams = ps, superOrigin = o }) =
  match ifaces o n
    Some kinds => map snd (filterList (pk => fst pk == p) (zipL ps kinds))
    None => []

declGradedScopeAdd : String ->
  List Kind ->
  List (String, List Kind) ->
  List (String, List Kind)
declGradedScopeAdd p kinds rest
  | anyList kindIsIndex kinds = (p, kinds) :: rest
  | otherwise = rest

-- Slot kinds of interface typaram [p].  Arity is the FIRST application's; an
-- application at any other arity is ignored (every lookup site guards on the arity
-- anyway, so a mixed-arity head simply stays opaque).
export
ifaceParamKindsOf : String -> List IfaceMethod -> List Kind
ifaceParamKindsOf p methods = match flatMap (ifaceMethodVarApps p) methods
  [] => []
  apps@((args0, _) :: _) =>
    ifaceSlotKinds
      (listLen args0)
      0
      (filterList (a => listLen (fst a) == listLen args0) apps)

-- every application of [p] in one method signature, paired with that signature's
-- effect-tail names (the "same signature" side of the KRow rule).
ifaceMethodVarApps : String -> IfaceMethod -> List (List Ty, List String)
ifaceMethodVarApps p (IfaceMethod _ mty _ _) =
  let tails = dedup (effTailNames mty)
  map (args => (args, tails)) (varHeadApps p mty)

ifaceSlotKinds : Int -> Int -> List (List Ty, List String) -> List Kind
ifaceSlotKinds arity i0 apps = go i0
  where
    go i
      | i >= arity = []
      | otherwise = (if anySlotIsRow i apps then KRow else KType) :: go (i + 1)

anySlotIsRow : Int -> List (List Ty, List String) -> Bool
anySlotIsRow _ [] = False
anySlotIsRow i ((args, tails) :: rest) = match nthTy i args
  Some (TyVar n) => contains n tails || anySlotIsRow i rest
  _ => anySlotIsRow i rest

-- every application whose SPINE HEAD is the type VARIABLE [p], as its argument
-- list.  The head of a spine is an atom (TyCon/TyVar), so recursing through the
-- arguments alone covers the whole tree.
varHeadApps : String -> Ty -> List (List Ty)
varHeadApps p (TyApp a b) =
  let sp = tyAppSpine (TyApp a b)
  varHeadHere p (fst sp) (snd sp) ++ flatMap (varHeadApps p) (snd sp)
varHeadApps p (TyFun a b) = varHeadApps p a ++ varHeadApps p b
varHeadApps p (TyTuple ts) = flatMap (varHeadApps p) ts
varHeadApps p (TyEffect _ _ t) = varHeadApps p t
varHeadApps p (TyConstrained _ t) = varHeadApps p t
varHeadApps p (TyNamed _ t _) = varHeadApps p t
varHeadApps p (TyQual t _ _) = varHeadApps p t
varHeadApps _ (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

varHeadHere : String -> Ty -> List Ty -> List (List Ty)
varHeadHere p (TyVar h) args
  | h == p = [args]
  | otherwise = []
varHeadHere _ _ _ = []

-- ── top-level driver ──────────────────────────────────────────────────────
export
funClausePair : FunClause -> (List Pat, Expr)
funClausePair (FunClause pats body) = (pats, body)

-- Every function clause [decls] define, in declaration order, folded from the
-- right as `step name patterns body`.  A `DFunDef` is one clause; a top-level
-- `let rec … with …` (`DLetGroup`) gives one per clause of each binding, exactly
-- like a multi-clause `DFunDef`, so the SCC builder groups the mutually recursive
-- members and gives them schemes on the letrec-group path; an attribute is seen
-- through.  The typechecker's one reading of these shapes (`eval/eval.mdk` keeps
-- its own, importing nothing from `types/`).
export
foldFunClauses : (String -> List Pat -> Expr -> b -> b) -> b -> List Decl -> b
foldFunClauses step end decls = go decls
  where
    go [] = end
    go ((DFunDef _ n pats body _ _) :: rest) = step n pats body (go rest)
    go ((DLetGroup _ binds) :: rest) =
      foldRight (letClauses step) (go rest) binds
    go ((DAttrib _ d) :: rest) = go (d :: rest)
    go (_ :: rest) = go rest

letClauses : (String -> List Pat -> Expr -> b -> b) -> LetBind -> b -> b
letClauses step (LetBind n clauses _ _) end = foldRight clause end clauses
  where
    clause (FunClause pats body) rest = step n pats body rest

export
funDefs : List Decl -> List (String, (List Pat, Expr))
funDefs decls =
  foldFunClauses (n pats body rest => (n, (pats, body)) :: rest) [] decls

-- argument types of a method (strip leading constraint/effect wrappers + arrows)
export
methodArgs : Ty -> List Ty
methodArgs (TyConstrained _ t) = methodArgs t
methodArgs (TyEffect _ _ t) = methodArgs t
methodArgs (TyFun a b) = a :: methodArgs b
methodArgs _ = []

export
anyArgMentions : List String -> List Ty -> Bool
anyArgMentions _ [] = False
anyArgMentions typarams (ty :: rest) =
  argMentions typarams ty || anyArgMentions typarams rest

-- the dispatch var of a method-level slot: its first tyvar that is not an
-- interface param, else its first tyvar.  Empty for a constraint over no tyvar.
constraintSlotDispatchVar : List String -> Constraint -> List String
constraintSlotDispatchVar typarams (Constraint { constraintArgs = args }) =
  let vars = flatMap tyVarNames args
  match removeAllS typarams vars
    n :: _ => [n]
    [] => match vars
      n :: _ => [n]
      [] => []

-- the shared retest, and it is spelling-KEYED THROUGH `dispHeadTab` ON PURPOSE —
-- it must be the same projection the bucketing applies, never A STRONGER ONE.
-- Every head comparison in this file bottoms out here (`headTabEq`
-- and `ieImplExistsForHeadGo`), and the buckets they scan are filed by `ieFileRowByHead` =
-- `regKeyRender (regKeyOfTab (dispHeadTab …))`.  So a retest that compared `HeadKey`s
-- STRUCTURALLY (`hd == Some hk`, which `deriving Eq` makes an IDENTITY comparison)
-- would be strictly stronger than the bucket it is scanning, and would answer False
-- wherever the two sides' ORIGINS differ.
--
-- That is the normal case, not a corner.  Neither projection GUARANTEES an
-- identity — both bottom out in `tabKeyOf`, which answers `TkBare` for an
-- origin it cannot attribute — but they are not SYMMETRIC in practice, and that
-- was measured, not argued (#1111): the impl side (`headTyconTy`, off a
-- `Ty.TyCon`) came back `TkIdent … IdentBuiltin` for every primitive head on
-- both driver arms, while the goal side (`headTyconMono`) came back mixed,
-- because `stdlib/runtime.mdk`'s EXTERN signatures never pass through resolve's
-- head-stamping walk.  So the receiver of `debug (stringLength "xy")` projects
-- `HkDecl (TkBare NsType "Int")` against the prelude impl's
-- `HkDecl (TkIdent (Ident NsType IdentBuiltin "Int"))`.  A structural compare
-- says "no impl of this method at this head", and a call is then silently routed to a
-- same-named standalone
-- (S0: `debug (stringLength "xy")` printed the standalone's answer at exit 0,
-- with `check` accepting).
--
-- This is exactly the asymmetry `dispHeadTab`'s own derivation records — the
-- goal side is neither SUPPLIED nor CANONICAL until the follow-on semantics
-- unit — which is why this site belongs IN that ledger and not outside it.
-- Corpus: `test/shadow_fixtures/i11_importer_extern_receiver`.
-- This derivation lives on the primitive every retest shares; `headTabOf` and
-- `ieImplExistsForHeadGo` cite it from here.
--
-- `None` is a headless (fully-general) entry, which lives in the headless
-- bucket and so cannot be reached from a `Some hk` head lookup at all; False
-- is both the unreachable answer and the pre-A-2.2b one (`noneHeadTag` never
-- equalled a projected head name).
headTabIs : Option HeadKey -> TabKey -> Bool
headTabIs (Some hk) goal = dispHeadTab hk == goal
headTabIs None _ = False

-- `headTabIs` widened to a goal that may itself be HEADLESS, for the counting
-- scans whose goal is an `Option HeadKey` rather than the bare `HeadKey` an existence test has.
-- Same rule, same reason: both sides go through `dispHeadTab`, so the retest is
-- exactly the partition the entries were filed under and never a stronger one
-- (see the note on `headTabIs` for what a stronger one costs, and
-- `dispHeadTab`'s ledger for the enrolment rule).
--
-- The headless arm answers True on purpose: the headless bucket's every entry
-- carries `None`, and pre-A-2.2b this was the literal
-- `"__none__" == "__none__"` those entries were filed under.  The mixed arms are
-- False, which is likewise what a name-vs-`noneHeadTag` compare answered — minus
-- the forgery, since a head that SPELLS `__none__` can no longer reach the
-- headless bucket at all (`headBucketKey`).
headTabEq : Option HeadKey -> Option TabKey -> Bool
headTabEq hd (Some goal) = headTabIs hd goal
headTabEq None None = True
headTabEq (Some _) None = False

-- the goal-side projection, hoisted OUT of the scans above: Medaka is strict, so
-- projecting inside the per-entry arm would rebuild the same `TabKey` once per
-- entry in the bucket.
headTabOf : Option HeadKey -> Option TabKey
headTabOf None = None
headTabOf (Some hk) = Some (dispHeadTab hk)

-- #2188: the SAME query with the admitted declaration supplied by the CALLER rather than
-- projected from the single-winner table.  The one caller that supplies it is the
-- admitted-set cardinality decision (`checkAdmittedOccObls`), which must ask the query
-- once per admitted declaration — `methodIfaceHere` cannot express that, because it is a
-- cardinality-1 projection by construction.  The body is `ieImplExistsForHead`'s former
-- body verbatim; the three existence READS above are unchanged and still route through
-- the single-argument spelling, so no read has been split off from the set.
export
ieImplExistsForHeadOf : ModuleCtx ->
  ImplEnv ->
  String ->
  HeadKey ->
  Option (List IfaceRef) ->
  Bool
-- #1386: a row's method set is keyed by the method's own DECLARED name, so an
-- alias-qualified occurrence is resolved to its origin here — once per query, beside
-- the admitted declaration, never inside the row scan.
ieImplExistsForHeadOf mctx env name hk admitted =
  ieImplExistsForHeadGo
    mctx.mcGraph
    (ieHeadRows (Some hk) env)
    (originMethodName mctx name)
    (dispHeadTab hk)
    admitted

-- STILL SPELLING-KEYED, THROUGH `dispHeadTab`/`headTabIs` — the retest keeps the
-- projection strength of the bucket it scans and NOT a stronger one.  The BUCKET is the
-- scoped head bucket, not a topological prefix; the RETEST has no shape of its own.  The
-- full derivation is the note on `headTabIs`: a structural `HeadKey`
-- compare here re-opens #1111's S0 (`debug (stringLength "xy")` printing the
-- standalone's answer at exit 0), because the impl side and the goal side are measured
-- to disagree on ORIGIN per provenance.  `univReceiverTag tys` is the same head
-- projection `ieFileRowByHead` files each row under, so the two sides of `headTabIs`
-- are the partition, exactly as every head retest owes it.
-- The last field lists supplied methods only. An admitted interface's defaults
-- answer too, through the same predicate used by instance selection.
--
-- #1351/#1664 Leg 3: the row's 3rd field, `IfaceRef`, was ALREADY THERE and was
-- discarded by this pattern (`ImplRow _ _ _ tys _ ms`).  Nothing about `ImplRow`
-- widened; the retest stopped throwing away the identity it was already carrying.
ieImplExistsForHeadGo : GraphCtx ->
  List ImplRow ->
  String ->
  TabKey ->
  Option (List IfaceRef) ->
  Bool
ieImplExistsForHeadGo gctx xs0 name goal admitted = go xs0
  where
    go [] = False
    go ((r@(ImplRow _ _ ir tys _ ms _)) :: rest)
      | headTabIs (univReceiverTag tys) goal
        && ieRowAdmittedBy ir admitted
        && ieRowAnswersMethod gctx r ms name admitted = True
      | otherwise = go rest

-- Does this row's interface match the declaration the querying module admits?
--
-- `None` falls back to the bare-NAME ANSWER — every row passes — and that is the
-- SETTLED reading, not a hedge.  S2-DECL (c) narrows the query to declarations `M` can
-- name; (d)'s `None` arm ("S1 already says `N` is not a shadow in `M`; the standalone
-- denotes.  Unchanged by this clause") hands the EMPTY-admitted-set case to S1, upstream
-- of this query, so S2-DECL gives this site no instruction for a table miss.  `None`
-- is a module scope that admits no declaration of [name] at all, and the file's own
-- precedent for exactly that miss is to fall back.
-- Answering `False` unconditionally instead would turn a dispatched occurrence into a
-- standalone one on every shape this query does not decide.  Two or more admitted
-- declarations are not a miss: they arrive as `Some []` (`methodAdmissionHere`) and
-- admit no row.
--
-- `ieRowIfaceMatches` (`sameTyConHead` over `irName`/`irOrigin`), NOT a bare `irName`
-- compare and NOT a deliberately spelling-only test: this is a
-- LOOKUP where a false HIT is silent wrongness (an impl of an unnameable declaration
-- answering `True` — the #1664 defect) and a false MISS costs only the fall-through to
-- the standalone.  It is the one standing comparator for IfaceRef-vs-IfaceRef identity in
-- this family (`ieIfaceHeadRows`, `cohSameIface`).
ieRowAdmittedBy : IfaceRef -> Option (List IfaceRef) -> Bool
ieRowAdmittedBy _ None = True
ieRowAdmittedBy ir (Some ifaces) = anyList (ieRowIfaceMatches ir) ifaces

-- Only the population moved; the discipline `B-2.1-g` established stays intact:
--   • Key strength is unchanged.  Both sides still project through `dispHeadTab`
--     (`headTabEq`), i.e. the head tycon spelling, as a head-tycon name
--     compare always did.  A structural
--     `HeadKey` compare here would re-open #1111 — see `headTabIs`'s note.
--   • The `requires`-only filter is kept (`ieRequiringByHead`).  `ImplBuckets` was
--     built by the entry builder, whose `match reqs [] => []` arm drops every impl with
--     no context, so the predecessor could only ever answer True for a
--     `requires`-carrying impl.  Dropping that filter is a SECOND, independent
--     semantic change (it would stop reducing to `compare` for context-free impls
--     that define the method directly) and it is NOT what the S1 needs.  It is
--     recorded as owed rather than smuggled in here.
-- The net motion is therefore a pure WIDENING of the same predicate: every True the
-- prefix answered, this answers; the ones it adds are exactly the impls the global
-- selector could already see and the guard could not.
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

-- the names of an interface's REQUIRED methods (those whose merged IfaceMethod
-- carries NO default body).  This is called once per interface at
-- `CeRow` construction (`classEnvRowsOf`) rather than once per impl-check, and it is
-- a pure computation, so nothing stores it.
requiredMethodNames : List IfaceMethod -> List String
requiredMethodNames [] = []
requiredMethodNames ((IfaceMethod n _ None _) :: rest) =
  n :: requiredMethodNames rest
requiredMethodNames ((IfaceMethod _ _ (Some _) _) :: rest) =
  requiredMethodNames rest

export
recordCandInfo : (Ident, String, RecordInfo) -> RecordInfo
recordCandInfo (_, _, ri) = ri

export
ceRowIfaceName : CeRow -> String
ceRowIfaceName r = match ceRowIface r
  IfaceRef { irName = n, ... } => n

-- The visited-set identity, rendered once.  `regKeyRender` is `RegKey`'s own
-- collision-free renderer, so two same-spelled interfaces in unrelated modules
-- get DIFFERENT set members — which is the whole point of the re-key.
export
ceRowDoneKey : CeRow -> String
ceRowDoneKey r = regKeyRender (ceRowKey r)

-- ── instance-`requires` impl-dict routing (Phase 83/84 single-level) ────────
-- `implMethodNameTc` and its callers route through the module-scoped `IE`
-- (`ieSelectRowByIface`); a headless impl's own `requires` is discharged the
-- same way, through `ieSelectRowByIface` with the iface known.
--
-- There is a SECOND SET beyond the registrars (who writes a bucket): the
-- READERS that index a single head bucket DIRECTLY, without the headless
-- union `ieCandidatesFor*` applies -- `ieImplExistsForHead`. Audit this set as
-- a SET, not one member at a time -- [T-GLOBAL-TABLE]'s discipline for any table
-- a new AST constructor or a new bucket population could reach.
export
implMethodNameTc : ImplMethod -> String
implMethodNameTc (ImplMethod n _ _) = n

-- the entry's declaration index (see KeyEntry).
keyEntryIdx : KeyEntry -> Int
keyEntryIdx (KeyEntry _ _ _ _ _ _ _ i) = i

-- THE `noneHeadTag` sentinel is no longer A BUCKET NAME — "this impl has no
-- head type constructor" is spelled STRUCTURALLY, as an EMPTY identity block.
-- That is the one place this unit strictly strengthens the table rather than
-- restructuring it: a reserved NAME can be forged by a head that spells it; an
-- empty identity block cannot be produced by any head at all, because every head
-- contributes exactly one `TabKey`.
--
-- what that bought, recorded here because no selector carries this derivation.  A goal-head
-- bucket could once EQUAL the headless bucket, so the head-plus-headless union had to
-- carry an explicit `tag == noneHeadTag` guard against merging the headless bucket with
-- ITSELF and silently doubling every candidate.  That was live, not defensive:
-- `paramMonoOf` synthesises a head from a TYPE-PARAMETER NAME for any param an
-- occurrence leaves unbound, and `__none__` lexes as a legal type VARIABLE — `data
-- __none__ = N` is a parse error, but `impl Q __none__ where …` type-checks at exit 0,
-- so an interface declared `Ix __none__ e` put the sentinel at `goals[0]`.  The guard's
-- PRECONDITION is now UNREPRESENTABLE: the headless key is `headlessBucketKey`, an
-- EMPTY identity block, while a goal's key is exactly ONE `TabKey` whatever the head is,
-- and `regKeyRender` count-prefixes the block — so a one-element block can never render
-- as a zero-element one.  A `__none__`-spelled head now names the (empty) bucket of a
-- head that happens to be spelled `__none__`.  Do NOT read this as "the guard was
-- defensive after all"; what retires it is that ABSENCE stopped being spelled as a
-- reserved NAME.  A rigid is still keyed by its spelling here (`dispHeadTab`), so the §8
-- I6.1 residual is untouched.
--
-- `noneHeadTag` itself remains the HEAD TAG a headless impl's entries carry for
-- arg-tag dispatch and symbol naming; no dictionary word is ever spelled with it.
-- ARCH B-2.1-a3: the key `IE`'s head-keyed index (`ieFileRowByHead`, which files
-- into a `MultiRegistry`) mints from a head — the SAME partition the retired
-- KeyBuckets table used to mint via `regKeyRender (headBucketKey hd)`.
headBucketKey : Option HeadKey -> RegKey
headBucketKey None = headlessBucketKey
headBucketKey (Some hk) = regKeyOfTab (dispHeadTab hk)

-- The key of the bucket holding the fully-general (`impl C a`) entries.
headlessBucketKey : RegKey
headlessBucketKey = regKeyNTab []

-- the canonical impl key: not a mirror of eval.mdk's impl key, it IS that function
-- (`route_key.implRouteKeyWord`), reached from both sides of
-- the seam.  This spelling passes `OriginUnresolved`, i.e. the BARE
-- interface name, and it is the mint for exactly ONE thing: `KeyEntry`'s 4th field,
-- written by `keyEntryOfRow` and read by nobody (measured, not grepped:
-- replacing the word at both sites with a literal `"__DEAD__"` builds, passes
-- `make check-self` and passes every assertion of the three dict-semantics
-- conformance gates).  The LIVE route words — the ones that
-- reach a dict cell — are minted at `rowRouteKey` from the winning ROW's own
-- `irOrigin`, so they carry the
-- interface's identity and this one does not.  Do not "unify" them without first
-- giving that field a reader.
implKeyTc : String -> List Ty -> String
implKeyTc iface tys = implRouteKeyWord OriginUnresolved iface tys None

-- stable merge of two entry lists on the declaration index.  Ties keep the LEFT
-- operand (the goal's own head bucket) first.
--
-- WHY A merge and not `++`.  `pickMostSpecificEntry` falls back to the head of the
-- list when the matching set has no unique min⊑.  That program is rejected
-- (`T-AMBIGUOUS-INSTANCE`), so the tie-break decides no value, but it still decides
-- which route the rejected compile stamps.  Concatenating buckets would make it
-- "concrete first" irrespective of where the impls appear in the source; merging on
-- the declaration index makes it DECLARATION ORDER, which the declaration-order
-- permutation differential (diff_compiler_dict_semantics_permute.sh) can see.
--
-- The PRECONDITION — both operands ascending by index — is a property of the
-- CALLER'S table, not of this function.  That is still worth stating, because it is
-- what makes a future violation possible; but it now holds at every call site, and
-- structurally rather than by convention.  ENUMERATED, since there are only two:
-- `ieCandidatesForIface` and `ieCandidatesForMethod`, both merging `ieHeadRows`
-- buckets whose index is `instRefSeq` — a WHOLE-GRAPH counter appended in build
-- order, so both operands are ascending BY CONSTRUCTION and the tie-break is
-- graph-global declaration order.
--
-- A cumulative accumulator that is not `omEmpty`-seeded per module would break it: the
-- entry numbering would restart at 0 within one table (indices duplicated) and each
-- module's slice would be prepended, never reversed (descending).  No `KeyBuckets`
-- value reaches this function.
--
-- On an unsorted operand this still terminates and is still deterministic; it is only
-- the "= declaration order" claim that would fail.
mergeByDeclIdx : List KeyEntry -> List KeyEntry -> List KeyEntry
mergeByDeclIdx [] ys = ys
mergeByDeclIdx xs [] = xs
mergeByDeclIdx (x :: xs) (y :: ys)
  | keyEntryIdx x <= keyEntryIdx y = x :: mergeByDeclIdx xs (y :: ys)
  | otherwise = y :: mergeByDeclIdx (x :: xs) ys

-- The three selection legs (checker, router, method-keyed) are coupled and must all
-- be updated together; repointing only two produces a segfault (the impl gains a
-- dict param but the element-route leg still selects from the prefix). See
-- compiler/TYPECHECK-TARGET-ARCHITECTURE.md § "9.6 The subsumption enumeration —
-- derived by SHAPE, not by prefix" for the measured failure and the three legs named.
--
-- DICT §11 / §6 *uniform resolution* forbids a second min⊑ selector, so every entry
-- point funnels through `pickMostSpecificEntry` — the same `entryCovers`, the same
-- closed-goal `T-AMBIGUOUS-INSTANCE` report, the same first-match fallback.
-- `keyEntryOfRow` projects rows into the `KeyEntry` that selector speaks.
--
-- The `instRefSeq` declaration index fixes ordering: every `ieHeadRows` bucket is
-- ascending by construction, so the tie-break at a no-unique-minimum goal is
-- graph-global declaration order.
--
-- The `KeyEntry` projection from a row: the `headTyconTy` head projection, the
-- `implKeyTc` key, the head types, and `instRefSeq` as the ordinal.
-- Rows with no head type (`tys = []`) are unselectable.
keyEntryOfRow : ImplRow -> List KeyEntry
keyEntryOfRow (ImplRow _ inst ir tys reqs ms _) = match tys
  headTy :: _ => [
    KeyEntry
      ms
      (headTyconTy headTy)
      headTy
      (implKeyTc ir.irName tys)
      ir.irName
      tys
      reqs
      (instRefSeq inst),
  ]
  [] => []

-- `entryHeadMatches` against a row's head vector, without building the row's
-- `KeyEntry` first — the whole point is that the hot scan below allocates only for
-- a row that MATCHES.  A `tys = []` row matches nothing (it has no head pattern to
-- match with), which agrees with `keyEntryOfRow` dropping it.
ieRowHeadMatches : List Ty -> List Mono -> Bool
ieRowHeadMatches (tys@(headTy :: _)) goals = entryHeadMatches headTy tys goals
ieRowHeadMatches [] _ = False

-- The iface-keyed candidate scan: every row of [rows] whose interface is [iface]
-- and whose head pattern matches [goals], as `KeyEntry`s, ORDER PRESERVED.  The
-- scan runs on the `IE` rows — same
-- `ifn == iface` filter (NOT method-name membership, so a specific impl inheriting
-- a method via a DEFAULT is still seen) and the same `entryHeadMatches`.
-- `keyEntryOfRow r` is a ONE-element list on this arm (the guard proved `tys`
-- non-empty), so the `++` is a single cons.
--
-- B-4b-i widened the query side to `IfaceRef` and changed nothing else — the
-- REPRESENTATION moved, the ANSWER did not, and the neutrality is STRUCTURAL rather
-- than measured.  The filter is now `sameTyConHead` (`frontend/ast.mdk`), the
-- ACCEPTANCE-direction rule: `n1 == n2 && not (tyConIdsConflict o1 o2)`, whose
-- `tyConIdsConflict` answers True only when BOTH origins are identities and they
-- differ.  Every caller in this tree still constructs its query with
-- `ifaceRefBare` (origin `OriginUnresolved` ⇒ `identOriginOf` = `None`), so the
-- conflict test's `(Some, Some)` arm is UNREACHABLE and the whole predicate
-- collapses to `ir.irName == iface.irName` — today's `==`, byte for byte.  That
-- also disposes of the `OriginBuiltin` asymmetry (`ifaceIdentity` maps it to
-- absence, `identOriginOf` maps it to `Some IdentBuiltin`): a row minted with
-- `OriginBuiltin` still cannot conflict with an ABSENT query, so this site does not
-- depend on the "no interface is builtin" invariant holding.
--
-- NOT `ifaceIdMatches`, and the choice is the whole point of the bite.  That is
-- the LOOKUP-direction rule (`a /= "" && a == b`) — absence NEVER matches — which
-- would make every flat-driver interface (single-file `check`, lsp, repl, doc: they
-- deliberately stamp nothing) a non-match and silently empty this scan.  The two
-- rules document each other at `frontend/ast.mdk`; neither may be copied to the
-- other's site.
--
-- B-4b-ii supplied real identity, so the `(Some, Some)` arm is now reachable and
-- the paragraph above is history, not A CURRENT DESCRIPTION.  Exactly ONE of the
-- family's two entry points supplies it at every call — `findMatchingImplReqsU` →
-- `iface`, read off `Require.requireOrigin` / `Predicate.iface`; see the derivation
-- there.  The other (`entailInst`'s `EKNestedTop` arm) forwards the interface its
-- caller supplies: identity-bearing on the `requires` leg
-- (`argImplReqRoutes` reads `requireOrigin`, #3534), and possibly the bare route word
-- `pushDictApp` projects into on the top-level constrained-call leg.
--
-- what that makes reachable, stated because B-4b-i's neutrality argument DEPENDED on it
-- being unreachable: a row whose interface carries `OriginBuiltin` would now conflict
-- with an origin-bearing query, since `ifaceIdentity` maps `OriginBuiltin` to absence
-- while `identOriginOf` maps it to `Some IdentBuiltin`.  DERIVED, not inherited from
-- the comments that assert it: `fillIfaceOccOrigin` asks the scope in the interface
-- namespace (`NsIface`), whose answers are declarations, each stamped `OriginModule`;
-- the builtin names (`bnTypes`, `bnLabels`) are type and label names, so that question
-- cannot return `OriginBuiltin`.  Its other arm only preserves an origin the occurrence
-- already had, and no site in the tree mints `OriginBuiltin` into an
-- interface-occurrence carrier (`tyConBuiltin` builds a `Ty`; `tconBuiltin` /
-- `tconTupleHead` / `headKeyOfCon OriginBuiltin` build type heads).  Corroborated on
-- the binary: every interface row of the origin-agreement corpus reads `mod:…`, the
-- prelude's `Eq`/`Ord`/`Debug` included, and none read builtin.
--
-- The rule is factored into `ieRowIfaceMatches` rather than inlined so the SELECTION
-- family has exactly ONE seam a supply bite has to reason about — and so it cannot be
-- confused with a deliberately spelling-only test, which is a different question.
export
ieRowIfaceMatches : IfaceRef -> IfaceRef -> Bool
ieRowIfaceMatches ir iface =
  sameTyConHead ir.irName ir.irOrigin iface.irName iface.irOrigin

export
ieEntriesForGoals : List ImplRow -> List Mono -> List KeyEntry
ieEntriesForGoals xs0 goals = go xs0
  where
    go [] = []
    go ((r@(ImplRow _ _ _ tys _ _ _)) :: rest)
      | ieRowHeadMatches tys goals = keyEntryOfRow r ++ go rest
      | otherwise = go rest

-- The METHOD-keyed candidate scan.  Same
-- method-name membership test, same head match, same order.
--
-- ── #1182: the candidate key now has an interface component ──────────────────
-- It used to admit a row on `contains name ms` ALONE, so two impls of two
-- DIFFERENT interfaces that merely share a method SPELLING landed in ONE candidate
-- set and were ranked against each other by `pickMostSpecificEntry`.  Their head
-- vectors are ⊑-incomparable for a reason that has nothing to do with overlap, so
-- the selector fell to the head of the list and the declaration order of the two
-- `impl` BLOCKS decided which body ran — silently, at exit 0, on both engines
-- (`test/must_fail_fixtures/1182-two-ifaces-same-method-name-order-decides`: the
-- entry imports the method name from `a1` ONLY, so the occurrence has exactly one
-- binding, and it printed `2` — A2's body — under one ordering and `1` under the
-- other).  §6 C1 is a condition on the instances of ONE class (`match(IE, C τ̄)`);
-- a set drawn across two classes is a candidate-set DEFORMATION, not a program.
--
-- The admitted declaration is the SAME one `ieImplExistsForHeadGo` already tests
-- for the EXISTENCE read (`ieRowAdmittedBy`, `methodAdmissionHere`), through the same
-- comparator — `ieRowIfaceMatches` (`sameTyConHead` over `irName`/`irOrigin`), NOT a
-- bare `irName` compare and NOT a deliberately spelling-only
-- test.  Selection is this shape's SECOND consumer; the existence read was its first.
--
-- `None` (this module's scope decides nothing for [name]) falls back to the
-- BARE-NAME ANSWER — every row passes, i.e. today's behaviour exactly.  The
-- derivation is `ieRowAdmittedBy`'s own doc-comment and is not restated here; the
-- consequence that IS specific to this site is recorded on `candsOneIface`.  Two or
-- more admitted declarations are `Some []`, not `None`, and admit no row
-- (`methodAdmissionHere`).
--
-- BEHAVIOUR-narrowing by design ([W-QUIETER] in the opposite direction): supplying
-- identity REMOVES candidates, so a program that used to dispatch by accident can now
-- fail to find an impl.  That is the point — the removed candidates implement an
-- interface the occurrence does not name.
--
-- this narrows what the scan ASKS, never which modules' instances may answer: the
-- env's scope decides that (`DICT-SEMANTICS.md` §8 I5), and `ieHeadRows … env`
-- applies it.
ieEntriesForMethod : GraphCtx ->
  List ImplRow ->
  String ->
  Option (List IfaceRef) ->
  List Mono ->
  List KeyEntry
ieEntriesForMethod gctx xs0 name admitted goals = go xs0
  where
    go [] = []
    go ((r@(ImplRow _ _ ir tys _ ms _)) :: rest)
      | ieRowAdmittedBy ir admitted
        && ieRowHeadMatches tys goals
        && ieRowAnswersMethod gctx r ms name admitted =
        keyEntryOfRow r ++ go rest
      | otherwise = go rest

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
-- none.  Two properties hold of it.
--
-- FILTER-THEN-MERGE and merge-then-filter
-- are the same list: `mergeByDeclIdx` is a stable merge on an index, and dropping
-- elements cannot reorder the ones that remain or change which side wins a tie
-- (ties keep the LEFT operand, and the left operand is the head bucket on both
-- spellings).  Filtering first is what keeps the scan allocation-free on the rows
-- it rejects.
--
-- and it preserves the empty-headless fast path, which is the
-- path essentially every real lookup takes (no module of compiler/, stdlib/ or
-- sqlite/ declares a bare-tyvar impl head).  Two clauses of `mergeByDeclIdx` do
-- it: `xs [] = xs` returns the left list ITSELF — no copy, no allocation — and
-- `ieEntriesFor*` on the empty headless bucket is its own `[] => []` clause.  So
-- the fast path costs one call and one match, not a bucket copy.
export
ieCandidatesForIface : ImplEnv ->
  Option HeadKey ->
  IfaceRef ->
  List Mono ->
  List KeyEntry
ieCandidatesForIface env hd iface goals = candidatesUnder hd (h =>
  ieEntriesForGoals (ieIfaceHeadRows env h iface) goals)

-- The matching entries filed under the head [hd] and those filed under none, in
-- declaration order; for a goal with no head, the latter alone.
candidatesUnder : Option HeadKey ->
  (Option HeadKey -> List KeyEntry) ->
  List KeyEntry
candidatesUnder None entriesUnder = entriesUnder None
candidatesUnder hd entriesUnder =
  mergeByDeclIdx (entriesUnder hd) (entriesUnder None)

export
ieCandidatesForMethod : GraphCtx ->
  ImplEnv ->
  Option HeadKey ->
  String ->
  Option (List IfaceRef) ->
  List Mono ->
  List KeyEntry
ieCandidatesForMethod gctx env hd name admitted goals =
  -- One admitted interface has its own rows at the head: a head such as `Int` has an
  -- impl of every interface the graph gives it.
  let rowsAt h = match admitted
    Some [iface] => ieIfaceHeadRows env h iface
    _ => ieHeadRows h env
  candidatesUnder hd (h =>
    ieEntriesForMethod gctx (rowsAt h) name admitted goals)

-- The inverse of `keyEntryOfRow`, and it is EXACT rather than heuristic: the
-- winner's `idx` IS its row's `instRefSeq`, a whole-graph counter unique within one
-- compile (`InstRef`), and the winner's row is filed in the bucket of its OWN head
-- — which is the `KeyEntry`'s own second field, minted by the same `headTyconTy`
-- `ieFileRowByHead` files under.  So ONE bucket scan finds it, with no fallback
-- arm to be silently wrong in.
export
ieRowOfEntry : ImplEnv -> Option KeyEntry -> Option ImplRow
ieRowOfEntry _ None = None
ieRowOfEntry env (Some (KeyEntry _ hd _ _ _ _ _ idx)) = do
  row <- ieRowWithSeq (mregLookupK (headBucketKey hd) env.ieByHead) idx
  if ieInScope env.ieScope (ieRowOrd row) then Some row else None

ieRowWithSeq : List ImplRow -> Int -> Option ImplRow
ieRowWithSeq [] _ = None
ieRowWithSeq ((r@(ImplRow _ inst _ _ _ _ _)) :: rest) s
  | instRefSeq inst == s = Some r
  | otherwise = ieRowWithSeq rest s

-- The three `KeyEntry` fields the iface-keyed selector hands the
-- router and the element-route legs — head pattern, FULL head vector, and the
-- impl's OWN `requires` ([] for a no-requires specific impl).  Kept as one
-- projection so the three consumers cannot drift in what they read off a row.
-- `None` on a `tys = []` row: unselectable by construction (`keyEntryOfRow`), so
-- that arm is totality, not a live fallback.
export
ieRowHeadTriple : Option ImplRow -> Option (Ty, List Ty, List Require)
ieRowHeadTriple None = None
ieRowHeadTriple (Some (ImplRow _ _ _ (tys@(headTy :: _)) reqs _ _)) =
  Some (headTy, tys, reqs)
ieRowHeadTriple (Some _) = None

-- ── the bare compatibility leg, and its drain condition ─────────────────────────
-- An impl is indexed under its interface's IDENTITY key — that is T2 — and, when it
-- HAS an identity, ALSO under the bare-spelling key.  The second index is not a
-- hedge about the impl side: it is the only thing that keeps a goal whose identity
-- is UNRECOVERABLE from missing every impl in the program.
--
-- MEASURED, and it is the finding that shaped this function.  With the identity
-- index ALONE, every predicate re-instantiated through a table with no identity keys
-- `TkBare` while the prelude's own impls key `TkIdent core`, so the lookup misses and
-- the obligation is reported as `No impl` — a FALSE REJECT, not a silent miss.  On
-- this tree that was: `medaka check` of a file containing nothing but
-- `main = println 1` → exit 1 with 9 rejects (`No impl of Applicative for Option`,
-- `Mappable`, `Thenable`, …, all mislocated to line 1); `check stdlib/core.mdk` → 7;
-- `stdlib/list.mdk` → 8; `stdlib/map.mdk` → 7; `check
-- compiler/driver/medaka_cli.mdk` → 37; and #1438's OWN control fixture (a legal
-- program the pin requires to keep working) rejected too.
--
-- the drain condition (#1507) — read it before deleting ANYTHING.  There were three
-- producers of a bare-spelling `IfaceRef` (`ifaceRefBare`), not two, the third being
-- `recordImplObligation`'s method-occurrence goal.  It records `iface`, the
-- identity-carrying `IfaceRef` `methodEntryHere` already held, instead of stripping it
-- via `ifaceRefBare iface.irName`, so every call site of `ifaceRefBare` is its
-- definition or a reader that holds only a spelling.
--
-- **and the leg still may not be deleted — measured, not inferred from the
-- CENSUS ABOVE.**  Zero remaining `ifaceRefBare` *goal-producer* call sites does not by
-- itself mean zero remaining *bare* goals: `methodEntryHere` itself can hold an
-- `IfaceRef` whose `irOrigin` is `OriginUnresolved` — not because a producer stripped
-- it, but because nothing upstream ever stamped one — and `recordImplObligation`
-- forwarding that value FAITHFULLY (which is the whole point of U1c) still produces a
-- bare goal in that case.  Two such sources, one closed by construction and one that
-- is NOT:
--   * The compatibility leg's OWN worked example above (`main = println 1`, …): on
--     the module-graph drivers a prelude interface occurrence carries identity
--     `core`, so goal and impl agree and no bare goal is minted.  The flat drivers
--     are unmeasured here: the prelude answer `stampTyOrigins` reads feeds only
--     `externSchemes`, the extern schemes.
--   * `medaka check stdlib/core.mdk` **directly** (the prelude checking ITSELF, not a
--     user program importing it) is a DIFFERENT shape and is NOT closed.  Checking
--     historically, checking `core.mdk` as the entry reached that checker without a prefix
--     (the "prelude is already flattened into `prog`" arm — see this file's own
--     so `core.mdk`'s own interfaces and impls were
--     stamped with a scope that does not include core.mdk's own declarations at all —
--     they never get an identity, on EITHER layer.  MEASURED, on this branch, with the
--     leg *removed* (a throwaway experiment, reverted — not landed):
--     `medaka check stdlib/core.mdk` regresses from a clean exit 0 to **exit 1 with 32
--     `No impl of <Iface> for <Ty>` false rejects** (re-derive with `grep -c 'No impl'`
--     on the check output rather than trust this number; `Ord`/`Eq`/`Foldable`/`Mappable`/…,
--     the exact cascade shape this leg's worked example predicted). With the leg
--     restored it is clean again. `compiler/driver/medaka_cli.mdk` and
--     `main = println 1` stayed clean in BOTH arms of this experiment — the residual is
--     narrower than the pre-#1227 cascade, but it is real and it is live TODAY, after
--     U1c, not a hypothetical.
--
-- So: **do not delete this leg.**  U1c closes the THIRD `ImplUniverse` goal
-- producer, which is a real and necessary step, but it is NOT the sole remaining
-- condition — a self-checking flat prelude is a fourth source of bare goals this leg
-- protects, independent of any producer, and it has no owner yet. Do not trust a census
-- of `ifaceRefBare` call sites to answer this question by itself; re-run the experiment
-- above (temporarily drop the bare key from `oblIfaceKeys`'s non-`OriginUnresolved`
-- arm, rebuild, `check stdlib/core.mdk`) before believing the leg is dead weight.
--
-- CONSEQUENCE FOR #1438.  U1b drained the PINNED INSTANCE (a signed forwarder,
-- reached through the signature `=>` slot channel U1b widened); the CLASS did not
-- drain with it — deleting one signature line reposed the same goal through the bare
-- METHOD OCCURRENCE producer this file no longer has, and it was a silent accept
-- (`check` exit 0, `build` exit 0, built binary SEGFAULTS at 139) right up to U1c. U1c
-- closes that remaining reach: the minimal pair that used to live at
-- `test/must_fail_fixtures/1507-xmod-iface-name-collision-method-occurrence/` now
-- REJECTS and the pin is retired, replaced by the positive pair
-- `test/dict_fixtures/i4-xmod-method-occurrence-{foreign-iface-rejected,
-- own-iface-control}` (alongside U1b's own
-- `i4-xmod-sig-constraint-{foreign-iface-rejected,own-iface-control}`). **#1438 itself
-- stays open** pending confirmation that no other reach of the same collision survives
-- (see #1507's own issue thread) — this comment records the obligation-channel half,
-- not the whole issue.
--
-- Order within a bucket is preserved per key (`ieIndexRows`), so
-- `findMatchingImplReqsU`'s declaration-order first-match is unchanged on either leg.
-- the interface keys an IMPL is indexed under: the identity key, plus the bare
-- spelling key when the two differ.  An origin `tabKeyOf` mints no identity for has the
-- bare key alone: a row filed under one key twice would be two candidates for its goal.
oblIfaceKeys : IfaceRef -> List TabKey
oblIfaceKeys ir =
  let bare = TkBare NsIface ir.irName
  match oblIfaceKey ir
    TkBare _ _ => [bare]
    ident => [ident, bare]

-- ✅ #1446 (T2): the obligation channel'S interface key is an identity.  `Predicate`
-- carries an `IfaceRef` (P1), so `checkOneCallObligation`'s goal side supplies the
-- same `TyConOrigin` the writer reads off `DImpl.implOrigin`, and this key is minted
-- through the ONE total mint (`tabKeyOf`) on both sides.
--
-- THIS BLOCK'S prediction was measured-wrong in direction, and the correction is
-- the reason the ledger says so rather than being quietly deleted.  It said keying the
-- writer while the readers stayed bare would "silently switch the whole missing-impl
-- obligation check off" — a `loud → silent` severity increase with no golden moving.
-- It is the OPPOSITE.  This is a PAYLOAD table, not a GATE: a missed lookup means "no
-- impl exists", i.e. a REJECT.  Measured twice — #1112's 2026-08-09 P1 experiment
-- (writer-only prototype: `make check-self` exit 1, 634 `No impl of …`, 61/61
-- behaviour goldens moved) and again here on this tree, where leaving just TWO goal
-- producers identity-less made `medaka check` of a file containing only
-- `main = println 1` exit 1 with 9 rejects.  The reasoning that produced the wrong
-- prediction generalised from a GATE-shaped sibling (a registered-interface gate, `Unit`-valued)
-- while describing a payload-shaped table; `.claude/workstreams/TYPECHECK.md` trap 11
-- now carries the rule.
--
-- the head half still does not move, and that is not symmetry-for-its-own-sake:
-- see `dispHeadTab` for the measured derivation (the closed S0 #1277).
-- The `NsIface` tag is not decoration either: it is what stops a future table that
-- mixes namespaces from colliding a bare interface name with a bare type name of the
-- same spelling.
--
-- AN IDENTITY-less goal is still legal and still matches by spelling — see
-- `oblIfaceKeys` for the compatibility leg, the `ifaceRefBare` producers that
-- still need it (U1b/#1482 retired two of three; #1507 owns the last), and the
-- corrected condition under which it is deleted.
export
oblIfaceKey : IfaceRef -> TabKey
oblIfaceKey ir = tabKeyOf NsIface ir.irOrigin ir.irName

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
-- The rigid arm (`headKeyName (HkRigid n) = n`) is keyed deliberately too: a
-- rigid may legally be spelled `__tupleN__` (`Mono.TRigid`'s naming rule)
-- and must still land in the tuple head's bucket.
--
-- This function is the ledger for every dispatch decision taken on a head's
-- spelling, not only for keys built from one: a retest that compares heads
-- without going through it silently strengthens from spelling-equality to
-- identity-equality and reroutes calls whose receiver came from an
-- unstamped extern signature (the `ieImplExistsForHeadGo` S0). Enrolment rule: if a site's answer would change
-- when the head half becomes an identity, it goes through this function.
-- See `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` § "9.4 Data shape, key,
-- and identity" for the full derivation.
--
--   grep -nw dispHeadTab compiler/types/typecheck.mdk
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

-- the dispatch var name of each method-level constraint that has one
-- (constraintSlotDispatchVar), in declaration order.
export
methodLevelConstraintVarNames : List String -> Ty -> List String
methodLevelConstraintVarNames typarams (TyConstrained cs t) =
  flatMap (constraintSlotDispatchVar typarams) cs
    ++ methodLevelConstraintVarNames typarams t
methodLevelConstraintVarNames typarams (TyEffect _ _ t) =
  methodLevelConstraintVarNames typarams t
methodLevelConstraintVarNames _ _ = []

export
removeAllS : List String -> List String -> List String
removeAllS drop xs = filter (x => not (contains x drop)) xs

-- Resolve an impl body's declared method type from the identity-keyed class row at
-- this module's ordinal.  The row owns the interface typarams and keeps each raw Ty
-- beside its graded scope, so the body cannot be checked under another interface's
-- same-spelled method.  Reading through ceLookupAt retains declaration visibility and
-- avoids a whole-program scan per impl method.
export
ceMethodTyAt : IfaceRef ->
  String ->
  Int ->
  ClassEnv ->
  Option (List String, Ty, List (String, List Kind))
ceMethodTyAt iface mname cur ce =
  let key = regKeyOfTab (ifaceTabKey iface.irOrigin iface.irName)
  do
    row <- ceLookupAt key cur ce
    ceMethodTyIn (ceRowTyparams row) mname (ceRowMethods row)

ceMethodTyIn : List String ->
  String ->
  List (String, Ty, List (String, List Kind)) ->
  Option (List String, Ty, List (String, List Kind))
ceMethodTyIn typarams mname xs0 = go xs0
  where
    go [] = None
    go ((name, mty, scope) :: rest)
      | name == mname = Some (typarams, mty, scope)
      | otherwise = go rest

-- Declaration identity for numeric anchors, predicate slots, and obligation keys.
-- Resolved occurrences compare by (module, name); two unresolved occurrences in
-- the former unstamped driver compared by spelling. A resolved occurrence never matches an
-- unresolved one. Reuse the declaration-key comparison so these consumers agree
-- with the identity index used by implementation-body inference.
export
sameIfaceDecl : IfaceRef -> IfaceRef -> Bool
sameIfaceDecl a b = tabKeyEq (oblIfaceKey a) (oblIfaceKey b)

-- Compatibility projection for the existing term environment and scheme output.
export
legacyMethodSchemes : List MethodSchemeRow -> List (String, Scheme)
legacyMethodSchemes [] = []
legacyMethodSchemes (row :: rest) =
  (row.msrName, row.msrScheme) :: legacyMethodSchemes rest

-- The method-context table's key: the declaring interface's identity and the
-- method's declared name, rendered through the method-row registry's own key.
export
methodSlotKey : IfaceRef -> String -> String
methodSlotKey iface method = regKeyRender (methodRowKey iface method)

-- The environment before any declaration, in the module [mctx]: the builtin
-- constructors and nothing else.
export
envFor : ModuleCtx -> TcEnv
envFor mctx = withCtors mctx builtinCtors

-- name-membership set, built ONCE, so `keepGroupNames` is O(log n)/ref instead of
-- O(names)/ref (the dep-graph build was O(names²·refs)). Output-order-preserving:
-- `keepGroupNames`'s `filterList` is unchanged, only its membership test is faster.
export
namesToSet : List String -> OrdMap Unit -> OrdMap Unit
namesToSet names m = omFromNames names m

-- does ANY impl of [iface] head at [hk], or head at nothing at all?  The existence twin
-- of `ieCandidatesForIface`, and it reads the same two buckets in the same order for the
-- same reason: a fully-general `impl C a` matches every goal but heads at none (#1128
-- F-3b), so the headless bucket is part of candidacy at every head.
export
ieHeadCandidateExists : ImplEnv -> IfaceRef -> HeadKey -> Bool
ieHeadCandidateExists env iface hk =
  isNonEmptyL (ieIfaceHeadRows env (Some hk) iface)
    || isNonEmptyL (ieIfaceHeadRows env None iface)

export
ifaceMethodNames : List IfaceMethod -> List String
ifaceMethodNames [] = []
ifaceMethodNames ((IfaceMethod n _ _ _) :: rest) = n :: ifaceMethodNames rest

-- The decls an importing module re-registers: those exporting constructors (a
-- newtype's constructor is module-private, so it never leaks), exported interfaces
-- (their method-to-interface-parameter maps feed obligation checking, so a numeric
-- literal's `Num` obligation finds `Num`'s entry), exported type aliases, and
-- `export impl` (so the impl-obligation check sees core's `impl Num Int`; without it a
-- legitimately Int-typed literal's obligation finds no impl head and is rejected).
-- `registerAllData` and `buildOracle` read only `DData`, so the interface and impl
-- entries are inert for them.
export
publicDataDecl : Decl -> Bool
publicDataDecl d =
  declExportsCtors d || declExportsIn nsInterfaces d || aliasOrImplPub d

-- Aliases ride `nsTypes`; `export impl` has no namespace and only keeps the impl.
aliasOrImplPub : Decl -> Bool
aliasOrImplPub (DImpl { pub = True, ... }) = True
aliasOrImplPub (d@(DTypeAlias { ... })) = declExportsIn nsTypes d
aliasOrImplPub _ = False

-- #1110: the decl passes THROUGH rather than being rebuilt, or the acquired
-- `dataOrigin` is dropped on the export path — `filterList` preserves that by
-- construction, where the old per-arm `d :: …` form preserved it by remembering to.
export
publicDataDecls : List Decl -> List Decl
publicDataDecls decls = filterList publicDataDecl decls

-- The decls whose type names publish their parameter kinds cross-module.  Wider than
-- `publicDataDecl`: it includes abstract data and exported newtypes, whose type name
-- is visible although the constructors are not.  A kind says nothing about a
-- constructor or field, so the abstraction `export` buys stays intact, and an opaque
-- type such as `Async` keeps its row-kinded slots in an importer (#804, #1028).
-- Only `declEnvKindEntries` consumes this; it mints kinds and nothing else, so no
-- constructor scheme, `RecordInfo` or `fieldOwnersRef` entry follows from it.
-- Private types are excluded: their names are not in scope for an importer and the
-- kind table is not import-scoped.
export
kindPublicDataDecl : Decl -> Bool
kindPublicDataDecl d = declExportsIn nsTypes d

export
ordinaryEnvBinding : Scheme -> EnvBinding
ordinaryEnvBinding scheme = EnvBinding {
  ebValue = ordinaryValueScheme scheme,
  ebMethodRow = None,
  ebStandalone = None,
  ebBuiltBy = None,
}

ordinaryValueScheme : Scheme -> ValueScheme
ordinaryValueScheme scheme =
  ValueScheme { vsScheme = scheme, vsDeclared = None }

export
methodEnvBinding : MethodSchemeRow -> EnvBinding
methodEnvBinding row = EnvBinding {
  ebValue = ordinaryValueScheme row.msrScheme,
  ebMethodRow = Some row,
  ebStandalone = None,
  ebBuiltBy = None,
}

export
lookupMethodRowById : IfaceRef ->
  String ->
  Registry MethodSchemeRow ->
  Option MethodSchemeRow
lookupMethodRowById iface n rows = do
  row <- regLookupK (methodRowKey iface n) rows
  if sameTyConHead
    row.msrIface.irName
    row.msrIface.irOrigin
    iface.irName
    iface.irOrigin then
    Some row
  else
    None

methodRowKey : IfaceRef -> String -> RegKey
methodRowKey iface method = regKeyNTab [
  ifaceTabKey iface.irOrigin iface.irName,
  TkBare NsMethod method,
]

export
methodRowsByIdentity : List MethodSchemeRow ->
  Registry MethodSchemeRow ->
  Registry MethodSchemeRow
methodRowsByIdentity [] acc = acc
methodRowsByIdentity (row :: rest) acc =
  if not (methodRowCanCarry row) then
    methodRowsByIdentity rest acc
  else
    let key = methodRowKey row.msrIface row.msrName
    let acc2 = match regLookupK key acc
      Some _ => acc
      None => regInsertK key row acc
    methodRowsByIdentity rest acc2

-- ── IMPORT-SCOPED per-module seeding ─────────────────────────────────────
-- The multi-module drivers must NOT flat-seed the cumulative UNION of every
-- dependency's public schemes into each module's env: omInsert is last-write-wins,
-- so a later-loaded dependency's same-named binding (e.g. `string.reverse :
-- String -> String`) silently overwrites an earlier one (`list.reverse :
-- List a -> List a`) — mis-typing a module that explicitly `import list.{reverse}`.
-- Instead each module's seed is built from ONLY the names its own `DUse` decls
-- import, looked up in the SPECIFIC dependency they name.  The implicit prelude
-- (runtime + core) is always fully in scope and is threaded separately as baseSeed.

-- the bare member names a single `import` form names from its dependency
-- (BEFORE mangle-key resolution):
--   UseGroup (_, ms) → the member names         (import dep.{a, b, c})
--   UseWild _        → ALL of the dep's schemes  (import dep.*)
--   UseName ns       → [last ns] if dotted (import a.b.name), else [] (bare name)
--   UseAlias _       → [] (alias only — no auto-imported value names)
-- `None` ⇒ wildcard (every scheme); `Some names` ⇒ exactly those member names.
-- (ORIGIN, LOCAL) per imported member.  They differ only under a member alias
-- (`import m.{a as b}`): the SCHEME is looked up under the origin `a` in the
-- dependency, and bound into this module's env under the local `b`.
export
importedBindings : UsePath -> Option (List (String, String))
importedBindings (UseGroup _ ms) = Some (map memberBinding ms)
importedBindings (UseWild _) = None
importedBindings (UseName ns)
  | listLen ns > 1 = Some [selfBinding (lastComponent ns)]
  | otherwise = Some []
-- A module alias enumerates the dependency's schemes, so it cannot be expressed as a
-- fixed member list — importFormSchemes handles it directly.
importedBindings (UseAlias _ _) = Some []

memberBinding : UseMember -> (String, String)
memberBinding m = (useMemberOrigin m, useMemberLocal m)

-- ── the method-IDENTITY rows a module carries (`meExports`) ──
-- `mid → [(name the row carries this method under, the Ident of the interface
-- declaration it means)]`, folded dependency-first by `methodEnvGo` so an
-- `export import src.{…}` resolves against `src`'s already-folded row, at any depth.
-- This is what lets `usePathWitnesses` answer "does this import bring in THAT
-- declaration" rather than "does the spelling match" (#1272 / #1275).
--
-- Resolve derives the same fact (`ModuleExports.expIfaceMethods`), but every driver
-- builds this one from the stamped decls, so typecheck does not read resolve's.
-- It must be built after `stampGraphTyOrigins`, which `buildDeclEnvs`' call site in
-- `graphPreamble` guarantees.
--
-- The safety property, a conjunction: (a) `GraphCtx.declEnvsRef`, which carries this
-- index, is overwritten whole at every Module-mode driver entry — there is one,
-- `graphPreamble` — never merged, so compile N's rows cannot reach compile N+1, and a
-- driver that skipped the write would read an empty index; (b) nothing resets it in
-- between — nothing resets a `GraphCtx` field within a drive, which is why the
-- index is not on `CrossRun` (`mintGraphCtx` cleared it between write and read: F1).  Both
-- halves, or neither.
--
-- A private interface's methods are in no importer's row, as in resolve's
-- interface-method export table: no import form binds one, and under a wildcard
-- import or an alias it would be admitted beside the declaration the name means.
-- The declaring module reads its own (`ownMethodIdent`), and its test sibling the
-- full view.
--
-- The (method name, declaring identity) pairs [decls] declare, as [view] shows them.
-- Only `DInterface` contributes, and a declaration with no module id contributes
-- nothing (honest absence, §8 I6.3), as in `methodRowsOfIface`.
declMethodIdentsUnder : ExportView -> List Decl -> List (String, Ident)
declMethodIdentsUnder view decls = flatMap (declMethodIdentsOf view) decls

declMethodIdentsOf : ExportView -> Decl -> List (String, Ident)
declMethodIdentsOf view (DAttrib _ d) = declMethodIdentsOf view d
declMethodIdentsOf view (DInterface { pub, methods, ifaceOrigin, ... }) =
  let shown = match view
    ExportedView => pub
    FullView => True
  if shown then
    flatMap (m => ifaceMethodIdentPair ifaceOrigin m) methods
  else
    []
declMethodIdentsOf _ _ = []

ifaceMethodIdentPair : TyConOrigin -> IfaceMethod -> List (String, Ident)
ifaceMethodIdentPair origin (IfaceMethod mname _ _ _) =
  match mkIdent NsMethod origin mname
    None => []
    Some i => [(mname, i)]

-- the identities a module RE-EXPORTS via `export import src.{…}` (`DUse True`), taken
-- from [env] — the dependency's already-folded rows.
--
-- `local` and `origin` are ALWAYS EQUAL here, so `reexportRenamed` never renames.
-- The parser refuses `export import m as A` and `export import m.{a as b}`
-- (`compiler/frontend/parser.mdk:2369,2376`), so no program renames on re-export.  The
-- generality is kept (it costs one `filterList`, and it is the shape a future
-- `export import … as …` would need) but it is dead today and must not be cited as
-- behaviour.
reexportedMethodIdentsOf : MethodEnv -> UsePath -> List (String, Ident)
reexportedMethodIdentsOf env path =
  let mid = useModId path
  match omLookup mid env.meExports
    None => []
    Some src => match importedBindings path
      -- `export import src.*` re-exports every one of src's methods, under their own names
      None => src
      Some bs =>
        flatMap (b => reexportRenamed b src) bs
          ++ ifaceNamedMethodIdents env path src

-- The method rows importer [importer] reads of module [mid], under
-- `viewFor`: [mid]'s `meExports` row, or its `meSubjectExports` row when
-- [importer] is [mid]'s test sibling.
export
importerMethodRows : GraphCtx -> String -> String -> List (String, Ident)
importerMethodRows gctx importer mid =
  let menv = gctx.declEnvsRef.value.deMethods
  match viewFor gctx.config.value.tcSibling importer mid
    ExportedView => optionOr [] (omLookup mid menv.meExports)
    FullView => match omLookup mid menv.meSubjectExports
      Some rows => rows
      None => optionOr [] (omLookup mid menv.meExports)

-- The interface-row index importer [importer] reads: `meIfaceExports`, with its
-- test subject's row under the full view when [importer] is a sibling.
export
importerIfaceIndex : GraphCtx -> String -> OrdMap (List (String, List String))
importerIfaceIndex gctx importer =
  let menv = gctx.declEnvsRef.value.deMethods
  let full subject = match omLookup subject menv.meSubjectIfaceExports
    Some row => omInsert subject row menv.meIfaceExports
    None => menv.meIfaceExports
  match subjectOf gctx.config.value.tcSibling importer
    None => menv.meIfaceExports
    Some subject => full subject

reexportRenamed : (String, String) ->
  List (String, Ident) ->
  List (String, Ident)
reexportRenamed (origin, local) src =
  map (e => (local, snd e)) (filterList (e => fst e == origin) src)

-- The methods [path] carries from a source with interface rows [ifaces] because its
-- member list names their interface, beyond the names the list spells:
-- `export import m.{I}` carries every method of `I` (S1-NS's type arm, the selection
-- `selectIfaceRows` makes).  A wildcard carries every name already, and a module alias
-- binds no bare name, so both answer [].  Every carrier of what a re-export brings
-- (the method identities, the scheme rows, the alias rewrite's method set) adds these.
ifaceNamedMethodNames : UsePath -> List (String, List String) -> List String
ifaceNamedMethodNames (UseAlias _ _) _ = []
ifaceNamedMethodNames path ifaces = match importedBindings path
  None => []
  Some bs =>
    let named = map fst bs
    dedup
      (filterList
        (n => not (contains n named))
        (flatMap snd (selectIfaceRows path ifaces)))

-- `ifaceNamedMethodNames` as identities, selected from the source's method rows
-- [methods] by the declaration of the interface: neither a value nor a method of an
-- interface the list does not name is carried for sharing a carried method's spelling.
ifaceNamedMethodIdents : MethodEnv ->
  UsePath ->
  List (String, Ident) ->
  List (String, Ident)
ifaceNamedMethodIdents env path methods = match importedBindings path
  None => []
  Some bs => match carriedIfaceKeys env.meIfaceKeys path
    [] => []
    keyed =>
      let named = omFromNames (map fst bs) omEmpty
      let keys = map snd keyed
      let declares i r = r.mrIdent == i && anyList (== r.mrIface) keys
      filterList
        ((n, i) =>
          not (omHasKey n named)
            && anyList (declares i) (optionOr [] (omLookup n env.meByName)))
        methods

-- The scheme rows [path] carries by naming an interface, out of the graph's method
-- tables.  Each is keyed by the method's identity and read from the table of the
-- module that declares it, where the module's own declarations come before what it
-- carries, so the row is that declaration whatever order the source imported its
-- names in.  [coreV] is core's table, which is not in [depEnv].
export
ifaceNamedMethodRows : GraphCtx ->
  List (String, a) ->
  OrdMap (List (String, a)) ->
  UsePath ->
  List (String, a)
ifaceNamedMethodRows gctx coreV depEnv path =
  let mid = useModId path
  let menv = gctx.declEnvsRef.value.deMethods
  flatMap
    (declaredRow coreV depEnv)
    (ifaceNamedMethodIdents
      menv
      path
      (optionOr [] (omLookup mid menv.meExports)))

declaredRow : List (String, a) ->
  OrdMap (List (String, a)) ->
  (String, Ident) ->
  List (String, a)
declaredRow coreV depEnv (local, Ident _ origin name) =
  let table =
    identOriginFold
      None
      (m => if m == preludeModuleId then Some coreV else omLookup m depEnv)
      origin
  match table
    None => []
    Some rows => match lookupAssoc name rows
      None => []
      Some row => [(local, row)]

-- method names a module re-exports via `export import src.{…}`, taken from [acc] —
-- the dependency's already-folded method set — and [ifaces], the dependency's
-- interface rows.
export
reexportedMethodNames : List (String, List String) ->
  OrdMap (List (String, List String)) ->
  List Decl ->
  List String
reexportedMethodNames acc ifaces ds =
  carriedMethodNames acc ifaces (carriedPaths ExportedView ds)

-- `reexportedMethodNames` over the paths [paths]: those of a test subject's full view
-- are what its sibling's alias of it carries.
export
carriedMethodNames : List (String, List String) ->
  OrdMap (List (String, List String)) ->
  List UsePath ->
  List String
carriedMethodNames acc ifaces =
  carriedRows identity namesWritten (reexportedMethodsOf acc ifaces)

reexportedMethodsOf : List (String, List String) ->
  OrdMap (List (String, List String)) ->
  UsePath ->
  List String
reexportedMethodsOf acc ifaces path =
  let mid = useModId path
  match lookupAssoc mid acc
    None => []
    Some srcMethods => match importedBindings path
      -- `export import src.*` re-exports every one of src's methods
      None => srcMethods
      Some bs =>
        filterList
          (n => contains n srcMethods)
          (map fst bs
            ++ ifaceNamedMethodNames path (optionOr [] (omLookup mid ifaces)))

-- ── #1354 unit A: the interface rows a module carries (`meIfaceExports`) ──────
-- `mid → [(interface name as this module provides it, the method names it admits)]`,
-- folded dependency-first by `methodEnvGo`.  Read only through `nameableIfaceRows`.
--
-- This is S1's INTERFACE operand (`SHADOW-SEMANTICS.md` §1.0: "is this interface one
-- `M` can name?"), a TYPE-namespace question, which is why it is not derived from
-- `meExports`: matching re-export member lists against METHOD names drops
-- `export import ifc.{Sizeable}` on a chain (S1-CHAIN, #1380), and admitting a
-- dependency's whole row on any import makes `import smod.{sf}` name `Sizeable`
-- (#1353).  `selectIfaceRows` applies the per-method S1-NS selection on both the
-- import and the re-export side.
--
-- Built here rather than taken from resolve for the same reason as `meExports` (every
-- driver builds it from the stamped decls), and like it without the private
-- interfaces, which no importer can name.
--
-- The (interface name, its method names) pairs [decls] DECLARES, private ones
-- included: a module reads its own.
export
ifaceMethodRows : List Decl -> List (String, List String)
ifaceMethodRows decls = flatMap ifaceMethodRowOf decls

-- C5: every interface method name declared anywhere in [decls] (unwrapping DAttrib).
export
allIfaceMethodNames : List Decl -> List String
allIfaceMethodNames [] = []
allIfaceMethodNames ((DAttrib _ d) :: rest) =
  allIfaceMethodNames [d] ++ allIfaceMethodNames rest
allIfaceMethodNames ((DInterface { methods, ... }) :: rest) =
  ifaceMethodNames methods ++ allIfaceMethodNames rest
allIfaceMethodNames (_ :: rest) = allIfaceMethodNames rest

ifaceMethodRowOf : Decl -> List (String, List String)
ifaceMethodRowOf (DAttrib _ d) = ifaceMethodRowOf d
ifaceMethodRowOf (DInterface { name, methods, ... }) =
  [(name, ifaceMethodNames methods)]
ifaceMethodRowOf _ = []

-- [ifaces] with module [mid]'s interface rows, which [decls] declare or re-export.
export
addIfaceRows : String ->
  List Decl ->
  OrdMap (List (String, List String)) ->
  OrdMap (List (String, List String))
addIfaceRows mid decls ifaces =
  omInsert
    mid
    (ifaceMethodRows decls ++ reexportedIfaceMethods ifaces decls)
    ifaces

-- the rows a module RE-EXPORTS via `export import src.{…}` (`DUse True`), taken from [acc]
-- — the dependency's already-folded row, which is what makes a chain of any depth resolve.
reexportedIfaceMethods : OrdMap (List (String, List String)) ->
  List Decl ->
  List (String, List String)
reexportedIfaceMethods acc decls = carriedIfaceRows acc (pubUsePaths decls)

-- The interface rows [paths] carry.  A list settles an interface when it writes its
-- name; the row a listed method narrows settles nothing.  A wildcard's row of a settled
-- name stays without the name: the methods are still on the surface (L10(a) settles each
-- namespace by itself), and no later import reaches them through the interface.
carriedIfaceRows : OrdMap (List (String, List String)) ->
  List UsePath ->
  List (String, List String)
carriedIfaceRows acc paths =
  let rowsOf = reexportedIfaceMethodsOf acc
  let settles path =
    let written = omFromNames (namesWritten path) omEmpty
    filterList (n => omHasKey n written) (map fst (rowsOf path))
  let settled = settledNames settles paths
  let carriedBy path =
    if isWildPath path && omSize settled > 0 then
      map
        (r => if omHasKey (fst r) settled then ("", snd r) else r)
        (rowsOf path)
    else
      rowsOf path
  flatMap carriedBy paths

reexportedIfaceMethodsOf : OrdMap (List (String, List String)) ->
  UsePath ->
  List (String, List String)
reexportedIfaceMethodsOf acc path = match omLookup (useModId path) acc
  None => []
  Some src => selectIfaceRows path src

-- ── S1-NS (RULED 2026-08-08): the rows of [src] a use-path admits ──────────
-- `docs/spec/SHADOW-SEMANTICS.md` S1-NS (a): S1's right operand is the PER-METHOD UNION of
-- the two namespaces.  A row `(I, ms)` is NARROWED, not merely kept or dropped:
--
--   * WILDCARD (`import m.*`) — everything the dependency provides, so the whole row.
--   * MODULE ALIAS (`import m as A`) — the whole row, on the VALUE arm: `A.n` is a legal
--     call for every method `n`.  An alias cannot put a TYPE name in scope (alias-qualified
--     names in type position are a parse error), so it admits nothing on the type arm — but
--     a union needs only one arm.
--   * MEMBER LIST — the TYPE arm admits the WHOLE row when the list names the interface `I`
--     (an author who can write `impl I T` can write every method of `I`); otherwise the
--     VALUE arm admits ONLY the methods the list actually names.
--   * BARE (`import m`) or DOTTED (`import a.b.n`) — `importedBindings` answers `Some []` for
--     the bare form, so the member list is EMPTY and admits NOTHING.  Stated because the
--     three bullets above read as an exhaustive enumeration and this is the fourth arm:
--     reading an empty member list as "binds everything" (the way a wildcard legitimately is
--     read) is a real mistake, and `i15_importer_iface_one_hop_unbound/bare.mdk` exists to
--     catch it.  A bare import brings IMPLS into scope, which S2 governs; it binds no NAMES,
--     which is all S1 asks about.
--
-- per method, not per row, and this is measured rather than stylistic: `import ifc.{tag}`
-- leaves a sibling method UNBOUND (*"Unbound variable: size. (Did you forget to
-- 'import ifc.{size}'?)"*), so admitting the whole row because the list names ONE method
-- makes a DIFFERENT name dispatch-eligible on evidence that says nothing about it.  That
-- over-approximates both namespaces at once, and it is what silently replaced a module's own
-- top-level `size` with a foreign impl body (777 where 42 is correct, exit 0, no diagnostic
-- on any verb — `test/shadow_fixtures/d23_definer_sibling_method_silent/`).
--
-- one selector, used on the import arm **AND** THE RE-EXPORT ARM.  S1-NS makes the two
-- symmetric: `export import ifc.{size}` must admit `size` one hop down exactly as
-- `export import ifc.{Sizeable}` admits the row.  An implementation whose arms evaluate
-- different namespaces is enumerated NON-CONFORMANT, and it was live here — a method-name
-- re-export chain that `main` builds and runs at 50 failed `build` with `E-PANIC: arg-tag
-- dispatch on impl type that owns no constructors`.  Keeping this ONE function is what makes
-- that unrepresentable rather than merely fixed (`i20_importer_method_reexport_chain/`).
export
selectIfaceRows : UsePath ->
  List (String, List String) ->
  List (String, List String)
selectIfaceRows (UseAlias _ _) src = src
selectIfaceRows path src = match importedBindings path
  None => src
  Some bs => flatMap (r => narrowRowToNamed (map fst bs) r) src

-- TYPE arm: the list names the interface → the whole row.  VALUE arm: it does not → only
-- the methods it names.  An empty narrowing contributes no row at all.
--
-- known deviation from S1-NS (a)(ii), and it is observable today.  [named] is built from
-- the member ORIGIN spellings (`map fst bs`), so `import ifc.{size as sz}` admits `size` —
-- the name in the DEPENDENCY — while the only name this module can write for that method is
-- `sz`.  S1-NS (a)(ii) says the admitted name must be the CALLABLE one.
--
-- An earlier version of this note claimed the deviation was "unobservable today because
-- member-ALIASED method imports are independently broken".  both halves are false, measured:
-- `import ifc.{size as sz}` then `sz "ab"` prints 7, so aliased method imports work fine;
-- and a program does reach the difference — with a standalone `size` imported from `fmod`,
-- adding `import ifc` prints 99 while adding `import ifc.{size as sz}` prints 7, the two
-- differing only in that second import line.  Under the clause, 99 is correct for BOTH: the
-- alias case gives this module no way to write `size` for the method, so `size` unambiguously
-- denotes `fmod`'s standalone.
--
-- not fixed here, deliberately.  It is NOT a regression — base prints 7 too, so the alias arm
-- is exactly where this unit changes nothing — and any fix is a behaviour change on a fresh
-- axis that no ruling has been written for.  Pinned instead, so it self-drains:
-- `test/shadow_fixtures/i22_importer_member_alias_not_nameable/`.
--
-- A member alias reaches this selector as written on every driver
-- (`renameAliasedMethodsIn` rewrites only module aliases), so `fst b` and `snd b` differ
-- for an aliased member here, and keying the value arm on `snd` is not a no-op by
-- construction.  It would change what a standalone-bound spelling means, which no ruling
-- covers yet.
narrowRowToNamed : List String ->
  (String, List String) ->
  List (String, List String)
narrowRowToNamed named r
  | contains (fst r) named = [r]
  | otherwise = match filterList (m => contains m named) (snd r)
    [] => []
    ms => [(fst r, ms)]

export
variantNamed : String -> List Variant -> Bool
variantNamed _ [] = False
variantNamed n ((Variant cn _) :: rest) = cn == n || variantNamed n rest

-- what module [mid] EXPORTS as values, each mapped to the module that DEFINED it and
-- the name it is defined under — read off the graph envelope `buildDeclEnvs` already
-- built for this driver.  Empty when the envelope is (Flat / loader-less drivers).
--
-- Re-exports resolve through `importFormRows`, so `export import u.{p}`,
-- `export import u.*` and a chain of either resolve identically and transitively, and
-- an aliased re-export keeps the ORIGIN half of the payload pointing at the definer's
-- own name.  Declared names come first: a module that both declares and re-exports a
-- name answers with its own binding, matching first-match resolution elsewhere.
--
-- RUN-XMOD-066: THIS IS A table lookup, not A walk, and that is load-bearing for ci.
-- The first cut recursed per call: `flatMap` over every row of `deModules` to find [mid],
-- then a fresh recursive walk per `export import`.  Nothing shares a subresult, so a
-- re-export CHAIN costs O(depth * modules) per importer and a branching re-export DAG
-- costs Fibonacci-many walks (round-3 breaker, F4).  A fuel bound of 64 capped the depth
-- and not the work: `test/diff_compiler_perf_scaling.sh`'s modules shape — 400 modules
-- in one `export import` chain — went from 1.69 s to 2.49 s of typecheck at N=400, with
-- the ADDED term growing 3.2x per doubling of N against ~2x for everything else, and CI's
-- `gates (types)` failed it twice deterministically as SUPERLINEAR (TIME).  A comment
-- landed here calling that cost "acceptable" (RUN-XMOD-064); it was measurably wrong and
-- is retracted.
--
-- The whole answer is now derived ONCE per graph, in `declEnvDefinerIndex`, and lives on
-- the envelope as `deDefiners` — a real `OrdMap` keyed by module id, O(log modules) to
-- read, NOT a `List` scanned per lookup (this tree's thirteen quadratics are all "a List
-- used as a set or a map"; a memo that reintroduced the scan would be the fourteenth).
--
-- KEY SCOPING.  The key is the loader's module id — the SAME `demId` `deOrdIndex` is
-- keyed by and the same one `useModId` produces at every reader.  Two positions in
-- the module graph cannot collide on it, because a module id names a `deModules` row and
-- `declEnvModulesFrom` builds exactly one row per loader module; and it cannot collide
-- ACROSS graphs, because the table is a field of the envelope rather than a program-global
-- ref — see `declEnvDefinerIndex` for why that is the point.
--
-- Empty when the envelope is (Flat / loader-less drivers), exactly as before: a miss
-- answers `[]`, which is the fail-closed-on-absent-identity discipline the whole seam
-- takes.
export
graphPubDefiners : GraphCtx -> String -> List (String, (String, String))
graphPubDefiners gctx mid = definersIn gctx.declEnvsRef.value.deDefiners mid

export
definersIn : OrdMap (List (String, (String, String))) ->
  String ->
  List (String, (String, String))
definersIn tbl mid = match omLookup mid tbl
  None => []
  Some rows => rows

-- The per-run method-slot table omits empty rows, because absence is its
-- unconstrained answer.  The module-qualified carrier records them explicitly, so
-- `methodDictArityAtOrigin` answers a declared-unconstrained method from the
-- declaring module's own row.
export
emptyMethodModulePredicateSlots : String ->
  List Decl ->
  List ((String, String), List MethodPredicateSlot)
emptyMethodModulePredicateSlots _ [] = []
emptyMethodModulePredicateSlots mid ((DAttrib _ d) :: rest) =
  emptyMethodModulePredicateSlots mid [d]
    ++ emptyMethodModulePredicateSlots mid rest
emptyMethodModulePredicateSlots mid ((DInterface { name, methods, ifaceOrigin, ... }) :: rest) =
  flatMap
      (emptyMethodModulePredicateSlot mid IfaceRef {
        irName = name,
        irOrigin = ifaceOrigin,
      })
      methods
    ++ emptyMethodModulePredicateSlots mid rest
emptyMethodModulePredicateSlots mid (_ :: rest) =
  emptyMethodModulePredicateSlots mid rest

emptyMethodModulePredicateSlot : String ->
  IfaceRef ->
  IfaceMethod ->
  List ((String, String), List MethodPredicateSlot)
emptyMethodModulePredicateSlot mid iface (IfaceMethod name ty _ _)
  | isEmptyL (methodLevelConstraints ty) =
    [((mid, methodSlotKey iface name), [])]
  | otherwise = []

-- membership-only sets (built once) instead of O(N) contains scans per entry:
-- scopeNames (~all top-level fn names) was scanned per promotedC entry → O(N²).

export
declTopFnNames : List Decl -> List String
declTopFnNames decls = foldFunClauses (n _ _ rest => n :: rest) [] decls

export
useModuleId : Decl -> List String
useModuleId (DUse _ path _) = [useModId path]
useModuleId _ = []

lastComponent : List String -> String
lastComponent ns = optionOr "" (last ns)

-- The import in [prog] that brings in module [owner]'s declarations: its own
-- import, or else the first import of a module that reaches it.
export
importLocFor : OrdMap (OrdMap Unit) -> List Decl -> String -> Option Loc
importLocFor reach prog owner =
  orElseLoc
    (findMap (importLocOf owner) prog)
    (findMap (importLocReaching reach owner) prog)

importLocOf : String -> Decl -> Option Loc
importLocOf owner (DUse _ path loc)
  | useModId path == owner = Some loc
importLocOf _ _ = None

importLocReaching : OrdMap (OrdMap Unit) -> String -> Decl -> Option Loc
importLocReaching reach owner (DUse _ path loc)
  | omHasKey owner (optionOr omEmpty (omLookup (useModId path) reach)) =
    Some loc
importLocReaching _ _ _ = None

-- the spelling each built-in class has in the prelude.  It is a CONSTANT of the
-- language, not a lookup key: nothing resolves this string against a scope.
export
builtinClassName : BuiltinClass -> String
builtinClassName BNum = "Num"
builtinClassName BEq = "Eq"
builtinClassName BOrd = "Ord"
builtinClassName BSemigroup = "Semigroup"

-- The built-in class a method an operator or literal denotes belongs to.
export
builtinClassOfMethod : String -> Option BuiltinClass
builtinClassOfMethod "eq" = Some BEq
builtinClassOfMethod "append" = Some BSemigroup
builtinClassOfMethod m
  | contains m ["compare", "lt", "gt", "lte", "gte"] = Some BOrd
  | contains m ["add", "sub", "mul", "div", "rem", "negate", "fromInt"] =
    Some BNum
  | otherwise = None

export
builtinClassOrigin : GraphCtx -> BuiltinClass -> TyConOrigin
builtinClassOrigin gctx BNum = gctx.crossRun.builtinClassesRef.value.bcNum
builtinClassOrigin gctx BEq = gctx.crossRun.builtinClassesRef.value.bcEq
builtinClassOrigin gctx BOrd = gctx.crossRun.builtinClassesRef.value.bcOrd
builtinClassOrigin gctx BSemigroup =
  gctx.crossRun.builtinClassesRef.value.bcSemigroup

-- the identity-carrying interface reference a synthetic occurrence records.
--
-- Standing condition, for the four call sites this function feeds
-- (`recordIfaceObligation`, `inferNumLitBare`, `numCallObls`, `numDictObls`).  Each of
-- them builds a DECL-LAYER obligation goal out of this ref, via `builtinClassOrigin` ->
-- `builtinClassesRef`, a table `builtinClassesGo` populates by reading
-- `DInterface { ifaceOrigin }`.  That is sound TODAY only because no user declaration can
-- reach that table's population — MEASURED on both arms: a module IN the import graph
-- redeclaring one of the four spellings is rejected `Duplicate interface: Semigroup`
-- (exit 1); a module NOT in the graph is never loaded at all, so it contributes no
-- `DInterface` to the walk; and a user `core.mdk` cannot shadow the prelude.  The
-- cross-layer defect U1c (#1507) cured at `recordImplObligation` RETURNS at all four
-- sites if ANY of these changes: the duplicate-interface guard is relaxed; DICT §7.1 U1
-- makes the prelude a graph node (at which point §8 I4 makes two same-spelled
-- declarations legal, which is precisely what removes the guard); or a fifth
-- `BuiltinClass` is added whose spelling the guard does not cover.  The safety here is a
-- property of the LANGUAGE's current namespace rules, not of this channel.  Background:
-- `compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §10.7.
export
builtinIfaceRef : GraphCtx -> BuiltinClass -> IfaceRef
builtinIfaceRef gctx c =
  IfaceRef { irName = builtinClassName c, irOrigin = builtinClassOrigin gctx c }

-- test-only observation: declarations whose only callers are tests and probes.

-- ── ARCH B-2.1-a2 history: standalone-decl-list `ImplEnv` ────────────────────
--
-- `buildImplEnv` above needs an ENVELOPE (`List DeclEnvModule`), which only the
-- graph driver builds (`buildDeclEnvs` ← `graphPreamble`, reached from `driveGraphK`
-- and from `checkModules`'s read of it).
-- The retired single-program path reached this helper through `checkBodyImpl`;
-- by `medaka check <no-import file>`, `lsp`, `repl`, `doc`, and `lint`'s policy pass
-- — never calls it, so `declEnvsRef.deImpls` is `emptyImplEnv` there.  The
-- `snapshot` tool and the `llvm_emit_typed_main` / `wasm_emit_typed_main` entries
-- are NOT on this list: they elaborate through `elaborateModules`, which is the
-- graph driver, so they build a real envelope.
-- That emptiness is the hazard RUN-B-017 probe 3 MEASURED: FLAT is
-- already whole-program and already CORRECT on #1564's shape (it accepts and prints
-- `wrap(int)` where the four-module program rejects), so a later bite that repoints
-- the evidence reader onto an EMPTY Flat `IE` is a correct→broken regression on the
-- busiest verbs in the CLI.  This function removes that emptiness FIRST, additively.
-- `bodyImplEnvRef` is read: the SELECTION legs read it (`concreteReqMatchByIface`,
-- `rowRouteKey`, `implDictRoutesForRow`/`argImplDictRoutesForEncl`),
-- and B-2.1-g added the METHOD-keyed route word (`keyForSite`) plus all three shadow
-- existence reads (`ieImplExistsForHead`).  Derive the set, do not trust a list:
-- `grep -n bodyImplEnvRef compiler/types/typecheck.mdk`.
--
-- One flat program is ONE scope, so every row takes ordinal 0 and [mid], the
-- id the caller gives that scope.  `InstRef`'s `seq` still runs across the whole
-- program, so identities stay unique within the compile, exactly as on Module.
-- Consequence, stated rather than left to be found: `instRefMid` cannot
-- distinguish a prelude impl from a user impl on FLAT.  B-2's route naming must not
-- key on `mid` for that reason — which is what the `InstRef` header already says
-- ("derive a NAME from (module id, interface identity, head) — content, not
-- position"), one path further.
--
-- RUN-B-007's declaration-index ruling depends on `ieRows` and every bucket being
-- ASCENDING by `instRefSeq`: the rows are in hand as one forward-ordered list, and
-- `ieIndexRows` keeps it in each bucket.
--
-- The env keeps its default scope, which admits every row: a path with no import
-- graph has nothing to scope.
export
buildFlatImplEnv : String -> List Decl -> ImplEnv
buildFlatImplEnv mid prog =
  let rows = implRowsOf mid 0 0 (implDeclFacts prog)
  ieSeatRows rows (ieIndexRows rows)

export
buildImplUniverse : String -> List Decl -> ImplUniverse
buildImplUniverse mid prog =
  let env = buildFlatImplEnv mid prog
  ImplUniverse ScopeAll env.ieConcrete env.ieHeadless

-- Immutable observer for the method-row preparation contract.  It projects every live
-- scheme/slot cell to ids or rendered text before restoring the caller's three state
-- bundles; no row, Mono, Ref, or graph object escapes.
export
methodRowTestIface : String -> String -> List String -> List IfaceMethod -> Decl
methodRowTestIface moduleId name typarams methods = DInterface {
  pub = False,
  def = False,
  name = name,
  typarams = typarams,
  typaramKinds = map (_ => None) typarams,
  supers = [],
  methods = methods,
  ifaceOrigin = OriginModule moduleId,
  ifaceNameLoc = None,
}

export
methodRowTestConstraint : String -> String -> List Ty -> Constraint
methodRowTestConstraint moduleId name args = Constraint {
  constraintHead = name,
  constraintArgs = args,
  constraintOrigin = OriginModule moduleId,
  constraintLoc = None,
}

export
methodRowTestFoldMapDecl : Decl
methodRowTestFoldMapDecl =
  methodRowTestIface
    "foldable-test"
    "Foldable"
    ["t"]
    [
      IfaceMethod
        "foldMap"
        (TyConstrained
          [methodRowTestConstraint "monoid-test" "Monoid" [TyVar "m"]]
          (TyFun
            (TyFun (TyVar "a") (TyVar "m"))
            (TyFun (TyApp (TyVar "t") (TyVar "a")) (TyVar "m"))))
        None
        None,
    ]

export
methodRowTestConstantDecl : Decl
methodRowTestConstantDecl = methodRowTestIface "constant-test" "Constant" [] [
  IfaceMethod "token" (tyConBuiltin "Int" None) None None,
]

export
methodRowTestSameA : Decl
methodRowTestSameA = methodRowTestIface "same-a" "A" [] [
  IfaceMethod
    "same"
    (TyFun (tyConBuiltin "Int" None) (tyConBuiltin "Int" None))
    None
    None,
  IfaceMethod "extra" (tyConBuiltin "Int" None) None None,
]

export
methodRowTestSameB : Decl
methodRowTestSameB =
  methodRowTestIface
    "same-b"
    "B"
    ["t"]
    [
      IfaceMethod
        "same"
        (TyConstrained
          [methodRowTestConstraint "d-test" "D" [TyVar "a"]]
          (TyFun (TyVar "a") (TyVar "a")))
        None
        None,
    ]

export
methodRowTestNum : String -> Ty -> Decl
methodRowTestNum moduleId fromIntTy =
  methodRowTestIface
    moduleId
    "Num"
    ["a"]
    [IfaceMethod "fromInt" fromIntTy None None]

export
methodRowTestUserFromInt : Decl
methodRowTestUserFromInt =
  methodRowTestIface
    "user-from-int"
    "Buildable"
    ["a"]
    [
      IfaceMethod
        "fromInt"
        (TyFun (tyConBuiltin "Bool" None) (TyVar "a"))
        None
        None,
    ]

export
methodRowSameNameView : List MethodSchemeRow -> List (String, String, Int, Int)
methodRowSameNameView rows =
  map
    (row => (
      row.msrIface.irName,
      row.msrName,
      listLen (schemeIds row.msrScheme),
      listLen row.msrMethodSlots,
    ))
    rows
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "argMentions" false) (mem "entryHeadMatches" false) (mem "headTyconTy" false) (mem "matchTyMonos" false) (mem "nthTy" false) (mem "schemeIds" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "builtinCtors" false) (mem "emptyClassEnv" false) (mem "emptyDataEnv" false) (mem "emptyDeclEnvSeedAcc" false) (mem "emptyImplEnv" false) (mem "emptyMethodEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "ImplSource" false) (mem "implIfaceLoc" false) (mem "Constraint" true) (mem "DataVis" true) (mem "BinderId" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "KindAnn" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "lookupTab" false) (mem "mapTyFull" false) (mem "mkIdent" false) (mem "orElseLoc" false) (mem "sameTyConHead" false) (mem "tabKeyEq" false) (mem "tabKeyName" false) (mem "tabKeyOf" false) (mem "tyConBuiltin" false) (mem "variantFieldTys" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AliasTable" true) (mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvAcc" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "EnvBinding" true) (mem "GraphCtx" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true) (mem "KeyEntry" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodPredicateSlot" true) (mem "MethodRow" true) (mem "MethodSchemeRow" true) (mem "ModuleCtx" true) (mem "RecordInfo" true) (mem "TcEnv" true) (mem "ValueScheme" true) (mem "AliasDecl" false) (mem "CDeclared" false) (mem "BuiltinClass" true) (mem "dynFor" false) (mem "MethodEntry" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "carriedUnder" false) (mem "directUnder" false) (mem "isWildPath" false) (mem "namesWritten" false) (mem "settledNames" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "plainUsePaths" false) (mem "subjectOf" false) (mem "viewFor" false) (mem "useModId" false) (mem "pubUsePaths" false) (mem "declExportsIn" false) (mem "declExportsCtors" false) (mem "nsInterfaces" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false) (mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "last" false) (mem "mapWithIndex" false) (mem "partition" false) (mem "somes" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "selfBinding" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregAddK" false) (mem "mregAppendAll" false) (mem "mregLookupK" false) (mem "regInsertK" false) (mem "Registry" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false) (mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookup" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "GoalOrigin" true))))
(DTypeSig true "aliasUniverseAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasUniverseAt" (PWild (PList)) (EListLit))
(DFunDef false "aliasUniverseAt" ((PVar "cur") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest"))) (EIf (EApp (EApp (EVar "aliasVisibleTo") (EVar "cur")) (EVar "ad")) (EBinOp "::" (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))) (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "aliasVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "AliasDecl") (TyCon "Bool"))))
(DFunDef false "aliasVisibleTo" ((PVar "cur") (PVar "ad")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "ad") "adOrd")) (EBinOp "/=" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur"))))
(DTypeSig true "aliasOwnAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasOwnAt" (PWild (PList)) (EListLit))
(DFunDef false "aliasOwnAt" ((PVar "cur") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur")) (EBinOp "::" (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))) (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceExportsIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceExportsIndex" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meIfaceExports"))
(DTypeSig true "bindingDeclared" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "bindingDeclared" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsDeclared"))))
(DTypeSig true "superLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "superLookup" ((PVar "gctx") (PVar "ir")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ceRowTyparams") (EVar "row")) (EApp (EVar "ceRowSupers") (EVar "row"))))) (EApp (EApp (EVar "ceLookupGraph") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces"))))))
(DTypeSig true "keyEntryIface" (TyFun (TyCon "KeyEntry") (TyCon "String")))
(DFunDef false "keyEntryIface" ((PCon "KeyEntry" PWild PWild PWild PWild (PVar "ifn") PWild PWild PWild)) (EVar "ifn"))
(DTypeSig true "graphAmbigValues" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "graphAmbigValues" ((PVar "gctx") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deAmbigValues")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "dtopFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyCon "Param"))))
(DFunDef false "dtopFor" ((PVar "gctx") (PVar "label")) (EApp (EVar "domainTop") (EApp (EApp (EVar "omLookup") (EApp (EVar "labelKey") (EVar "label"))) (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value"))))
(DTypeSig true "domainHasPatterns" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "domainHasPatterns" ((PCon "PPrefix" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PPath" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PProgram" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PProduct" (PCons (PTuple PWild (PVar "axis")) PWild))) (EApp (EVar "domainHasPatterns") (EVar "axis")))
(DFunDef false "domainHasPatterns" (PWild) (EVar "False"))
(DTypeSig true "rangedOver" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "rangedOver" ((PVar "gctx") (PVar "l") (PVar "pat")) (EBinOp "&&" (EVar "pat") (EApp (EVar "domainHasPatterns") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l")))))
(DTypeSig true "tyTabKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey"))))
(DFunDef false "tyTabKey" ((PVar "o") (PVar "n")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "o")) (EVar "n")))
(DTypeSig true "ifaceTabKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey"))))
(DFunDef false "ifaceTabKey" ((PVar "o") (PVar "n")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EVar "o")) (EVar "n")))
(DTypeSig true "emptyDeclEnvAcc" (TyCon "DeclEnvAcc"))
(DFunDef false "emptyDeclEnvAcc" () (ERecordCreate "DeclEnvAcc" ((fa "daOrdIndex" (EVar "omEmpty")) (fa "daDefiners" (EVar "omEmpty")) (fa "daAmbig" (EVar "omEmpty")) (fa "daData" (EVar "emptyDataEnv")) (fa "daImpls" (EVar "emptyImplAcc")) (fa "daIfaces" (EVar "emptyClassEnv")) (fa "daMethods" (EVar "emptyMethodEnv")) (fa "daSeeds" (EVar "emptyDeclEnvSeedAcc")) (fa "daPolarity" (ETuple (ETuple (EListLit) (EVar "omEmpty")) (EVar "omEmpty"))) (fa "daOwnerModules" (EVar "omEmpty")))))
(DTypeSig true "declEnvModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModule" ((PVar "gctx") (PVar "k") (PVar "mid") (PVar "decls")) (ERecordCreate "DeclEnvModule" ((fa "demOrd" (EVar "k")) (fa "demId" (EVar "mid")) (fa "demDecls" (EVar "decls")) (fa "demPubDecls" (EApp (EVar "publicDataDecls") (EVar "decls"))) (fa "demKindEntries" (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EListLit)) (EVar "decls"))) (fa "demSiblingOrd" (EVar "None")))))
(DTypeSig true "declEnvSiblingSees" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyCon "Bool"))))
(DFunDef false "declEnvSiblingSees" ((PVar "cur") (PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "demSiblingOrd") (EApp (EVar "Some") (EVar "cur"))) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd"))))
(DTypeSig true "declEnvDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "declEnvDeclsOf" ((PList)) (EListLit))
(DFunDef false "declEnvDeclsOf" ((PCons (PVar "m") (PVar "rest"))) (EBinOp "++" (EFieldAccess (EVar "m") "demDecls") (EApp (EVar "declEnvDeclsOf") (EVar "rest"))))
(DTypeSig true "declEnvVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declEnvVisibleAt" ((PVar "cur") (PVar "entryOrd")) (EBinOp "<=" (EVar "entryOrd") (EVar "cur")))
(DTypeSig true "declEnvsOrdOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "Int"))))
(DFunDef false "declEnvsOrdOf" ((PVar "mid") (PVar "envs")) (EApp (EApp (EVar "ordOfIndex") (EVar "mid")) (EFieldAccess (EVar "envs") "deOrdIndex")))
(DTypeSig true "ordOfIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ordOfIndex" ((PVar "mid") (PVar "index")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "index")) (arm (PCon "Some" (PVar "k")) () (EVar "k")) (arm (PCon "None") () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig true "declEnvVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "declEnvVisibleTo" ((PVar "cur") (PVar "entryOrd") (PVar "entryIsPublic")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EVar "entryOrd")) (EBinOp "||" (EBinOp "==" (EVar "entryOrd") (EVar "cur")) (EVar "entryIsPublic"))))
(DTypeSig true "declEnvRowVisible" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "declEnvRowVisible" ((PVar "cur") (PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EFieldAccess (EVar "m") "demDecls") (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "m") "demPubDecls") (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "declEnvKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "declEnvKindEntries" ((PVar "gctx") (PVar "decls")) (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EListLit)) (EVar "decls")))
(DTypeSig true "declEnvImportClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvImportClosure" ((PVar "edges") (PVar "rows") (PVar "mid") (PVar "seed")) (EBlock (DoLet false true (PVar "largest") (ELam ((PVar "best")) (ELam ((PVar "dep")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "dep")) (EVar "seed")) (EVar "best") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "rows")) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) (PCon "Some" (PTuple PWild (PVar "previous")))) ((GBool (EBinOp "<=" (EApp (EVar "ScopeMap.size") (EVar "known")) (EApp (EVar "ScopeMap.size") (EVar "previous"))))) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) PWild) () (EApp (EVar "Some") (ETuple (EVar "dep") (EVar "known")))) (arm PWild () (EVar "best"))))))) (DoLet false false (PVar "initial") (EMatch (EApp (EApp (EApp (EVar "fold") (EVar "largest")) (EVar "None")) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid"))) (arm (PCon "Some" (PTuple (PVar "dep") (PVar "known"))) () (EApp (EApp (EVar "ScopeMap.union") (EVar "known")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dep")) (ELit LUnit)) (EVar "seed")))) (arm (PCon "None") () (EVar "seed")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EListLit (EVar "mid"))) (EVar "initial")))))
(DTypeSig true "declEnvReachFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "declEnvReachFrom" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvReachFrom" ((PVar "edges") (PCons (PVar "mid") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "seen"))))) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EBinOp "++" (EVar "fresh") (EVar "rest"))) (EApp (EApp (EVar "declEnvMarkReached") (EVar "fresh")) (EVar "seen"))))))
(DTypeSig false "declEnvMarkReached" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declEnvMarkReached" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvMarkReached" ((PCons (PVar "d") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "declEnvMarkReached") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (ELit LUnit)) (EVar "seen"))))
(DTypeSig true "moduleReaches" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleReaches" ((PVar "reach") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "reach")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "omHasKey") (EVar "to")) (EVar "row"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declEnvDirectImports" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEnvDirectImports" ((PVar "edges") (PVar "mid")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "edges"))))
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
(DTypeSig false "emptyImplAcc" (TyCon "ImplAcc"))
(DFunDef false "emptyImplAcc" () (ERecordCreate "ImplAcc" ((fa "iaEnv" (EVar "emptyImplEnv")) (fa "iaSeq" (ELit (LInt 0))))))
(DTypeSig true "implAccFinish" (TyFun (TyCon "ImplAcc") (TyCon "ImplEnv")))
(DFunDef false "implAccFinish" ((PVar "ia")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EVar "ia") "iaEnv")) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ieRows"))) (EVar "env")))))
(DTypeSig false "ieSeatRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieSeatRows" ((PVar "rows") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EVar "rows")) (fa "ieRequiring" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EApp (EVar "ieRowRequires") (EVar "r"))))) (EVar "rows"))) (fa "ieOwned" (EApp (EApp (EApp (EVar "fold") (EVar "fileOwned")) (EVar "ScopeMap.empty")) (EApp (EVar "reverseL") (EVar "rows")))))))
(DTypeSig false "fileOwned" (TyFun (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyFun (TyCon "ImplRow") (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "fileOwned" ((PVar "owned") (PVar "r")) (EBlock (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ScopeMap.insert") (EVar "ord")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "ord")) (EVar "owned"))))) (EVar "owned")))))
(DTypeSig false "ieRowRequires" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "ieRowRequires" ((PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild)) (EVar "reqs"))
(DTypeSig true "buildImplEnvGo" (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ImplAcc") (TyCon "ImplAcc")))))
(DFunDef false "buildImplEnvGo" ((PVar "ce") (PVar "mods") (PVar "ia0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "ia")) (EVar "ia")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "ia")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "ia") "iaSeq")) (EApp (EVar "implDeclFacts") (EFieldAccess (EVar "m") "demDecls")))) (DoLet false false (PTuple (PVar "wrong") (PVar "filed")) (EApp (EApp (EVar "partition") (EApp (EVar "ieRowWrongCount") (EVar "ce"))) (EVar "rows"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "ieAddRows") (EVar "filed")) (EFieldAccess (EVar "ia") "iaEnv"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ERecordCreate "ImplAcc" ((fa "iaEnv" (EIf (EApp (EVar "isEmptyL") (EVar "wrong")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "ieWrongCount" (EBinOp "++" (EVar "wrong") (EFieldAccess (EVar "env") "ieWrongCount"))))))) (fa "iaSeq" (EBinOp "+" (EFieldAccess (EVar "ia") "iaSeq") (EApp (EVar "listLen") (EVar "rows")))))))))))) (EApp (EApp (EVar "go") (EVar "mods")) (EVar "ia0"))))
(DTypeSig false "ieRowWrongCount" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowWrongCount" ((PVar "ce") (PVar "r")) (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EApp (EVar "ieRowIface") (EVar "r"))) (arm (PCon "Some" (PVar "row")) () (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "r"))) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ceRowOfIface" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceRowOfIface" ((PVar "ce") (PVar "iface")) (EApp (EApp (EVar "ceLookupGraph") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EVar "ce")))
(DTypeSig false "implDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))))
(DFunDef false "implDeclFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "implDeclFact")) (EVar "prog")))
(DTypeSig false "implDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))))
(DFunDef false "implDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclFact") (EVar "d")))
(DFunDef false "implDeclFact" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EListLit (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin")))) (EVar "tys") (EVar "reqs") (EApp (EApp (EVar "map") (EVar "implMethodNameTc")) (EVar "methods")) (EVar "implSource"))))
(DFunDef false "implDeclFact" (PWild) (EListLit))
(DTypeSig false "implRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource"))) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "implRowsOf" ((PVar "mid") (PVar "ord") (PVar "seq0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seq") (PCons (PTuple (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "ms") (PVar "source")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplRow") (EVar "ord")) (EApp (EApp (EApp (EVar "InstRef") (EVar "mid")) (EVar "ord")) (EVar "seq"))) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "ms")) (EVar "source")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "seq") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seq0")) (EVar "xs0"))))
(DTypeSig false "ieAddRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ieAddRows" ((PVar "rows") (PVar "env")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ieIndexRows") (EVar "rows"))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EBinOp "++" (EApp (EVar "reverseL") (EVar "rows")) (EFieldAccess (EVar "env") "ieRows"))) (fa "ieConcrete" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "own") "ieConcrete"))) (fa "ieHeadless" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieHeadless")) (EFieldAccess (EVar "own") "ieHeadless"))) (fa "ieByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieByHead")) (EFieldAccess (EVar "own") "ieByHead"))) (fa "ieRequiringByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "own") "ieRequiringByHead"))))))))
(DTypeSig false "ieIndexRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "ImplEnv")))
(DFunDef false "ieIndexRows" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ieFileRow") (EVar "r")) (EVar "env")))))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "emptyImplEnv"))))
(DTypeSig false "ieFileRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRow" ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EApp (EVar "oblIfaceKeys") (EVar "ir"))) (EVar "r")) (EApp (EApp (EVar "ieFileRowByHead") (EVar "r")) (EVar "env"))))
(DTypeSig false "ieFileRowByHead" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRowByHead" ((PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "headBucketKey") (EApp (EVar "univReceiverTag") (EVar "tys")))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieByHead" (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieByHead"))) (fa "ieRequiringByHead" (EIf (EApp (EVar "implRowHasReqs") (EVar "reqs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "env") "ieRequiringByHead"))))))))
(DTypeSig true "ieHeadRows" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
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
(DTypeSig true "markMalformedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "markMalformedHeads" ((PVar "byName") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieMalformedHeads" (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EVar "byName")) (ELit (LInt 0))) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (EApp (EVar "tyHoldsAlias") (EVar "byName"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EFieldAccess (EVar "env") "ieRows")))))))
(DTypeSig false "tyHoldsAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyHoldsAlias" ((PVar "aliases") (PVar "ty")) (EApp (EVar "snd") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) () (ETuple (EVar "t") (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))) (arm PWild () (ETuple (EVar "t") (EVar "False")))))) (EVar "ty"))))
(DTypeSig true "malformedHeadReaches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedHeadReaches" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "owner") (PVar "opened"))) (EBinOp "&&" (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "owner")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EVar "opened")) (EVar "args")))))) (EApp (EVar "malformedHeads") (EVar "mctx")))))
(DTypeSig false "malformedHeads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "malformedHeads" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef") "value") (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoLet false true (PVar "openedOf") (ELam ((PTuple (PVar "iface") (PVar "tys"))) (EApp (EApp (EVar "map") (ELam ((PVar "opened")) (ETuple (EVar "iface") (EVar "opened")))) (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (DoLet false false (PVar "heads") (EApp (EApp (EVar "filterMap") (EVar "openedOf")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EVar "ieRowsAll") (EVar "impls"))) (EApp (EApp (EVar "flatMap") (EVar "requiredHeads")) (EApp (EVar "ieRowsRequiring") (EVar "impls")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef")) (EApp (EVar "Some") (EVar "heads")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "requiredHeads" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "requiredHeads" ((PVar "row")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EFieldAccess (EVar "r") "requireArgs")))) (EApp (EVar "ieRowRequires") (EVar "row"))))
(DTypeSig true "wrongCountReaches" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "wrongCountReaches" ((PVar "ce") (PVar "env") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "agrees") (ELam ((PVar "tys")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "min") (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EApp (EVar "take") (EVar "shared")) (EVar "tys"))) (EApp (EApp (EVar "take") (EVar "shared")) (EVar "args")))))))) (DoExpr (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EVar "iface")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EVar "agrees") (EApp (EVar "ieRowTys") (EVar "r")))))) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieWrongCount")))))))))
(DTypeSig false "headsMayBeMalformed" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "headsMayBeMalformed" ((PVar "mctx")) (EBinOp "||" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieMalformedHeads")))
(DTypeSig true "openedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "openedHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EIf (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EApp (EVar "headJudgeOf") (EVar "mctx"))) (EVar "slots")) (ELit (LString "0"))) (EVar "tys")) (arm (PTuple (PVar "opened") (PCon "True")) () (EApp (EVar "Some") (EVar "opened"))) (arm (PTuple PWild (PCon "False")) () (EVar "None"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openMalformedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "openMalformedHead" ((PVar "mctx") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EApp (EVar "ieRowIface") (EVar "row"))) (EApp (EVar "ieRowTys") (EVar "row"))) (arm (PCon "Some" (PVar "opened")) () (EVar "opened")) (arm (PCon "None") () (EApp (EVar "ieRowTys") (EVar "row")))))
(DTypeSig false "ifaceKindsHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceKindsHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "ceParamKindsAt") (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))))))
(DData Private "HeadJudge" () ((variant "HeadJudge" (ConNamed (field "hjKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "hjAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "headJudgeOf" (TyFun (TyCon "ModuleCtx") (TyCon "HeadJudge")))
(DFunDef false "headJudgeOf" ((PVar "mctx")) (ERecordCreate "HeadJudge" ((fa "hjKinds" (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (fa "hjAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesByName")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))
(DTypeSig false "kindMisfits" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kindMisfits" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "kindMisfits" ((PVar "want") (PCon "Some" (PVar "params")) (PVar "nArgs")) (EBinOp "||" (EBinOp ">" (EVar "nArgs") (EApp (EVar "listLen") (EVar "params"))) (EMatch (EVar "want") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "kindClashes") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "nArgs")) (EVar "params")))) (EVar "k"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "openHeadTys" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "openHeadTys" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "tys")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "openHeadTy") (EVar "judge")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "t")))) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "opened")) (EApp (EApp (EVar "anyList") (EVar "snd")) (EVar "opened"))))))
(DTypeSig false "openHeadTy" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openHeadTy" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "takesTerm")) (EVar "want")) (EApp (EVar "isPlainType") (EVar "ty"))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "openTypeHead") (EVar "judge")) (EVar "want")) (EVar "at")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesTerm" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesTerm" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "takesTerm" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig false "isPlainType" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isPlainType" ((POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild))) (EVar "True"))
(DFunDef false "isPlainType" (PWild) (EVar "False"))
(DTypeSig false "openTypeHead" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openTypeHead" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EFieldAccess (EVar "judge") "hjKinds") (EVar "o")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EFieldAccess (EVar "judge") "hjAlias") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "at")) (EVar "hd")) (EVar "args")))))) (arm (PTuple (PCon "TyFun" (PVar "a") (PVar "b")) (PList)) () (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EVar "at")) (EListLit (EVar "a") (EVar "b"))) (arm (PTuple (PList (PVar "a2") (PVar "b2")) (PVar "found")) () (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "found"))) (arm PWild () (ETuple (EVar "ty") (EVar "False"))))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) (PList)) () (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts"))) (EVar "at")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "opened")) (EVar "found"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EListLit)) (EVar "at")) (EVar "hd")) (EVar "args")))))
(DTypeSig false "openHeadArgs" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "openHeadArgs" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EVar "wants")) (EVar "at")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "arg")))) (EVar "hd")) (EVar "opened")) (EVar "found")))))
(DTypeSig true "goalIsIllKinded" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsIllKinded" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EApp (EApp (EVar "anyMisfit") (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (EVar "args"))))
(DTypeSig false "anyMisfit" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "anyMisfit" ((PVar "kinds") (PVar "wants") (PVar "monos")) (EApp (EApp (EVar "anyList") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "m")) (EApp (EApp (EApp (EVar "monoMisfits") (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EVar "m")))) (EVar "monos"))))
(DTypeSig false "monoMisfits" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "monoMisfits" ((PVar "kinds") (PVar "want") (PVar "mono")) (EMatch (EApp (EVar "monoAppSpine") (EVar "mono")) (arm (PTuple (PCon "TCon" (PVar "n") (PVar "o")) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "kinds") (EVar "o")) (EVar "n"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "args")))))) (arm (PTuple (PCon "TFun" (PVar "a") PWild (PVar "b")) (PList)) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EListLit (EVar "a") (EVar "b")))) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit)) (EVar "args")))))
(DTypeSig false "monoAppSpine" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "monoAppSpine" ((PVar "mono")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "::" (EVar "x") (EVar "args"))) (EVar "f"))) (arm (PVar "hd") () (ETuple (EVar "hd") (EVar "args"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "mono"))))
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
(DFunDef false "ieInsertRowKeys" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "ieInsertRowKeys" ((PCons (PVar "ifk") (PVar "rest")) (PVar "r") (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EVar "rest")) (EVar "r")) (EApp (EApp (EApp (EVar "ieInsertRowAt") (EVar "ifk")) (EVar "r")) (EVar "env"))))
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
(DTypeSig false "ceRowKey" (TyFun (TyCon "CeRow") (TyCon "RegKey")))
(DFunDef false "ceRowKey" ((PCon "CeRow" (PVar "k") PWild PWild PWild PWild PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "ceRowOrd" (TyFun (TyCon "CeRow") (TyCon "Int")))
(DFunDef false "ceRowOrd" ((PCon "CeRow" PWild (PVar "o") PWild PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ceRowIface" (TyFun (TyCon "CeRow") (TyCon "IfaceRef")))
(DFunDef false "ceRowIface" ((PCon "CeRow" PWild PWild (PVar "ir") PWild PWild PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ceRowTyparams" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowTyparams" ((PCon "CeRow" PWild PWild PWild (PVar "tp") PWild PWild PWild PWild PWild)) (EVar "tp"))
(DTypeSig true "ceRowMethods" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceRowMethods" ((PCon "CeRow" PWild PWild PWild PWild (PVar "ms") PWild PWild PWild PWild)) (EVar "ms"))
(DTypeSig true "ceRowSupers" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ceRowSupers" ((PCon "CeRow" PWild PWild PWild PWild PWild (PVar "sups") PWild PWild PWild)) (EVar "sups"))
(DTypeSig true "ceRowParamKinds" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ceRowParamKinds" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild (PVar "pk") PWild PWild)) (EVar "pk"))
(DTypeSig true "ceRowRequired" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowRequired" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild (PVar "req") PWild)) (EVar "req"))
(DTypeSig true "ceRowLoc" (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ceRowLoc" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "classEnvFinish" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "classEnvFinish" ((PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ceRows"))))))
(DTypeSig true "buildClassEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))))))
(DFunDef false "buildClassEnvGo" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EVar "classEnvDeclFacts") (EFieldAccess (EVar "m") "demDecls")) (arm (PList) () (EListLit)) (arm (PVar "facts") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "classEnvModuleRows") (EVar "gctx")) (EVar "known")) (EVar "knownIndex")) (EVar "m")) (EVar "env")) (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "classEnvModuleRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "CeRow")))))))))
(DFunDef false "classEnvModuleRows" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "m") (PVar "env") (PVar "facts")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "headKindsIn") (EApp (EApp (EVar "tabNameIndexOnto") (EApp (EApp (EApp (EVar "ownKindEntries") (EVar "gctx")) (EVar "known")) (EVar "m"))) (EVar "knownIndex")))) (DoLet false false (PVar "readsIn") (ELam ((PVar "ce")) (ERecordCreate "KindReads" ((fa "krSlots" (EVar "heads")) (fa "krHeads" (EVar "heads")) (fa "krIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EFieldAccess (EVar "m") "demOrd")) (EVar "ce"))))))) (DoLet false false (PVar "roundOf") (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "classEnvRowsOf") (EVar "gctx")) (EVar "readsIn")) (EFieldAccess (EVar "m") "demOrd")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env"))) (EVar "facts")))) (DoLet false false (PVar "first") (EApp (EVar "roundOf") (EListLit))) (DoExpr (EIf (EApp (EVar "refersAhead") (EVar "facts")) (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EApp (EVar "listLen") (EVar "facts"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "ownKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ownKindEntries" ((PVar "gctx") (PVar "known") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EVar "True")) (EVar "d"))) (EApp (EVar "kindPublicDataDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "known")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known"))) (EApp (EVar "not") (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls")))))) (EFieldAccess (EVar "m") "demKindEntries") (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls"))))
(DTypeSig false "refersAhead" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Bool")))
(DFunDef false "refersAhead" ((PVar "facts")) (ELetGroup ((lgb "places" (clause () (EApp (EVar "niFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "n") PWild PWild PWild PWild PWild PWild)) (ETuple (EVar "n") (EVar "i")))) (EVar "facts"))))) (lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PTuple PWild PWild PWild (PVar "methods") (PVar "supers") PWild PWild) (PVar "rest"))) (EBlock (DoLet false true (PVar "ahead") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "i")))) (EApp (EApp (EVar "niLookup") (EVar "h")) (EVar "places"))))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EVar "ahead") (EFieldAccess (EVar "s") "superHead")))) (EVar "supers")) (EApp (EApp (EVar "anyList") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "ahead")) (EApp (EVar "constraintHeadsIn") (EVar "mty"))))) (EVar "methods"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "facts"))))
(DTypeSig false "classEnvRowsFix" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))))))
(DFunDef false "classEnvRowsFix" ((PVar "roundOf") (PVar "fuel") (PVar "rows")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ceRowHasConstructorParam")) (EVar "rows")))) (EVar "rows") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EVar "roundOf") (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "sameCeRowKinds") (EVar "rows")) (EVar "next")) (EVar "next") (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ceRowHasConstructorParam" (TyFun (TyCon "CeRow") (TyCon "Bool")))
(DFunDef false "ceRowHasConstructorParam" ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "slots")) (EApp (EVar "kindHasArrow") (EApp (EVar "kindOfParams") (EVar "slots"))))) (EApp (EVar "ceRowParamKinds") (EVar "r"))))
(DTypeSig false "sameCeRowKinds" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyCon "Bool"))))
(DFunDef false "sameCeRowKinds" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindsEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "ceRowParamKinds") (EVar "a"))) (EApp (EVar "ceRowParamKinds") (EVar "b")))) (EApp (EApp (EVar "sameCeRowKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameCeRowKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameCeRowKinds" (PWild PWild) (EVar "False"))
(DTypeSig true "ceParamKindsAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceParamKindsAt" ((PVar "cur") (PVar "ce") (PVar "o") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EApp (EVar "map") (EVar "kindOfParams")) (EApp (EVar "ceRowParamKinds") (EVar "row"))))) (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")))) (EVar "cur")) (EVar "ce"))))
(DTypeSig false "classEnvDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "classEnvDeclFacts" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "classEnvDeclFact")) (EVar "prog")))
(DTypeSig false "classEnvDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "classEnvDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "classEnvDeclFact") (EVar "d")))
(DFunDef false "classEnvDeclFact" ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" None) (rf "ifaceNameLoc" None)) true)) (EListLit (ETuple (EVar "name") (EVar "typarams") (EVar "typaramKinds") (EVar "methods") (EVar "supers") (EVar "ifaceOrigin") (EVar "ifaceNameLoc"))))
(DFunDef false "classEnvDeclFact" (PWild) (EListLit))
(DTypeSig false "classEnvRowsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "ClassEnv") (TyCon "KindReads")) (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "CeRow"))))))))
(DFunDef false "classEnvRowsOf" ((PVar "gctx") (PVar "readsIn") (PVar "ord") (PVar "ce0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "ce") (PCons (PTuple (PVar "name") (PVar "typarams") (PVar "kinds") (PVar "methods") (PVar "supers") (PVar "o") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "readsIn") (EVar "ce"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "kinds"))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CeRow") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "name")))) (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "o"))))) (EVar "typarams")) (EApp (EApp (EVar "map") (EApp (EVar "ceMethodOf") (EVar "scope"))) (EVar "methods"))) (EVar "supers")) (EApp (EApp (EVar "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceParamKindsDecl") (EVar "gctx")) (EVar "reads")) (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "fst") (EVar "pa"))) (EVar "supers")) (EVar "methods")))) (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "kinds"))))) (EApp (EVar "requiredMethodNames") (EVar "methods"))) (EVar "loc"))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EApp (EVar "go") (EApp (EApp (EVar "ceInsertRow") (EVar "row")) (EVar "ce"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "ce0")) (EVar "xs0"))))
(DTypeSig false "ceMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceMethodOf" ((PVar "scope") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild PWild)) (ETuple (EVar "n") (EVar "ty") (EVar "scope")))
(DTypeSig false "ceAddRows" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ceAddRows" ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "ceAddRows") (EVar "rest")) (EApp (EApp (EVar "ceInsertRow") (EVar "r")) (EVar "env"))))
(DTypeSig false "ceInsertRow" (TyFun (TyCon "CeRow") (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceInsertRow" ((PVar "r") (PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EBinOp "::" (EVar "r") (EFieldAccess (EVar "env") "ceRows"))) (fa "ceByKey" (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "ceRowKey") (EVar "r"))) (EVar "r")) (EFieldAccess (EVar "env") "ceByKey"))))))
(DTypeSig true "ceLookupAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow"))))))
(DFunDef false "ceLookupAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey"))) (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))) (EApp (EVar "Some") (EVar "r")) (EVar "None")))))
(DTypeSig false "ceLookupGraph" (TyFun (TyCon "RegKey") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceLookupGraph" ((PVar "key") (PVar "env")) (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey")))
(DTypeSig true "ceRowsVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsVisibleAt" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "cur")))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceSlotKindsAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceSlotKindsAt" ((PVar "key") (PVar "cur") (PVar "i") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))) (ELam ((PVar "r")) (EApp (EApp (EVar "nthKindList") (EVar "i")) (EApp (EVar "ceRowParamKinds") (EVar "r"))))))
(DTypeSig true "ceRequiredAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ceRequiredAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "map") (EVar "ceRowRequired")) (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))))
(DTypeSig false "nthKindList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "nthKindList" (PWild (PList)) (EVar "None"))
(DFunDef false "nthKindList" ((PVar "i") (PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "nthKindList") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ceRowMethodNames" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowMethodNames" ((PVar "r")) (EApp (EApp (EVar "map") (EVar "ceMethodName")) (EApp (EVar "ceRowMethods") (EVar "r"))))
(DTypeSig false "ceMethodName" (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "String")))
(DFunDef false "ceMethodName" ((PTuple (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "methodEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "MethodEnv") (TyCon "MethodEnv")))))
(DFunDef false "methodEnvGo" ((PVar "_gctx") (PList) (PVar "env")) (EVar "env"))
(DFunDef false "methodEnvGo" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "ifaceRow") (EApp (EApp (EApp (EVar "ifaceRowUnder") (EVar "ExportedView")) (EFieldAccess (EVar "env") "meIfaceExports")) (EFieldAccess (EVar "m") "demDecls"))) (DoLet false false (PVar "exportRow") (EApp (EApp (EApp (EVar "methodRowUnder") (EVar "ExportedView")) (EVar "env")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EApp (EApp (EApp (EVar "methodEnvGo") (EVar "gctx")) (EVar "rest")) (ERecordCreate "MethodEnv" ((fa "meByName" (EApp (EApp (EApp (EApp (EVar "methodRowsInto") (EVar "gctx")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demDecls")) (EFieldAccess (EVar "env") "meByName"))) (fa "meExports" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "exportRow")) (EFieldAccess (EVar "env") "meExports"))) (fa "meIfaceExports" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "ifaceRow")) (EFieldAccess (EVar "env") "meIfaceExports"))) (fa "meIfaceKeys" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EVar "ifaceKeyRow") (EFieldAccess (EVar "env") "meIfaceKeys")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meIfaceKeys"))) (fa "meCoreIfaceSet" (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "preludeModuleId")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "ifaceRow"))) (EVar "omEmpty")) (EFieldAccess (EVar "env") "meCoreIfaceSet"))) (fa "meSubjectExports" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "m") "demSiblingOrd")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "methodRowUnder") (EVar "FullView")) (EVar "env")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meSubjectExports")) (EFieldAccess (EVar "env") "meSubjectExports"))) (fa "meSubjectIfaceExports" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "m") "demSiblingOrd")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "ifaceRowUnder") (EVar "FullView")) (EFieldAccess (EVar "env") "meIfaceExports")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meSubjectIfaceExports")) (EFieldAccess (EVar "env") "meSubjectIfaceExports")))))))))
(DTypeSig false "withoutOwnValues" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "withoutOwnValues" ((PVar "decls") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "decls"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "own"))))) (EVar "rows")))))
(DTypeSig false "methodRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyCon "MethodEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "methodRowUnder" ((PVar "view") (PVar "env") (PVar "decls")) (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EVar "settledNames") (EVar "namesWritten")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "fst")) (EApp (EVar "reexportedMethodIdentsOf") (EVar "env")))) (DoLet false false (PVar "imported") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EListLit)) (arm (PCon "FullView") () (EApp (EApp (EVar "withoutOwnValues") (EVar "decls")) (EApp (EVar "carried") (EApp (EVar "plainUsePaths") (EVar "decls"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "declMethodIdentsUnder") (EVar "view")) (EVar "decls")) (EApp (EApp (EApp (EVar "unsettledReexports") (EVar "view")) (EApp (EVar "carried") (EApp (EVar "pubUsePaths") (EVar "decls")))) (EVar "decls"))) (EVar "imported")))))
(DTypeSig false "unsettledReexports" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "unsettledReexports" (PWild (PList) PWild) (EListLit))
(DFunDef false "unsettledReexports" ((PVar "view") (PVar "carried") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "own"))))) (EVar "carried")))))
(DTypeSig false "ifaceKeyRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "ifaceKeyRow" ((PVar "keys") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownIfaceKeys") (EVar "decls"))) (DoLet false false (PVar "carriedFrom") (EApp (EVar "carriedIfaceKeys") (EVar "keys"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EBinOp "<<" (EApp (EVar "map") (EVar "fst")) (EVar "carriedFrom"))) (EVar "carriedFrom")) (EApp (EVar "pubUsePaths") (EVar "decls"))) (arm (PList) () (EVar "own")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "declared"))))) (EVar "carried"))))))))))
(DTypeSig false "ownIfaceKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))))
(DFunDef false "ownIfaceKeys" ((PVar "decls")) (EMatch (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsInterfaces")) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "public_") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EVar "public_")) (EVar "omEmpty"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "classEnvDeclFacts") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shown"))))) (EApp (EVar "map") (ELam ((PTuple (PVar "n") PWild PWild PWild PWild (PVar "origin") PWild)) (ETuple (EVar "n") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "origin")) (EVar "n"))))))))))))
(DTypeSig false "carriedIfaceKeys" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "carriedIfaceKeys" ((PVar "keys") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "keys")))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "named")))) (EVar "src")))))))))
(DTypeSig false "ifaceRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceRowUnder" ((PVar "view") (PVar "ifaces") (PVar "decls")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))))
(DTypeSig false "methodRowsInto" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRowsInto" ((PVar "gctx") (PVar "ord") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "go") (EListLit (EVar "d"))) (EVar "acc")))) (clause ((PCons (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRowsOfIface") (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "typarams")) (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")) (EVar "acc")))) (clause ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "methodRowsOfIface" (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))))))))))
(DFunDef false "methodRowsOfIface" ((PVar "ord") (PVar "iface") (PVar "key") (PVar "typarams") (PVar "scope") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EFieldAccess (EVar "iface") "irOrigin")) (EVar "mname")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "row") (ERecordCreate "MethodRow" ((fa "mrIdent" (EVar "ident")) (fa "mrOrd" (EVar "ord")) (fa "mrIface" (EVar "key")) (fa "mrEntry" (ETuple (EVar "iface") (EVar "typarams") (EVar "mty") (EVar "scope")))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EVar "acc")))) (EListLit (EVar "row")))) (EVar "acc"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig true "methodRowById" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodRowById" (PWild (PList)) (EVar "None"))
(DFunDef false "methodRowById" ((PVar "ident") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")) (EApp (EVar "Some") (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "methodRowCand" (TyFun (TyCon "MethodRow") (TyTuple (TyCon "Ident") (TyCon "MethodEntry"))))
(DFunDef false "methodRowCand" ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "mrIdent") (EFieldAccess (EVar "r") "mrEntry")))
(DTypeSig true "methodRowIface" (TyFun (TyCon "MethodRow") (TyCon "IfaceRef")))
(DFunDef false "methodRowIface" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "mrEntry") (arm (PTuple (PVar "iface") PWild PWild PWild) () (EVar "iface"))))
(DTypeSig true "methodPreludeRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodPreludeRow" ((PVar "n") (PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (ELit (LString "core")))) (EVar "n"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "cs")))))
(DTypeSig true "dispatchTyparams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispatchTyparams" ((PList)) (EListLit))
(DFunDef false "dispatchTyparams" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig true "effTailNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effTailNames" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "effTailNames" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "effTailNames" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EVar "effTailNames") (EVar "b"))))
(DFunDef false "effTailNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EVar "effTailNames") (EVar "b"))))
(DFunDef false "effTailNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "effTailNames")) (EVar "ts")))
(DFunDef false "effTailNames" ((PCon "TyEffect" PWild (PVar "tail") (PVar "t"))) (EBinOp "++" (EVar "tail") (EApp (EVar "effTailNames") (EVar "t"))))
(DFunDef false "effTailNames" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "effTailNames") (EVar "t")))
(DFunDef false "effTailNames" ((PCon "TyRow" PWild (PVar "tail") PWild)) (EVar "tail"))
(DFunDef false "effTailNames" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "effTailNames" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "effTailNames") (EVar "t")))
(DFunDef false "effTailNames" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "effTailNames") (EVar "t")))
(DTypeSig true "lookupBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EnvBinding")))))
(DFunDef false "lookupBinding" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")))
(DTypeSig true "lookupVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupVar" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "None")) (EVar "n")))))
(DTypeSig true "lookupMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "lookupMethodRow" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebMethodRow"))))
(DTypeSig true "lookupCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtor" ((PVar "env") (PVar "origin") (PVar "n")) (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")))
(DTypeSig true "lookupCtorIdent" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtorIdent" ((PVar "env") (PVar "ident") (PVar "n")) (EApp (EApp (EApp (EVar "spLookup") (EVar "ident")) (EVar "n")) (EFieldAccess (EVar "env") "teCtors")))
(DTypeSig true "extendVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendVar" ((PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ordinaryEnvBinding") (EVar "s"))))) (EVar "vars"))))
(DTypeSig true "extendMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "MethodSchemeRow") (TyCon "TcEnv")))))
(DFunDef false "extendMethodRow" ((PVar "env") (PVar "n") (PVar "row")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "methodEnvBinding") (EVar "row"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))
(DFunDef false "extendMethodRows" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendMethodRows" ((PVar "env") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "env2") (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EVar "row")) (EApp (EApp (EApp (EVar "extendVar") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")))) (DoExpr (EApp (EApp (EVar "extendMethodRows") (EVar "env2")) (EVar "rest")))))
(DTypeSig true "extendBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding"))) (TyCon "TcEnv"))))
(DFunDef false "extendBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendBindings" ((PVar "env") (PVar "bindings")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EVar "omFromPairs") (EVar "bindings")) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "lookupStandaloneValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "lookupStandaloneValue" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebStandalone"))))
(DTypeSig true "hasImportDefiner" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasImportDefiner" ((PVar "mctx") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "bindingWithStandalone" (TyFun (TyCon "EnvBinding") (TyFun (TyCon "ValueScheme") (TyCon "EnvBinding"))))
(DFunDef false "bindingWithStandalone" ((PVar "binding") (PVar "source")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EFieldAccess (EVar "binding") "ebValue")) (fa "ebMethodRow" (EFieldAccess (EVar "binding") "ebMethodRow")) (fa "ebStandalone" (EApp (EVar "Some") (EVar "source"))) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "extendTermBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendTermBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendTermBindings" ((PVar "env") (PCons (PTuple (PVar "name") (PVar "scheme")) (PVar "rest"))) (EApp (EApp (EVar "extendTermBindings") (EApp (EApp (EVar "extendBindings") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EApp (EVar "ordinaryEnvBinding") (EVar "scheme"))) (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))))))) (EVar "rest")))
(DTypeSig true "extendLocalVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendLocalVar" ((PVar "env") (PVar "n") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EVar "AParam")) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig false "extendLocalAs" (TyFun (TyCon "AlphaBinder") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalAs" ((PVar "binder") (PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))) (fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EVar "binder")) (EFieldAccess (EVar "env") "teAlphaLets"))) (fa "teIsLocal" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "True")) (EFieldAccess (EVar "env") "teIsLocal"))))))
(DTypeSig true "extendLocalLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Expr") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalLet" ((PVar "env") (PVar "n") (PVar "s") (PVar "rhs")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig true "extendLocalVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendLocalVars" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendLocalVars" ((PVar "env") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EApp (EApp (EVar "extendLocalVars") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "n")) (EVar "s"))) (EVar "rest")))
(DTypeSig true "builtBy" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))) (TyCon "TcEnv"))))
(DFunDef false "builtBy" ((PVar "env") (PTuple (PVar "n") (PVar "built"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ERecordUpdate (EVar "binding") ((fa "ebBuiltBy" (EApp (EVar "Some") (EVar "built")))))) (EFieldAccess (EVar "env") "teVars")))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "lookupBuiltBy" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))
(DFunDef false "lookupBuiltBy" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebBuiltBy"))))
(DTypeSig true "lookupLocalFlag" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lookupLocalFlag" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "env") "teIsLocal")))
(DTypeSig true "addCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))))
(DFunDef false "addCtor" ((PVar "env") (PVar "origin") (PVar "owner") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teCtors" (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")) (EVar "owner")) (EVar "s")) (EFieldAccess (EVar "env") "teCtors"))))))
(DTypeSig true "withCtors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "TcEnv"))))
(DFunDef false "withCtors" ((PVar "mctx") (PVar "cs")) (ERecordCreate "TcEnv" ((fa "teVars" (EVar "omEmpty")) (fa "teCtors" (EVar "cs")) (fa "teAlphaLets" (EListLit)) (fa "teIsLocal" (EVar "omEmpty")) (fa "teDyn" (EApp (EVar "dynFor") (EVar "mctx"))))))
(DTypeSig true "seedAlphaLets" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "seedAlphaLets" ((PVar "env") (PVar "n") (PVar "rhs")) (ERecordUpdate (EVar "env") ((fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EFieldAccess (EVar "env") "teAlphaLets"))))))
(DTypeSig true "envAlphaLets" (TyFun (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))))
(DFunDef false "envAlphaLets" ((PVar "env")) (EFieldAccess (EVar "env") "teAlphaLets"))
(DTypeSig true "originMethodName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originMethodName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value"))))
(DTypeSig true "lookupIdxById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lookupIdxById" ((PVar "iface") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "ir") (PVar "mn")) (PVar "i")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mn") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodRowCanCarry" (TyFun (TyCon "MethodSchemeRow") (TyCon "Bool")))
(DFunDef false "methodRowCanCarry" ((PVar "row")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "identOriginOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin"))) (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "row") "msrTyparams"))) (EApp (EVar "methodArgs") (EFieldAccess (EVar "row") "msrType"))))))
(DTypeSig true "envVarType" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "envVarType" ((PVar "env") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x"))) (ELam ((PVar "b")) (EMatch (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme") (arm (PCon "Forall" (PList) (PList) (PList) PWild PWild (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lookupRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "lookupRecordByName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "spLookup") (EVar "None")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "lookupHeadRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupHeadRecord" ((PVar "mctx") (PVar "name") (PVar "origin")) (EApp (EApp (EApp (EVar "spLookup") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name"))) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "declParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "declParamKinds" ((PVar "gctx") (PVar "params") (PVar "anns")) (EApp (EApp (EVar "map") (EApp (EVar "kindOfAnn") (EVar "gctx"))) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))
(DTypeSig true "padAnns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "padAnns" ((PList) PWild) (EListLit))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "rest"))))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PList)) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EListLit))))
(DTypeSig false "kindOfAnn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Kind"))))
(DFunDef false "kindOfAnn" ((PVar "gctx") (PCon "Some" (PVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")))
(DFunDef false "kindOfAnn" ((PVar "_gctx") (PCon "None")) (EVar "KType"))
(DTypeSig true "kindAnnSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindAnnSlots" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "::" (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EVar "b"))))
(DFunDef false "kindAnnSlots" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "kindAnnAtom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyCon "Kind"))))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindType")) (EVar "KType"))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindEffect")) (EVar "KRow"))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)) (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "b"))))
(DTypeSig true "kindOfParams" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Kind")))
(DFunDef false "kindOfParams" ((PList)) (EVar "KType"))
(DFunDef false "kindOfParams" ((PCons (PVar "k") (PVar "ks"))) (EApp (EApp (EVar "KArrow") (EVar "k")) (EApp (EVar "kindOfParams") (EVar "ks"))))
(DTypeSig true "kindParams" (TyFun (TyCon "Kind") (TyApp (TyCon "List") (TyCon "Kind"))))
(DFunDef false "kindParams" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "::" (EVar "d") (EApp (EVar "kindParams") (EVar "r"))))
(DFunDef false "kindParams" (PWild) (EListLit))
(DTypeSig true "kindTypeOnly" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindTypeOnly" ((PCon "KType")) (EVar "True"))
(DFunDef false "kindTypeOnly" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "&&" (EApp (EVar "kindTypeOnly") (EVar "d")) (EApp (EVar "kindTypeOnly") (EVar "r"))))
(DFunDef false "kindTypeOnly" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "False"))
(DTypeSig true "kindEq" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindEq" ((PCon "KType") (PCon "KType")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KRow") (PCon "KRow")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KAuth" (PVar "l1") (PVar "p1")) (PCon "KAuth" (PVar "l2") (PVar "p2"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "labelKey") (EVar "l1")) (EApp (EVar "labelKey") (EVar "l2"))) (EBinOp "==" (EVar "p1") (EVar "p2"))))
(DFunDef false "kindEq" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "d1")) (EVar "d2")) (EApp (EApp (EVar "kindEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindEq" (PWild PWild) (EVar "False"))
(DTypeSig true "kindClashes" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindClashes" ((PVar "got") (PVar "want")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "kindTypeOnly") (EVar "got")) (EApp (EVar "isNonEmptyL") (EApp (EVar "kindParams") (EVar "got")))) (EApp (EVar "kindTypeOnly") (EVar "want"))) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "got")) (EVar "want")))))
(DData Public "KindReads" () ((variant "KindReads" (ConNamed (field "krSlots" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))) ())
(DTypeSig true "kindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUses" ((PVar "reads") (PVar "vars") (PVar "pos") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) (PList)) () (EMatch (EVar "pos") (arm (PCon "Some" (PCon "KType")) () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EListLit (ETuple (EVar "v") (EVar "k")))) (arm (PCon "None") () (EListLit)))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EBinOp "::" (ETuple (EVar "v") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "map") (EApp (EApp (EVar "argKindOf") (EFieldAccess (EVar "reads") "krHeads")) (EVar "vars"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "varSlots") (EVar "vars")) (EVar "v"))) (EVar "args")))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EIf (EApp (EApp (EVar "anyList") (EVar "takesPosition")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krSlots") (EVar "o")) (EVar "n")))) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "hd")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args"))))))
(DTypeSig false "varSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "varSlots" ((PVar "vars") (PVar "v")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) ((GBool (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EVar "kindParams") (EVar "k"))) (arm PWild () (EListLit))))
(DTypeSig false "argKindOf" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Ty") (TyCon "Kind")))))
(DFunDef false "argKindOf" ((PVar "heads") (PVar "vars") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "heads") (EVar "o")) (EVar "n")))) (EApp (EVar "listLen") (EVar "args")))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (EVar "KType")))) (arm PWild () (EVar "KType"))))
(DTypeSig false "leftUnapplied" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyCon "Int") (TyCon "Kind"))))
(DFunDef false "leftUnapplied" ((PVar "params") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "params")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "n") (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "kindTypeOnly") (EVar "k"))) (EVar "k") (EVar "KType")))))
(DTypeSig false "takesPosition" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "takesPosition" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "takesPosition" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" (PWild) (EVar "False"))
(DTypeSig false "kindUsesIn" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "constraintKindUses") (EVar "reads")) (EVar "vars"))) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "constraintKindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "constraintKindUses" ((PVar "reads") (PVar "vars") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "kindUsesAt" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesAt" ((PVar "reads") (PVar "vars") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "as2")))) (clause ((PList) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as2")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "varKindsOf" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "varKindsOf" ((PVar "reads") (PVar "declared") (PVar "items")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "first")) (EApp (EApp (EVar "carriesKind") (EVar "first")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "it")) (EApp (EVar "varArgNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))) (EApp (EApp (EApp (EApp (EApp (EVar "varKindsFix") (EVar "reads")) (EVar "declared")) (EVar "items")) (EApp (EVar "listLen") (EVar "first"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "carriesKind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "carriesKind" ((PVar "vars") (PVar "passed")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars"))))) (EVar "passed")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "passed")) (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "takesConstructor") (EApp (EVar "snd") (EVar "e"))))) (EVar "vars")))))
(DTypeSig false "takesConstructor" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesConstructor" ((PVar "k")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "kindParams") (EVar "k"))))
(DTypeSig false "varKindsFix" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))))
(DFunDef false "varKindsFix" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameVarKinds") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "varKindsRound" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "varKindsRound" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "vars")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "flatMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "declared") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u")))))) (EVar "used"))) (EApp (EVar "joinedKinds") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u"))))) (EVar "used")))))))
(DTypeSig false "joinedKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))
(DFunDef false "joinedKinds" ((PList)) (EListLit))
(DFunDef false "joinedKinds" ((PCons (PTuple (PVar "v") (PVar "k")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "mine") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "v")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EApp (EVar "fold") (EVar "kindJoin")) (EVar "k")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "mine")))) (EApp (EVar "joinedKinds") (EVar "others"))))))
(DTypeSig false "kindJoin" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Kind"))))
(DFunDef false "kindJoin" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindJoin") (EVar "d1")) (EVar "d2"))) (EApp (EApp (EVar "kindJoin") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindJoin" ((PCon "KType") (PVar "b")) (EVar "b"))
(DFunDef false "kindJoin" ((PAs "a" (POr (PCon "KRow") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) PWild) (EVar "a"))
(DTypeSig false "sameVarKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyCon "Bool"))))
(DFunDef false "sameVarKinds" ((PCons (PTuple (PVar "a") (PVar "ka")) (PVar "as2")) (PCons (PTuple (PVar "b") (PVar "kb")) (PVar "bs"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "kindEq") (EVar "ka")) (EVar "kb"))) (EApp (EApp (EVar "sameVarKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameVarKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameVarKinds" (PWild PWild) (EVar "False"))
(DTypeSig false "varArgNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNames" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "argHeadVar")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "varArgNamesIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EVar "varArgNamesIn") (EVar "hd")) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "args"))))))
(DTypeSig false "argHeadVar" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argHeadVar" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) PWild) () (EListLit (EVar "v"))) (arm PWild () (EListLit))))
(DTypeSig false "varArgNamesIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNamesIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "varArgNames") (EVar "a")) (EApp (EVar "varArgNames") (EVar "b"))))
(DFunDef false "varArgNamesIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "ts")))
(DFunDef false "varArgNamesIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" (PWild) (EListLit))
(DTypeSig false "constraintHeadsIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EVar "constraintHeadsIn") (EVar "t"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "constraintHeadsIn")) (EVar "ts")))
(DFunDef false "constraintHeadsIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "kindHasArrow" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindHasArrow" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EApp (EVar "kindTypeOnly") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))
(DFunDef false "kindHasArrow" (PWild) (EVar "False"))
(DData Private "KindHead" () ((variant "KindHead" (ConPos (TyCon "TabKey") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Ty"))))) ())
(DTypeSig false "kindHeadsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadsOf" ((PVar "gctx") (PVar "ds")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EApp (EVar "kindPublicDataDecl") (EVar "d"))) (EVar "d")))) (EVar "ds")))
(DTypeSig false "kindHeadOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadOf" ((PVar "gctx") (PVar "pub") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EApp (EApp (EVar "flatMap") (EVar "variantFieldTys")) (EVar "vs"))))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EListLit (EVar "fty"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EListLit (EVar "rhs"))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declaredParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))))))
(DFunDef false "declaredParamKinds" ((PVar "gctx") (PVar "ps") (PVar "ks")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "kindAnnAtom") (EVar "gctx")))) (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "ks"))))
(DTypeSig true "declKindsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declKindsIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "snd"))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EVar "somes") (EApp (EApp (EApp (EVar "declKindsIn") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesPublicIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesPublicIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCon "Some" (PTuple (PCon "True") (PVar "entry"))) () (EApp (EVar "Some") (EVar "entry"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig false "declKindsSolved" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "declKindsSolved" ((PVar "gctx") (PVar "known") (PVar "ds")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))) (DoLet false false (PVar "arrows") (EIf (EApp (EApp (EVar "anyList") (EVar "kindHeadInfers")) (EVar "heads")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EListLit))) (DoLet false false (PVar "others") (EIf (EApp (EVar "kindHeadsPassHeads") (EVar "heads")) (EApp (EVar "tabNameIndex") (EVar "known")) (EVar "omEmpty"))) (DoLet false false (PVar "start") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "kindHeadStart"))) (EVar "heads"))) (DoLet false false (PVar "solved") (EApp (EApp (EApp (EApp (EApp (EVar "kindsFixpoint") (EVar "arrows")) (EVar "others")) (EVar "heads")) (EApp (EVar "listLen") (EVar "ds"))) (EVar "start"))) (DoExpr (EApp (EApp (EVar "withPublicity") (EVar "heads")) (EVar "solved")))))
(DTypeSig true "declKindsReadKnown" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "declKindsReadKnown" ((PVar "gctx") (PVar "ds")) (EApp (EVar "kindHeadsPassHeads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))))
(DTypeSig false "kindHeadsPassHeads" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyCon "Bool")))
(DFunDef false "kindHeadsPassHeads" ((PVar "heads")) (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EMatch (EVar "h") (arm (PCon "Some" (PCon "KindHead" PWild PWild PWild PWild (PVar "uses"))) () (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "uses"))) (arm (PCon "None") () (EVar "False"))))) (EVar "heads")))
(DTypeSig false "passesHead" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHead" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isHeadArg")) (EVar "args")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "passesHeadIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "passesHeadIn") (EVar "hd")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args"))))))
(DTypeSig false "isHeadArg" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isHeadArg" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "passesHeadIn" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHeadIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "passesHead") (EVar "a")) (EApp (EVar "passesHead") (EVar "b"))))
(DFunDef false "passesHeadIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "ts")))
(DFunDef false "passesHeadIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" (PWild) (EVar "False"))
(DTypeSig false "kindHeadStart" (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindHeadStart" ((PCon "KindHead" (PVar "key") PWild PWild (PVar "declared") PWild)) (ETuple (EVar "key") (EApp (EApp (EVar "map") (EApp (EVar "optionOr") (EVar "KType"))) (EVar "declared"))))
(DTypeSig false "withPublicity" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "withPublicity" ((PCons (PCon "Some" (PCon "KindHead" PWild (PVar "pub") PWild PWild PWild)) (PVar "hs")) (PCons (PCon "Some" (PVar "e")) (PVar "es"))) (EBinOp "::" (EApp (EVar "Some") (ETuple (EVar "pub") (EVar "e"))) (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" ((PCons PWild (PVar "hs")) (PCons PWild (PVar "es"))) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" (PWild PWild) (EListLit))
(DTypeSig false "kindsFixpoint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "kindsFixpoint" ((PVar "arrows") (PVar "others") (PVar "heads") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tabNameIndex") (EBinOp "++" (EApp (EVar "somes") (EVar "cur")) (EVar "arrows")))) (DoLet false false (PVar "reads") (ERecordCreate "KindReads" ((fa "krSlots" (EApp (EVar "headKindsIn") (EVar "table"))) (fa "krHeads" (ELam ((PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "table")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "headKindsIn") (EVar "others")) (EVar "o")) (EVar "n")))))) (fa "krIfaces" (ELam (PWild PWild) (EVar "None")))))) (DoLet false false (PVar "next") (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "kindHeadRound") (EVar "reads")))) (EVar "heads"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameKindRows") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "kindHeadInfers" (TyFun (TyApp (TyCon "Option") (TyCon "KindHead")) (TyCon "Bool")))
(DFunDef false "kindHeadInfers" ((PCon "None")) (EVar "False"))
(DFunDef false "kindHeadInfers" ((PCon "Some" (PCon "KindHead" PWild PWild PWild (PVar "declared") PWild))) (EApp (EApp (EVar "anyList") (EVar "isNone")) (EVar "declared")))
(DTypeSig false "kindHeadRound" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "kindHeadRound" ((PVar "reads") (PCon "KindHead" (PVar "key") PWild (PVar "ps") (PVar "declared") (PVar "uses"))) (EIf (EApp (EApp (EVar "anyList") (EVar "isNone")) (EVar "declared")) (ETuple (EVar "key") (EApp (EApp (EApp (EVar "paramKindsFrom") (EApp (EApp (EApp (EApp (EVar "kindEvidence") (EVar "reads")) (EVar "ps")) (EVar "declared")) (EVar "uses"))) (EVar "ps")) (EVar "declared"))) (ETuple (EVar "key") (EApp (EApp (EApp (EVar "paramKindsFrom") (EListLit)) (EVar "ps")) (EVar "declared")))))
(DTypeSig false "kindEvidence" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindEvidence" ((PVar "reads") (PVar "ps") (PVar "declared") (PVar "uses")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "kindHasArrow") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "declared"))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EVar "uses")))))
(DTypeSig false "declaredPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "declaredPairs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds"))))
(DFunDef false "declaredPairs" ((PCons PWild (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds")))
(DFunDef false "declaredPairs" (PWild PWild) (EListLit))
(DTypeSig true "headKindsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "headKindsIn" ((PVar "index") (PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "index")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EVar "builtinParamKinds") (EVar "o")) (EVar "n")))))
(DTypeSig true "builtinParamKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "builtinParamKinds" ((PCon "OriginBuiltin") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")))) (EApp (EVar "Some") (EListLit (EVar "KType"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "KType"))) (ERangeList (ELit (LInt 1)) (EVar "k") true)))) (arm (PCon "None") () (EApp (EVar "Some") (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "builtinParamKinds" (PWild PWild) (EVar "None"))
(DTypeSig true "tabNameIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))))))
(DFunDef false "tabNameIndex" ((PVar "rows")) (EApp (EApp (EVar "tabNameIndexOnto") (EVar "rows")) (EVar "omEmpty")))
(DTypeSig true "tabNameIndexOnto" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))))))
(DFunDef false "tabNameIndexOnto" ((PVar "rows") (PVar "index0")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PVar "row")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "row")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "index"))))) (EVar "index")))))) (EVar "index0")) (EApp (EVar "reverseL") (EVar "rows"))))
(DTypeSig true "tabNameLookup" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))) (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "tabNameLookup" ((PVar "index") (PVar "key")) (EApp (EApp (EVar "lookupTab") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "key"))) (EVar "index")))))
(DTypeSig true "aliasTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyCon "AliasTable")))
(DFunDef false "aliasTable" ((PVar "rows")) (ERecordCreate "AliasTable" ((fa "atRows" (EVar "rows")) (fa "atByName" (EApp (EVar "tabNameIndex") (EVar "rows"))) (fa "atRowLed" (EApp (EApp (EVar "anyList") (EVar "rowLedAlias")) (EVar "rows"))))))
(DTypeSig false "rowLedAlias" (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyCon "Bool")))
(DFunDef false "rowLedAlias" ((PTuple PWild (PTuple PWild (PCon "TyEffect" PWild PWild PWild)))) (EVar "True"))
(DFunDef false "rowLedAlias" (PWild) (EVar "False"))
(DTypeSig true "aliasTableWith" (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyFun (TyCon "AliasTable") (TyCon "AliasTable"))))
(DFunDef false "aliasTableWith" ((PVar "row") (PVar "table")) (ERecordCreate "AliasTable" ((fa "atRows" (EBinOp "::" (EVar "row") (EFieldAccess (EVar "table") "atRows"))) (fa "atByName" (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "row"))) (EFieldAccess (EVar "table") "atByName"))) (fa "atRowLed" (EBinOp "||" (EApp (EVar "rowLedAlias") (EVar "row")) (EFieldAccess (EVar "table") "atRowLed"))))))
(DTypeSig true "aliasRow" (TyFun (TyCon "AliasTable") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "aliasRow" ((PVar "table") (PVar "key")) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EVar "table") "atByName")) (EVar "key")))
(DTypeSig true "appliedKinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "appliedKinds" ((PVar "index") (PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "index")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EVar "kinds"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramKindsFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons PWild (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "ev"))) (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" (PWild PWild PWild) (EListLit))
(DTypeSig false "sameKindRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "Bool"))))
(DFunDef false "sameKindRows" ((PCons (PCon "Some" (PTuple PWild (PVar "a"))) (PVar "as2")) (PCons (PCon "Some" (PTuple PWild (PVar "b"))) (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindsEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameKindRows" ((PCons (PCon "None") (PVar "as2")) (PCons (PCon "None") (PVar "bs"))) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs")))
(DFunDef false "sameKindRows" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameKindRows" (PWild PWild) (EVar "False"))
(DTypeSig true "kindsEq" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "kindsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "kindsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "kindsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "kindsEq" (PWild PWild) (EVar "False"))
(DTypeSig true "anyKRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "anyKRow" ((PList)) (EVar "False"))
(DFunDef false "anyKRow" ((PCons (PCon "KRow") PWild)) (EVar "True"))
(DFunDef false "anyKRow" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyKRow") (EVar "rest")))
(DTypeSig true "kindIsIndex" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsIndex" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "kindIsIndex" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig true "declGradedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScope" ((PVar "gctx") (PVar "ps0") (PVar "anns0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps")) (PList)) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "p") (EVar "ps"))) (EListLit (EVar "None")))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EApp (EApp (EApp (EVar "declGradedScopeAdd") (EVar "p")) (EApp (EApp (EVar "declaredSlotKinds") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns")))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "anns0"))))
(DTypeSig false "declaredSlotKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "declaredSlotKinds" ((PVar "gctx") (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b")))) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "declaredSlotKinds" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "ifaceParamKindsDecl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "gctx") PWild (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b"))) PWild PWild PWild) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "_gctx") (PVar "reads") PWild (PVar "p") (PVar "supers") (PVar "methods")) (EBlock (DoLet false false (PVar "uses") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "superParamKinds") (EFieldAccess (EVar "reads") "krIfaces")) (EVar "p"))) (EVar "supers")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "methodParamKind") (EVar "reads")) (EVar "p"))) (EVar "methods")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "kindHasArrow")) (EVar "uses")) (arm (PCons (PVar "k") (PVar "ks")) () (EApp (EVar "kindParams") (EApp (EApp (EApp (EVar "fold") (EVar "kindJoin")) (EVar "k")) (EVar "ks")))) (arm (PList) () (EListLit))))))
(DTypeSig false "methodParamKind" (TyFun (TyCon "KindReads") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "methodParamKind" ((PVar "reads") (PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty"))))) (arm (PCon "Some" (PVar "k")) () (EListLit (EVar "k"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superParamKinds" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "superParamKinds" ((PVar "ifaces") (PVar "p") (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps")) (rf "superOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "ifaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "pk")) (EBinOp "==" (EApp (EVar "fst") (EVar "pk")) (EVar "p")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "declGradedScopeAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScopeAdd" ((PVar "p") (PVar "kinds") (PVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "kinds")) (EBinOp "::" (ETuple (EVar "p") (EVar "kinds")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceParamKindsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceParamKindsOf" ((PVar "p") (PVar "methods")) (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "ifaceMethodVarApps") (EVar "p"))) (EVar "methods")) (arm (PList) () (EListLit)) (arm (PAs "apps" (PCons (PTuple (PVar "args0") PWild) PWild)) () (EApp (EApp (EApp (EVar "ifaceSlotKinds") (EApp (EVar "listLen") (EVar "args0"))) (ELit (LInt 0))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "listLen") (EVar "args0"))))) (EVar "apps"))))))
(DTypeSig false "ifaceMethodVarApps" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodVarApps" ((PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EBlock (DoLet false false (PVar "tails") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EVar "mty")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "args")) (ETuple (EVar "args") (EVar "tails")))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "mty"))))))
(DTypeSig false "ifaceSlotKinds" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "ifaceSlotKinds" ((PVar "arity") (PVar "i0") (PVar "apps")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EIf (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "apps")) (EVar "KRow") (EVar "KType")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "anySlotIsRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "anySlotIsRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anySlotIsRow" ((PVar "i") (PCons (PTuple (PVar "args") (PVar "tails")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthTy") (EVar "i")) (EVar "args")) (arm (PCon "Some" (PCon "TyVar" (PVar "n"))) () (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tails")) (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))))
(DTypeSig false "varHeadApps" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "sp") (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "varHeadHere") (EVar "p")) (EApp (EVar "fst") (EVar "sp"))) (EApp (EVar "snd") (EVar "sp"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EApp (EVar "snd") (EVar "sp")))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "b"))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EVar "ts")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "varHeadHere" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "varHeadHere" ((PVar "p") (PCon "TyVar" (PVar "h")) (PVar "args")) (EIf (EBinOp "==" (EVar "h") (EVar "p")) (EListLit (EVar "args")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "varHeadHere" (PWild PWild PWild) (EListLit))
(DTypeSig true "funClausePair" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClausePair" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "foldFunClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "b")))))
(DFunDef false "foldFunClauses" ((PVar "step") (PVar "end") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "end")) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EApp (EApp (EApp (EVar "foldRight") (EApp (EVar "letClauses") (EVar "step"))) (EApp (EVar "go") (EVar "rest"))) (EVar "binds"))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "letClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyCon "LetBind") (TyFun (TyVar "b") (TyVar "b")))))
(DFunDef false "letClauses" ((PVar "step") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "end")) (ELetGroup ((lgb "clause" (clause ((PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest")) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "foldRight") (EVar "clause")) (EVar "end")) (EVar "clauses"))))
(DTypeSig true "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "funDefs" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "methodArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgs" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgs") (EVar "b"))))
(DFunDef false "methodArgs" (PWild) (EListLit))
(DTypeSig true "anyArgMentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))
(DFunDef false "anyArgMentions" (PWild (PList)) (EVar "False"))
(DFunDef false "anyArgMentions" ((PVar "typarams") (PCons (PVar "ty") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "argMentions") (EVar "typarams")) (EVar "ty")) (EApp (EApp (EVar "anyArgMentions") (EVar "typarams")) (EVar "rest"))))
(DTypeSig false "constraintSlotDispatchVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintSlotDispatchVar" ((PVar "typarams") (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "removeAllS") (EVar "typarams")) (EVar "vars")) (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EMatch (EVar "vars") (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EListLit))))))))
(DTypeSig false "headTabIs" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "headTabIs" ((PCon "Some" (PVar "hk")) (PVar "goal")) (EBinOp "==" (EApp (EVar "dispHeadTab") (EVar "hk")) (EVar "goal")))
(DFunDef false "headTabIs" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "headTabEq" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "headTabEq" ((PVar "hd") (PCon "Some" (PVar "goal"))) (EApp (EApp (EVar "headTabIs") (EVar "hd")) (EVar "goal")))
(DFunDef false "headTabEq" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "headTabEq" ((PCon "Some" PWild) (PCon "None")) (EVar "False"))
(DTypeSig false "headTabOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headTabOf" ((PCon "None")) (EVar "None"))
(DFunDef false "headTabOf" ((PCon "Some" (PVar "hk"))) (EApp (EVar "Some") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig true "ieImplExistsForHeadOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "HeadKey") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieImplExistsForHeadOf" ((PVar "mctx") (PVar "env") (PVar "name") (PVar "hk") (PVar "admitted")) (EApp (EApp (EApp (EApp (EApp (EVar "ieImplExistsForHeadGo") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ieHeadRows") (EApp (EVar "Some") (EVar "hk"))) (EVar "env"))) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name"))) (EApp (EVar "dispHeadTab") (EVar "hk"))) (EVar "admitted")))
(DTypeSig false "ieImplExistsForHeadGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieImplExistsForHeadGo" ((PVar "gctx") (PVar "xs0") (PVar "name") (PVar "goal") (PVar "admitted")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild)) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "headTabIs") (EApp (EVar "univReceiverTag") (EVar "tys"))) (EVar "goal")) (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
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
(DTypeSig false "requiredMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredMethodNames" ((PList)) (EListLit))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "None") PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "requiredMethodNames") (EVar "rest"))))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" PWild) PWild) (PVar "rest"))) (EApp (EVar "requiredMethodNames") (EVar "rest")))
(DTypeSig true "recordCandInfo" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "RecordInfo")))
(DFunDef false "recordCandInfo" ((PTuple PWild PWild (PVar "ri"))) (EVar "ri"))
(DTypeSig true "ceRowIfaceName" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowIfaceName" ((PVar "r")) (EMatch (EApp (EVar "ceRowIface") (EVar "r")) (arm (PRec "IfaceRef" ((rf "irName" (PVar "n"))) true) () (EVar "n"))))
(DTypeSig true "ceRowDoneKey" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowDoneKey" ((PVar "r")) (EApp (EVar "regKeyRender") (EApp (EVar "ceRowKey") (EVar "r"))))
(DTypeSig true "implMethodNameTc" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameTc" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "keyEntryIdx" (TyFun (TyCon "KeyEntry") (TyCon "Int")))
(DFunDef false "keyEntryIdx" ((PCon "KeyEntry" PWild PWild PWild PWild PWild PWild PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "RegKey")))
(DFunDef false "headBucketKey" ((PCon "None")) (EVar "headlessBucketKey"))
(DFunDef false "headBucketKey" ((PCon "Some" (PVar "hk"))) (EApp (EVar "regKeyOfTab") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig false "headlessBucketKey" (TyCon "RegKey"))
(DFunDef false "headlessBucketKey" () (EApp (EVar "regKeyNTab") (EListLit)))
(DTypeSig false "implKeyTc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "implKeyTc" ((PVar "iface") (PVar "tys")) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "OriginUnresolved")) (EVar "iface")) (EVar "tys")) (EVar "None")))
(DTypeSig false "mergeByDeclIdx" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "mergeByDeclIdx" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeByDeclIdx" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeByDeclIdx" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "keyEntryIdx") (EVar "x")) (EApp (EVar "keyEntryIdx") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeByDeclIdx") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeByDeclIdx") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keyEntryOfRow" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "KeyEntry"))))
(DFunDef false "keyEntryOfRow" ((PCon "ImplRow" PWild (PVar "inst") (PVar "ir") (PVar "tys") (PVar "reqs") (PVar "ms") PWild)) (EMatch (EVar "tys") (arm (PCons (PVar "headTy") PWild) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "KeyEntry") (EVar "ms")) (EApp (EVar "headTyconTy") (EVar "headTy"))) (EVar "headTy")) (EApp (EApp (EVar "implKeyTc") (EFieldAccess (EVar "ir") "irName")) (EVar "tys"))) (EFieldAccess (EVar "ir") "irName")) (EVar "tys")) (EVar "reqs")) (EApp (EVar "instRefSeq") (EVar "inst"))))) (arm (PList) () (EListLit))))
(DTypeSig false "ieRowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ieRowHeadMatches" ((PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "goals")) (EApp (EApp (EApp (EVar "entryHeadMatches") (EVar "headTy")) (EVar "tys")) (EVar "goals")))
(DFunDef false "ieRowHeadMatches" ((PList) PWild) (EVar "False"))
(DTypeSig true "ieRowIfaceMatches" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ieRowIfaceMatches" ((PVar "ir") (PVar "iface")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")))
(DTypeSig true "ieEntriesForGoals" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "ieEntriesForGoals" ((PVar "xs0") (PVar "goals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (PVar "rest"))) (EIf (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals")) (EBinOp "++" (EApp (EVar "keyEntryOfRow") (EVar "r")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ieEntriesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry"))))))))
(DFunDef false "ieEntriesForMethod" ((PVar "gctx") (PVar "xs0") (PVar "name") (PVar "admitted") (PVar "goals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild)) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted")) (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))) (EBinOp "++" (EApp (EVar "keyEntryOfRow") (EVar "r")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ieRowAnswersMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieRowAnswersMethod" ((PVar "_gctx") PWild (PVar "ms") (PVar "name") (PCon "None")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")))
(DFunDef false "ieRowAnswersMethod" ((PVar "gctx") (PVar "r") (PVar "ms") (PVar "name") (PCon "Some" PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")) (EApp (EApp (EApp (EVar "ieRowInheritsDefault") (EVar "gctx")) (EVar "r")) (EVar "name"))))
(DTypeSig false "ieRowInheritsDefault" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ieRowInheritsDefault" ((PVar "gctx") (PVar "r") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "iface") PWild PWild) (EApp (EVar "ieRowTriple") (EVar "r"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "r"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "ceRow")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowMethodNames") (EVar "ceRow"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowRequired") (EVar "ceRow"))))))))))
(DTypeSig true "ieCandidatesForIface" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))))
(DFunDef false "ieCandidatesForIface" ((PVar "env") (PVar "hd") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EVar "ieEntriesForGoals") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (EVar "goals")))))
(DTypeSig false "candidatesUnder" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "KeyEntry"))) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "candidatesUnder" ((PCon "None") (PVar "entriesUnder")) (EApp (EVar "entriesUnder") (EVar "None")))
(DFunDef false "candidatesUnder" ((PVar "hd") (PVar "entriesUnder")) (EApp (EApp (EVar "mergeByDeclIdx") (EApp (EVar "entriesUnder") (EVar "hd"))) (EApp (EVar "entriesUnder") (EVar "None"))))
(DTypeSig true "ieCandidatesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))))))
(DFunDef false "ieCandidatesForMethod" ((PVar "gctx") (PVar "env") (PVar "hd") (PVar "name") (PVar "admitted") (PVar "goals")) (EBlock (DoLet false true (PVar "rowsAt") (ELam ((PVar "h")) (EMatch (EVar "admitted") (arm (PCon "Some" (PList (PVar "iface"))) () (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (arm PWild () (EApp (EApp (EVar "ieHeadRows") (EVar "h")) (EVar "env")))))) (DoExpr (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EApp (EVar "ieEntriesForMethod") (EVar "gctx")) (EApp (EVar "rowsAt") (EVar "h"))) (EVar "name")) (EVar "admitted")) (EVar "goals")))))))
(DTypeSig true "ieRowOfEntry" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))
(DFunDef false "ieRowOfEntry" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "ieRowOfEntry" ((PVar "env") (PCon "Some" (PCon "KeyEntry" PWild (PVar "hd") PWild PWild PWild PWild PWild (PVar "idx")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ieRowWithSeq") (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))) (EVar "idx"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "ieInScope") (EFieldAccess (EVar "env") "ieScope")) (EApp (EVar "ieRowOrd") (EVar "row"))) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "ieRowWithSeq" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ImplRow")))))
(DFunDef false "ieRowWithSeq" ((PList) PWild) (EVar "None"))
(DFunDef false "ieRowWithSeq" ((PCons (PAs "r" (PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (PVar "rest")) (PVar "s")) (EIf (EBinOp "==" (EApp (EVar "instRefSeq") (EVar "inst")) (EVar "s")) (EApp (EVar "Some") (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ieRowWithSeq") (EVar "rest")) (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ieRowHeadTriple" (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require"))))))
(DFunDef false "ieRowHeadTriple" ((PCon "None")) (EVar "None"))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" (PCon "ImplRow" PWild PWild PWild (PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "reqs") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "headTy") (EVar "tys") (EVar "reqs"))))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" PWild)) (EVar "None"))
(DTypeSig false "oblIfaceKeys" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "oblIfaceKeys" ((PVar "ir")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irName"))) (DoExpr (EMatch (EApp (EVar "oblIfaceKey") (EVar "ir")) (arm (PCon "TkBare" PWild PWild) () (EListLit (EVar "bare"))) (arm (PVar "ident") () (EListLit (EVar "ident") (EVar "bare")))))))
(DTypeSig true "oblIfaceKey" (TyFun (TyCon "IfaceRef") (TyCon "TabKey")))
(DFunDef false "oblIfaceKey" ((PVar "ir")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "dispHeadTab" (TyFun (TyCon "HeadKey") (TyCon "TabKey")))
(DFunDef false "dispHeadTab" ((PVar "hk")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EApp (EVar "headKeyTag") (EVar "hk"))))
(DTypeSig false "univReceiverTag" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "univReceiverTag" ((PCons (PVar "headTy") PWild)) (EApp (EVar "headTyconTy") (EVar "headTy")))
(DFunDef false "univReceiverTag" ((PList)) (EVar "None"))
(DTypeSig true "ieRowOfIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowOfIface" ((PVar "iface") (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "ir")) (EVar "iface")))
(DTypeSig true "ieRowTys" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "ieRowTys" ((PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (EVar "tys"))
(DTypeSig true "methodLevelConstraintVarNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "constraintSlotDispatchVar") (EVar "typarams"))) (EVar "cs")) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t"))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t")))
(DFunDef false "methodLevelConstraintVarNames" (PWild PWild) (EListLit))
(DTypeSig true "removeAllS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeAllS" ((PVar "drop") (PVar "xs")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "drop"))))) (EVar "xs")))
(DTypeSig true "ceMethodTyAt" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "ceMethodTyAt" ((PVar "iface") (PVar "mname") (PVar "cur") (PVar "ce")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce"))) (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "ceMethodTyIn") (EApp (EVar "ceRowTyparams") (EVar "row"))) (EVar "mname")) (EApp (EVar "ceRowMethods") (EVar "row"))))))))
(DTypeSig false "ceMethodTyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "ceMethodTyIn" ((PVar "typarams") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "name") (PVar "mty") (PVar "scope")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "mname")) (EApp (EVar "Some") (ETuple (EVar "typarams") (EVar "mty") (EVar "scope"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "sameIfaceDecl" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sameIfaceDecl" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "oblIfaceKey") (EVar "a"))) (EApp (EVar "oblIfaceKey") (EVar "b"))))
(DTypeSig true "legacyMethodSchemes" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "legacyMethodSchemes" ((PList)) (EListLit))
(DFunDef false "legacyMethodSchemes" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "::" (ETuple (EFieldAccess (EVar "row") "msrName") (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "legacyMethodSchemes") (EVar "rest"))))
(DTypeSig true "methodSlotKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodSlotKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyRender") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "method"))))
(DTypeSig true "envFor" (TyFun (TyCon "ModuleCtx") (TyCon "TcEnv")))
(DFunDef false "envFor" ((PVar "mctx")) (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EVar "builtinCtors")))
(DTypeSig true "namesToSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "namesToSet" ((PVar "names") (PVar "m")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "m")))
(DTypeSig true "ieHeadCandidateExists" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "HeadKey") (TyCon "Bool")))))
(DFunDef false "ieHeadCandidateExists" ((PVar "env") (PVar "iface") (PVar "hk")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))))
(DTypeSig true "ifaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PList)) (EListLit))
(DFunDef false "ifaceMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "ifaceMethodNames") (EVar "rest"))))
(DTypeSig true "publicDataDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "publicDataDecl" ((PVar "d")) (EBinOp "||" (EBinOp "||" (EApp (EVar "declExportsCtors") (EVar "d")) (EApp (EApp (EVar "declExportsIn") (EVar "nsInterfaces")) (EVar "d"))) (EApp (EVar "aliasOrImplPub") (EVar "d"))))
(DTypeSig false "aliasOrImplPub" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "aliasOrImplPub" ((PRec "DImpl" ((rf "pub" (PCon "True"))) true)) (EVar "True"))
(DFunDef false "aliasOrImplPub" ((PAs "d" (PRec "DTypeAlias" () true))) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")))
(DFunDef false "aliasOrImplPub" (PWild) (EVar "False"))
(DTypeSig true "publicDataDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "publicDataDecls" ((PVar "decls")) (EApp (EApp (EVar "filterList") (EVar "publicDataDecl")) (EVar "decls")))
(DTypeSig true "kindPublicDataDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "kindPublicDataDecl" ((PVar "d")) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")))
(DTypeSig true "ordinaryEnvBinding" (TyFun (TyCon "Scheme") (TyCon "EnvBinding")))
(DFunDef false "ordinaryEnvBinding" ((PVar "scheme")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig false "ordinaryValueScheme" (TyFun (TyCon "Scheme") (TyCon "ValueScheme")))
(DFunDef false "ordinaryValueScheme" ((PVar "scheme")) (ERecordCreate "ValueScheme" ((fa "vsScheme" (EVar "scheme")) (fa "vsDeclared" (EVar "None")))))
(DTypeSig true "methodEnvBinding" (TyFun (TyCon "MethodSchemeRow") (TyCon "EnvBinding")))
(DFunDef false "methodEnvBinding" ((PVar "row")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EFieldAccess (EVar "row") "msrScheme"))) (fa "ebMethodRow" (EApp (EVar "Some") (EVar "row"))) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "lookupMethodRowById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "lookupMethodRowById" ((PVar "iface") (PVar "n") (PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "n"))) (EVar "rows"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "methodRowKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "RegKey"))))
(DFunDef false "methodRowKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EVar "TkBare") (EVar "NsMethod")) (EVar "method")))))
(DTypeSig true "methodRowsByIdentity" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")))))
(DFunDef false "methodRowsByIdentity" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "methodRowsByIdentity" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EVar "methodRowCanCarry") (EVar "row"))) (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodRowKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EVar "regLookupK") (EVar "key")) (EVar "acc")) (arm (PCon "Some" PWild) () (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "regInsertK") (EVar "key")) (EVar "row")) (EVar "acc"))))) (DoExpr (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc2"))))))
(DTypeSig true "importedBindings" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importedBindings" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "memberBinding")) (EVar "ms"))))
(DFunDef false "importedBindings" ((PCon "UseWild" PWild)) (EVar "None"))
(DFunDef false "importedBindings" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "Some") (EListLit (EApp (EVar "selfBinding") (EApp (EVar "lastComponent") (EVar "ns"))))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "importedBindings" ((PCon "UseAlias" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DTypeSig false "memberBinding" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBinding" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig false "declMethodIdentsUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "declMethodIdentsUnder" ((PVar "view") (PVar "decls")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declMethodIdentsOf") (EVar "view"))) (EVar "decls")))
(DTypeSig false "declMethodIdentsOf" (TyFun (TyCon "ExportView") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "declMethodIdentsOf" ((PVar "view") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declMethodIdentsOf") (EVar "view")) (EVar "d")))
(DFunDef false "declMethodIdentsOf" ((PVar "view") (PRec "DInterface" ((rf "pub" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EBlock (DoLet false false (PVar "shown") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EVar "pub")) (arm (PCon "FullView") () (EVar "True")))) (DoExpr (EIf (EVar "shown") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "ifaceMethodIdentPair") (EVar "ifaceOrigin")) (EVar "m")))) (EVar "methods")) (EListLit)))))
(DFunDef false "declMethodIdentsOf" (PWild PWild) (EListLit))
(DTypeSig false "ifaceMethodIdentPair" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "ifaceMethodIdentPair" ((PVar "origin") (PCon "IfaceMethod" (PVar "mname") PWild PWild PWild)) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EVar "origin")) (EVar "mname")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "i")) () (EListLit (ETuple (EVar "mname") (EVar "i"))))))
(DTypeSig false "reexportedMethodIdentsOf" (TyFun (TyCon "MethodEnv") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "reexportedMethodIdentsOf" ((PVar "env") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "env") "meExports")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "reexportRenamed") (EVar "b")) (EVar "src")))) (EVar "bs")) (EApp (EApp (EApp (EVar "ifaceNamedMethodIdents") (EVar "env")) (EVar "path")) (EVar "src"))))))))))
(DTypeSig true "importerMethodRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "importerMethodRows" ((PVar "gctx") (PVar "importer") (PVar "mid")) (EBlock (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (EVar "mid")) (arm (PCon "ExportedView") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports")))) (arm (PCon "FullView") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meSubjectExports")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports"))))))))))
(DTypeSig true "importerIfaceIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "importerIfaceIndex" ((PVar "gctx") (PVar "importer")) (EBlock (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoLet false true (PVar "full") (ELam ((PVar "subject")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "menv") "meSubjectIfaceExports")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "row")) (EFieldAccess (EVar "menv") "meIfaceExports"))) (arm (PCon "None") () (EFieldAccess (EVar "menv") "meIfaceExports"))))) (DoExpr (EMatch (EApp (EApp (EVar "subjectOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (arm (PCon "None") () (EFieldAccess (EVar "menv") "meIfaceExports")) (arm (PCon "Some" (PVar "subject")) () (EApp (EVar "full") (EVar "subject")))))))
(DTypeSig false "reexportRenamed" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "reexportRenamed" ((PTuple (PVar "origin") (PVar "local")) (PVar "src")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "origin")))) (EVar "src"))))
(DTypeSig false "ifaceNamedMethodNames" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceNamedMethodNames" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DFunDef false "ifaceNamedMethodNames" ((PVar "path") (PVar "ifaces")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "named"))))) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "ifaces"))))))))))
(DTypeSig false "ifaceNamedMethodIdents" (TyFun (TyCon "MethodEnv") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "ifaceNamedMethodIdents" ((PVar "env") (PVar "path") (PVar "methods")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "bs")) () (EMatch (EApp (EApp (EVar "carriedIfaceKeys") (EFieldAccess (EVar "env") "meIfaceKeys")) (EVar "path")) (arm (PList) () (EListLit)) (arm (PVar "keyed") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "keyed"))) (DoLet false true (PVar "declares") (ELam ((PVar "i")) (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "i")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "r") "mrIface")))) (EVar "keys")))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") (PVar "i"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "named"))) (EApp (EApp (EVar "anyList") (EApp (EVar "declares") (EVar "i"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "meByName"))))))) (EVar "methods")))))))))
(DTypeSig true "ifaceNamedMethodRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "ifaceNamedMethodRows" ((PVar "gctx") (PVar "coreV") (PVar "depEnv") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "declaredRow") (EVar "coreV")) (EVar "depEnv"))) (EApp (EApp (EApp (EVar "ifaceNamedMethodIdents") (EVar "menv")) (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports"))))))))
(DTypeSig false "declaredRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (TyFun (TyTuple (TyCon "String") (TyCon "Ident")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "declaredRow" ((PVar "coreV") (PVar "depEnv") (PTuple (PVar "local") (PCon "Ident" PWild (PVar "origin") (PVar "name")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "None")) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "preludeModuleId")) (EApp (EVar "Some") (EVar "coreV")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "depEnv"))))) (EVar "origin"))) (DoExpr (EMatch (EVar "table") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "rows")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "row")) () (EListLit (ETuple (EVar "local") (EVar "row"))))))))))
(DTypeSig true "reexportedMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reexportedMethodNames" ((PVar "acc") (PVar "ifaces") (PVar "ds")) (EApp (EApp (EApp (EVar "carriedMethodNames") (EVar "acc")) (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "ExportedView")) (EVar "ds"))))
(DTypeSig true "carriedMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "carriedMethodNames" ((PVar "acc") (PVar "ifaces")) (EApp (EApp (EApp (EVar "carriedRows") (EVar "identity")) (EVar "namesWritten")) (EApp (EApp (EVar "reexportedMethodsOf") (EVar "acc")) (EVar "ifaces"))))
(DTypeSig false "reexportedMethodsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reexportedMethodsOf" ((PVar "acc") (PVar "ifaces") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "acc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "srcMethods")) () (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "srcMethods")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "srcMethods")))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs")) (EApp (EApp (EVar "ifaceNamedMethodNames") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "ifaces")))))))))))))
(DTypeSig true "ifaceMethodRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodRows" ((PVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "ifaceMethodRowOf")) (EVar "decls")))
(DTypeSig true "allIfaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allIfaceMethodNames" ((PList)) (EListLit))
(DFunDef false "allIfaceMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "allIfaceMethodNames") (EListLit (EVar "d"))) (EApp (EVar "allIfaceMethodNames") (EVar "rest"))))
(DFunDef false "allIfaceMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EVar "ifaceMethodNames") (EVar "methods")) (EApp (EVar "allIfaceMethodNames") (EVar "rest"))))
(DFunDef false "allIfaceMethodNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "allIfaceMethodNames") (EVar "rest")))
(DTypeSig false "ifaceMethodRowOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodRowOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodRowOf") (EVar "d")))
(DFunDef false "ifaceMethodRowOf" ((PRec "DInterface" ((rf "name" None) (rf "methods" None)) true)) (EListLit (ETuple (EVar "name") (EApp (EVar "ifaceMethodNames") (EVar "methods")))))
(DFunDef false "ifaceMethodRowOf" (PWild) (EListLit))
(DTypeSig true "addIfaceRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "addIfaceRows" ((PVar "mid") (PVar "decls") (PVar "ifaces")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "++" (EApp (EVar "ifaceMethodRows") (EVar "decls")) (EApp (EApp (EVar "reexportedIfaceMethods") (EVar "ifaces")) (EVar "decls")))) (EVar "ifaces")))
(DTypeSig false "reexportedIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reexportedIfaceMethods" ((PVar "acc") (PVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "acc")) (EApp (EVar "pubUsePaths") (EVar "decls"))))
(DTypeSig false "carriedIfaceRows" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "carriedIfaceRows" ((PVar "acc") (PVar "paths")) (EBlock (DoLet false false (PVar "rowsOf") (EApp (EVar "reexportedIfaceMethodsOf") (EVar "acc"))) (DoLet false true (PVar "settles") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesWritten") (EVar "path"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "written")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "rowsOf") (EVar "path")))))))) (DoLet false false (PVar "settled") (EApp (EApp (EVar "settledNames") (EVar "settles")) (EVar "paths"))) (DoLet false true (PVar "carriedBy") (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "isWildPath") (EVar "path")) (EBinOp ">" (EApp (EVar "omSize") (EVar "settled")) (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "settled")) (ETuple (ELit (LString "")) (EApp (EVar "snd") (EVar "r"))) (EVar "r")))) (EApp (EVar "rowsOf") (EVar "path"))) (EApp (EVar "rowsOf") (EVar "path"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "carriedBy")) (EVar "paths")))))
(DTypeSig false "reexportedIfaceMethodsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reexportedIfaceMethodsOf" ((PVar "acc") (PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "acc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "src")))))
(DTypeSig true "selectIfaceRows" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "selectIfaceRows" ((PCon "UseAlias" PWild PWild) (PVar "src")) (EVar "src"))
(DFunDef false "selectIfaceRows" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EVar "narrowRowToNamed") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))) (EVar "r")))) (EVar "src")))))
(DTypeSig false "narrowRowToNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "narrowRowToNamed" ((PVar "named") (PVar "r")) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "r"))) (EVar "named")) (EListLit (EVar "r")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "named")))) (EApp (EVar "snd") (EVar "r"))) (arm (PList) () (EListLit)) (arm (PVar "ms") () (EListLit (ETuple (EApp (EVar "fst") (EVar "r")) (EVar "ms"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "variantNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool"))))
(DFunDef false "variantNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "variantNamed" ((PVar "n") (PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "cn") (EVar "n")) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "rest"))))
(DTypeSig true "graphPubDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "graphPubDefiners" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "definersIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deDefiners")) (EVar "mid")))
(DTypeSig true "definersIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "definersIn" ((PVar "tbl") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "emptyMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "emptyMethodModulePredicateSlots" (PWild (PList)) (EListLit))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EListLit (EVar "d"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "emptyMethodModulePredicateSlot") (EVar "mid")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EVar "methods")) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest")))
(DTypeSig false "emptyMethodModulePredicateSlot" (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "emptyMethodModulePredicateSlot" ((PVar "mid") (PVar "iface") (PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "methodLevelConstraints") (EVar "ty"))) (EListLit (ETuple (ETuple (EVar "mid") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "name"))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declTopFnNames" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") PWild PWild (PVar "rest")) (EBinOp "::" (EVar "n") (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "useModuleId" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleId" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "useModuleId" (PWild) (EListLit))
(DTypeSig false "lastComponent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastComponent" ((PVar "ns")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))
(DTypeSig true "importLocFor" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "importLocFor" ((PVar "reach") (PVar "prog") (PVar "owner")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EApp (EVar "importLocOf") (EVar "owner"))) (EVar "prog"))) (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "importLocReaching") (EVar "reach")) (EVar "owner"))) (EVar "prog"))))
(DTypeSig false "importLocOf" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "importLocOf" ((PVar "owner") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "owner")) (EApp (EVar "Some") (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importLocOf" (PWild PWild) (EVar "None"))
(DTypeSig false "importLocReaching" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "importLocReaching" ((PVar "reach") (PVar "owner") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "reach")))) (EApp (EVar "Some") (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importLocReaching" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "builtinClassName" (TyFun (TyCon "BuiltinClass") (TyCon "String")))
(DFunDef false "builtinClassName" ((PCon "BNum")) (ELit (LString "Num")))
(DFunDef false "builtinClassName" ((PCon "BEq")) (ELit (LString "Eq")))
(DFunDef false "builtinClassName" ((PCon "BOrd")) (ELit (LString "Ord")))
(DFunDef false "builtinClassName" ((PCon "BSemigroup")) (ELit (LString "Semigroup")))
(DTypeSig true "builtinClassOfMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BuiltinClass"))))
(DFunDef false "builtinClassOfMethod" ((PLit (LString "eq"))) (EApp (EVar "Some") (EVar "BEq")))
(DFunDef false "builtinClassOfMethod" ((PLit (LString "append"))) (EApp (EVar "Some") (EVar "BSemigroup")))
(DFunDef false "builtinClassOfMethod" ((PVar "m")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "compare")) (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")))) (EApp (EVar "Some") (EVar "BOrd")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "rem")) (ELit (LString "negate")) (ELit (LString "fromInt")))) (EApp (EVar "Some") (EVar "BNum")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "builtinClassOrigin" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "TyConOrigin"))))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BNum")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcNum"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BEq")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcEq"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcOrd"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BSemigroup")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcSemigroup"))
(DTypeSig true "builtinIfaceRef" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "IfaceRef"))))
(DFunDef false "builtinIfaceRef" ((PVar "gctx") (PVar "c")) (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "builtinClassName") (EVar "c"))) (fa "irOrigin" (EApp (EApp (EVar "builtinClassOrigin") (EVar "gctx")) (EVar "c"))))))
(DTypeSig true "buildFlatImplEnv" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImplEnv"))))
(DFunDef false "buildFlatImplEnv" ((PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EVar "mid")) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "implDeclFacts") (EVar "prog")))) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EVar "rows")) (EApp (EVar "ieIndexRows") (EVar "rows"))))))
(DTypeSig true "buildImplUniverse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImplUniverse"))))
(DFunDef false "buildImplUniverse" ((PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "buildFlatImplEnv") (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ImplUniverse") (EVar "ScopeAll")) (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "env") "ieHeadless")))))
(DTypeSig true "methodRowTestIface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Decl"))))))
(DFunDef false "methodRowTestIface" ((PVar "moduleId") (PVar "name") (PVar "typarams") (PVar "methods")) (ERecordCreate "DInterface" ((fa "pub" (EVar "False")) (fa "def" (EVar "False")) (fa "name" (EVar "name")) (fa "typarams" (EVar "typarams")) (fa "typaramKinds" (EApp (EApp (EVar "map") (ELam (PWild) (EVar "None"))) (EVar "typarams"))) (fa "supers" (EListLit)) (fa "methods" (EVar "methods")) (fa "ifaceOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "ifaceNameLoc" (EVar "None")))))
(DTypeSig true "methodRowTestConstraint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Constraint")))))
(DFunDef false "methodRowTestConstraint" ((PVar "moduleId") (PVar "name") (PVar "args")) (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "name")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "constraintLoc" (EVar "None")))))
(DTypeSig true "methodRowTestFoldMapDecl" (TyCon "Decl"))
(DFunDef false "methodRowTestFoldMapDecl" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "foldable-test"))) (ELit (LString "Foldable"))) (EListLit (ELit (LString "t")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "foldMap"))) (EApp (EApp (EVar "TyConstrained") (EListLit (EApp (EApp (EApp (EVar "methodRowTestConstraint") (ELit (LString "monoid-test"))) (ELit (LString "Monoid"))) (EListLit (EApp (EVar "TyVar") (ELit (LString "m"))))))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "TyFun") (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "m"))))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "TyApp") (EApp (EVar "TyVar") (ELit (LString "t")))) (EApp (EVar "TyVar") (ELit (LString "a"))))) (EApp (EVar "TyVar") (ELit (LString "m"))))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestConstantDecl" (TyCon "Decl"))
(DFunDef false "methodRowTestConstantDecl" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "constant-test"))) (ELit (LString "Constant"))) (EListLit)) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "token"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestSameA" (TyCon "Decl"))
(DFunDef false "methodRowTestSameA" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "same-a"))) (ELit (LString "A"))) (EListLit)) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "same"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (EVar "None")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "extra"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestSameB" (TyCon "Decl"))
(DFunDef false "methodRowTestSameB" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "same-b"))) (ELit (LString "B"))) (EListLit (ELit (LString "t")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "same"))) (EApp (EApp (EVar "TyConstrained") (EListLit (EApp (EApp (EApp (EVar "methodRowTestConstraint") (ELit (LString "d-test"))) (ELit (LString "D"))) (EListLit (EApp (EVar "TyVar") (ELit (LString "a"))))))) (EApp (EApp (EVar "TyFun") (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestNum" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Decl"))))
(DFunDef false "methodRowTestNum" ((PVar "moduleId") (PVar "fromIntTy")) (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (EVar "moduleId")) (ELit (LString "Num"))) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "fromInt"))) (EVar "fromIntTy")) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestUserFromInt" (TyCon "Decl"))
(DFunDef false "methodRowTestUserFromInt" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "user-from-int"))) (ELit (LString "Buildable"))) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "fromInt"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Bool"))) (EVar "None"))) (EApp (EVar "TyVar") (ELit (LString "a"))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowSameNameView" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "methodRowSameNameView" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName") (EFieldAccess (EVar "row") "msrName") (EApp (EVar "listLen") (EApp (EVar "schemeIds") (EFieldAccess (EVar "row") "msrScheme"))) (EApp (EVar "listLen") (EFieldAccess (EVar "row") "msrMethodSlots"))))) (EVar "rows")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "argMentions" false) (mem "entryHeadMatches" false) (mem "headTyconTy" false) (mem "matchTyMonos" false) (mem "nthTy" false) (mem "schemeIds" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "builtinCtors" false) (mem "emptyClassEnv" false) (mem "emptyDataEnv" false) (mem "emptyDeclEnvSeedAcc" false) (mem "emptyImplEnv" false) (mem "emptyMethodEnv" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "ImplSource" false) (mem "implIfaceLoc" false) (mem "Constraint" true) (mem "DataVis" true) (mem "BinderId" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "KindAnn" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "Require" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "lookupTab" false) (mem "mapTyFull" false) (mem "mkIdent" false) (mem "orElseLoc" false) (mem "sameTyConHead" false) (mem "tabKeyEq" false) (mem "tabKeyName" false) (mem "tabKeyOf" false) (mem "tyConBuiltin" false) (mem "variantFieldTys" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "AlphaBinder" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AliasTable" true) (mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvAcc" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "EnvBinding" true) (mem "GraphCtx" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true) (mem "KeyEntry" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodPredicateSlot" true) (mem "MethodRow" true) (mem "MethodSchemeRow" true) (mem "ModuleCtx" true) (mem "RecordInfo" true) (mem "TcEnv" true) (mem "ValueScheme" true) (mem "AliasDecl" false) (mem "CDeclared" false) (mem "BuiltinClass" true) (mem "dynFor" false) (mem "MethodEntry" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "carriedUnder" false) (mem "directUnder" false) (mem "isWildPath" false) (mem "namesWritten" false) (mem "settledNames" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "plainUsePaths" false) (mem "subjectOf" false) (mem "viewFor" false) (mem "useModId" false) (mem "pubUsePaths" false) (mem "declExportsIn" false) (mem "declExportsCtors" false) (mem "nsInterfaces" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "niFromPairs" false) (mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "last" false) (mem "mapWithIndex" false) (mem "partition" false) (mem "somes" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "selfBinding" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "headKeyTag" false) (mem "mregAddK" false) (mem "mregAppendAll" false) (mem "mregLookupK" false) (mem "regInsertK" false) (mem "Registry" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false) (mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookup" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "implRouteKeyWord" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "GoalOrigin" true))))
(DTypeSig true "aliasUniverseAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasUniverseAt" (PWild (PList)) (EListLit))
(DFunDef false "aliasUniverseAt" ((PVar "cur") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest"))) (EIf (EApp (EApp (EVar "aliasVisibleTo") (EVar "cur")) (EVar "ad")) (EBinOp "::" (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))) (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasUniverseAt") (EVar "cur")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "aliasVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "AliasDecl") (TyCon "Bool"))))
(DFunDef false "aliasVisibleTo" ((PVar "cur") (PVar "ad")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "ad") "adOrd")) (EBinOp "/=" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur"))))
(DTypeSig true "aliasOwnAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasOwnAt" (PWild (PList)) (EListLit))
(DFunDef false "aliasOwnAt" ((PVar "cur") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur")) (EBinOp "::" (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))) (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasOwnAt") (EVar "cur")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceExportsIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceExportsIndex" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meIfaceExports"))
(DTypeSig true "bindingDeclared" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CDeclared")))))
(DFunDef false "bindingDeclared" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsDeclared"))))
(DTypeSig true "superLookup" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Super")))))))
(DFunDef false "superLookup" ((PVar "gctx") (PVar "ir")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ceRowTyparams") (EVar "row")) (EApp (EVar "ceRowSupers") (EVar "row"))))) (EApp (EApp (EVar "ceLookupGraph") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces"))))))
(DTypeSig true "keyEntryIface" (TyFun (TyCon "KeyEntry") (TyCon "String")))
(DFunDef false "keyEntryIface" ((PCon "KeyEntry" PWild PWild PWild PWild (PVar "ifn") PWild PWild PWild)) (EVar "ifn"))
(DTypeSig true "graphAmbigValues" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "graphAmbigValues" ((PVar "gctx") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deAmbigValues")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "dtopFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyCon "Param"))))
(DFunDef false "dtopFor" ((PVar "gctx") (PVar "label")) (EApp (EVar "domainTop") (EApp (EApp (EVar "omLookup") (EApp (EVar "labelKey") (EVar "label"))) (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value"))))
(DTypeSig true "domainHasPatterns" (TyFun (TyCon "Param") (TyCon "Bool")))
(DFunDef false "domainHasPatterns" ((PCon "PPrefix" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PPath" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PProgram" PWild)) (EVar "True"))
(DFunDef false "domainHasPatterns" ((PCon "PProduct" (PCons (PTuple PWild (PVar "axis")) PWild))) (EApp (EVar "domainHasPatterns") (EVar "axis")))
(DFunDef false "domainHasPatterns" (PWild) (EVar "False"))
(DTypeSig true "rangedOver" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "rangedOver" ((PVar "gctx") (PVar "l") (PVar "pat")) (EBinOp "&&" (EVar "pat") (EApp (EVar "domainHasPatterns") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l")))))
(DTypeSig true "tyTabKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey"))))
(DFunDef false "tyTabKey" ((PVar "o") (PVar "n")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsType")) (EVar "o")) (EVar "n")))
(DTypeSig true "ifaceTabKey" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "TabKey"))))
(DFunDef false "ifaceTabKey" ((PVar "o") (PVar "n")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EVar "o")) (EVar "n")))
(DTypeSig true "emptyDeclEnvAcc" (TyCon "DeclEnvAcc"))
(DFunDef false "emptyDeclEnvAcc" () (ERecordCreate "DeclEnvAcc" ((fa "daOrdIndex" (EVar "omEmpty")) (fa "daDefiners" (EVar "omEmpty")) (fa "daAmbig" (EVar "omEmpty")) (fa "daData" (EVar "emptyDataEnv")) (fa "daImpls" (EVar "emptyImplAcc")) (fa "daIfaces" (EVar "emptyClassEnv")) (fa "daMethods" (EVar "emptyMethodEnv")) (fa "daSeeds" (EVar "emptyDeclEnvSeedAcc")) (fa "daPolarity" (ETuple (ETuple (EListLit) (EVar "omEmpty")) (EVar "omEmpty"))) (fa "daOwnerModules" (EVar "omEmpty")))))
(DTypeSig true "declEnvModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModule" ((PVar "gctx") (PVar "k") (PVar "mid") (PVar "decls")) (ERecordCreate "DeclEnvModule" ((fa "demOrd" (EVar "k")) (fa "demId" (EVar "mid")) (fa "demDecls" (EVar "decls")) (fa "demPubDecls" (EApp (EVar "publicDataDecls") (EVar "decls"))) (fa "demKindEntries" (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EListLit)) (EVar "decls"))) (fa "demSiblingOrd" (EVar "None")))))
(DTypeSig true "declEnvSiblingSees" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyCon "Bool"))))
(DFunDef false "declEnvSiblingSees" ((PVar "cur") (PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "demSiblingOrd") (EApp (EVar "Some") (EVar "cur"))) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd"))))
(DTypeSig true "declEnvDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "declEnvDeclsOf" ((PList)) (EListLit))
(DFunDef false "declEnvDeclsOf" ((PCons (PVar "m") (PVar "rest"))) (EBinOp "++" (EFieldAccess (EVar "m") "demDecls") (EApp (EVar "declEnvDeclsOf") (EVar "rest"))))
(DTypeSig true "declEnvVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declEnvVisibleAt" ((PVar "cur") (PVar "entryOrd")) (EBinOp "<=" (EVar "entryOrd") (EVar "cur")))
(DTypeSig true "declEnvsOrdOf" (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "Int"))))
(DFunDef false "declEnvsOrdOf" ((PVar "mid") (PVar "envs")) (EApp (EApp (EVar "ordOfIndex") (EVar "mid")) (EFieldAccess (EVar "envs") "deOrdIndex")))
(DTypeSig true "ordOfIndex" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ordOfIndex" ((PVar "mid") (PVar "index")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EMethodRef "index")) (arm (PCon "Some" (PVar "k")) () (EVar "k")) (arm (PCon "None") () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))))
(DTypeSig true "declEnvVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "declEnvVisibleTo" ((PVar "cur") (PVar "entryOrd") (PVar "entryIsPublic")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EVar "entryOrd")) (EBinOp "||" (EBinOp "==" (EVar "entryOrd") (EVar "cur")) (EVar "entryIsPublic"))))
(DTypeSig true "declEnvRowVisible" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "declEnvRowVisible" ((PVar "cur") (PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EFieldAccess (EVar "m") "demDecls") (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "m") "demPubDecls") (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "declEnvKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "declEnvKindEntries" ((PVar "gctx") (PVar "decls")) (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EListLit)) (EVar "decls")))
(DTypeSig true "declEnvImportClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvImportClosure" ((PVar "edges") (PVar "rows") (PVar "mid") (PVar "seed")) (EBlock (DoLet false true (PVar "largest") (ELam ((PVar "best")) (ELam ((PVar "dep")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "dep")) (EVar "seed")) (EVar "best") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "rows")) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) (PCon "Some" (PTuple PWild (PVar "previous")))) ((GBool (EBinOp "<=" (EApp (EVar "ScopeMap.size") (EVar "known")) (EApp (EVar "ScopeMap.size") (EVar "previous"))))) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) PWild) () (EApp (EVar "Some") (ETuple (EVar "dep") (EVar "known")))) (arm PWild () (EVar "best"))))))) (DoLet false false (PVar "initial") (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EVar "largest")) (EVar "None")) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid"))) (arm (PCon "Some" (PTuple (PVar "dep") (PVar "known"))) () (EApp (EApp (EVar "ScopeMap.union") (EVar "known")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dep")) (ELit LUnit)) (EVar "seed")))) (arm (PCon "None") () (EVar "seed")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EListLit (EVar "mid"))) (EVar "initial")))))
(DTypeSig true "declEnvReachFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "declEnvReachFrom" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvReachFrom" ((PVar "edges") (PCons (PVar "mid") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "seen"))))) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EBinOp "++" (EVar "fresh") (EVar "rest"))) (EApp (EApp (EVar "declEnvMarkReached") (EVar "fresh")) (EVar "seen"))))))
(DTypeSig false "declEnvMarkReached" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declEnvMarkReached" ((PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvMarkReached" ((PCons (PVar "d") (PVar "rest")) (PVar "seen")) (EApp (EApp (EVar "declEnvMarkReached") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (ELit LUnit)) (EVar "seen"))))
(DTypeSig true "moduleReaches" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleReaches" ((PVar "reach") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "reach")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "omHasKey") (EVar "to")) (EVar "row"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declEnvDirectImports" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEnvDirectImports" ((PVar "edges") (PVar "mid")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "edges"))))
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
(DTypeSig false "emptyImplAcc" (TyCon "ImplAcc"))
(DFunDef false "emptyImplAcc" () (ERecordCreate "ImplAcc" ((fa "iaEnv" (EVar "emptyImplEnv")) (fa "iaSeq" (ELit (LInt 0))))))
(DTypeSig true "implAccFinish" (TyFun (TyCon "ImplAcc") (TyCon "ImplEnv")))
(DFunDef false "implAccFinish" ((PVar "ia")) (EBlock (DoLet false false (PVar "env") (EFieldAccess (EVar "ia") "iaEnv")) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ieRows"))) (EVar "env")))))
(DTypeSig false "ieSeatRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieSeatRows" ((PVar "rows") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EVar "rows")) (fa "ieRequiring" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "isNonEmptyL") (EApp (EVar "ieRowRequires") (EVar "r"))))) (EVar "rows"))) (fa "ieOwned" (EApp (EApp (EApp (EMethodRef "fold") (EVar "fileOwned")) (EVar "ScopeMap.empty")) (EApp (EVar "reverseL") (EVar "rows")))))))
(DTypeSig false "fileOwned" (TyFun (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))) (TyFun (TyCon "ImplRow") (TyApp (TyApp (TyCon "ScopeMap.Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow"))))))
(DFunDef false "fileOwned" ((PVar "owned") (PVar "r")) (EBlock (DoLet false false (PVar "ord") (EApp (EVar "ieRowOrd") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "ScopeMap.insert") (EVar "ord")) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "ScopeMap.get") (EVar "ord")) (EVar "owned"))))) (EVar "owned")))))
(DTypeSig false "ieRowRequires" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Require"))))
(DFunDef false "ieRowRequires" ((PCon "ImplRow" PWild PWild PWild PWild (PVar "reqs") PWild PWild)) (EVar "reqs"))
(DTypeSig true "buildImplEnvGo" (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ImplAcc") (TyCon "ImplAcc")))))
(DFunDef false "buildImplEnvGo" ((PVar "ce") (PVar "mods") (PVar "ia0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "ia")) (EVar "ia")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "ia")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "ia") "iaSeq")) (EApp (EVar "implDeclFacts") (EFieldAccess (EVar "m") "demDecls")))) (DoLet false false (PTuple (PVar "wrong") (PVar "filed")) (EApp (EApp (EVar "partition") (EApp (EVar "ieRowWrongCount") (EVar "ce"))) (EVar "rows"))) (DoLet false false (PVar "env") (EApp (EApp (EVar "ieAddRows") (EVar "filed")) (EFieldAccess (EVar "ia") "iaEnv"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ERecordCreate "ImplAcc" ((fa "iaEnv" (EIf (EApp (EVar "isEmptyL") (EVar "wrong")) (EVar "env") (ERecordUpdate (EVar "env") ((fa "ieWrongCount" (EBinOp "++" (EVar "wrong") (EFieldAccess (EVar "env") "ieWrongCount"))))))) (fa "iaSeq" (EBinOp "+" (EFieldAccess (EVar "ia") "iaSeq") (EApp (EVar "listLen") (EVar "rows")))))))))))) (EApp (EApp (EVar "go") (EVar "mods")) (EVar "ia0"))))
(DTypeSig false "ieRowWrongCount" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowWrongCount" ((PVar "ce") (PVar "r")) (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EApp (EVar "ieRowIface") (EVar "r"))) (arm (PCon "Some" (PVar "row")) () (EBinOp "/=" (EApp (EVar "listLen") (EApp (EVar "ieRowTys") (EVar "r"))) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row"))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "ceRowOfIface" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceRowOfIface" ((PVar "ce") (PVar "iface")) (EApp (EApp (EVar "ceLookupGraph") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EVar "ce")))
(DTypeSig false "implDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))))
(DFunDef false "implDeclFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "implDeclFact")) (EVar "prog")))
(DTypeSig false "implDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))))
(DFunDef false "implDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "implDeclFact") (EVar "d")))
(DFunDef false "implDeclFact" ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None) (rf "implOrigin" None) (rf "implSource" None)) true)) (EListLit (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EVar "iface")) (fa "irOrigin" (EVar "implOrigin")))) (EVar "tys") (EVar "reqs") (EApp (EApp (EMethodRef "map") (EVar "implMethodNameTc")) (EVar "methods")) (EVar "implSource"))))
(DFunDef false "implDeclFact" (PWild) (EListLit))
(DTypeSig false "implRowsOf" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource"))) (TyApp (TyCon "List") (TyCon "ImplRow")))))))
(DFunDef false "implRowsOf" ((PVar "mid") (PVar "ord") (PVar "seq0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seq") (PCons (PTuple (PVar "iface") (PVar "tys") (PVar "reqs") (PVar "ms") (PVar "source")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ImplRow") (EVar "ord")) (EApp (EApp (EApp (EVar "InstRef") (EVar "mid")) (EVar "ord")) (EVar "seq"))) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "ms")) (EVar "source")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "seq") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "seq0")) (EVar "xs0"))))
(DTypeSig false "ieAddRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ieAddRows" ((PVar "rows") (PVar "env")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ieIndexRows") (EVar "rows"))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieRows" (EBinOp "++" (EApp (EVar "reverseL") (EVar "rows")) (EFieldAccess (EVar "env") "ieRows"))) (fa "ieConcrete" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "own") "ieConcrete"))) (fa "ieHeadless" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieHeadless")) (EFieldAccess (EVar "own") "ieHeadless"))) (fa "ieByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieByHead")) (EFieldAccess (EVar "own") "ieByHead"))) (fa "ieRequiringByHead" (EApp (EApp (EVar "mregAppendAll") (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "own") "ieRequiringByHead"))))))))
(DTypeSig false "ieIndexRows" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyCon "ImplEnv")))
(DFunDef false "ieIndexRows" ((PVar "rows")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ieFileRow") (EVar "r")) (EVar "env")))))) (EApp (EApp (EVar "go") (EApp (EVar "reverseL") (EVar "rows"))) (EVar "emptyImplEnv"))))
(DTypeSig false "ieFileRow" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRow" ((PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EApp (EVar "oblIfaceKeys") (EVar "ir"))) (EVar "r")) (EApp (EApp (EVar "ieFileRowByHead") (EVar "r")) (EVar "env"))))
(DTypeSig false "ieFileRowByHead" (TyFun (TyCon "ImplRow") (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "ieFileRowByHead" ((PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild)) (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "headBucketKey") (EApp (EVar "univReceiverTag") (EVar "tys")))) (DoExpr (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieByHead" (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieByHead"))) (fa "ieRequiringByHead" (EIf (EApp (EVar "implRowHasReqs") (EVar "reqs")) (EApp (EApp (EApp (EVar "mregAddK") (EVar "key")) (EVar "r")) (EFieldAccess (EVar "env") "ieRequiringByHead")) (EFieldAccess (EVar "env") "ieRequiringByHead"))))))))
(DTypeSig true "ieHeadRows" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "ImplEnv") (TyApp (TyCon "List") (TyCon "ImplRow")))))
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
(DTypeSig true "markMalformedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "ImplEnv") (TyCon "ImplEnv"))))
(DFunDef false "markMalformedHeads" ((PVar "byName") (PVar "env")) (EVariantUpdate "ImplEnv" (EVar "env") ((fa "ieMalformedHeads" (EBinOp "&&" (EBinOp ">" (EApp (EVar "omSize") (EVar "byName")) (ELit (LInt 0))) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EApp (EApp (EVar "anyList") (EApp (EVar "tyHoldsAlias") (EVar "byName"))) (EApp (EVar "ieRowTys") (EVar "row"))))) (EFieldAccess (EVar "env") "ieRows")))))))
(DTypeSig false "tyHoldsAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl")))) (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "tyHoldsAlias" ((PVar "aliases") (PVar "ty")) (EApp (EVar "snd") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) () (ETuple (EVar "t") (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))) (arm PWild () (ETuple (EVar "t") (EVar "False")))))) (EVar "ty"))))
(DTypeSig true "malformedHeadReaches" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "malformedHeadReaches" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EApp (EApp (EVar "anyList") (ELam ((PTuple (PVar "owner") (PVar "opened"))) (EBinOp "&&" (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "owner")) (EVar "iface")) (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EVar "opened")) (EVar "args")))))) (EApp (EVar "malformedHeads") (EVar "mctx")))))
(DTypeSig false "malformedHeads" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "malformedHeads" ((PVar "mctx")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef") "value") (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "impls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")) (DoLet false true (PVar "openedOf") (ELam ((PTuple (PVar "iface") (PVar "tys"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "opened")) (ETuple (EVar "iface") (EVar "opened")))) (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (DoLet false false (PVar "heads") (EApp (EApp (EMethodRef "filterMap") (EVar "openedOf")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "ieRowIface") (EVar "row")) (EApp (EVar "ieRowTys") (EVar "row"))))) (EApp (EVar "ieRowsAll") (EVar "impls"))) (EApp (EApp (EDictApp "flatMap") (EVar "requiredHeads")) (EApp (EVar "ieRowsRequiring") (EVar "impls")))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "malformedHeadsRef")) (EApp (EVar "Some") (EVar "heads")))) (DoExpr (EVar "heads"))))))
(DTypeSig false "requiredHeads" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "requiredHeads" ((PVar "row")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (ERecordCreate "IfaceRef" ((fa "irName" (EFieldAccess (EVar "r") "requireHead")) (fa "irOrigin" (EFieldAccess (EVar "r") "requireOrigin")))) (EFieldAccess (EVar "r") "requireArgs")))) (EApp (EVar "ieRowRequires") (EVar "row"))))
(DTypeSig true "wrongCountReaches" (TyFun (TyCon "ClassEnv") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))
(DFunDef false "wrongCountReaches" ((PVar "ce") (PVar "env") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "agrees") (ELam ((PVar "tys")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EMethodRef "min") (EApp (EVar "listLen") (EVar "tys"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EVar "matchTyMonos") (EApp (EApp (EVar "take") (EVar "shared")) (EVar "tys"))) (EApp (EApp (EVar "take") (EVar "shared")) (EVar "args")))))))) (DoExpr (EMatch (EApp (EApp (EVar "ceRowOfIface") (EVar "ce")) (EVar "iface")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "row")) () (EBinOp "||" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "ceRowTyparams") (EVar "row")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "r")) (EBinOp "&&" (EApp (EApp (EVar "ieRowOfIface") (EVar "iface")) (EVar "r")) (EApp (EVar "agrees") (EApp (EVar "ieRowTys") (EVar "r")))))) (EApp (EApp (EVar "scopeRows") (EFieldAccess (EVar "env") "ieScope")) (EFieldAccess (EVar "env") "ieWrongCount")))))))))
(DTypeSig false "headsMayBeMalformed" (TyFun (TyCon "ModuleCtx") (TyCon "Bool")))
(DFunDef false "headsMayBeMalformed" ((PVar "mctx")) (EBinOp "||" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value") "ieMalformedHeads")))
(DTypeSig true "openedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "openedHead" ((PVar "mctx") (PVar "iface") (PVar "tys")) (EIf (EApp (EVar "headsMayBeMalformed") (EVar "mctx")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EApp (EVar "headJudgeOf") (EVar "mctx"))) (EVar "slots")) (ELit (LString "0"))) (EVar "tys")) (arm (PTuple (PVar "opened") (PCon "True")) () (EApp (EVar "Some") (EVar "opened"))) (arm (PTuple PWild (PCon "False")) () (EVar "None"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "openMalformedHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty")))))
(DFunDef false "openMalformedHead" ((PVar "mctx") (PVar "row")) (EMatch (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EApp (EVar "ieRowIface") (EVar "row"))) (EApp (EVar "ieRowTys") (EVar "row"))) (arm (PCon "Some" (PVar "opened")) () (EVar "opened")) (arm (PCon "None") () (EApp (EVar "ieRowTys") (EVar "row")))))
(DTypeSig false "ifaceKindsHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceKindsHere" ((PVar "mctx") (PVar "iface")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EApp (EApp (EVar "ceParamKindsAt") (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))))))
(DData Private "HeadJudge" () ((variant "HeadJudge" (ConNamed (field "hjKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "hjAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "headJudgeOf" (TyFun (TyCon "ModuleCtx") (TyCon "HeadJudge")))
(DFunDef false "headJudgeOf" ((PVar "mctx")) (ERecordCreate "HeadJudge" ((fa "hjKinds" (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (fa "hjAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesByName")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))
(DTypeSig false "kindMisfits" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "kindMisfits" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "kindMisfits" ((PVar "want") (PCon "Some" (PVar "params")) (PVar "nArgs")) (EBinOp "||" (EBinOp ">" (EVar "nArgs") (EApp (EVar "listLen") (EVar "params"))) (EMatch (EVar "want") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "kindClashes") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "nArgs")) (EVar "params")))) (EVar "k"))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "openHeadTys" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "openHeadTys" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "tys")) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "openHeadTy") (EVar "judge")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EVar "t")))) (EVar "tys"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "opened")) (EApp (EApp (EVar "anyList") (EVar "snd")) (EVar "opened"))))))
(DTypeSig false "openHeadTy" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openHeadTy" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "takesTerm")) (EVar "want")) (EApp (EVar "isPlainType") (EVar "ty"))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "openTypeHead") (EVar "judge")) (EVar "want")) (EVar "at")) (EVar "ty")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "takesTerm" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesTerm" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "takesTerm" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig false "isPlainType" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isPlainType" ((POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild))) (EVar "True"))
(DFunDef false "isPlainType" (PWild) (EVar "False"))
(DTypeSig false "openTypeHead" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "openTypeHead" ((PVar "judge") (PVar "want") (PVar "at") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EFieldAccess (EVar "judge") "hjKinds") (EVar "o")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EFieldAccess (EVar "judge") "hjAlias") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EVar "at")) (EVar "True")) (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "at")) (EVar "hd")) (EVar "args")))))) (arm (PTuple (PCon "TyFun" (PVar "a") (PVar "b")) (PList)) () (EMatch (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EVar "at")) (EListLit (EVar "a") (EVar "b"))) (arm (PTuple (PList (PVar "a2") (PVar "b2")) (PVar "found")) () (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "found"))) (arm PWild () (ETuple (EVar "ty") (EVar "False"))))) (arm (PTuple (PCon "TyTuple" (PVar "ts")) (PList)) () (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts"))) (EVar "at")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "opened")) (EVar "found"))))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "openHeadArgs") (EVar "judge")) (EListLit)) (EVar "at")) (EVar "hd")) (EVar "args")))))
(DTypeSig false "openHeadArgs" (TyFun (TyCon "HeadJudge") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Bool"))))))))
(DFunDef false "openHeadArgs" ((PVar "judge") (PVar "wants") (PVar "at") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PTuple (PVar "opened") (PVar "found")) (EApp (EApp (EApp (EApp (EVar "openHeadTys") (EVar "judge")) (EVar "wants")) (EVar "at")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EVar "arg")))) (EVar "hd")) (EVar "opened")) (EVar "found")))))
(DTypeSig true "goalIsIllKinded" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "goalIsIllKinded" ((PVar "mctx") (PVar "iface") (PVar "args")) (EBinOp "&&" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "typeErrorsSticky") "value") (EApp (EApp (EApp (EVar "anyMisfit") (EApp (EVar "headKindsIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "ifaceKindsHere") (EVar "mctx")) (EVar "iface")))) (EVar "args"))))
(DTypeSig false "anyMisfit" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "anyMisfit" ((PVar "kinds") (PVar "wants") (PVar "monos")) (EApp (EApp (EVar "anyList") (EVar "identity")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "m")) (EApp (EApp (EApp (EVar "monoMisfits") (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "get") (EVar "i")) (EVar "wants")))) (EVar "m")))) (EVar "monos"))))
(DTypeSig false "monoMisfits" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "monoMisfits" ((PVar "kinds") (PVar "want") (PVar "mono")) (EMatch (EApp (EVar "monoAppSpine") (EVar "mono")) (arm (PTuple (PCon "TCon" (PVar "n") (PVar "o")) (PVar "args")) () (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "kinds") (EVar "o")) (EVar "n"))) (DoExpr (EBinOp "||" (EApp (EApp (EApp (EVar "kindMisfits") (EVar "want")) (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "params")))) (EVar "args")))))) (arm (PTuple (PCon "TFun" (PVar "a") PWild (PVar "b")) (PList)) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit (EApp (EVar "Some") (EVar "KType")) (EApp (EVar "Some") (EVar "KType")))) (EListLit (EVar "a") (EVar "b")))) (arm (PTuple PWild (PVar "args")) () (EApp (EApp (EApp (EVar "anyMisfit") (EVar "kinds")) (EListLit)) (EVar "args")))))
(DTypeSig false "monoAppSpine" (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "monoAppSpine" ((PVar "mono")) (ELetGroup ((lgb "go" (clause ((PVar "args") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "go") (EBinOp "::" (EVar "x") (EVar "args"))) (EVar "f"))) (arm (PVar "hd") () (ETuple (EVar "hd") (EVar "args"))))))) (EApp (EApp (EVar "go") (EListLit)) (EVar "mono"))))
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
(DFunDef false "ieInsertRowKeys" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "ieInsertRowKeys" ((PCons (PVar "ifk") (PVar "rest")) (PVar "r") (PVar "env")) (EApp (EApp (EApp (EVar "ieInsertRowKeys") (EVar "rest")) (EVar "r")) (EApp (EApp (EApp (EVar "ieInsertRowAt") (EVar "ifk")) (EVar "r")) (EVar "env"))))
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
(DTypeSig false "ceRowKey" (TyFun (TyCon "CeRow") (TyCon "RegKey")))
(DFunDef false "ceRowKey" ((PCon "CeRow" (PVar "k") PWild PWild PWild PWild PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "ceRowOrd" (TyFun (TyCon "CeRow") (TyCon "Int")))
(DFunDef false "ceRowOrd" ((PCon "CeRow" PWild (PVar "o") PWild PWild PWild PWild PWild PWild PWild)) (EVar "o"))
(DTypeSig true "ceRowIface" (TyFun (TyCon "CeRow") (TyCon "IfaceRef")))
(DFunDef false "ceRowIface" ((PCon "CeRow" PWild PWild (PVar "ir") PWild PWild PWild PWild PWild PWild)) (EVar "ir"))
(DTypeSig true "ceRowTyparams" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowTyparams" ((PCon "CeRow" PWild PWild PWild (PVar "tp") PWild PWild PWild PWild PWild)) (EVar "tp"))
(DTypeSig true "ceRowMethods" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceRowMethods" ((PCon "CeRow" PWild PWild PWild PWild (PVar "ms") PWild PWild PWild PWild)) (EVar "ms"))
(DTypeSig true "ceRowSupers" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "Super"))))
(DFunDef false "ceRowSupers" ((PCon "CeRow" PWild PWild PWild PWild PWild (PVar "sups") PWild PWild PWild)) (EVar "sups"))
(DTypeSig true "ceRowParamKinds" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ceRowParamKinds" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild (PVar "pk") PWild PWild)) (EVar "pk"))
(DTypeSig true "ceRowRequired" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowRequired" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild (PVar "req") PWild)) (EVar "req"))
(DTypeSig true "ceRowLoc" (TyFun (TyCon "CeRow") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "ceRowLoc" ((PCon "CeRow" PWild PWild PWild PWild PWild PWild PWild PWild (PVar "l"))) (EVar "l"))
(DTypeSig true "classEnvFinish" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "classEnvFinish" ((PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EApp (EVar "reverseL") (EFieldAccess (EVar "env") "ceRows"))))))
(DTypeSig true "buildClassEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))))))
(DFunDef false "buildClassEnvGo" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "rows") (EMatch (EApp (EVar "classEnvDeclFacts") (EFieldAccess (EVar "m") "demDecls")) (arm (PList) () (EListLit)) (arm (PVar "facts") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "classEnvModuleRows") (EVar "gctx")) (EVar "known")) (EVar "knownIndex")) (EVar "m")) (EVar "env")) (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "classEnvModuleRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "DeclEnvModule") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "CeRow")))))))))
(DFunDef false "classEnvModuleRows" ((PVar "gctx") (PVar "known") (PVar "knownIndex") (PVar "m") (PVar "env") (PVar "facts")) (EBlock (DoLet false false (PVar "heads") (EApp (EVar "headKindsIn") (EApp (EApp (EVar "tabNameIndexOnto") (EApp (EApp (EApp (EVar "ownKindEntries") (EVar "gctx")) (EVar "known")) (EVar "m"))) (EVar "knownIndex")))) (DoLet false false (PVar "readsIn") (ELam ((PVar "ce")) (ERecordCreate "KindReads" ((fa "krSlots" (EVar "heads")) (fa "krHeads" (EVar "heads")) (fa "krIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EFieldAccess (EVar "m") "demOrd")) (EVar "ce"))))))) (DoLet false false (PVar "roundOf") (ELam ((PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EVar "classEnvRowsOf") (EVar "gctx")) (EVar "readsIn")) (EFieldAccess (EVar "m") "demOrd")) (EApp (EApp (EVar "ceAddRows") (EVar "rows")) (EVar "env"))) (EVar "facts")))) (DoLet false false (PVar "first") (EApp (EVar "roundOf") (EListLit))) (DoExpr (EIf (EApp (EVar "refersAhead") (EVar "facts")) (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EApp (EVar "listLen") (EVar "facts"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "ownKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ownKindEntries" ((PVar "gctx") (PVar "known") (PVar "m")) (EIf (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "d")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EVar "True")) (EVar "d"))) (EApp (EVar "kindPublicDataDecl") (EVar "d"))))) (EFieldAccess (EVar "m") "demDecls")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "known")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known"))) (EApp (EVar "not") (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls")))))) (EFieldAccess (EVar "m") "demKindEntries") (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls"))))
(DTypeSig false "refersAhead" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Bool")))
(DFunDef false "refersAhead" ((PVar "facts")) (ELetGroup ((lgb "places" (clause () (EApp (EVar "niFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PTuple (PVar "n") PWild PWild PWild PWild PWild PWild)) (ETuple (EVar "n") (EVar "i")))) (EVar "facts"))))) (lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PTuple PWild PWild PWild (PVar "methods") (PVar "supers") PWild PWild) (PVar "rest"))) (EBlock (DoLet false true (PVar "ahead") (ELam ((PVar "h")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "i")))) (EApp (EApp (EVar "niLookup") (EVar "h")) (EVar "places"))))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EApp (EVar "ahead") (EFieldAccess (EVar "s") "superHead")))) (EVar "supers")) (EApp (EApp (EVar "anyList") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "ahead")) (EApp (EVar "constraintHeadsIn") (EVar "mty"))))) (EVar "methods"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "facts"))))
(DTypeSig false "classEnvRowsFix" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyApp (TyCon "List") (TyCon "CeRow"))))))
(DFunDef false "classEnvRowsFix" ((PVar "roundOf") (PVar "fuel") (PVar "rows")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "ceRowHasConstructorParam")) (EVar "rows")))) (EVar "rows") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EVar "roundOf") (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "sameCeRowKinds") (EVar "rows")) (EVar "next")) (EVar "next") (EApp (EApp (EApp (EVar "classEnvRowsFix") (EVar "roundOf")) (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ceRowHasConstructorParam" (TyFun (TyCon "CeRow") (TyCon "Bool")))
(DFunDef false "ceRowHasConstructorParam" ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "slots")) (EApp (EVar "kindHasArrow") (EApp (EVar "kindOfParams") (EVar "slots"))))) (EApp (EVar "ceRowParamKinds") (EVar "r"))))
(DTypeSig false "sameCeRowKinds" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyCon "Bool"))))
(DFunDef false "sameCeRowKinds" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindsEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EApp (EVar "ceRowParamKinds") (EVar "a"))) (EApp (EVar "ceRowParamKinds") (EVar "b")))) (EApp (EApp (EVar "sameCeRowKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameCeRowKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameCeRowKinds" (PWild PWild) (EVar "False"))
(DTypeSig true "ceParamKindsAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceParamKindsAt" ((PVar "cur") (PVar "ce") (PVar "o") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EApp (EMethodRef "map") (EVar "kindOfParams")) (EApp (EVar "ceRowParamKinds") (EVar "row"))))) (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "n")))) (EVar "cur")) (EVar "ce"))))
(DTypeSig false "classEnvDeclFacts" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "classEnvDeclFacts" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "classEnvDeclFact")) (EVar "prog")))
(DTypeSig false "classEnvDeclFact" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "classEnvDeclFact" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "classEnvDeclFact") (EVar "d")))
(DFunDef false "classEnvDeclFact" ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" None) (rf "ifaceNameLoc" None)) true)) (EListLit (ETuple (EVar "name") (EVar "typarams") (EVar "typaramKinds") (EVar "methods") (EVar "supers") (EVar "ifaceOrigin") (EVar "ifaceNameLoc"))))
(DFunDef false "classEnvDeclFact" (PWild) (EListLit))
(DTypeSig false "classEnvRowsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyFun (TyCon "ClassEnv") (TyCon "KindReads")) (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "CeRow"))))))))
(DFunDef false "classEnvRowsOf" ((PVar "gctx") (PVar "readsIn") (PVar "ord") (PVar "ce0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "ce") (PCons (PTuple (PVar "name") (PVar "typarams") (PVar "kinds") (PVar "methods") (PVar "supers") (PVar "o") (PVar "loc")) (PVar "rest"))) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "readsIn") (EVar "ce"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "kinds"))) (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CeRow") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "o")) (EVar "name")))) (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "o"))))) (EVar "typarams")) (EApp (EApp (EMethodRef "map") (EApp (EVar "ceMethodOf") (EVar "scope"))) (EVar "methods"))) (EVar "supers")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "pa")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ifaceParamKindsDecl") (EVar "gctx")) (EVar "reads")) (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "fst") (EVar "pa"))) (EVar "supers")) (EVar "methods")))) (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "kinds"))))) (EApp (EVar "requiredMethodNames") (EVar "methods"))) (EVar "loc"))) (DoExpr (EBinOp "::" (EVar "row") (EApp (EApp (EVar "go") (EApp (EApp (EVar "ceInsertRow") (EVar "row")) (EVar "ce"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "ce0")) (EVar "xs0"))))
(DTypeSig false "ceMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceMethod") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceMethodOf" ((PVar "scope") (PCon "IfaceMethod" (PVar "n") (PVar "ty") PWild PWild)) (ETuple (EVar "n") (EVar "ty") (EVar "scope")))
(DTypeSig false "ceAddRows" (TyFun (TyApp (TyCon "List") (TyCon "CeRow")) (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceAddRows" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "ceAddRows" ((PCons (PVar "r") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "ceAddRows") (EVar "rest")) (EApp (EApp (EVar "ceInsertRow") (EVar "r")) (EVar "env"))))
(DTypeSig false "ceInsertRow" (TyFun (TyCon "CeRow") (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv"))))
(DFunDef false "ceInsertRow" ((PVar "r") (PVar "env")) (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceRows" (EBinOp "::" (EVar "r") (EFieldAccess (EVar "env") "ceRows"))) (fa "ceByKey" (EApp (EApp (EApp (EVar "regInsertK") (EApp (EVar "ceRowKey") (EVar "r"))) (EVar "r")) (EFieldAccess (EVar "env") "ceByKey"))))))
(DTypeSig true "ceLookupAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow"))))))
(DFunDef false "ceLookupAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey"))) (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))) (EApp (EVar "Some") (EVar "r")) (EVar "None")))))
(DTypeSig false "ceLookupGraph" (TyFun (TyCon "RegKey") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyCon "CeRow")))))
(DFunDef false "ceLookupGraph" ((PVar "key") (PVar "env")) (EApp (EApp (EVar "regLookupK") (EVar "key")) (EFieldAccess (EVar "env") "ceByKey")))
(DTypeSig true "ceRowsVisibleAt" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsVisibleAt" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EApp (EVar "ceRowOrd") (EVar "r"))))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceRowsOwnedBy" (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "List") (TyCon "CeRow")))))
(DFunDef false "ceRowsOwnedBy" ((PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "ceRowOrd") (EVar "r")) (EVar "cur")))) (EFieldAccess (EVar "env") "ceRows")))
(DTypeSig true "ceSlotKindsAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "ceSlotKindsAt" ((PVar "key") (PVar "cur") (PVar "i") (PVar "env")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))) (ELam ((PVar "r")) (EApp (EApp (EVar "nthKindList") (EVar "i")) (EApp (EVar "ceRowParamKinds") (EVar "r"))))))
(DTypeSig true "ceRequiredAt" (TyFun (TyCon "RegKey") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ceRequiredAt" ((PVar "key") (PVar "cur") (PVar "env")) (EApp (EApp (EMethodRef "map") (EVar "ceRowRequired")) (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "env"))))
(DTypeSig false "nthKindList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "nthKindList" (PWild (PList)) (EVar "None"))
(DFunDef false "nthKindList" ((PVar "i") (PCons (PVar "k") (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EApp (EVar "Some") (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "nthKindList") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ceRowMethodNames" (TyFun (TyCon "CeRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ceRowMethodNames" ((PVar "r")) (EApp (EApp (EMethodRef "map") (EVar "ceMethodName")) (EApp (EVar "ceRowMethods") (EVar "r"))))
(DTypeSig false "ceMethodName" (TyFun (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "String")))
(DFunDef false "ceMethodName" ((PTuple (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig true "methodEnvGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "MethodEnv") (TyCon "MethodEnv")))))
(DFunDef false "methodEnvGo" ((PVar "_gctx") (PList) (PVar "env")) (EVar "env"))
(DFunDef false "methodEnvGo" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "ifaceRow") (EApp (EApp (EApp (EVar "ifaceRowUnder") (EVar "ExportedView")) (EFieldAccess (EVar "env") "meIfaceExports")) (EFieldAccess (EVar "m") "demDecls"))) (DoLet false false (PVar "exportRow") (EApp (EApp (EApp (EVar "methodRowUnder") (EVar "ExportedView")) (EVar "env")) (EFieldAccess (EVar "m") "demDecls"))) (DoExpr (EApp (EApp (EApp (EVar "methodEnvGo") (EVar "gctx")) (EVar "rest")) (ERecordCreate "MethodEnv" ((fa "meByName" (EApp (EApp (EApp (EApp (EVar "methodRowsInto") (EVar "gctx")) (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demDecls")) (EFieldAccess (EVar "env") "meByName"))) (fa "meExports" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "exportRow")) (EFieldAccess (EVar "env") "meExports"))) (fa "meIfaceExports" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "ifaceRow")) (EFieldAccess (EVar "env") "meIfaceExports"))) (fa "meIfaceKeys" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EVar "ifaceKeyRow") (EFieldAccess (EVar "env") "meIfaceKeys")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meIfaceKeys"))) (fa "meCoreIfaceSet" (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "preludeModuleId")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "ifaceRow"))) (EVar "omEmpty")) (EFieldAccess (EVar "env") "meCoreIfaceSet"))) (fa "meSubjectExports" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "m") "demSiblingOrd")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "methodRowUnder") (EVar "FullView")) (EVar "env")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meSubjectExports")) (EFieldAccess (EVar "env") "meSubjectExports"))) (fa "meSubjectIfaceExports" (EIf (EApp (EVar "isSome") (EFieldAccess (EVar "m") "demSiblingOrd")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "ifaceRowUnder") (EVar "FullView")) (EFieldAccess (EVar "env") "meIfaceExports")) (EFieldAccess (EVar "m") "demDecls"))) (EFieldAccess (EVar "env") "meSubjectIfaceExports")) (EFieldAccess (EVar "env") "meSubjectIfaceExports")))))))))
(DTypeSig false "withoutOwnValues" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "withoutOwnValues" ((PVar "decls") (PVar "rows")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "decls"))))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "own"))))) (EVar "rows")))))
(DTypeSig false "methodRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyCon "MethodEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "methodRowUnder" ((PVar "view") (PVar "env") (PVar "decls")) (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EVar "settledNames") (EVar "namesWritten")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))) (DoLet false false (PVar "carried") (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "fst")) (EApp (EVar "reexportedMethodIdentsOf") (EVar "env")))) (DoLet false false (PVar "imported") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EListLit)) (arm (PCon "FullView") () (EApp (EApp (EVar "withoutOwnValues") (EVar "decls")) (EApp (EVar "carried") (EApp (EVar "plainUsePaths") (EVar "decls"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "declMethodIdentsUnder") (EVar "view")) (EVar "decls")) (EApp (EApp (EApp (EVar "unsettledReexports") (EVar "view")) (EApp (EVar "carried") (EApp (EVar "pubUsePaths") (EVar "decls")))) (EVar "decls"))) (EVar "imported")))))
(DTypeSig false "unsettledReexports" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "unsettledReexports" (PWild (PList) PWild) (EListLit))
(DFunDef false "unsettledReexports" ((PVar "view") (PVar "carried") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "own"))))) (EVar "carried")))))
(DTypeSig false "ifaceKeyRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "ifaceKeyRow" ((PVar "keys") (PVar "decls")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "ownIfaceKeys") (EVar "decls"))) (DoLet false false (PVar "carriedFrom") (EApp (EVar "carriedIfaceKeys") (EVar "keys"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EBinOp "<<" (EApp (EMethodRef "map") (EVar "fst")) (EVar "carriedFrom"))) (EVar "carriedFrom")) (EApp (EVar "pubUsePaths") (EVar "decls"))) (arm (PList) () (EVar "own")) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "declared"))))) (EVar "carried"))))))))))
(DTypeSig false "ownIfaceKeys" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))))
(DFunDef false "ownIfaceKeys" ((PVar "decls")) (EMatch (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsInterfaces")) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "public_") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EVar "public_")) (EVar "omEmpty"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "classEnvDeclFacts") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild PWild PWild PWild PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shown"))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") PWild PWild PWild PWild (PVar "origin") PWild)) (ETuple (EVar "n") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "origin")) (EVar "n"))))))))))))
(DTypeSig false "carriedIfaceKeys" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "carriedIfaceKeys" ((PVar "keys") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "keys")))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "named")))) (EVar "src")))))))))
(DTypeSig false "ifaceRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceRowUnder" ((PVar "view") (PVar "ifaces") (PVar "decls")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))))
(DTypeSig false "methodRowsInto" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRowsInto" ((PVar "gctx") (PVar "ord") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "go") (EListLit (EVar "d"))) (EVar "acc")))) (clause ((PCons (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRowsOfIface") (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "typarams")) (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")) (EVar "acc")))) (clause ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "methodRowsOfIface" (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))))))))))
(DFunDef false "methodRowsOfIface" ((PVar "ord") (PVar "iface") (PVar "key") (PVar "typarams") (PVar "scope") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EFieldAccess (EVar "iface") "irOrigin")) (EVar "mname")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "row") (ERecordCreate "MethodRow" ((fa "mrIdent" (EVar "ident")) (fa "mrOrd" (EVar "ord")) (fa "mrIface" (EVar "key")) (fa "mrEntry" (ETuple (EVar "iface") (EVar "typarams") (EVar "mty") (EVar "scope")))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EVar "acc")))) (EListLit (EVar "row")))) (EVar "acc"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig true "methodRowById" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodRowById" (PWild (PList)) (EVar "None"))
(DFunDef false "methodRowById" ((PVar "ident") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")) (EApp (EVar "Some") (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "methodRowCand" (TyFun (TyCon "MethodRow") (TyTuple (TyCon "Ident") (TyCon "MethodEntry"))))
(DFunDef false "methodRowCand" ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "mrIdent") (EFieldAccess (EVar "r") "mrEntry")))
(DTypeSig true "methodRowIface" (TyFun (TyCon "MethodRow") (TyCon "IfaceRef")))
(DFunDef false "methodRowIface" ((PVar "r")) (EMatch (EFieldAccess (EVar "r") "mrEntry") (arm (PTuple (PVar "iface") PWild PWild PWild) () (EVar "iface"))))
(DTypeSig true "methodPreludeRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodPreludeRow" ((PVar "n") (PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (ELit (LString "core")))) (EVar "n"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "cs")))))
(DTypeSig true "dispatchTyparams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispatchTyparams" ((PList)) (EListLit))
(DFunDef false "dispatchTyparams" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig true "effTailNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effTailNames" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "effTailNames" ((PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "effTailNames" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EVar "effTailNames") (EVar "b"))))
(DFunDef false "effTailNames" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "a")) (EApp (EVar "effTailNames") (EVar "b"))))
(DFunDef false "effTailNames" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "effTailNames")) (EVar "ts")))
(DFunDef false "effTailNames" ((PCon "TyEffect" PWild (PVar "tail") (PVar "t"))) (EBinOp "++" (EVar "tail") (EApp (EVar "effTailNames") (EVar "t"))))
(DFunDef false "effTailNames" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "effTailNames") (EVar "t")))
(DFunDef false "effTailNames" ((PCon "TyRow" PWild (PVar "tail") PWild)) (EVar "tail"))
(DFunDef false "effTailNames" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "effTailNames" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "effTailNames") (EVar "t")))
(DFunDef false "effTailNames" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "effTailNames") (EVar "t")))
(DTypeSig true "lookupBinding" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "EnvBinding")))))
(DFunDef false "lookupBinding" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")))
(DTypeSig true "lookupVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme")))))
(DFunDef false "lookupVar" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "binding") "ebValue") "vsScheme"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EVar "None")) (EVar "n")))))
(DTypeSig true "lookupMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "lookupMethodRow" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebMethodRow"))))
(DTypeSig true "lookupCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtor" ((PVar "env") (PVar "origin") (PVar "n")) (EApp (EApp (EApp (EVar "lookupCtorIdent") (EVar "env")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")))
(DTypeSig true "lookupCtorIdent" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Scheme"))))))
(DFunDef false "lookupCtorIdent" ((PVar "env") (PVar "ident") (PVar "n")) (EApp (EApp (EApp (EVar "spLookup") (EVar "ident")) (EVar "n")) (EFieldAccess (EVar "env") "teCtors")))
(DTypeSig true "extendVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendVar" ((PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendVars" ((PVar "env") (PVar "vars")) (EApp (EApp (EVar "extendBindings") (EVar "env")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "s"))) (ETuple (EVar "n") (EApp (EVar "ordinaryEnvBinding") (EVar "s"))))) (EVar "vars"))))
(DTypeSig true "extendMethodRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "MethodSchemeRow") (TyCon "TcEnv")))))
(DFunDef false "extendMethodRow" ((PVar "env") (PVar "n") (PVar "row")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "methodEnvBinding") (EVar "row"))) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "extendMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))
(DFunDef false "extendMethodRows" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendMethodRows" ((PVar "env") (PCons (PVar "row") (PVar "rest"))) (EBlock (DoLet false false (PVar "env2") (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EVar "row")) (EApp (EApp (EApp (EVar "extendVar") (EVar "env")) (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")))) (DoExpr (EApp (EApp (EVar "extendMethodRows") (EVar "env2")) (EVar "rest")))))
(DTypeSig true "extendBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EnvBinding"))) (TyCon "TcEnv"))))
(DFunDef false "extendBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendBindings" ((PVar "env") (PVar "bindings")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EVar "omFromPairs") (EVar "bindings")) (EFieldAccess (EVar "env") "teVars"))))))
(DTypeSig true "lookupStandaloneValue" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ValueScheme")))))
(DFunDef false "lookupStandaloneValue" ((PVar "env") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebStandalone"))))
(DTypeSig true "hasImportDefiner" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "hasImportDefiner" ((PVar "mctx") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentImportDefinersRef") "value"))))
(DTypeSig true "bindingWithStandalone" (TyFun (TyCon "EnvBinding") (TyFun (TyCon "ValueScheme") (TyCon "EnvBinding"))))
(DFunDef false "bindingWithStandalone" ((PVar "binding") (PVar "source")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EFieldAccess (EVar "binding") "ebValue")) (fa "ebMethodRow" (EFieldAccess (EVar "binding") "ebMethodRow")) (fa "ebStandalone" (EApp (EVar "Some") (EVar "source"))) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "extendTermBindings" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendTermBindings" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendTermBindings" ((PVar "env") (PCons (PTuple (PVar "name") (PVar "scheme")) (PVar "rest"))) (EApp (EApp (EVar "extendTermBindings") (EApp (EApp (EVar "extendBindings") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "bindingWithStandalone") (EApp (EVar "ordinaryEnvBinding") (EVar "scheme"))) (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))))))) (EVar "rest")))
(DTypeSig true "extendLocalVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))
(DFunDef false "extendLocalVar" ((PVar "env") (PVar "n") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EVar "AParam")) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig false "extendLocalAs" (TyFun (TyCon "AlphaBinder") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalAs" ((PVar "binder") (PVar "env") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ordinaryEnvBinding") (EVar "s"))) (EFieldAccess (EVar "env") "teVars"))) (fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EVar "binder")) (EFieldAccess (EVar "env") "teAlphaLets"))) (fa "teIsLocal" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "True")) (EFieldAccess (EVar "env") "teIsLocal"))))))
(DTypeSig true "extendLocalLet" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "Expr") (TyCon "TcEnv"))))))
(DFunDef false "extendLocalLet" ((PVar "env") (PVar "n") (PVar "s") (PVar "rhs")) (EApp (EApp (EApp (EApp (EVar "extendLocalAs") (EApp (EVar "ALet") (EVar "rhs"))) (EVar "env")) (EVar "n")) (EVar "s")))
(DTypeSig true "extendLocalVars" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "TcEnv"))))
(DFunDef false "extendLocalVars" ((PVar "env") (PList)) (EVar "env"))
(DFunDef false "extendLocalVars" ((PVar "env") (PCons (PTuple (PVar "n") (PVar "s")) (PVar "rest"))) (EApp (EApp (EVar "extendLocalVars") (EApp (EApp (EApp (EVar "extendLocalVar") (EVar "env")) (EVar "n")) (EVar "s"))) (EVar "rest")))
(DTypeSig true "builtBy" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "BinderId") (TyCon "Ident"))) (TyCon "TcEnv"))))
(DFunDef false "builtBy" ((PVar "env") (PTuple (PVar "n") (PVar "built"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars")) (arm (PCon "Some" (PVar "binding")) () (ERecordUpdate (EVar "env") ((fa "teVars" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ERecordUpdate (EVar "binding") ((fa "ebBuiltBy" (EApp (EVar "Some") (EVar "built")))))) (EFieldAccess (EVar "env") "teVars")))))) (arm (PCon "None") () (EVar "env"))))
(DTypeSig true "lookupBuiltBy" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "BinderId") (TyCon "Ident"))))))
(DFunDef false "lookupBuiltBy" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "teVars"))) (ELam ((PVar "binding")) (EFieldAccess (EVar "binding") "ebBuiltBy"))))
(DTypeSig true "lookupLocalFlag" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lookupLocalFlag" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "env") "teIsLocal")))
(DTypeSig true "addCtor" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "TcEnv")))))))
(DFunDef false "addCtor" ((PVar "env") (PVar "origin") (PVar "owner") (PVar "n") (PVar "s")) (ERecordUpdate (EVar "env") ((fa "teCtors" (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "n"))) (EVar "n")) (EVar "owner")) (EVar "s")) (EFieldAccess (EVar "env") "teCtors"))))))
(DTypeSig true "withCtors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyCon "TcEnv"))))
(DFunDef false "withCtors" ((PVar "mctx") (PVar "cs")) (ERecordCreate "TcEnv" ((fa "teVars" (EVar "omEmpty")) (fa "teCtors" (EVar "cs")) (fa "teAlphaLets" (EListLit)) (fa "teIsLocal" (EVar "omEmpty")) (fa "teDyn" (EApp (EVar "dynFor") (EVar "mctx"))))))
(DTypeSig true "seedAlphaLets" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "seedAlphaLets" ((PVar "env") (PVar "n") (PVar "rhs")) (ERecordUpdate (EVar "env") ((fa "teAlphaLets" (EBinOp "::" (ETuple (EVar "n") (EApp (EVar "ALet") (EVar "rhs"))) (EFieldAccess (EVar "env") "teAlphaLets"))))))
(DTypeSig true "envAlphaLets" (TyFun (TyCon "TcEnv") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "AlphaBinder")))))
(DFunDef false "envAlphaLets" ((PVar "env")) (EFieldAccess (EVar "env") "teAlphaLets"))
(DTypeSig true "originMethodName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originMethodName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value"))))
(DTypeSig true "lookupIdxById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lookupIdxById" ((PVar "iface") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "ir") (PVar "mn")) (PVar "i")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mn") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodRowCanCarry" (TyFun (TyCon "MethodSchemeRow") (TyCon "Bool")))
(DFunDef false "methodRowCanCarry" ((PVar "row")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "identOriginOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin"))) (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "row") "msrTyparams"))) (EApp (EVar "methodArgs") (EFieldAccess (EVar "row") "msrType"))))))
(DTypeSig true "envVarType" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Mono")))))
(DFunDef false "envVarType" ((PVar "env") (PVar "x")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x"))) (ELam ((PVar "b")) (EMatch (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme") (arm (PCon "Forall" (PList) (PList) (PList) PWild PWild (PVar "ty")) () (EApp (EVar "Some") (EVar "ty"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "lookupRecordByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "RecordInfo")))))
(DFunDef false "lookupRecordByName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "spLookup") (EVar "None")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "lookupHeadRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))
(DFunDef false "lookupHeadRecord" ((PVar "mctx") (PVar "name") (PVar "origin")) (EApp (EApp (EApp (EVar "spLookup") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "origin")) (EVar "name"))) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))
(DTypeSig true "declParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "declParamKinds" ((PVar "gctx") (PVar "params") (PVar "anns")) (EApp (EApp (EMethodRef "map") (EApp (EVar "kindOfAnn") (EVar "gctx"))) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))
(DTypeSig true "padAnns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "padAnns" ((PList) PWild) (EListLit))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "rest"))))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PList)) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EListLit))))
(DTypeSig false "kindOfAnn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Kind"))))
(DFunDef false "kindOfAnn" ((PVar "gctx") (PCon "Some" (PVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")))
(DFunDef false "kindOfAnn" ((PVar "_gctx") (PCon "None")) (EVar "KType"))
(DTypeSig true "kindAnnSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindAnnSlots" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "::" (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EVar "b"))))
(DFunDef false "kindAnnSlots" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "kindAnnAtom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyCon "Kind"))))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindType")) (EVar "KType"))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindEffect")) (EVar "KRow"))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)) (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "b"))))
(DTypeSig true "kindOfParams" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Kind")))
(DFunDef false "kindOfParams" ((PList)) (EVar "KType"))
(DFunDef false "kindOfParams" ((PCons (PVar "k") (PVar "ks"))) (EApp (EApp (EVar "KArrow") (EVar "k")) (EApp (EVar "kindOfParams") (EVar "ks"))))
(DTypeSig true "kindParams" (TyFun (TyCon "Kind") (TyApp (TyCon "List") (TyCon "Kind"))))
(DFunDef false "kindParams" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "::" (EVar "d") (EApp (EVar "kindParams") (EVar "r"))))
(DFunDef false "kindParams" (PWild) (EListLit))
(DTypeSig true "kindTypeOnly" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindTypeOnly" ((PCon "KType")) (EVar "True"))
(DFunDef false "kindTypeOnly" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "&&" (EApp (EVar "kindTypeOnly") (EVar "d")) (EApp (EVar "kindTypeOnly") (EVar "r"))))
(DFunDef false "kindTypeOnly" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "False"))
(DTypeSig true "kindEq" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindEq" ((PCon "KType") (PCon "KType")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KRow") (PCon "KRow")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KAuth" (PVar "l1") (PVar "p1")) (PCon "KAuth" (PVar "l2") (PVar "p2"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "labelKey") (EVar "l1")) (EApp (EVar "labelKey") (EVar "l2"))) (EBinOp "==" (EVar "p1") (EVar "p2"))))
(DFunDef false "kindEq" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "d1")) (EVar "d2")) (EApp (EApp (EVar "kindEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindEq" (PWild PWild) (EVar "False"))
(DTypeSig true "kindClashes" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindClashes" ((PVar "got") (PVar "want")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "kindTypeOnly") (EVar "got")) (EApp (EVar "isNonEmptyL") (EApp (EVar "kindParams") (EVar "got")))) (EApp (EVar "kindTypeOnly") (EVar "want"))) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "got")) (EVar "want")))))
(DData Public "KindReads" () ((variant "KindReads" (ConNamed (field "krSlots" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))) ())
(DTypeSig true "kindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUses" ((PVar "reads") (PVar "vars") (PVar "pos") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) (PList)) () (EMatch (EVar "pos") (arm (PCon "Some" (PCon "KType")) () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EListLit (ETuple (EVar "v") (EVar "k")))) (arm (PCon "None") () (EListLit)))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EBinOp "::" (ETuple (EVar "v") (EApp (EVar "kindOfParams") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "argKindOf") (EFieldAccess (EVar "reads") "krHeads")) (EVar "vars"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "varSlots") (EVar "vars")) (EVar "v"))) (EVar "args")))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EIf (EApp (EApp (EVar "anyList") (EVar "takesPosition")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krSlots") (EVar "o")) (EVar "n")))) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "hd")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args"))))))
(DTypeSig false "varSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "varSlots" ((PVar "vars") (PVar "v")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) ((GBool (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EVar "kindParams") (EVar "k"))) (arm PWild () (EListLit))))
(DTypeSig false "argKindOf" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Ty") (TyCon "Kind")))))
(DFunDef false "argKindOf" ((PVar "heads") (PVar "vars") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "heads") (EVar "o")) (EVar "n")))) (EApp (EVar "listLen") (EVar "args")))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (EVar "KType")))) (arm PWild () (EVar "KType"))))
(DTypeSig false "leftUnapplied" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyCon "Int") (TyCon "Kind"))))
(DFunDef false "leftUnapplied" ((PVar "params") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "params")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "n") (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "kindTypeOnly") (EVar "k"))) (EVar "k") (EVar "KType")))))
(DTypeSig false "takesPosition" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "takesPosition" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "takesPosition" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" (PWild) (EVar "False"))
(DTypeSig false "kindUsesIn" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "constraintKindUses") (EVar "reads")) (EVar "vars"))) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "constraintKindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "constraintKindUses" ((PVar "reads") (PVar "vars") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "kindUsesAt" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesAt" ((PVar "reads") (PVar "vars") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "as2")))) (clause ((PList) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as2")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "varKindsOf" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "varKindsOf" ((PVar "reads") (PVar "declared") (PVar "items")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "first")) (EApp (EApp (EVar "carriesKind") (EVar "first")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "it")) (EApp (EVar "varArgNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))) (EApp (EApp (EApp (EApp (EApp (EVar "varKindsFix") (EVar "reads")) (EVar "declared")) (EVar "items")) (EApp (EVar "listLen") (EVar "first"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "carriesKind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "carriesKind" ((PVar "vars") (PVar "passed")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars"))))) (EVar "passed")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "passed")) (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "takesConstructor") (EApp (EVar "snd") (EVar "e"))))) (EVar "vars")))))
(DTypeSig false "takesConstructor" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesConstructor" ((PVar "k")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "kindParams") (EVar "k"))))
(DTypeSig false "varKindsFix" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))))
(DFunDef false "varKindsFix" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameVarKinds") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "varKindsRound" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "varKindsRound" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "vars")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "declared") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u")))))) (EVar "used"))) (EApp (EVar "joinedKinds") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u"))))) (EVar "used")))))))
(DTypeSig false "joinedKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))
(DFunDef false "joinedKinds" ((PList)) (EListLit))
(DFunDef false "joinedKinds" ((PCons (PTuple (PVar "v") (PVar "k")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "mine") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "v")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EApp (EMethodRef "fold") (EVar "kindJoin")) (EVar "k")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "mine")))) (EApp (EVar "joinedKinds") (EVar "others"))))))
(DTypeSig false "kindJoin" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Kind"))))
(DFunDef false "kindJoin" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindJoin") (EVar "d1")) (EVar "d2"))) (EApp (EApp (EVar "kindJoin") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindJoin" ((PCon "KType") (PVar "b")) (EVar "b"))
(DFunDef false "kindJoin" ((PAs "a" (POr (PCon "KRow") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) PWild) (EVar "a"))
(DTypeSig false "sameVarKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyCon "Bool"))))
(DFunDef false "sameVarKinds" ((PCons (PTuple (PVar "a") (PVar "ka")) (PVar "as2")) (PCons (PTuple (PVar "b") (PVar "kb")) (PVar "bs"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "kindEq") (EVar "ka")) (EVar "kb"))) (EApp (EApp (EVar "sameVarKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameVarKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameVarKinds" (PWild PWild) (EVar "False"))
(DTypeSig false "varArgNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNames" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "argHeadVar")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "varArgNamesIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EVar "varArgNamesIn") (EVar "hd")) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "args"))))))
(DTypeSig false "argHeadVar" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argHeadVar" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) PWild) () (EListLit (EVar "v"))) (arm PWild () (EListLit))))
(DTypeSig false "varArgNamesIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNamesIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "varArgNames") (EVar "a")) (EApp (EVar "varArgNames") (EVar "b"))))
(DFunDef false "varArgNamesIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "ts")))
(DFunDef false "varArgNamesIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" (PWild) (EListLit))
(DTypeSig false "constraintHeadsIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EVar "constraintHeadsIn") (EVar "t"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "constraintHeadsIn")) (EVar "ts")))
(DFunDef false "constraintHeadsIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "kindHasArrow" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindHasArrow" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EApp (EVar "kindTypeOnly") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))
(DFunDef false "kindHasArrow" (PWild) (EVar "False"))
(DData Private "KindHead" () ((variant "KindHead" (ConPos (TyCon "TabKey") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Ty"))))) ())
(DTypeSig false "kindHeadsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadsOf" ((PVar "gctx") (PVar "ds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EApp (EVar "kindPublicDataDecl") (EVar "d"))) (EVar "d")))) (EVar "ds")))
(DTypeSig false "kindHeadOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadOf" ((PVar "gctx") (PVar "pub") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldTys")) (EVar "vs"))))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EListLit (EVar "fty"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "KindHead") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "pub")) (EVar "ps")) (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (EListLit (EVar "rhs"))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declaredParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))))))
(DFunDef false "declaredParamKinds" ((PVar "gctx") (PVar "ps") (PVar "ks")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "kindAnnAtom") (EVar "gctx")))) (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "ks"))))
(DTypeSig true "declKindsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declKindsIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "snd"))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EVar "somes") (EApp (EApp (EApp (EVar "declKindsIn") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesPublicIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesPublicIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCon "Some" (PTuple (PCon "True") (PVar "entry"))) () (EApp (EVar "Some") (EVar "entry"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig false "declKindsSolved" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "declKindsSolved" ((PVar "gctx") (PVar "known") (PVar "ds")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))) (DoLet false false (PVar "arrows") (EIf (EApp (EApp (EVar "anyList") (EVar "kindHeadInfers")) (EVar "heads")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EListLit))) (DoLet false false (PVar "others") (EIf (EApp (EVar "kindHeadsPassHeads") (EVar "heads")) (EApp (EVar "tabNameIndex") (EVar "known")) (EVar "omEmpty"))) (DoLet false false (PVar "start") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "kindHeadStart"))) (EVar "heads"))) (DoLet false false (PVar "solved") (EApp (EApp (EApp (EApp (EApp (EVar "kindsFixpoint") (EVar "arrows")) (EVar "others")) (EVar "heads")) (EApp (EVar "listLen") (EVar "ds"))) (EVar "start"))) (DoExpr (EApp (EApp (EVar "withPublicity") (EVar "heads")) (EVar "solved")))))
(DTypeSig true "declKindsReadKnown" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "declKindsReadKnown" ((PVar "gctx") (PVar "ds")) (EApp (EVar "kindHeadsPassHeads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))))
(DTypeSig false "kindHeadsPassHeads" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyCon "Bool")))
(DFunDef false "kindHeadsPassHeads" ((PVar "heads")) (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EMatch (EVar "h") (arm (PCon "Some" (PCon "KindHead" PWild PWild PWild PWild (PVar "uses"))) () (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "uses"))) (arm (PCon "None") () (EVar "False"))))) (EVar "heads")))
(DTypeSig false "passesHead" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHead" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isHeadArg")) (EVar "args")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "passesHeadIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "passesHeadIn") (EVar "hd")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args"))))))
(DTypeSig false "isHeadArg" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isHeadArg" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "passesHeadIn" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHeadIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "passesHead") (EVar "a")) (EApp (EVar "passesHead") (EVar "b"))))
(DFunDef false "passesHeadIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "ts")))
(DFunDef false "passesHeadIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" (PWild) (EVar "False"))
(DTypeSig false "kindHeadStart" (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindHeadStart" ((PCon "KindHead" (PVar "key") PWild PWild (PVar "declared") PWild)) (ETuple (EVar "key") (EApp (EApp (EMethodRef "map") (EApp (EVar "optionOr") (EVar "KType"))) (EVar "declared"))))
(DTypeSig false "withPublicity" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "withPublicity" ((PCons (PCon "Some" (PCon "KindHead" PWild (PVar "pub") PWild PWild PWild)) (PVar "hs")) (PCons (PCon "Some" (PVar "e")) (PVar "es"))) (EBinOp "::" (EApp (EVar "Some") (ETuple (EVar "pub") (EVar "e"))) (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" ((PCons PWild (PVar "hs")) (PCons PWild (PVar "es"))) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" (PWild PWild) (EListLit))
(DTypeSig false "kindsFixpoint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "kindsFixpoint" ((PVar "arrows") (PVar "others") (PVar "heads") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tabNameIndex") (EBinOp "++" (EApp (EVar "somes") (EVar "cur")) (EVar "arrows")))) (DoLet false false (PVar "reads") (ERecordCreate "KindReads" ((fa "krSlots" (EApp (EVar "headKindsIn") (EVar "table"))) (fa "krHeads" (ELam ((PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "table")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "headKindsIn") (EVar "others")) (EVar "o")) (EVar "n")))))) (fa "krIfaces" (ELam (PWild PWild) (EVar "None")))))) (DoLet false false (PVar "next") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "kindHeadRound") (EVar "reads")))) (EVar "heads"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameKindRows") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "kindHeadInfers" (TyFun (TyApp (TyCon "Option") (TyCon "KindHead")) (TyCon "Bool")))
(DFunDef false "kindHeadInfers" ((PCon "None")) (EVar "False"))
(DFunDef false "kindHeadInfers" ((PCon "Some" (PCon "KindHead" PWild PWild PWild (PVar "declared") PWild))) (EApp (EApp (EVar "anyList") (EVar "isNone")) (EVar "declared")))
(DTypeSig false "kindHeadRound" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "kindHeadRound" ((PVar "reads") (PCon "KindHead" (PVar "key") PWild (PVar "ps") (PVar "declared") (PVar "uses"))) (EIf (EApp (EApp (EVar "anyList") (EVar "isNone")) (EVar "declared")) (ETuple (EVar "key") (EApp (EApp (EApp (EVar "paramKindsFrom") (EApp (EApp (EApp (EApp (EVar "kindEvidence") (EVar "reads")) (EVar "ps")) (EVar "declared")) (EVar "uses"))) (EVar "ps")) (EVar "declared"))) (ETuple (EVar "key") (EApp (EApp (EApp (EVar "paramKindsFrom") (EListLit)) (EVar "ps")) (EVar "declared")))))
(DTypeSig false "kindEvidence" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindEvidence" ((PVar "reads") (PVar "ps") (PVar "declared") (PVar "uses")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "kindHasArrow") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "declared"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EVar "uses")))))
(DTypeSig false "declaredPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "declaredPairs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds"))))
(DFunDef false "declaredPairs" ((PCons PWild (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds")))
(DFunDef false "declaredPairs" (PWild PWild) (EListLit))
(DTypeSig true "headKindsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "headKindsIn" ((PVar "index") (PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EMethodRef "index")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EVar "builtinParamKinds") (EVar "o")) (EVar "n")))))
(DTypeSig true "builtinParamKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "builtinParamKinds" ((PCon "OriginBuiltin") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")))) (EApp (EVar "Some") (EListLit (EVar "KType"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "KType"))) (ERangeList (ELit (LInt 1)) (EVar "k") true)))) (arm (PCon "None") () (EApp (EVar "Some") (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "builtinParamKinds" (PWild PWild) (EVar "None"))
(DTypeSig true "tabNameIndex" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))))))
(DFunDef false "tabNameIndex" ((PVar "rows")) (EApp (EApp (EVar "tabNameIndexOnto") (EVar "rows")) (EVar "omEmpty")))
(DTypeSig true "tabNameIndexOnto" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))))))
(DFunDef false "tabNameIndexOnto" ((PVar "rows") (PVar "index0")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PVar "row")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "row")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EMethodRef "index"))))) (EMethodRef "index")))))) (EVar "index0")) (EApp (EVar "reverseL") (EVar "rows"))))
(DTypeSig true "tabNameLookup" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyVar "v")))) (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyVar "v")))))
(DFunDef false "tabNameLookup" ((PVar "index") (PVar "key")) (EApp (EApp (EVar "lookupTab") (EVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "tabKeyName") (EVar "key"))) (EMethodRef "index")))))
(DTypeSig true "aliasTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyCon "AliasTable")))
(DFunDef false "aliasTable" ((PVar "rows")) (ERecordCreate "AliasTable" ((fa "atRows" (EVar "rows")) (fa "atByName" (EApp (EVar "tabNameIndex") (EVar "rows"))) (fa "atRowLed" (EApp (EApp (EVar "anyList") (EVar "rowLedAlias")) (EVar "rows"))))))
(DTypeSig false "rowLedAlias" (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyCon "Bool")))
(DFunDef false "rowLedAlias" ((PTuple PWild (PTuple PWild (PCon "TyEffect" PWild PWild PWild)))) (EVar "True"))
(DFunDef false "rowLedAlias" (PWild) (EVar "False"))
(DTypeSig true "aliasTableWith" (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyFun (TyCon "AliasTable") (TyCon "AliasTable"))))
(DFunDef false "aliasTableWith" ((PVar "row") (PVar "table")) (ERecordCreate "AliasTable" ((fa "atRows" (EBinOp "::" (EVar "row") (EFieldAccess (EVar "table") "atRows"))) (fa "atByName" (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "row"))) (EFieldAccess (EVar "table") "atByName"))) (fa "atRowLed" (EBinOp "||" (EApp (EVar "rowLedAlias") (EVar "row")) (EFieldAccess (EVar "table") "atRowLed"))))))
(DTypeSig true "aliasRow" (TyFun (TyCon "AliasTable") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "aliasRow" ((PVar "table") (PVar "key")) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EVar "table") "atByName")) (EVar "key")))
(DTypeSig true "appliedKinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "appliedKinds" ((PVar "index") (PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EMethodRef "index")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EVar "kinds"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramKindsFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons PWild (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "ev"))) (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" (PWild PWild PWild) (EListLit))
(DTypeSig false "sameKindRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "Bool"))))
(DFunDef false "sameKindRows" ((PCons (PCon "Some" (PTuple PWild (PVar "a"))) (PVar "as2")) (PCons (PCon "Some" (PTuple PWild (PVar "b"))) (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindsEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameKindRows" ((PCons (PCon "None") (PVar "as2")) (PCons (PCon "None") (PVar "bs"))) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs")))
(DFunDef false "sameKindRows" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameKindRows" (PWild PWild) (EVar "False"))
(DTypeSig true "kindsEq" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "kindsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "kindsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "kindsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "kindsEq" (PWild PWild) (EVar "False"))
(DTypeSig true "anyKRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "anyKRow" ((PList)) (EVar "False"))
(DFunDef false "anyKRow" ((PCons (PCon "KRow") PWild)) (EVar "True"))
(DFunDef false "anyKRow" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyKRow") (EVar "rest")))
(DTypeSig true "kindIsIndex" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsIndex" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "kindIsIndex" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig true "declGradedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScope" ((PVar "gctx") (PVar "ps0") (PVar "anns0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps")) (PList)) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "p") (EVar "ps"))) (EListLit (EVar "None")))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EApp (EApp (EApp (EVar "declGradedScopeAdd") (EVar "p")) (EApp (EApp (EVar "declaredSlotKinds") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns")))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "anns0"))))
(DTypeSig false "declaredSlotKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "declaredSlotKinds" ((PVar "gctx") (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b")))) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "declaredSlotKinds" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "ifaceParamKindsDecl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "gctx") PWild (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b"))) PWild PWild PWild) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "_gctx") (PVar "reads") PWild (PVar "p") (PVar "supers") (PVar "methods")) (EBlock (DoLet false false (PVar "uses") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "superParamKinds") (EFieldAccess (EVar "reads") "krIfaces")) (EVar "p"))) (EVar "supers")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "methodParamKind") (EVar "reads")) (EVar "p"))) (EVar "methods")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "kindHasArrow")) (EVar "uses")) (arm (PCons (PVar "k") (PVar "ks")) () (EApp (EVar "kindParams") (EApp (EApp (EApp (EMethodRef "fold") (EVar "kindJoin")) (EVar "k")) (EVar "ks")))) (arm (PList) () (EListLit))))))
(DTypeSig false "methodParamKind" (TyFun (TyCon "KindReads") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "methodParamKind" ((PVar "reads") (PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty"))))) (arm (PCon "Some" (PVar "k")) () (EListLit (EVar "k"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superParamKinds" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "superParamKinds" ((PVar "ifaces") (PVar "p") (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps")) (rf "superOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "ifaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "pk")) (EBinOp "==" (EApp (EVar "fst") (EVar "pk")) (EVar "p")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "declGradedScopeAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScopeAdd" ((PVar "p") (PVar "kinds") (PVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "kinds")) (EBinOp "::" (ETuple (EVar "p") (EVar "kinds")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceParamKindsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceParamKindsOf" ((PVar "p") (PVar "methods")) (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ifaceMethodVarApps") (EVar "p"))) (EVar "methods")) (arm (PList) () (EListLit)) (arm (PAs "apps" (PCons (PTuple (PVar "args0") PWild) PWild)) () (EApp (EApp (EApp (EVar "ifaceSlotKinds") (EApp (EVar "listLen") (EVar "args0"))) (ELit (LInt 0))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "listLen") (EVar "args0"))))) (EVar "apps"))))))
(DTypeSig false "ifaceMethodVarApps" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodVarApps" ((PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EBlock (DoLet false false (PVar "tails") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EVar "mty")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "args")) (ETuple (EVar "args") (EVar "tails")))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "mty"))))))
(DTypeSig false "ifaceSlotKinds" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "ifaceSlotKinds" ((PVar "arity") (PVar "i0") (PVar "apps")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EIf (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "apps")) (EVar "KRow") (EVar "KType")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "anySlotIsRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "anySlotIsRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anySlotIsRow" ((PVar "i") (PCons (PTuple (PVar "args") (PVar "tails")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthTy") (EVar "i")) (EVar "args")) (arm (PCon "Some" (PCon "TyVar" (PVar "n"))) () (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tails")) (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))))
(DTypeSig false "varHeadApps" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "sp") (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "varHeadHere") (EVar "p")) (EApp (EVar "fst") (EVar "sp"))) (EApp (EVar "snd") (EVar "sp"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EApp (EVar "snd") (EVar "sp")))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "b"))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EVar "ts")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "varHeadHere" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "varHeadHere" ((PVar "p") (PCon "TyVar" (PVar "h")) (PVar "args")) (EIf (EBinOp "==" (EVar "h") (EVar "p")) (EListLit (EVar "args")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "varHeadHere" (PWild PWild PWild) (EListLit))
(DTypeSig true "funClausePair" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClausePair" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "foldFunClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "b")))))
(DFunDef false "foldFunClauses" ((PVar "step") (PVar "end") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "end")) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EApp (EApp (EApp (EMethodRef "foldRight") (EApp (EVar "letClauses") (EVar "step"))) (EApp (EVar "go") (EVar "rest"))) (EVar "binds"))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "letClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyCon "LetBind") (TyFun (TyVar "b") (TyVar "b")))))
(DFunDef false "letClauses" ((PVar "step") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "end")) (ELetGroup ((lgb "clause" (clause ((PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest")) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EVar "rest"))))) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "clause")) (EVar "end")) (EVar "clauses"))))
(DTypeSig true "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "funDefs" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "methodArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgs" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgs") (EVar "b"))))
(DFunDef false "methodArgs" (PWild) (EListLit))
(DTypeSig true "anyArgMentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))
(DFunDef false "anyArgMentions" (PWild (PList)) (EVar "False"))
(DFunDef false "anyArgMentions" ((PVar "typarams") (PCons (PVar "ty") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EVar "argMentions") (EVar "typarams")) (EVar "ty")) (EApp (EApp (EVar "anyArgMentions") (EVar "typarams")) (EVar "rest"))))
(DTypeSig false "constraintSlotDispatchVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintSlotDispatchVar" ((PVar "typarams") (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "removeAllS") (EVar "typarams")) (EVar "vars")) (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EMatch (EVar "vars") (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EListLit))))))))
(DTypeSig false "headTabIs" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "headTabIs" ((PCon "Some" (PVar "hk")) (PVar "goal")) (EBinOp "==" (EApp (EVar "dispHeadTab") (EVar "hk")) (EVar "goal")))
(DFunDef false "headTabIs" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "headTabEq" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyCon "Bool"))))
(DFunDef false "headTabEq" ((PVar "hd") (PCon "Some" (PVar "goal"))) (EApp (EApp (EVar "headTabIs") (EVar "hd")) (EVar "goal")))
(DFunDef false "headTabEq" ((PCon "None") (PCon "None")) (EVar "True"))
(DFunDef false "headTabEq" ((PCon "Some" PWild) (PCon "None")) (EVar "False"))
(DTypeSig false "headTabOf" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "Option") (TyCon "TabKey"))))
(DFunDef false "headTabOf" ((PCon "None")) (EVar "None"))
(DFunDef false "headTabOf" ((PCon "Some" (PVar "hk"))) (EApp (EVar "Some") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig true "ieImplExistsForHeadOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "HeadKey") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieImplExistsForHeadOf" ((PVar "mctx") (PVar "env") (PVar "name") (PVar "hk") (PVar "admitted")) (EApp (EApp (EApp (EApp (EApp (EVar "ieImplExistsForHeadGo") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "ieHeadRows") (EApp (EVar "Some") (EVar "hk"))) (EVar "env"))) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name"))) (EApp (EVar "dispHeadTab") (EVar "hk"))) (EVar "admitted")))
(DTypeSig false "ieImplExistsForHeadGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieImplExistsForHeadGo" ((PVar "gctx") (PVar "xs0") (PVar "name") (PVar "goal") (PVar "admitted")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild)) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "headTabIs") (EApp (EVar "univReceiverTag") (EVar "tys"))) (EVar "goal")) (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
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
(DTypeSig false "requiredMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "requiredMethodNames" ((PList)) (EListLit))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild (PCon "None") PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "requiredMethodNames") (EVar "rest"))))
(DFunDef false "requiredMethodNames" ((PCons (PCon "IfaceMethod" PWild PWild (PCon "Some" PWild) PWild) (PVar "rest"))) (EApp (EVar "requiredMethodNames") (EVar "rest")))
(DTypeSig true "recordCandInfo" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "RecordInfo")))
(DFunDef false "recordCandInfo" ((PTuple PWild PWild (PVar "ri"))) (EVar "ri"))
(DTypeSig true "ceRowIfaceName" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowIfaceName" ((PVar "r")) (EMatch (EApp (EVar "ceRowIface") (EVar "r")) (arm (PRec "IfaceRef" ((rf "irName" (PVar "n"))) true) () (EVar "n"))))
(DTypeSig true "ceRowDoneKey" (TyFun (TyCon "CeRow") (TyCon "String")))
(DFunDef false "ceRowDoneKey" ((PVar "r")) (EApp (EVar "regKeyRender") (EApp (EVar "ceRowKey") (EVar "r"))))
(DTypeSig true "implMethodNameTc" (TyFun (TyCon "ImplMethod") (TyCon "String")))
(DFunDef false "implMethodNameTc" ((PCon "ImplMethod" (PVar "n") PWild PWild)) (EVar "n"))
(DTypeSig false "keyEntryIdx" (TyFun (TyCon "KeyEntry") (TyCon "Int")))
(DFunDef false "keyEntryIdx" ((PCon "KeyEntry" PWild PWild PWild PWild PWild PWild PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "headBucketKey" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyCon "RegKey")))
(DFunDef false "headBucketKey" ((PCon "None")) (EVar "headlessBucketKey"))
(DFunDef false "headBucketKey" ((PCon "Some" (PVar "hk"))) (EApp (EVar "regKeyOfTab") (EApp (EVar "dispHeadTab") (EVar "hk"))))
(DTypeSig false "headlessBucketKey" (TyCon "RegKey"))
(DFunDef false "headlessBucketKey" () (EApp (EVar "regKeyNTab") (EListLit)))
(DTypeSig false "implKeyTc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "implKeyTc" ((PVar "iface") (PVar "tys")) (EApp (EApp (EApp (EApp (EVar "implRouteKeyWord") (EVar "OriginUnresolved")) (EVar "iface")) (EVar "tys")) (EVar "None")))
(DTypeSig false "mergeByDeclIdx" (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyFun (TyApp (TyCon "List") (TyCon "KeyEntry")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "mergeByDeclIdx" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "mergeByDeclIdx" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "mergeByDeclIdx" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EApp (EVar "keyEntryIdx") (EVar "x")) (EApp (EVar "keyEntryIdx") (EVar "y"))) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "mergeByDeclIdx") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "mergeByDeclIdx") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "keyEntryOfRow" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "KeyEntry"))))
(DFunDef false "keyEntryOfRow" ((PCon "ImplRow" PWild (PVar "inst") (PVar "ir") (PVar "tys") (PVar "reqs") (PVar "ms") PWild)) (EMatch (EVar "tys") (arm (PCons (PVar "headTy") PWild) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "KeyEntry") (EVar "ms")) (EApp (EVar "headTyconTy") (EVar "headTy"))) (EVar "headTy")) (EApp (EApp (EVar "implKeyTc") (EFieldAccess (EVar "ir") "irName")) (EVar "tys"))) (EFieldAccess (EVar "ir") "irName")) (EVar "tys")) (EVar "reqs")) (EApp (EVar "instRefSeq") (EVar "inst"))))) (arm (PList) () (EListLit))))
(DTypeSig false "ieRowHeadMatches" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "ieRowHeadMatches" ((PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "goals")) (EApp (EApp (EApp (EVar "entryHeadMatches") (EVar "headTy")) (EVar "tys")) (EVar "goals")))
(DFunDef false "ieRowHeadMatches" ((PList) PWild) (EVar "False"))
(DTypeSig true "ieRowIfaceMatches" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "ieRowIfaceMatches" ((PVar "ir") (PVar "iface")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")))
(DTypeSig true "ieEntriesForGoals" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "ieEntriesForGoals" ((PVar "xs0") (PVar "goals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (PVar "rest"))) (EIf (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals")) (EBinOp "++" (EApp (EVar "keyEntryOfRow") (EVar "r")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ieEntriesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry"))))))))
(DFunDef false "ieEntriesForMethod" ((PVar "gctx") (PVar "xs0") (PVar "name") (PVar "admitted") (PVar "goals")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PAs "r" (PCon "ImplRow" PWild PWild (PVar "ir") (PVar "tys") PWild (PVar "ms") PWild)) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "ieRowAdmittedBy") (EVar "ir")) (EVar "admitted")) (EApp (EApp (EVar "ieRowHeadMatches") (EVar "tys")) (EVar "goals"))) (EApp (EApp (EApp (EApp (EApp (EVar "ieRowAnswersMethod") (EVar "gctx")) (EVar "r")) (EVar "ms")) (EVar "name")) (EVar "admitted"))) (EBinOp "++" (EApp (EVar "keyEntryOfRow") (EVar "r")) (EApp (EVar "go") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "ieRowAnswersMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyCon "Bool")))))))
(DFunDef false "ieRowAnswersMethod" ((PVar "_gctx") PWild (PVar "ms") (PVar "name") (PCon "None")) (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")))
(DFunDef false "ieRowAnswersMethod" ((PVar "gctx") (PVar "r") (PVar "ms") (PVar "name") (PCon "Some" PWild)) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "name")) (EVar "ms")) (EApp (EApp (EApp (EVar "ieRowInheritsDefault") (EVar "gctx")) (EVar "r")) (EVar "name"))))
(DTypeSig false "ieRowInheritsDefault" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplRow") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "ieRowInheritsDefault" ((PVar "gctx") (PVar "r") (PVar "name")) (EBlock (DoLet false false (PTuple (PVar "iface") PWild PWild) (EApp (EVar "ieRowTriple") (EVar "r"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (EApp (EVar "ieRowOrd") (EVar "r"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deIfaces")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "ceRow")) () (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowMethodNames") (EVar "ceRow"))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "ceRowRequired") (EVar "ceRow"))))))))))
(DTypeSig true "ieCandidatesForIface" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))))
(DFunDef false "ieCandidatesForIface" ((PVar "env") (PVar "hd") (PVar "iface") (PVar "goals")) (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EVar "ieEntriesForGoals") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (EVar "goals")))))
(DTypeSig false "candidatesUnder" (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyApp (TyCon "List") (TyCon "KeyEntry"))) (TyApp (TyCon "List") (TyCon "KeyEntry")))))
(DFunDef false "candidatesUnder" ((PCon "None") (PVar "entriesUnder")) (EApp (EVar "entriesUnder") (EVar "None")))
(DFunDef false "candidatesUnder" ((PVar "hd") (PVar "entriesUnder")) (EApp (EApp (EVar "mergeByDeclIdx") (EApp (EVar "entriesUnder") (EVar "hd"))) (EApp (EVar "entriesUnder") (EVar "None"))))
(DTypeSig true "ieCandidatesForMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "HeadKey")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "KeyEntry")))))))))
(DFunDef false "ieCandidatesForMethod" ((PVar "gctx") (PVar "env") (PVar "hd") (PVar "name") (PVar "admitted") (PVar "goals")) (EBlock (DoLet false true (PVar "rowsAt") (ELam ((PVar "h")) (EMatch (EVar "admitted") (arm (PCon "Some" (PList (PVar "iface"))) () (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "h")) (EVar "iface"))) (arm PWild () (EApp (EApp (EVar "ieHeadRows") (EVar "h")) (EVar "env")))))) (DoExpr (EApp (EApp (EVar "candidatesUnder") (EVar "hd")) (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EApp (EVar "ieEntriesForMethod") (EVar "gctx")) (EApp (EVar "rowsAt") (EVar "h"))) (EVar "name")) (EVar "admitted")) (EVar "goals")))))))
(DTypeSig true "ieRowOfEntry" (TyFun (TyCon "ImplEnv") (TyFun (TyApp (TyCon "Option") (TyCon "KeyEntry")) (TyApp (TyCon "Option") (TyCon "ImplRow")))))
(DFunDef false "ieRowOfEntry" (PWild (PCon "None")) (EVar "None"))
(DFunDef false "ieRowOfEntry" ((PVar "env") (PCon "Some" (PCon "KeyEntry" PWild (PVar "hd") PWild PWild PWild PWild PWild (PVar "idx")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "ieRowWithSeq") (EApp (EApp (EVar "mregLookupK") (EApp (EVar "headBucketKey") (EVar "hd"))) (EFieldAccess (EVar "env") "ieByHead"))) (EVar "idx"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EVar "ieInScope") (EFieldAccess (EVar "env") "ieScope")) (EApp (EVar "ieRowOrd") (EVar "row"))) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "ieRowWithSeq" (TyFun (TyApp (TyCon "List") (TyCon "ImplRow")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "ImplRow")))))
(DFunDef false "ieRowWithSeq" ((PList) PWild) (EVar "None"))
(DFunDef false "ieRowWithSeq" ((PCons (PAs "r" (PCon "ImplRow" PWild (PVar "inst") PWild PWild PWild PWild PWild)) (PVar "rest")) (PVar "s")) (EIf (EBinOp "==" (EApp (EVar "instRefSeq") (EVar "inst")) (EVar "s")) (EApp (EVar "Some") (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "ieRowWithSeq") (EVar "rest")) (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ieRowHeadTriple" (TyFun (TyApp (TyCon "Option") (TyCon "ImplRow")) (TyApp (TyCon "Option") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require"))))))
(DFunDef false "ieRowHeadTriple" ((PCon "None")) (EVar "None"))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" (PCon "ImplRow" PWild PWild PWild (PAs "tys" (PCons (PVar "headTy") PWild)) (PVar "reqs") PWild PWild))) (EApp (EVar "Some") (ETuple (EVar "headTy") (EVar "tys") (EVar "reqs"))))
(DFunDef false "ieRowHeadTriple" ((PCon "Some" PWild)) (EVar "None"))
(DTypeSig false "oblIfaceKeys" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "oblIfaceKeys" ((PVar "ir")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irName"))) (DoExpr (EMatch (EApp (EVar "oblIfaceKey") (EVar "ir")) (arm (PCon "TkBare" PWild PWild) () (EListLit (EVar "bare"))) (arm (PVar "ident") () (EListLit (EVar "ident") (EVar "bare")))))))
(DTypeSig true "oblIfaceKey" (TyFun (TyCon "IfaceRef") (TyCon "TabKey")))
(DFunDef false "oblIfaceKey" ((PVar "ir")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "dispHeadTab" (TyFun (TyCon "HeadKey") (TyCon "TabKey")))
(DFunDef false "dispHeadTab" ((PVar "hk")) (EApp (EApp (EVar "TkBare") (EVar "NsType")) (EApp (EVar "headKeyTag") (EVar "hk"))))
(DTypeSig false "univReceiverTag" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadKey"))))
(DFunDef false "univReceiverTag" ((PCons (PVar "headTy") PWild)) (EApp (EVar "headTyconTy") (EVar "headTy")))
(DFunDef false "univReceiverTag" ((PList)) (EVar "None"))
(DTypeSig true "ieRowOfIface" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "ImplRow") (TyCon "Bool"))))
(DFunDef false "ieRowOfIface" ((PVar "iface") (PCon "ImplRow" PWild PWild (PVar "ir") PWild PWild PWild PWild)) (EApp (EApp (EVar "ieRowIfaceMatches") (EVar "ir")) (EVar "iface")))
(DTypeSig true "ieRowTys" (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "ieRowTys" ((PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild)) (EVar "tys"))
(DTypeSig true "methodLevelConstraintVarNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "constraintSlotDispatchVar") (EVar "typarams"))) (EVar "cs")) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t"))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t")))
(DFunDef false "methodLevelConstraintVarNames" (PWild PWild) (EListLit))
(DTypeSig true "removeAllS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeAllS" ((PVar "drop") (PVar "xs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "drop"))))) (EVar "xs")))
(DTypeSig true "ceMethodTyAt" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "ClassEnv") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "ceMethodTyAt" ((PVar "iface") (PVar "mname") (PVar "cur") (PVar "ce")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EVar "ce"))) (ELam ((PVar "row")) (EApp (EApp (EApp (EVar "ceMethodTyIn") (EApp (EVar "ceRowTyparams") (EVar "row"))) (EVar "mname")) (EApp (EVar "ceRowMethods") (EVar "row"))))))))
(DTypeSig false "ceMethodTyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "ceMethodTyIn" ((PVar "typarams") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "name") (PVar "mty") (PVar "scope")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "name") (EVar "mname")) (EApp (EVar "Some") (ETuple (EVar "typarams") (EVar "mty") (EVar "scope"))) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "sameIfaceDecl" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sameIfaceDecl" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "oblIfaceKey") (EVar "a"))) (EApp (EVar "oblIfaceKey") (EVar "b"))))
(DTypeSig true "legacyMethodSchemes" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))
(DFunDef false "legacyMethodSchemes" ((PList)) (EListLit))
(DFunDef false "legacyMethodSchemes" ((PCons (PVar "row") (PVar "rest"))) (EBinOp "::" (ETuple (EFieldAccess (EVar "row") "msrName") (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "legacyMethodSchemes") (EVar "rest"))))
(DTypeSig true "methodSlotKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodSlotKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyRender") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "method"))))
(DTypeSig true "envFor" (TyFun (TyCon "ModuleCtx") (TyCon "TcEnv")))
(DFunDef false "envFor" ((PVar "mctx")) (EApp (EApp (EVar "withCtors") (EVar "mctx")) (EVar "builtinCtors")))
(DTypeSig true "namesToSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "namesToSet" ((PVar "names") (PVar "m")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "m")))
(DTypeSig true "ieHeadCandidateExists" (TyFun (TyCon "ImplEnv") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "HeadKey") (TyCon "Bool")))))
(DFunDef false "ieHeadCandidateExists" ((PVar "env") (PVar "iface") (PVar "hk")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EApp (EVar "Some") (EVar "hk"))) (EVar "iface"))) (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "ieIfaceHeadRows") (EVar "env")) (EVar "None")) (EVar "iface")))))
(DTypeSig true "ifaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PList)) (EListLit))
(DFunDef false "ifaceMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "ifaceMethodNames") (EVar "rest"))))
(DTypeSig true "publicDataDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "publicDataDecl" ((PVar "d")) (EBinOp "||" (EBinOp "||" (EApp (EVar "declExportsCtors") (EVar "d")) (EApp (EApp (EVar "declExportsIn") (EVar "nsInterfaces")) (EVar "d"))) (EApp (EVar "aliasOrImplPub") (EVar "d"))))
(DTypeSig false "aliasOrImplPub" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "aliasOrImplPub" ((PRec "DImpl" ((rf "pub" (PCon "True"))) true)) (EVar "True"))
(DFunDef false "aliasOrImplPub" ((PAs "d" (PRec "DTypeAlias" () true))) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")))
(DFunDef false "aliasOrImplPub" (PWild) (EVar "False"))
(DTypeSig true "publicDataDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "publicDataDecls" ((PVar "decls")) (EApp (EApp (EVar "filterList") (EVar "publicDataDecl")) (EVar "decls")))
(DTypeSig true "kindPublicDataDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "kindPublicDataDecl" ((PVar "d")) (EApp (EApp (EVar "declExportsIn") (EVar "nsTypes")) (EVar "d")))
(DTypeSig true "ordinaryEnvBinding" (TyFun (TyCon "Scheme") (TyCon "EnvBinding")))
(DFunDef false "ordinaryEnvBinding" ((PVar "scheme")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EVar "scheme"))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig false "ordinaryValueScheme" (TyFun (TyCon "Scheme") (TyCon "ValueScheme")))
(DFunDef false "ordinaryValueScheme" ((PVar "scheme")) (ERecordCreate "ValueScheme" ((fa "vsScheme" (EVar "scheme")) (fa "vsDeclared" (EVar "None")))))
(DTypeSig true "methodEnvBinding" (TyFun (TyCon "MethodSchemeRow") (TyCon "EnvBinding")))
(DFunDef false "methodEnvBinding" ((PVar "row")) (ERecordCreate "EnvBinding" ((fa "ebValue" (EApp (EVar "ordinaryValueScheme") (EFieldAccess (EVar "row") "msrScheme"))) (fa "ebMethodRow" (EApp (EVar "Some") (EVar "row"))) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))
(DTypeSig true "lookupMethodRowById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "lookupMethodRowById" ((PVar "iface") (PVar "n") (PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "n"))) (EVar "rows"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "methodRowKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "RegKey"))))
(DFunDef false "methodRowKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EVar "TkBare") (EVar "NsMethod")) (EVar "method")))))
(DTypeSig true "methodRowsByIdentity" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")))))
(DFunDef false "methodRowsByIdentity" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "methodRowsByIdentity" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EVar "methodRowCanCarry") (EVar "row"))) (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodRowKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EVar "regLookupK") (EVar "key")) (EVar "acc")) (arm (PCon "Some" PWild) () (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "regInsertK") (EVar "key")) (EVar "row")) (EVar "acc"))))) (DoExpr (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc2"))))))
(DTypeSig true "importedBindings" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importedBindings" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "memberBinding")) (EVar "ms"))))
(DFunDef false "importedBindings" ((PCon "UseWild" PWild)) (EVar "None"))
(DFunDef false "importedBindings" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "Some") (EListLit (EApp (EVar "selfBinding") (EApp (EVar "lastComponent") (EVar "ns"))))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EListLit)) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "importedBindings" ((PCon "UseAlias" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DTypeSig false "memberBinding" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBinding" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig false "declMethodIdentsUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "declMethodIdentsUnder" ((PVar "view") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declMethodIdentsOf") (EVar "view"))) (EVar "decls")))
(DTypeSig false "declMethodIdentsOf" (TyFun (TyCon "ExportView") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "declMethodIdentsOf" ((PVar "view") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declMethodIdentsOf") (EVar "view")) (EVar "d")))
(DFunDef false "declMethodIdentsOf" ((PVar "view") (PRec "DInterface" ((rf "pub" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EBlock (DoLet false false (PVar "shown") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EVar "pub")) (arm (PCon "FullView") () (EVar "True")))) (DoExpr (EIf (EVar "shown") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EVar "ifaceMethodIdentPair") (EVar "ifaceOrigin")) (EVar "m")))) (EVar "methods")) (EListLit)))))
(DFunDef false "declMethodIdentsOf" (PWild PWild) (EListLit))
(DTypeSig false "ifaceMethodIdentPair" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "ifaceMethodIdentPair" ((PVar "origin") (PCon "IfaceMethod" (PVar "mname") PWild PWild PWild)) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EVar "origin")) (EVar "mname")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "i")) () (EListLit (ETuple (EVar "mname") (EVar "i"))))))
(DTypeSig false "reexportedMethodIdentsOf" (TyFun (TyCon "MethodEnv") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "reexportedMethodIdentsOf" ((PVar "env") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "env") "meExports")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "reexportRenamed") (EVar "b")) (EVar "src")))) (EVar "bs")) (EApp (EApp (EApp (EVar "ifaceNamedMethodIdents") (EVar "env")) (EVar "path")) (EVar "src"))))))))))
(DTypeSig true "importerMethodRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "importerMethodRows" ((PVar "gctx") (PVar "importer") (PVar "mid")) (EBlock (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoExpr (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (EVar "mid")) (arm (PCon "ExportedView") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports")))) (arm (PCon "FullView") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meSubjectExports")) (arm (PCon "Some" (PVar "rows")) () (EVar "rows")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports"))))))))))
(DTypeSig true "importerIfaceIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "importerIfaceIndex" ((PVar "gctx") (PVar "importer")) (EBlock (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoLet false true (PVar "full") (ELam ((PVar "subject")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "subject")) (EFieldAccess (EVar "menv") "meSubjectIfaceExports")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "row")) (EFieldAccess (EVar "menv") "meIfaceExports"))) (arm (PCon "None") () (EFieldAccess (EVar "menv") "meIfaceExports"))))) (DoExpr (EMatch (EApp (EApp (EVar "subjectOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (arm (PCon "None") () (EFieldAccess (EVar "menv") "meIfaceExports")) (arm (PCon "Some" (PVar "subject")) () (EApp (EVar "full") (EVar "subject")))))))
(DTypeSig false "reexportRenamed" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))))
(DFunDef false "reexportRenamed" ((PTuple (PVar "origin") (PVar "local")) (PVar "src")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "origin")))) (EVar "src"))))
(DTypeSig false "ifaceNamedMethodNames" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceNamedMethodNames" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DFunDef false "ifaceNamedMethodNames" ((PVar "path") (PVar "ifaces")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "named"))))) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "ifaces"))))))))))
(DTypeSig false "ifaceNamedMethodIdents" (TyFun (TyCon "MethodEnv") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident")))))))
(DFunDef false "ifaceNamedMethodIdents" ((PVar "env") (PVar "path") (PVar "methods")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "bs")) () (EMatch (EApp (EApp (EVar "carriedIfaceKeys") (EFieldAccess (EVar "env") "meIfaceKeys")) (EVar "path")) (arm (PList) () (EListLit)) (arm (PVar "keyed") () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "keyed"))) (DoLet false true (PVar "declares") (ELam ((PVar "i")) (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "i")) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "r") "mrIface")))) (EVar "keys")))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") (PVar "i"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "named"))) (EApp (EApp (EVar "anyList") (EApp (EVar "declares") (EVar "i"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "meByName"))))))) (EVar "methods")))))))))
(DTypeSig true "ifaceNamedMethodRows" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "ifaceNamedMethodRows" ((PVar "gctx") (PVar "coreV") (PVar "depEnv") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "menv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods")) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "declaredRow") (EVar "coreV")) (EVar "depEnv"))) (EApp (EApp (EApp (EVar "ifaceNamedMethodIdents") (EVar "menv")) (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "menv") "meExports"))))))))
(DTypeSig false "declaredRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))) (TyFun (TyTuple (TyCon "String") (TyCon "Ident")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "declaredRow" ((PVar "coreV") (PVar "depEnv") (PTuple (PVar "local") (PCon "Ident" PWild (PVar "origin") (PVar "name")))) (EBlock (DoLet false false (PVar "table") (EApp (EApp (EApp (EVar "identOriginFold") (EVar "None")) (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "preludeModuleId")) (EApp (EVar "Some") (EVar "coreV")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "depEnv"))))) (EVar "origin"))) (DoExpr (EMatch (EVar "table") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "rows")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "row")) () (EListLit (ETuple (EVar "local") (EVar "row"))))))))))
(DTypeSig true "reexportedMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reexportedMethodNames" ((PVar "acc") (PVar "ifaces") (PVar "ds")) (EApp (EApp (EApp (EVar "carriedMethodNames") (EVar "acc")) (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "ExportedView")) (EVar "ds"))))
(DTypeSig true "carriedMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "carriedMethodNames" ((PVar "acc") (PVar "ifaces")) (EApp (EApp (EApp (EVar "carriedRows") (EVar "identity")) (EVar "namesWritten")) (EApp (EApp (EVar "reexportedMethodsOf") (EVar "acc")) (EVar "ifaces"))))
(DTypeSig false "reexportedMethodsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "reexportedMethodsOf" ((PVar "acc") (PVar "ifaces") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "acc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "srcMethods")) () (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "srcMethods")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "srcMethods")))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs")) (EApp (EApp (EVar "ifaceNamedMethodNames") (EVar "path")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "ifaces")))))))))))))
(DTypeSig true "ifaceMethodRows" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodRows" ((PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "ifaceMethodRowOf")) (EVar "decls")))
(DTypeSig true "allIfaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "allIfaceMethodNames" ((PList)) (EListLit))
(DFunDef false "allIfaceMethodNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "allIfaceMethodNames") (EListLit (EVar "d"))) (EApp (EVar "allIfaceMethodNames") (EVar "rest"))))
(DFunDef false "allIfaceMethodNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EVar "ifaceMethodNames") (EVar "methods")) (EApp (EVar "allIfaceMethodNames") (EVar "rest"))))
(DFunDef false "allIfaceMethodNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "allIfaceMethodNames") (EVar "rest")))
(DTypeSig false "ifaceMethodRowOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodRowOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ifaceMethodRowOf") (EVar "d")))
(DFunDef false "ifaceMethodRowOf" ((PRec "DInterface" ((rf "name" None) (rf "methods" None)) true)) (EListLit (ETuple (EVar "name") (EApp (EVar "ifaceMethodNames") (EVar "methods")))))
(DFunDef false "ifaceMethodRowOf" (PWild) (EListLit))
(DTypeSig true "addIfaceRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "addIfaceRows" ((PVar "mid") (PVar "decls") (PVar "ifaces")) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EBinOp "++" (EApp (EVar "ifaceMethodRows") (EVar "decls")) (EApp (EApp (EVar "reexportedIfaceMethods") (EVar "ifaces")) (EVar "decls")))) (EVar "ifaces")))
(DTypeSig false "reexportedIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reexportedIfaceMethods" ((PVar "acc") (PVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "acc")) (EApp (EVar "pubUsePaths") (EVar "decls"))))
(DTypeSig false "carriedIfaceRows" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "carriedIfaceRows" ((PVar "acc") (PVar "paths")) (EBlock (DoLet false false (PVar "rowsOf") (EApp (EVar "reexportedIfaceMethodsOf") (EVar "acc"))) (DoLet false true (PVar "settles") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesWritten") (EVar "path"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "written")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "rowsOf") (EVar "path")))))))) (DoLet false false (PVar "settled") (EApp (EApp (EVar "settledNames") (EVar "settles")) (EVar "paths"))) (DoLet false true (PVar "carriedBy") (ELam ((PVar "path")) (EIf (EBinOp "&&" (EApp (EVar "isWildPath") (EVar "path")) (EBinOp ">" (EApp (EVar "omSize") (EVar "settled")) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "settled")) (ETuple (ELit (LString "")) (EApp (EVar "snd") (EVar "r"))) (EVar "r")))) (EApp (EVar "rowsOf") (EVar "path"))) (EApp (EVar "rowsOf") (EVar "path"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "carriedBy")) (EVar "paths")))))
(DTypeSig false "reexportedIfaceMethodsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "reexportedIfaceMethodsOf" ((PVar "acc") (PVar "path")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "acc")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "src")))))
(DTypeSig true "selectIfaceRows" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "selectIfaceRows" ((PCon "UseAlias" PWild PWild) (PVar "src")) (EVar "src"))
(DFunDef false "selectIfaceRows" ((PVar "path") (PVar "src")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EVar "narrowRowToNamed") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))) (EVar "r")))) (EVar "src")))))
(DTypeSig false "narrowRowToNamed" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "narrowRowToNamed" ((PVar "named") (PVar "r")) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "r"))) (EVar "named")) (EListLit (EVar "r")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "named")))) (EApp (EVar "snd") (EVar "r"))) (arm (PList) () (EListLit)) (arm (PVar "ms") () (EListLit (ETuple (EApp (EVar "fst") (EVar "r")) (EVar "ms"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "variantNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool"))))
(DFunDef false "variantNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "variantNamed" ((PVar "n") (PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "cn") (EVar "n")) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "rest"))))
(DTypeSig true "graphPubDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "graphPubDefiners" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "definersIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deDefiners")) (EVar "mid")))
(DTypeSig true "definersIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "definersIn" ((PVar "tbl") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "emptyMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "emptyMethodModulePredicateSlots" (PWild (PList)) (EListLit))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EListLit (EVar "d"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "emptyMethodModulePredicateSlot") (EVar "mid")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EVar "methods")) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest")))
(DTypeSig false "emptyMethodModulePredicateSlot" (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "emptyMethodModulePredicateSlot" ((PVar "mid") (PVar "iface") (PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "methodLevelConstraints") (EVar "ty"))) (EListLit (ETuple (ETuple (EVar "mid") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "name"))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "declTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declTopFnNames" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") PWild PWild (PVar "rest")) (EBinOp "::" (EVar "n") (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "useModuleId" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleId" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "useModuleId" (PWild) (EListLit))
(DTypeSig false "lastComponent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastComponent" ((PVar "ns")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns"))))
(DTypeSig true "importLocFor" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "importLocFor" ((PVar "reach") (PVar "prog") (PVar "owner")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EApp (EVar "importLocOf") (EVar "owner"))) (EVar "prog"))) (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "importLocReaching") (EVar "reach")) (EVar "owner"))) (EVar "prog"))))
(DTypeSig false "importLocOf" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "importLocOf" ((PVar "owner") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "owner")) (EApp (EVar "Some") (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importLocOf" (PWild PWild) (EVar "None"))
(DTypeSig false "importLocReaching" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "importLocReaching" ((PVar "reach") (PVar "owner") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "reach")))) (EApp (EVar "Some") (EVar "loc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "importLocReaching" (PWild PWild PWild) (EVar "None"))
(DTypeSig true "builtinClassName" (TyFun (TyCon "BuiltinClass") (TyCon "String")))
(DFunDef false "builtinClassName" ((PCon "BNum")) (ELit (LString "Num")))
(DFunDef false "builtinClassName" ((PCon "BEq")) (ELit (LString "Eq")))
(DFunDef false "builtinClassName" ((PCon "BOrd")) (ELit (LString "Ord")))
(DFunDef false "builtinClassName" ((PCon "BSemigroup")) (ELit (LString "Semigroup")))
(DTypeSig true "builtinClassOfMethod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "BuiltinClass"))))
(DFunDef false "builtinClassOfMethod" ((PLit (LString "eq"))) (EApp (EVar "Some") (EVar "BEq")))
(DFunDef false "builtinClassOfMethod" ((PLit (LString "append"))) (EApp (EVar "Some") (EVar "BSemigroup")))
(DFunDef false "builtinClassOfMethod" ((PVar "m")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "compare")) (ELit (LString "lt")) (ELit (LString "gt")) (ELit (LString "lte")) (ELit (LString "gte")))) (EApp (EVar "Some") (EVar "BOrd")) (EIf (EApp (EApp (EVar "contains") (EVar "m")) (EListLit (ELit (LString "add")) (ELit (LString "sub")) (ELit (LString "mul")) (ELit (LString "div")) (ELit (LString "rem")) (ELit (LString "negate")) (ELit (LString "fromInt")))) (EApp (EVar "Some") (EVar "BNum")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "builtinClassOrigin" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "TyConOrigin"))))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BNum")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcNum"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BEq")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcEq"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BOrd")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcOrd"))
(DFunDef false "builtinClassOrigin" ((PVar "gctx") (PCon "BSemigroup")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "builtinClassesRef") "value") "bcSemigroup"))
(DTypeSig true "builtinIfaceRef" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "BuiltinClass") (TyCon "IfaceRef"))))
(DFunDef false "builtinIfaceRef" ((PVar "gctx") (PVar "c")) (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "builtinClassName") (EVar "c"))) (fa "irOrigin" (EApp (EApp (EVar "builtinClassOrigin") (EVar "gctx")) (EVar "c"))))))
(DTypeSig true "buildFlatImplEnv" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImplEnv"))))
(DFunDef false "buildFlatImplEnv" ((PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EApp (EVar "implRowsOf") (EVar "mid")) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "implDeclFacts") (EVar "prog")))) (DoExpr (EApp (EApp (EVar "ieSeatRows") (EVar "rows")) (EApp (EVar "ieIndexRows") (EVar "rows"))))))
(DTypeSig true "buildImplUniverse" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImplUniverse"))))
(DFunDef false "buildImplUniverse" ((PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "env") (EApp (EApp (EVar "buildFlatImplEnv") (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "ImplUniverse") (EVar "ScopeAll")) (EFieldAccess (EVar "env") "ieConcrete")) (EFieldAccess (EVar "env") "ieHeadless")))))
(DTypeSig true "methodRowTestIface" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Decl"))))))
(DFunDef false "methodRowTestIface" ((PVar "moduleId") (PVar "name") (PVar "typarams") (PVar "methods")) (ERecordCreate "DInterface" ((fa "pub" (EVar "False")) (fa "def" (EVar "False")) (fa "name" (EVar "name")) (fa "typarams" (EVar "typarams")) (fa "typaramKinds" (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "None"))) (EVar "typarams"))) (fa "supers" (EListLit)) (fa "methods" (EVar "methods")) (fa "ifaceOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "ifaceNameLoc" (EVar "None")))))
(DTypeSig true "methodRowTestConstraint" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Constraint")))))
(DFunDef false "methodRowTestConstraint" ((PVar "moduleId") (PVar "name") (PVar "args")) (ERecordCreate "Constraint" ((fa "constraintHead" (EVar "name")) (fa "constraintArgs" (EVar "args")) (fa "constraintOrigin" (EApp (EVar "OriginModule") (EVar "moduleId"))) (fa "constraintLoc" (EVar "None")))))
(DTypeSig true "methodRowTestFoldMapDecl" (TyCon "Decl"))
(DFunDef false "methodRowTestFoldMapDecl" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "foldable-test"))) (ELit (LString "Foldable"))) (EListLit (ELit (LString "t")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "foldMap"))) (EApp (EApp (EVar "TyConstrained") (EListLit (EApp (EApp (EApp (EVar "methodRowTestConstraint") (ELit (LString "monoid-test"))) (ELit (LString "Monoid"))) (EListLit (EApp (EVar "TyVar") (ELit (LString "m"))))))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "TyFun") (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "m"))))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "TyApp") (EApp (EVar "TyVar") (ELit (LString "t")))) (EApp (EVar "TyVar") (ELit (LString "a"))))) (EApp (EVar "TyVar") (ELit (LString "m"))))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestConstantDecl" (TyCon "Decl"))
(DFunDef false "methodRowTestConstantDecl" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "constant-test"))) (ELit (LString "Constant"))) (EListLit)) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "token"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestSameA" (TyCon "Decl"))
(DFunDef false "methodRowTestSameA" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "same-a"))) (ELit (LString "A"))) (EListLit)) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "same"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None")))) (EVar "None")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "extra"))) (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Int"))) (EVar "None"))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestSameB" (TyCon "Decl"))
(DFunDef false "methodRowTestSameB" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "same-b"))) (ELit (LString "B"))) (EListLit (ELit (LString "t")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "same"))) (EApp (EApp (EVar "TyConstrained") (EListLit (EApp (EApp (EApp (EVar "methodRowTestConstraint") (ELit (LString "d-test"))) (ELit (LString "D"))) (EListLit (EApp (EVar "TyVar") (ELit (LString "a"))))))) (EApp (EApp (EVar "TyFun") (EApp (EVar "TyVar") (ELit (LString "a")))) (EApp (EVar "TyVar") (ELit (LString "a")))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestNum" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Decl"))))
(DFunDef false "methodRowTestNum" ((PVar "moduleId") (PVar "fromIntTy")) (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (EVar "moduleId")) (ELit (LString "Num"))) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "fromInt"))) (EVar "fromIntTy")) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowTestUserFromInt" (TyCon "Decl"))
(DFunDef false "methodRowTestUserFromInt" () (EApp (EApp (EApp (EApp (EVar "methodRowTestIface") (ELit (LString "user-from-int"))) (ELit (LString "Buildable"))) (EListLit (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (ELit (LString "fromInt"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Bool"))) (EVar "None"))) (EApp (EVar "TyVar") (ELit (LString "a"))))) (EVar "None")) (EVar "None")))))
(DTypeSig true "methodRowSameNameView" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "methodRowSameNameView" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName") (EFieldAccess (EVar "row") "msrName") (EApp (EVar "listLen") (EApp (EVar "schemeIds") (EFieldAccess (EVar "row") "msrScheme"))) (EApp (EVar "listLen") (EFieldAccess (EVar "row") "msrMethodSlots"))))) (EVar "rows")))
