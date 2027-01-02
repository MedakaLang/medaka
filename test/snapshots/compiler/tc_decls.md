# META
source_lines=3185
stages=DESUGAR,MARK
# SOURCE
-- tc_decls: declaration analysis above the written-type layer: building `DataEnv` and `DeclEnvs`
-- from declarations (`buildDeclEnvs`, `dataEnvAddDecl`, the owner tables), variant and record
-- registration (`registerVariants`, `registerRecordInfoKeyed`, the existential cells), type aliases
-- (`addAliasDecl`, cycle rejection by `rejectCyclicAliases`, the expansion normal form
-- `tyAliasNormalForm`), the graph pre-pass over declarations (`stampGraphDecls`: type-constructor
-- identity, then impl heads in alias normal form), the recording of declared kinds
-- (`recordDeclKinds`, `recordDeclaredKinds`), the method scheme rows, and the signature layer over
-- the conversion (`sigToScheme`, `signatureNames`, `instantiateSigTracked`, `astTypeFreshTbl`,
-- `headAnnotTy`). The conversion itself and the kind, authority, effect-domain and effect-parameter
-- checks are `tc_decls_types`.
--
-- Spec: DICT section 1; EFFECTS section 4.1 (the signature binders), section 6.1 (kinds), section 6.2
-- (kind annotations bind parameters at declaration heads), section 6.4 (kind consistency and indices
-- of a declared head); DICT section 8 I4 (the alias normal form keeps resolved identity);
-- language-design Data Types.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_foreign`,
-- `tc_solve_givens`, `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_decls_variance.{
  declEnvPolarityChain, declEnvPolarityEntriesFix, paramOccurrences,
  payloadAstTypes, seedParamPolarityFixpointScoped, variantPayload
}
import types.tc_mark_sets.{ScopeAnswers(..), driveScopeAnswers}
import types.tc_term_env.{addCtor}
import types.tc_decls_kinds.{
  kindScopeOf, reportWrittenKinds, recoveredVariants, recoveredScope
}
import types.tc_malformed_heads.{markMalformedHeads}
import types.tc_authority_report.{namedArgDomains}
import types.tc_types.{methodPredicateSlotsFor, GraphCtx, ModuleCtx, TcEnv}
import types.tc_diag.{findsErrors, pushTypeErrorOncePerSite}
import types.tc_unify_rows.{atomsEscape}
import types.tc_slots.{
  PredicateSlotArgs(..), MethodPredicateSlot(..), MethodPredicateTemplate(..),
  MethodSchemeRow(..), PredicateSlot(..)
}
import types.tc_param_kinds.{
  appliedKinds, padAnns, declGradedScope, declKindEntriesIn, declKindsReadKnown,
  declKindEntriesPublicIn, declKindsIn, declParamKinds, kindHasArrow
}
import types.tc_class_env.{
  buildClassEnvGo, ceRowDoneKey, ceRowSupers, classEnvFinish
}
import types.tc_decl_envs.{
  ClassEnv(..), AliasTable, OverlayHit(..), AliasDecl(..), BuiltinClass(..),
  BuiltinClasses(..), DataEnv(..), DataTypeDecl(..), DeclEnvAcc(..),
  DeclEnvs(..), DeclEnvSeedAcc(..), Kind(..), Polarity(..), PolarityTable,
  SigVars(..), DeclEnvModule(..), RecordInfo(..), AliasOccurrence(..),
  AuthorityParams
}
import types.tc_method_env.{methodEnvGo, methodSlotKey}
import types.tc_decls_types.{
  atomsOfWritten, authArgBindersIn, authorityBinderBound, authorityNamesWritten,
  binderDomainsIn, writtenBinderBounds, bindingForceFromAst, fromAstTypeE,
  namedArgTypes, namedAtomBinders, patternSlotNamesIn, payloadTypesE,
  ScopedTy(..), readAliasArguments, aliasNode, aliasScopeE, qualifiedKindScope,
  recFieldMono, checkAliasText, checkAliasKinds, checkBinderDomains,
  reportBinderDomains, reported, reportUnboundAuthorityNames,
  reportUnboundAuthorityNamesIn, rowArgNames, sigConstraintsOf, rowArgNamesIn,
  sigVarsWithAuths, typeHeadsOf, writtenBindingForce, reportMixedVariables,
  dedupByName
}
import types.tc_decls_alias.{signatureSpine, signatureSpineIn, aliasExpansion}
import types.tc_state.{emptyBuiltinClasses, envAt, envAtIfSome, mctxAtIfSome}
import types.tc_mono.{
  applyParams, authvarIdOf, collectAuthvarIds, collectRowEffvarIds,
  collectTyIds, effvarIdOf, foldrFun, isUnboundTvar, monoTyvarId, schemeIds,
  sourcesBeside, boundsOf, tconFrom, tyAppSpine, tyVarNames
}
import types.tc_scope.{importFormRows}
import types.tc_impl_env.{buildImplEnvGo, implAccFinish, implScopesOf}
import types.tc_unify_authority.{wantAuthority}
import types.tc_drive.{DriveInputs(..)}
import types.tc_env.{
  ifaceTabKey, publicDataDecls, aliasRow, aliasTable, aliasTableWith,
  tabNameLookup, tabNameIndex, tabNameIndexOnto, builtinIfaceRef,
  declEnvDeclsOf, declEnvImportClosure, declEnvRowVisible, declEnvSiblingSees,
  declEnvVisibleTo, declTopFnNames, definersIn, graphPubDefiners, dtopFor,
  effTailNames, importLocFor, moduleReaches, kindPublicDataDecl, namesToSet,
  publicDataDecl, rangedOver, removeAllS, sameIfaceDecl, tyTabKey, useModuleId
}
import types.tc_bindings.{ExportBinding(..), ModuleBindings(..)}
import types.tc_vars.{
  freshAuthBinderRanged, freshAuthvar, freshAuthvarRanged, withWrittenDomain,
  freshEffMap, freshEffvar, freshTvMap, refusedTvMap, freshVar, freshVars
}
import support.diag_codes.{DiagCode(..)}
import types.invocation_basis.{setPolarityTable}
import types.effect_authority.{
  Authority(..), Authvar(..), authvarId, authvarBound, boundAuthvar,
  plainBinder, unboundAuthvar
}
import types.effect_rows.{
  Atom(..), EffLabel(..), EffRow(..), Effvar(..), atomsNorm, pureRow
}
import frontend.ast.{
  orElseLoc,
  methodLevelConstraints,
  UsePath(..),
  Ns(..),
  Lit(..),
  Expr(..),
  Attr(..),
  ConPayload(..),
  Constraint(..),
  DataVis(..),
  Decl(..),
  EffAtomTy(..),
  ExternDecl(..),
  Field(..),
  Ident(..),
  IfaceMethod(..),
  KindAnn(..),
  Loc(..),
  Require(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  UseMember(..),
  Variant(..),
  variantName,
  externDecls,
  firstTyLoc,
  firstTyLocList,
  identOriginFold,
  locateTyAt,
  mapRowAtomLocs,
  mapTyFull,
  mkIdent,
  tyConBuiltin,
  tyWithLoc,
  tabKeyEq,
  tabKeyName,
}
import types.publish.{methodContextKey}
import types.repr.{IfaceRef(..), Mono(..), Scheme(..), VecObl(..)}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omFromPairs,
  omSize,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omMapValues,
  omRestrict,
  restrictedPairs,
  OrdMap,
}
import types.effect_domain.{Param(..)}
import support.scc.{tarjanSCCs}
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
  zipL,
  preludeModuleId,
}
import list.{elemIndex, filterMap, head}
import types.registry.{spInsert, regKeyOfTab, regKeyRender}
import frontend.ast.{
  SiblingPair(..),
}
import frontend.visibility.{
  ExportView(..), useModId, carriedPaths, carriedRows, namesWritten,
  directUnder, nsIfaceMethods, nsValues, subjectOf, valueNamesUnder, viewFor
}
import frontend.resolve_origins.{stampGraphTyOrigins}
import map.{Map}
import map as IdMap

-- Fold rows into the accumulator, one row at a time, through each table's OWN
-- fold (each called with a singleton list).  Going through the existing folds
-- rather than open-coding a per-row step is what keeps a resumed prefix and a
-- whole-graph build the same function: there is exactly one implementation of
-- every table, so the two cannot drift.
export
declEnvAccOf : GraphCtx -> List DeclEnvModule -> DeclEnvAcc -> DeclEnvAcc
declEnvAccOf _gctx [] a = a
declEnvAccOf gctx (m :: rest) a =
  -- #1675: BOTH definer projections come out of ONE fold.  They are derived from
  -- the same row list -- `deDefiners` keeps every distinct declaration per name,
  -- `deAmbigValues` records the names that carry two of them -- so computing them
  -- apart would walk `modulePubDefiners` twice and let the two disagree.
  let definers = declEnvDefinerIndex a.daDefiners a.daAmbig [m]
  let ifaces =
    buildClassEnvGo gctx a.daSeeds.dsKAcc a.daSeeds.dsNAcc [m] a.daIfaces
  declEnvAccOf gctx rest DeclEnvAcc {
    daOrdIndex = declEnvOrdIndex a.daOrdIndex [m],
    daDefiners = fst definers,
    daAmbig = snd definers,
    daData = dataEnvFromRowsGo [m] a.daData,
    daImpls = buildImplEnvGo ifaces [m] a.daImpls,
    daIfaces = ifaces,
    daMethods = methodEnvGo gctx [m] a.daMethods,
    daSeeds = declEnvSeedChain gctx [m] a.daSeeds,
    daPolarity = declEnvPolarityChain [m] a.daPolarity,
    daOwnerModules = declEnvOwnerModules [m] a.daOwnerModules,
  }

-- Build the envelope from an accumulator that already holds the prelude row, the
-- prelude row itself, and the loader's dependency-first module list.
-- Must run AFTER the driver's `stampGraphTyOrigins`, for the same reason
-- `meExports` must: identity lives on the decls, so an envelope built
-- from the unstamped tree would carry a different one.  Both current call sites
-- (`graphPreamble`, `elaborateModules`) sit after their driver's stamp.
--
-- `coreRow` is the CALLER'S row even when `acc` is a resumed prefix: it is what
-- `deModules`/`deAllDecls` publish, and those must name the decls this analyze
-- stamped.  See `DeclEnvAcc`.
--
-- The rows arrive built rather than being derived here, because the Module-mode
-- drivers need the same rows earlier -- `populateEffectDomainsGraph` has to run
-- before this function does (`deAtomsBefore` below reads the table it fills).
export
buildDeclEnvs : GraphCtx ->
  DeclEnvAcc ->
  DeclEnvModule ->
  List DeclEnvModule ->
  DeclEnvs
buildDeclEnvs gctx acc coreRow modRows =
  let mods = coreRow :: modRows
  let a = declEnvAccOf gctx modRows acc
  let deData = dataEnvFinish a.daData
  let reach = declEnvReachIndex mods
  let aliasesByName = tabNameIndex deData.deAliases
  DeclEnvs {
    deModules = mods,
    deOrdIndex = a.daOrdIndex,
    deDefiners = a.daDefiners,
    deAmbigValues = a.daAmbig,
    -- `deAllDecls` IS `coreDecls ++ flatMap snd modules` (see
    -- `declEnvDeclsOf`).
    deAllDecls = declEnvDeclsOf mods,
    -- `IE` and `CE` inherit this fold's ordering and
    -- its must-run-after-`stampGraphTyOrigins` precondition, exactly as `deData`
    -- does.  All three are pure folds over the same rows and none mutates a ref;
    -- `IE` reads `DE`'s aliases to find its malformed heads.
    deData = deData,
    deImpls = markMalformedHeads aliasesByName (implAccFinish a.daImpls),
    deIfaces = decideIfaceCycles (classEnvFinish a.daIfaces),
    deMethods = a.daMethods,
    deKindsBefore = a.daSeeds.dsKinds,
    -- #2158: `deKindsBefore`'s BARE-NAME twin, out of the SAME fold and the same
    -- kind-accumulator rows -- see `declEnvSeedChain`.
    deNameIndexBefore = a.daSeeds.dsNames,
    -- The VARIANCE seed.  A SEPARATE chain rather than a fourth
    -- accumulator inside `declEnvSeedChain` because it is the only one of the
    -- three that has to read its own accumulator while building it --
    -- `data Cell a = MkCell (Ref a)` composes with `Ref`'s row, and a
    -- cross-module `data W a = MkW (Cell a)` composes with a row an EARLIER
    -- module contributed.  Same ordinal-ascending walk, same "[m]'s seed is
    -- everything strictly before [m]" stamping.
    dePolaritiesBefore = snd a.daPolarity,
    -- The ATOM-GUARANTEE seed, a third chain for a DIFFERENT reason
    -- than the variance one above: `inferParamRowAtoms` reads the finished
    -- polarities and no atom row of another declaration (see its note), so this
    -- chain needs no fixpoint.
    --
    -- It is derived over EVERY row here rather than resumed from `acc`, and that
    -- placement is load-bearing: an entry's ⊤ parameter comes from `dtopFor`,
    -- which reads `GraphCtx.effectDomains`.  That table is filled from the
    -- WHOLE graph's `effect` decls, so a prelude entry cached under a
    -- prelude-only key would pin whichever reading the first analyze in the
    -- process happened to take.  See `DeclEnvAcc`.
    deAtomsBefore =
      snd
        (declEnvRowAtomsChain gctx (snd a.daPolarity) mods (
          omEmpty,
          omEmpty,
        )),
    deOwnersBefore = a.daSeeds.dsOwners,
    -- #1597: the two halves of the field-owner REACHABILITY filter.  Both are
    -- whole-graph and reader-independent (the reader is applied at the READ, in
    -- `fieldOwnerNames`).  `deReach` is not in `DeclEnvAcc` because its per-row
    -- answer depends on the WHOLE graph's import index, not on a prefix.
    deOwnerModules = a.daOwnerModules,
    deReach = reach,
    deScopes = implScopesOf a.daOrdIndex reach,
    deAliasesBefore = aliasSeedChain mods (reverseL deData.deAliases),
    deAliasesByName = aliasesByName,
    deAliasesAcyclic =
      isEmptyL
        (cyclicAliases
          (map ((key, ad) => (key, (ad.adParams, ad.adRhs))) deData.deAliases)),
    deOverlayIdx = declEnvOverlayIndex mods,
  }

-- The alias table each module reads: every alias of a module before it, the latest
-- first, which are the rows `aliasUniverseAt` gives at its ordinal.  [aliases] are the
-- graph's in declaration order.  One table grows along the modules and each module
-- holds it as it stood, so the read is one lookup and no module pays for the aliases
-- of those before it.  A right-hand side is held without its spans: each is a place in
-- the alias's file, and a report made where the alias is used names the user's file.
aliasSeedChain : List DeclEnvModule ->
  List (TabKey, AliasDecl) ->
  OrdMap AliasTable
aliasSeedChain mods0 aliases0 = go mods0 aliases0 (aliasTable []) omEmpty
  where
    go [] _ _ acc = acc
    go (m :: rest) aliases table acc =
      let (table2, later) = declared m.demOrd aliases table
      go rest later table2 (omInsert m.demId table acc)
    declared ord ((key, ad) :: rest) table
      | ad.adOrd == ord =
        declared
          ord
          rest
          (aliasTableWith (key, (ad.adParams, spanlessTy ad.adRhs)) table)
    declared _ rest table = (table, rest)

-- [env] with its superinterface cycles decided over the whole graph.  A module sees
-- some of these interfaces, so where the graph has no cycle no module has one, and
-- `checkInterfaceCycles` need not walk the graph again for each.
decideIfaceCycles : ClassEnv -> ClassEnv
decideIfaceCycles env =
  let keyed = map (r => (ceRowDoneKey r, r)) env.ceRows
  let keys = map fst keyed
  let known = omFromNames keys omEmpty
  let superKeys r =
    filterList
      (k => omHasKey k known)
      (map
        (s =>
          regKeyRender (regKeyOfTab (ifaceTabKey s.superOrigin s.superHead)))
        (ceRowSupers r))
  let graph =
    omFromPairs (reverseL (map ((k, r) => (k, superKeys r)) keyed)) omEmpty
  ClassEnv { env | ceAcyclic = isEmptyL (cyclicNodes graph keys) }

-- The kind entries of row [m] that a reader at ordinal [cur] may see — the exact
-- peer of `declEnvRowVisible` one projection over, and composed from the same two
-- predicates.
-- The own-row arm is unfiltered because a module's own kinds are: `registerData`'s
-- `DData` arm calls `recordParamKinds` regardless of `dataVis`.
-- [known] is every earlier row's visible entries, which an own head can pass a
-- parameter on to.  The memo is solved against none of them, so a row that can see
-- an imported head with a constructor parameter, or that passes a head to a
-- variable (`declKindsReadKnown`), is solved again against them.
declEnvRowKindEntries : GraphCtx ->
  Int ->
  DeclEnvModule ->
  List (TabKey, List Kind) ->
  List (TabKey, List Kind)
declEnvRowKindEntries gctx cur m known
  | declEnvVisibleTo cur m.demOrd False || declEnvSiblingSees cur m =
    declKindEntriesIn gctx known m.demDecls
  | declEnvVisibleTo cur m.demOrd True =
    if anyList (e => anyList kindHasArrow (snd e)) known
      || declKindsReadKnown gctx m.demDecls then
      declKindEntriesPublicIn gctx known m.demDecls
    else
      m.demKindEntries
  | otherwise = []

-- The seed chain: reader k's seed is reader (k-1)'s seed with row (k-1)'s public
-- projection folded in, built once for the whole graph, so the read is one `omLookup`
-- and allocates nothing.  Folding the visible rows at every read costs O(universe)
-- per module, and that put `typecheck` over its floor in `diff_compiler_perf_scaling`'s
-- `modules` shape.
--
-- A reader's seed never holds its own row: a module registers its own declarations
-- right after the seed is loaded (`registerAllData`), so seeding them here as well
-- would put a doubled owner key in the raw field-owner multimap.  `fieldOwnerNames`
-- dedupes it on read, so the answer would not change, but the shape and the work
-- would.  Tests in `tc_decls_test.mdk` pin the exclusion.
--
-- Do not hand every row the final accumulator.  It includes the reader's own row, and
-- the name and data scoping tables keep the ordinal prefix rule of `declEnvVisibleAt`:
-- widening the field-owner half narrows acceptance (`declEnvVisibleTo`).  Each step
-- still routes its projection through `declEnvRowKindEntries` and `declEnvRowVisible`,
-- hence through `declEnvVisibleTo`'s two conjuncts.
declEnvSeedChain : GraphCtx ->
  List DeclEnvModule ->
  DeclEnvSeedAcc ->
  DeclEnvSeedAcc
declEnvSeedChain _gctx [] s = s
declEnvSeedChain gctx (m :: rest) s =
  let kents = declEnvRowKindEntries gctx (m.demOrd + 1) m s.dsKAcc
  declEnvSeedChain gctx rest DeclEnvSeedAcc {
    dsKAcc = kents ++ s.dsKAcc,
    dsOAcc =
      declEnvDeclFieldOwners (declEnvRowVisible (m.demOrd + 1) m) s.dsOAcc,
    dsNAcc = tabNameIndexOnto kents s.dsNAcc,
    dsKinds = omInsert m.demId s.dsKAcc s.dsKinds,
    dsOwners = omInsert m.demId s.dsOAcc s.dsOwners,
    dsNames = omInsert m.demId s.dsNAcc s.dsNames,
  }

-- ── the ATOM-GUARANTEE seed chain ────────────────────────────
-- `declEnvPolarityChain`'s shape, one table over: the same ordinal-ascending
-- walk, the same `declEnvVisibleTo`-routed row projection, the same "row [m]'s
-- seed is every row strictly earlier than [m]" stamping under [m]'s module id.
-- Read back by `declEnvSeedDataUniverse` in exactly one `omLookup`.
--
-- WITHOUT THIS, #2110's fix is single-FILE-only and silently so — the same
-- failure `declEnvPolarityChain`'s own records, MEASURED again on the
-- row-atoms table: `export data Slot e = Slot (Unit -> <Stdout | e> Unit)`
-- (ABSTRACT export, the ordinary way a library ships a wrapper) never reaches
-- an importer's `registerVariants`, so `paramRowAtomsOf` missed there and
-- `mkSlot f = Slot f` — accepted verbatim in `Slot`'s OWN module — was
-- REJECTED through the module boundary.  The direction is over-rejection, so
-- the gap was loud rather than a launder, but it made #2110 inapplicable to
-- every abstractly-exported wrapper.
--
-- The state is the PAIR -- (accumulator, per-module seed table) -- that
-- `declEnvPolarityChain` carries, for the same reason.  This chain is NOT resumed
-- from a cached prefix, though: see `deAtomsBefore`'s note in `buildDeclEnvs`.
-- [polarities] is `dePolaritiesBefore`.
declEnvRowAtomsChain : GraphCtx ->
  OrdMap PolarityTable ->
  List DeclEnvModule ->
  (OrdMap (List (TabKey, List (Option (List Atom)))), OrdMap (OrdMap (List (TabKey, List (Option (List Atom)))))) ->
  (OrdMap (List (TabKey, List (Option (List Atom)))), OrdMap (OrdMap (List (TabKey, List (Option (List Atom))))))
declEnvRowAtomsChain gctx polarities mods0 s0 = go mods0 s0
  where
    go [] s = s
    go (m :: rest) (aacc, am) =
      let entries = declEnvRowAtomsEntries gctx polarities (m.demOrd + 1) m
      go rest (tabNameIndexOnto entries aacc, omInsert m.demId aacc am)

-- The atom entries of row [m] a reader at ordinal [cur] may see — the peer of
-- `declEnvRowKindEntries` and `declEnvRowPolarityEntries`, composed from the
-- same two predicates rather than an open-coded `<=`, and using the same
-- `kindPublicDataDecl` projection for the cross-module arm (a param's ATOM
-- GUARANTEE travels with an abstract export for the same reason its KIND and
-- its VARIANCE do — #804/#1028: the importer can write the type even though it
-- cannot see the constructors).
--
-- The publicity filter may stand on the input: an entry reads its own declaration and
-- the polarities, and those are computed over the whole row, private declarations
-- included, since a public wrapper's occurrences compose with a private type's
-- polarity.
declEnvRowAtomsEntries : GraphCtx ->
  OrdMap PolarityTable ->
  Int ->
  DeclEnvModule ->
  List (TabKey, List (Option (List Atom)))
declEnvRowAtomsEntries gctx polarities cur m
  | declEnvVisibleTo cur m.demOrd False = entriesOf m.demDecls
  | declEnvVisibleTo cur m.demOrd True =
    entriesOf (filterList kindPublicDataDecl m.demDecls)
  | otherwise = []
  where
    entriesOf ds =
      if anyList hasEffectParam ds then
        let before = optionOr [] (map fst (omLookup m.demId polarities))
        declEnvRowAtomEntries
          gctx
          (declEnvPolarityEntriesFix before m.demDecls ++ before)
          ds
      else
        []

-- Whether a declaration has an `Effect` parameter, the only kind an entry of the
-- atom-guarantee table answers for.
hasEffectParam : Decl -> Bool
hasEffectParam (DAttrib _ d) = hasEffectParam d
hasEffectParam (DData { dataParamKinds = ks, ... } | DNewtype { newtypeParamKinds = ks, ... }) =
  anyList isEffectKind ks
hasEffectParam _ = False

isEffectKind : Option KindAnn -> Bool
isEffectKind (Some KindEffect) = True
isEffectKind _ = False

-- The population half, with the `DAttrib` unwrap and the arms of the kinds
-- (`tc_param_kinds.kindHeadOf`) save the one for a `DTypeAlias`.  That omission
-- is deliberate and matches the WRITER: `recordParamRowAtoms` is reached only
-- through `registerVariants`, which `registerData` calls from its `DData` and
-- `DNewtype` arms only (its alias arm writes `aliasTableRef` instead), so an
-- alias has no per-run row either.  Adding one here would publish a
-- cross-module entry with no single-file counterpart.
declEnvRowAtomEntries : GraphCtx ->
  List (TabKey, List Polarity) ->
  List Decl ->
  List (TabKey, List (Option (List Atom)))
declEnvRowAtomEntries gctx tab ds0 = go ds0
  where
    go [] = []
    go ((DAttrib _ d) :: rest) = go (d :: rest)
    go ((DData { dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataOrigin = o }) :: rest) =
      (tyTabKey o n, inferParamRowAtoms gctx tab ps ks vs) :: go rest
    go ((DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeCtor = con, newtypeFieldTy = fty, newtypeOrigin = o }) :: rest) =
      let vs = [Variant con (ConPos [fty])]
      (tyTabKey o n, inferParamRowAtoms gctx tab ps ks vs) :: go rest
    go (_ :: rest) = go rest

declEnvDeclFieldOwners : List Decl ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvDeclFieldOwners [] acc = acc
declEnvDeclFieldOwners ((DAttrib _ d) :: rest) acc =
  declEnvDeclFieldOwners (d :: rest) acc
declEnvDeclFieldOwners ((DData { dataCtors = vs }) :: rest) acc =
  declEnvDeclFieldOwners rest (declEnvVariantFieldOwners vs acc)
declEnvDeclFieldOwners (_ :: rest) acc = declEnvDeclFieldOwners rest acc

declEnvVariantFieldOwners : List Variant ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvVariantFieldOwners [] acc = acc
declEnvVariantFieldOwners ((Variant cn (ConNamed fields _)) :: rest) acc =
  declEnvVariantFieldOwners
    rest
    (addFieldOwners cn (map fieldNameOf fields) acc)
declEnvVariantFieldOwners (_ :: rest) acc = declEnvVariantFieldOwners rest acc

fieldNameOf : Field -> String
fieldNameOf (Field fn _) = fn

-- The reach filter of #1597: an earlier module's record votes in
-- `resolveFieldByOwners`' ambiguity test only if the reading module reaches it through
-- `DUse` edges.  Being earlier in the topological order is not reachability: a module
-- importing nothing was rejected because an unrelated module sorted first.  Only the
-- field-owner reader gets this extra conjunct; the ordinal prefix and the population
-- stay as they are, since `declEnvVisibleAt` is shared by four name-scoping tables.
-- The closure walks every `DUse` edge regardless of publicity, selectivity or
-- re-export, so it only removes a module the reader has no import path to at all; a
-- reachable module the reader may not legally name still votes.
--
-- Field-owner KEY → the module ids that declare it.  Same `DData`/`ConNamed` walk as
-- `declEnvDeclFieldOwners`, including the `DAttrib` unwrap, so the keys here are the
-- same strings that function puts in the seed.  A LIST, not a single id: two modules
-- may declare the same named-field constructor name, and collapsing them would drop a
-- legitimate owner.
declEnvOwnerModules : List DeclEnvModule ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvOwnerModules modules acc =
  fold
    (owners m => declEnvDeclOwnerModules m.demId m.demDecls owners)
    acc
    modules

declEnvDeclOwnerModules : String ->
  List Decl ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvDeclOwnerModules _ [] acc = acc
declEnvDeclOwnerModules mid ((DAttrib _ d) :: rest) acc =
  declEnvDeclOwnerModules mid (d :: rest) acc
declEnvDeclOwnerModules mid ((DData { dataCtors = vs }) :: rest) acc =
  declEnvDeclOwnerModules mid rest (declEnvVariantOwnerModules mid vs acc)
declEnvDeclOwnerModules mid (_ :: rest) acc =
  declEnvDeclOwnerModules mid rest acc

declEnvVariantOwnerModules : String ->
  List Variant ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvVariantOwnerModules _ [] acc = acc
declEnvVariantOwnerModules mid ((Variant cn (ConNamed _ _)) :: rest) acc =
  declEnvVariantOwnerModules
    mid
    rest
    (omInsert cn (mid :: optionOr [] (omLookup cn acc)) acc)
declEnvVariantOwnerModules mid (_ :: rest) acc =
  declEnvVariantOwnerModules mid rest acc

-- The one call site of the two seeds, so that a third table goes on both sides.
--
-- Keyed by the loader MODULE ID, the same string `buildDeclEnvs` stamped the chain
-- under, so no ordinal arithmetic happens at the read.  The prelude is a row like
-- any other, so ordinal 0's empty seed is a HIT rather than a miss that happens to
-- agree.
--
-- A miss yields the empty seed, and the two halves then fail in opposite
-- directions:
--   * OWNERS — fail-CLOSED, loud.  Zero owners makes `resolveFieldByOwners` take its
--     `[]` arm, `undeclaredFieldMsg`, exit 1.  A reader with an unknown id LOSES
--     cross-module owners and REJECTS; it cannot silently accept.
--   * KINDS — fail-SILENT.  A missing param-kind entry makes `fromAstTypeApp` fall
--     to `appFallback` instead of `foldAppKinds`, so a written row in a `KRow` slot
--     elaborates as an ordinary type and the effect is erased at exit 0.
--
-- No program is known to give an unknown [mid].  If one did, the owner half would report
-- it and the kind half would not.
--
-- The last two lines are #1597's half and they are not A THIRD SEED.  They do not
-- change WHAT is in `fieldOwnersRef`; they hand `fieldOwnerNames` the two facts it
-- needs to drop a vote at the READ.  `deOwnerModules` is graph-global (the same value
-- for every reader); `deReach` is indexed by the reading module, and a MISS yields the
-- empty set — which `fieldOwnerReachFilter` treats as "know nothing, filter nothing".
-- That is the fallback `#1597`'s own design note requires: a closure miss falls back
-- to today's prefix answer, never to `[]`.
export
declEnvSeedDataUniverse : ModuleCtx -> String -> DeclEnvs -> Unit
declEnvSeedDataUniverse mctx mid envs =
  mctx.mcCells.dataParamKindsRef :=
    optionOr [] (omLookup mid envs.deKindsBefore)
  -- #2158: the BARE-NAME half of the same seed, read under the same key and from
  -- the same fold (`declEnvSeedChain`'s third accumulator), so it holds exactly
  -- the `tabKeyName`s of the line above's keys by construction.
  -- The index is read, never rebuilt here from the kind list: that list is
  -- `deKindsBefore[mid]`, whose length grows with the module ordinal, so a
  -- rebuild per module is quadratic in the modules (the IR scaling gate's
  -- `modules:typecheck` row measures it).
  -- A MISS is fail-SILENT and STRICTLY BENIGN, unlike the kind half's: an empty
  -- index makes `noImplHintFor` withhold the "add deriving / write an impl"
  -- hint, so the reject still happens with its unhinted message.
  mctx.mcCells.dataParamNameIndexRef :=
    optionOr omEmpty (omLookup mid envs.deNameIndexBefore)
  -- The VARIANCE half of the same seed, read under the same key.  A
  -- MISS here is fail-SILENT in the same direction the kind half is (an absent
  -- row makes `unifyN`'s variance gate abstain, i.e. today's leniency) — it can
  -- lose a rejection, never manufacture one.
  setPolarityTable
    mctx
    (optionOr ([], omEmpty) (omLookup mid envs.dePolaritiesBefore))
  -- The ATOM-GUARANTEE half of the same seed, read under the same
  -- key.  A MISS here is fail-LOUD, not fail-silent like the two above: an
  -- absent row reads as "this declaration guarantees nothing", which is the
  -- pre-#2110 behaviour, so it can only over-reject.  That is why the table
  -- shipped without a seed at all and why the gap was recoverable.
  mctx.mcCells.dataParamRowAtomsRef :=
    optionOr omEmpty (omLookup mid envs.deAtomsBefore)
  mctx.mcCells.fieldOwnersRef :=
    optionOr omEmpty (omLookup mid envs.deOwnersBefore)
  mctx.mcCells.fieldOwnerModulesRef := envs.deOwnerModules
  mctx.mcCells.fieldOwnerReachRef :=
    optionOr omEmpty (omLookup mid envs.deReach)

-- Both ident indexes are accumulated newest-first per key and reversed once here,
-- so the fold that fills them stays resumable (see `DeclEnvAcc`).
dataEnvFinish : DataEnv -> DataEnv
dataEnvFinish env = DataEnv { env |
  deRecordIdents = omMapValues reverseL env.deRecordIdents,
  deFieldOwnerIdents = omMapValues reverseL env.deFieldOwnerIdents,
}

dataEnvFromRowsGo : List DeclEnvModule -> DataEnv -> DataEnv
dataEnvFromRowsGo modules acc =
  fold (env m => dataEnvFromDeclsGo m.demOrd m.demDecls env) acc modules

export
dataEnvFromDeclsGo : Int -> List Decl -> DataEnv -> DataEnv
dataEnvFromDeclsGo ord decls acc =
  fold (env d => dataEnvAddDecl ord d env) acc decls

-- One decl into the index, an attributed one as the declaration it wraps.
dataEnvAddDecl : Int -> Decl -> DataEnv -> DataEnv
dataEnvAddDecl ord d0 acc = go d0
  where
    go (DAttrib _ d) = go d
    go (DData { dataName, dataParams, dataCtors, dataOrigin, ... }) =
      addDataTypeDecl dataName dataOrigin dataParams dataCtors acc
    go (DNewtype { newtypeName, newtypeParams, newtypeCtor, newtypeFieldTy, newtypeOrigin, ... }) =
      addDataTypeDecl
        newtypeName
        newtypeOrigin
        newtypeParams
        [Variant newtypeCtor (ConPos [newtypeFieldTy])]
        acc
    go (DTypeAlias { tyAliasName, tyAliasParams, tyAliasRhs, tyAliasOrigin, ... }) =
      addAliasDecl tyAliasName tyAliasOrigin tyAliasParams tyAliasRhs ord acc
    go _ = acc

addDataTypeDecl : String ->
  TyConOrigin ->
  List String ->
  List Variant ->
  DataEnv ->
  DataEnv
addDataTypeDecl name o params variants env =
  let key = tyTabKey o name
  let dt = DataTypeDecl {
    dtKey = key,
    dtName = name,
    dtOrigin = o,
    dtParams = params,
    dtVariants = variants,
  }
  addVariantIdentsRaw name o variants DataEnv { env |
    deTypes = (key, dt) :: env.deTypes,
  }

addVariantIdentsRaw : String ->
  TyConOrigin ->
  List Variant ->
  DataEnv ->
  DataEnv
addVariantIdentsRaw tyName o xs0 env0 = go xs0 env0
  where
    go [] env = env
    go ((Variant cn payload) :: rest) env =
      go rest (addCtorIdentRaw tyName o cn payload env)

-- Honest absence, exactly as `spInsert`'s callers: no module id ⇒ no identity ⇒
-- no candidate — `mkIdent` refuses `OriginUnresolved`/`OriginModule ""`.
addCtorIdentRaw : String ->
  TyConOrigin ->
  String ->
  ConPayload ->
  DataEnv ->
  DataEnv
addCtorIdentRaw tyName o cn payload env = match mkIdent NsCtor o cn
  None => env
  Some ident =>
    let next =
      optionOr [] (omLookup cn env.deCtorIdents)
        ++ [(ident, tyName, Variant cn payload)]
    let env2 =
      DataEnv { env | deCtorIdents = omInsert cn next env.deCtorIdents }
    match payload
      ConNamed fields _ => addRecordIdentRaw tyName cn ident fields env2
      ConPos _ => env2

-- Each insert conses onto its key's bucket, so a bucket of `deRecordIdents` or
-- `deFieldOwnerIdents` is in reverse order while the fold runs: appending would be
-- quadratic in the bucket (#2147).  `dataEnvFinish` restores the order, once, with
-- one `omMapValues reverseL` pass over each map.
addRecordIdentRaw : String ->
  String ->
  Ident ->
  List Field ->
  DataEnv ->
  DataEnv
addRecordIdentRaw tyName cn ident fields env =
  let next =
    (ident, tyName, fields) :: optionOr [] (omLookup cn env.deRecordIdents)
  addFieldOwnerIdents ident cn fields DataEnv { env |
    deRecordIdents = omInsert cn next env.deRecordIdents,
  }

addFieldOwnerIdents : Ident -> String -> List Field -> DataEnv -> DataEnv
addFieldOwnerIdents ident cn xs0 env0 = go xs0 env0
  where
    go [] env = env
    go ((Field fn _) :: rest) env =
      let next = (ident, cn) :: optionOr [] (omLookup fn env.deFieldOwnerIdents)
      go rest DataEnv { env |
        deFieldOwnerIdents = omInsert fn next env.deFieldOwnerIdents,
      }

-- The prepend is the order contract, not an implementation detail.  Rows are
-- folded in ASCENDING ordinal, decls in declaration order, and each row is
-- CONSED — so `deAliases` reads back DESCENDING by ordinal, and within one
-- module in reverse declaration order.  That is byte-for-byte the order the
-- retired `CrossRun.universeAliasTable` had: `loadDataUniverse` seeded module
-- k's working table from the universe and `registerAllData` consed module k's
-- own public aliases onto its FRONT before the universe was written back,
-- so the accumulator was `[k rev] ++ [k-1 rev] ++ … ++ [0 rev]` too.
-- Order is observable twice over: `lookupTab` is FIRST-match, and
-- `rejectCyclicAliases` builds its graph from this list in list order and
-- `emitCyclicAliasErrors` renders in that order into goldens.  See
-- `aliasUniverseAt`, which filters this list and therefore preserves it.
addAliasDecl : String ->
  TyConOrigin ->
  List String ->
  Ty ->
  Int ->
  DataEnv ->
  DataEnv
addAliasDecl name o params rhs ord env =
  let key = tyTabKey o name
  let ad = AliasDecl {
    adKey = key,
    adName = name,
    adParams = params,
    adRhs = rhs,
    adOrd = ord,
  }
  DataEnv { env | deAliases = (key, ad) :: env.deAliases }

-- #2110: the ATOM-GUARANTEE read, sibling of `paramPolaritiesOf`.  No builtin
-- rows: `Ref`/`Array` have no KRow parameter, so they guarantee no atoms and a
-- miss (`None`) already says exactly that.
export
paramRowAtomsOf : ModuleCtx -> TabKey -> Option (List (Option (List Atom)))
paramRowAtomsOf mctx key =
  tabNameLookup mctx.mcCells.dataParamRowAtomsRef.value key

-- WS-1c: the tyvar names appearing in a signature's `=>` CONSTRAINTS (not the value
-- type).  `tyVarNames` deliberately skips TyConstrained's constraints, so a constraint
-- var that NEVER appears in the value type (`Mk a => Int -> Int` — `a` only in `Mk a`)
-- was dropped from the fresh-var map and the generalized scheme: the scheme didn't
-- quantify `a`, so a call-site instantiation couldn't pin it (anyIdPinned False), the
-- call fell to the recursive-app path with empty ids → an empty dict → runtime
-- `intToString: not an Int` / a null build dict.  Including these names (deduped
-- against tyVarNames, so a constraint var ALSO in the value type is unaffected) lets
-- the constraint var be freshened + quantified like any other, so the undetermined
-- call routes through the normal dict-application path (`pushDictApp`, then `routeUndeterminedTop`).
constraintVarNamesTy : Ty -> List String
constraintVarNamesTy (TyConstrained cs t) =
  flatMap constraintArgVarNames cs ++ constraintVarNamesTy t
constraintVarNamesTy (TyEffect _ _ t) = constraintVarNamesTy t
constraintVarNamesTy _ = []

constraintArgVarNames : Constraint -> List String
constraintArgVarNames (Constraint { constraintArgs = tys }) =
  flatMap tyVarNames tys

-- tyVarNames PLUS the signature's constraint-only vars (deduped).
tyVarNamesWithConstraints : Ty -> List String
tyVarNamesWithConstraints ty = dedup (tyVarNames ty ++ constraintVarNamesTy ty)

-- ── alias cycle detection (stage 4) ──────────────────────────────────────────
-- Collect all TyCon (type-constructor) names referenced anywhere in a surface
-- Ty.  Mirrors tyVarNames but for constructor slots.  TyVar names are alias
-- params and never alias dependencies, so they are excluded.
export
tyConNamesInTy : Ty -> List String
tyConNamesInTy (TyCon { tyConName = n }) = [n]
tyConNamesInTy (TyVar _) = []
tyConNamesInTy (TyApp a b) = tyConNamesInTy a ++ tyConNamesInTy b
tyConNamesInTy (TyFun a b) = tyConNamesInTy a ++ tyConNamesInTy b
tyConNamesInTy (TyTuple ts) = flatMap tyConNamesInTy ts
tyConNamesInTy (TyEffect _ _ t) = tyConNamesInTy t
tyConNamesInTy (TyRow _ _ _) = []
tyConNamesInTy (TyAuth _ _) = []
tyConNamesInTy (TyNamed _ t _) = tyConNamesInTy t
tyConNamesInTy (TyQual t _ _) = tyConNamesInTy t
tyConNamesInTy (TyConstrained cs t) =
  flatMap tyConNamesInConstraint cs ++ tyConNamesInTy t

tyConNamesInConstraint : Constraint -> List String
tyConNamesInConstraint (Constraint { constraintHead = iname, constraintArgs = tys }) =
  iname :: flatMap tyConNamesInTy tys

-- One table entry's node with the aliases its right-hand side names.
buildAliasGraphEntry : OrdMap Unit ->
  (TabKey, (List String, Ty)) ->
  (String, List String)
buildAliasGraphEntry aliasSet (key, (_, rhs)) = (
  aliasNode key,
  typeHeadsOf rhs
    |> map aliasNode
    |> dedup
    |> filterList (k => omHasKey k aliasSet),
)

-- The nodes of [graph] that lie on a cycle: the members of each strongly connected
-- component of two or more, and each node with an edge to itself.
cyclicNodes : OrdMap (List String) -> List String -> List String
cyclicNodes graph nodes =
  let onCycle group = match group
    [n] => if contains n (optionOr [] (omLookup n graph)) then [n] else []
    _ => group
  flatMap onCycle (tarjanSCCs nodes graph)

-- Each report is located at the alias's right-hand side, the type that refers
-- back to it, when the reading module declares the alias; an alias another
-- module declares is reported at the import that brings it in ([prog] is the
-- reading module's declarations), since its right-hand side is in another file.
--
-- Two aliases of one name in two modules are two reports, told apart by where each
-- is located.
emitCyclicAliasErrors : ModuleCtx ->
  List Decl ->
  List (TabKey, (List String, Ty)) ->
  Unit
emitCyclicAliasErrors mctx prog cyclic = each report (filterList ((key, _) => reportsAlias mctx key) cyclic)
  where
    report (key, (_, rhs)) =
      let loc =
        if aliasDeclaredBy mctx.mcCells.currentModuleRef.value key then
          firstTyLoc rhs
        else do
          owner <- tabKeyModule key
          importLocFor mctx.mcGraph.declEnvsRef.value.deReach prog owner
      pushTypeErrorOncePerSite
        mctx
        TRecursiveAlias
        loc
        "type alias `\{tabKeyName key}` is recursive; a type alias cannot refer to itself, so declare a `data` type instead"

-- Whether the module being checked reports a cycle through the alias keyed [key]: one of
-- its own, or one a module it reaches exports.  A private alias is out of its reader's
-- hands, and the module declaring it reports it; so is the alias of a module this one
-- has no import path to, which it could name at no import.
reportsAlias : ModuleCtx -> TabKey -> Bool
reportsAlias mctx key =
  let cur = mctx.mcCells.currentModuleRef.value
  let envs = mctx.mcGraph.declEnvsRef.value
  aliasDeclaredBy cur key
    || anyList
      (m =>
        Some m.demId == tabKeyModule key
          && moduleReaches envs.deReach cur m.demId
          && anyList (declaresAlias (tabKeyName key)) m.demPubDecls)
      envs.deModules

declaresAlias : String -> Decl -> Bool
declaresAlias name d = match overlayUnattributed d
  DTypeAlias { tyAliasName, ... } => tyAliasName == name
  _ => False

-- Does module [reader] declare the alias keyed [key]?  A key with no module
-- (a flat program's) is the reader's own.
aliasDeclaredBy : String -> TabKey -> Bool
aliasDeclaredBy reader key = match tabKeyModule key
  Some owner => owner == reader
  None => True

-- The module a key's declaration belongs to, if it names one.
tabKeyModule : TabKey -> Option String
tabKeyModule (TkIdent (Ident _ origin _)) =
  identOriginFold None (mid => Some mid) origin
tabKeyModule (TkBare _ _) = None

-- Cycle-detection pre-pass over aliasTableRef.  MUST run after the aliases are
-- in the table and BEFORE any fromAstType* call (which would infinite-loop on a
-- cyclic alias via the recursive expansion added in stages 2–3); a declaration's
-- fields elaborate during registration, so `registerAliases` and
-- `registerImportOverlay` run it between their alias and non-alias folds.
-- A rerun finds nothing new and the diagnostic is message-deduped.
-- For each alias found on a cycle:
--   (1) emits a deduped type_error naming the offending alias;
--   (2) removes it from aliasTableRef so the expansion seam falls through to an
--       opaque TCon and cannot recurse → no stack overflow.
-- [prog] is the reading module's declarations, whose imports locate a report of
-- an alias another module declares.
export
rejectCyclicAliases : ModuleCtx -> List Decl -> Unit
rejectCyclicAliases mctx prog
  -- A module's table holds aliases of the graph only.
  | mctx.mcGraph.declEnvsRef.value.deAliasesAcyclic = ()
  | otherwise =
    let whole = mctx.mcCells.aliasTableRef.value.atRows
    match cyclicAliases whole
      [] => ()
      cyclic =>
        let cyclicSet =
          omFromNames (map (e => aliasNode (fst e)) cyclic) omEmpty
        let isCyclic entry = omHasKey (aliasNode (fst entry)) cyclicSet
        -- The table lists the later declaration first.
        emitCyclicAliasErrors mctx prog (reverseL cyclic)
        mctx.mcCells.aliasTableRef :=
          aliasTable (filterList (e => not (isCyclic e)) whole)

-- The entries of the table [whole] that lie on a cycle, in its order.
cyclicAliases : List (TabKey, (List String, Ty)) ->
  List (TabKey, (List String, Ty))
cyclicAliases whole =
  let table = aliasesNamingAliases whole
  let aliasKeys = map (e => aliasNode (fst e)) table
  let aliasSet = omFromNames aliasKeys omEmpty
  -- first entry wins a duplicate key, as `lookupAssoc` did over the list
  let graph =
    omFromPairs (reverseL (map (buildAliasGraphEntry aliasSet) table)) omEmpty
  match cyclicNodes graph aliasKeys
    [] => []
    cyclic =>
      let cyclicSet = omFromNames cyclic omEmpty
      filterList (e => omHasKey (aliasNode (fst e)) cyclicSet) table

-- The entries of [table] that a cycle can hold: those spelled like an alias whose
-- right-hand side names some alias's spelling.  Few do, and the test renders no key,
-- where the graph over the rest renders every one.
aliasesNamingAliases : List (TabKey, (List String, Ty)) ->
  List (TabKey, (List String, Ty))
aliasesNamingAliases table =
  let nameOf entry = tabKeyName (fst entry)
  let names = omFromNames (map nameOf table) omEmpty
  let naming =
    filterList
      ((_, (_, rhs)) =>
        anyList (k => omHasKey (tabKeyName k) names) (typeHeadsOf rhs))
      table
  let linked = omFromNames (map nameOf naming) omEmpty
  filterList (entry => omHasKey (nameOf entry) linked) table

-- [ty] converted with fresh variables, and the name→fresh-tyvar map (the same fresh
-- vars used in the Mono), so a caller can check post-unify whether each
-- annotation tyvar stayed a distinct unbound var (C3 AnnotationTooGeneral).
-- An annotation is a written type (EFFECTS-SEMANTICS §6.2), judged where it
-- converts: its kind error is reported here, and what the judgement rejects
-- converts as a variable (`recoveredScope`).
-- A written type converted with fresh variables: the type, the variable each
-- written name got, and its row variables and authority binders.
public export data ConvertedTy = ConvertedTy {
  ctMono : Mono,
  ctVars : List (String, Mono),
  ctSigVars : SigVars,
}

-- A signature as a scheme, with the variable each written name got and its row
-- variables and authority binders.
public export data SigScheme = SigScheme {
  ssScheme : Scheme,
  ssVars : List (String, Mono),
  ssSigVars : SigVars,
}

export
astTypeFreshTbl : ModuleCtx -> Ty -> ConvertedTy
astTypeFreshTbl mctx ty =
  reportMixedVariables mctx [] None [ty]
  reportWrittenKinds mctx (kindScopeOf mctx) [] None [(Some KType, ty)]
  checkBinderDomains mctx ty
  freshTblWith recoveredScope mctx ty

-- [ty] converted with a fresh variable per written variable, [written] the
-- form of [ty] that converts with its extra variables.
freshTblWith : (ModuleCtx -> List (String, Mono) -> Ty -> (Ty, List (String, Mono))) ->
  ModuleCtx ->
  Ty ->
  ConvertedTy
freshTblWith written outer ty = atSignature
  outer
  ty
  (mctx =>
    let kinds = qualifiedKindScope mctx [] ty
    let (tyVars, rows, auths) = signatureNames mctx kinds ty
    let etbl = sigVarsForWith mctx kinds ty rows auths
    let tvs = freshTvMap mctx tyVars
    let (converted, scope) = written mctx tvs ty
    -- The type converts while its binders still carry what they write.
    let mono = fromAstTypeE mctx etbl scope converted
    each (wantBinderBound mctx) etbl.svAuths
    ConvertedTy { ctMono = mono, ctVars = tvs, ctSigVars = etbl })

-- An annotation declares no variable: its binder is one inference solves, so a
-- bound written on it is an obligation of the annotated expression, and the
-- variable carries none to assume.
wantBinderBound : ModuleCtx -> (String, Ref Authvar) -> Unit
wantBinderBound mctx (_, cell) = match authvarBound cell
  Some bound =>
    unboundAuthvar cell
    wantAuthority mctx (AVar cell) bound
  None => ()

-- The head-pin's target type: if the annotation's head is a TyCon with a known
-- declared arity (from `dataParamKindsRef`), rebuild it at that arity with fresh
-- vars (so an empty literal's wrong-arity pin is corrected); otherwise fall back
-- to the literal annotation type, which desugar wrote, so it is not judged.
export
headAnnotTy : ModuleCtx -> Ty -> Mono
headAnnotTy mctx ty = match tyAppSpine ty
  -- OCCURRENCE MINT (#1110): same source as `fromAstTypeE`'s — the identity of
  -- the annotation head being rebuilt at its declared arity.
  (TyCon { tyConName = n, tyConOrigin = o }, _) =>
    match tabNameLookup mctx.mcCells.dataParamNameIndexRef.value (tyTabKey o n)
      Some kinds => applyParams (tconFrom o n) (freshVars mctx (listLen kinds))
      None => writtenMono mctx ty
  _ => writtenMono mctx ty

writtenMono : ModuleCtx -> Ty -> Mono
writtenMono mctx ty = (freshTblWith asWritten mctx ty).ctMono

asWritten : ModuleCtx -> List (String, Mono) -> Ty -> (Ty, List (String, Mono))
asWritten _ tvs ty = (ty, tvs)

-- A diagnostic a signature's elaboration raises without a span of its own
-- lands on the signature, not on whatever the walk last visited.
atSignature : ModuleCtx -> Ty -> (ModuleCtx -> a) -> a
atSignature mctx ty body = body (mctxAtIfSome (firstTyLoc ty) mctx)

-- a signature → a scheme quantifying its free tyvars
export
sigToScheme : ModuleCtx -> Ty -> Scheme
sigToScheme mctx ty = (sigToSchemeTvs mctx ty).ssScheme

-- like sigToScheme but also returns the variables it built: the name→tyvar map,
-- and the row variables and authority binders.  A `=>` context is part of the
-- signature, so a caller reads the context's arguments under both, and each name
-- it writes is the variable the signature's body writes.  The returned scheme
-- carries those same ids, so a call-site instantiation's subst maps them.
export
sigToSchemeTvs : ModuleCtx -> Ty -> SigScheme
sigToSchemeTvs mctx ty = sigToSchemeTvsIn mctx [] ty

-- Interface methods contribute their enclosing declaration's kinds; qualified
-- signatures additionally obtain kinds from their resolved predicates.
export
sigToSchemeTvsIn : ModuleCtx -> List (String, List Kind) -> Ty -> SigScheme
sigToSchemeTvsIn outer scope ty = atSignature
  outer
  ty
  (mctx =>
    let kinds = qualifiedKindScope mctx scope ty
    let (tyVars, rows, auths) = signatureNames mctx kinds ty
    let tvs = freshTvMap mctx tyVars
    let etbl = sigVarsForWith mctx kinds ty rows auths
    -- A rejected occurrence's variable is quantified, not returned: no written
    -- name or constraint refers to it.
    let (written, quantified) = recoveredScope mctx tvs ty
    let force = bindingForceFromAst mctx etbl tvs ty
    let body = fromAstTypeE mctx etbl quantified written
    let binders =
      IdMap.fromList (map (b => (authvarIdOf b, snd b)) etbl.svAuths)
    let scheme =
      Forall
        (map (snd >> monoTyvarId) quantified)
        (map effvarIdOf etbl.svRows)
        (map authvarIdOf etbl.svAuths)
        (sourcesBeside force body binders ++ boundsOf (map snd etbl.svAuths))
        force
        body
    SigScheme { ssScheme = scheme, ssVars = tvs, ssSigVars = etbl })

-- An impl head's variables and types: [tvMap] is each type variable it writes, [vars]
-- its row variables and authority binders, and [types] its types under both.
public export data ImplHeadVars = ImplHeadVars {
  tvMap : List (String, Mono),
  vars : SigVars,
  types : List Mono,
}

-- An impl head elaborated as the declaration it is (EFFECTS-SEMANTICS §6):
-- every name it writes is a variable of the instance, a type variable in the
-- map and a row variable or an authority binder in the table.  A row name is a
-- variable wherever it is written, on an arrow or in an `Effect` slot, so the
-- head never reads it as the empty row.
export
implHeadScope : ModuleCtx -> List Ty -> ImplHeadVars
implHeadScope mctx tys =
  let (tvMap, vars) = ownScopeOf mctx tys
  ImplHeadVars {
    tvMap = tvMap,
    vars = vars,
    types = map (fromAstTypeE mctx vars tvMap) tys,
  }

-- The types [tys] in a scope of their own, where every name they write is a variable.
ownScopeOf : ModuleCtx -> List Ty -> (List (String, Mono), SigVars)
ownScopeOf mctx tys =
  let auths = dedupByName (flatMap (authArgBindersIn mctx []) tys) []
  let pats = flatMap (patternSlotNamesIn mctx []) tys
  let rows = dedup (flatMap (ty => effTailNames ty ++ rowArgNames mctx ty) tys)
  let tvMap =
    freshTvMap
      mctx
      (removeAllS (map fst auths ++ rows) (dedup (flatMap tyVarNames tys)))
  let etbl = SigVars {
    svRows = freshEffMap mctx rows,
    svAuths =
      map (b => freshAuthBinderRanged mctx (contains (fst b) pats) b) auths,
    svKinds = [],
    svAlias = None,
  }
  (tvMap, etbl)

-- What is wrong with the arguments this module gives an alias in an impl's head, a
-- `requires` and an interface method's type.  Runs after the module's aliases are
-- registered.
export
checkAliasOccurrences : ModuleCtx -> Unit
checkAliasOccurrences mctx =
  let module = mctx.mcCells.currentModuleRef.value
  each
    (given =>
      let here = mctxAtIfSome (firstTyLoc given.aoWritten) mctx
      let (tvMap, vars) = ownScopeOf here [given.aoWritten]
      readAliasArguments here vars tvMap given)
    (optionOr [] (omLookup module mctx.mcGraph.graphAliasOccurrences))

-- The type a signature's body writes, then each type its `=>` context does.
signatureTypes : Ty -> List Ty
signatureTypes ty = ty :: flatMap (c => c.constraintArgs) (sigConstraintsOf ty)

-- The variables a signature quantifies, by kind: its type variables, its row
-- variables, and its authority index binders.  A name the context alone writes is
-- one of them, after the body's.  [scope] gives the kinds of its abstract heads.
export
signatureNames : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  (List String, List String, List (String, Param))
signatureNames mctx scope ty =
  let written = signatureTypes ty
  let rowArgs = flatMap (rowArgNamesIn mctx scope) written
  let auths = flatMap (authArgBindersIn mctx scope) written
  (
    sigTyVarNames ty rowArgs (map fst auths),
    dedup (flatMap effTailNames written ++ rowArgs),
    auths,
  )

-- The table of a signature's row variables and authority binders, given its row
-- names and its index-slot binders (`signatureNames`), already walked once
-- [kinds] gives those of its abstract heads, as it gave `signatureNames`.
-- (`authArgBindersIn` looks the head's kinds up per type application, so a
-- seam that also needs the names for its type-variable set walks once and
-- hands the result here).
export
sigVarsForWith : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List String ->
  List (String, Param) ->
  SigVars
sigVarsForWith = sigVarsBeside []

-- `sigVarsForWith` where a check of the declaration the type comes from judges the
-- domains of the authorities [judged].
sigVarsBeside : List String ->
  ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List String ->
  List (String, Param) ->
  SigVars
sigVarsBeside judged mctx kinds ty rowNames auths =
  -- Binders are read off the signature's arrow spine, through any alias that
  -- stands on it (`signatureSpine`).
  let spine = signatureSpine mctx ty
  let named = namedArgTypes spine
  let authNames = map fst auths
  let (uses, bounds) = binderUsesOf mctx spine auths
  let (usesToJudge, _) =
    if omSize mctx.mcGraph.graphRun.refusedAliasesRef.value == 0 then
      (uses, bounds)
    else
      binderUsesOf mctx (standingSpine mctx ty) auths
  reportBinderDomains
    mctx
    ty
    (filterList (u => not (contains (fst u) judged)) usesToJudge)
  let written = namedArgDomains spine
  let ranged =
    binderIsPattern
      mctx.mcGraph
      written
      (flatMap (patternSlotNamesIn mctx kinds) (signatureTypes ty))
  let sv = SigVars {
    svRows = freshEffMap mctx rowNames,
    svAuths =
      map
        (b =>
          withWrittenBound
            bounds
            (withWrittenDomain
              written
              (freshAuthBinderRanged mctx (ranged (fst b)) b)))
        (filterList
          (b => authorityBinderBound named authNames (fst b))
          (dedupByName uses [])),
    svKinds = kinds,
    svAlias = None,
  }
  reportUnboundAuthorityNames mctx ty sv
  sv

-- The domain of each use of an authority name on the arrow spine [spine], [auths]
-- among them, and the bounds its named arguments write.
binderUsesOf : ModuleCtx ->
  Ty ->
  List (String, Param) ->
  (List (String, Param), List (String, (Param, Authority)))
binderUsesOf mctx spine auths =
  let stated =
    binderDomainsIn mctx.mcGraph spine
      ++ namedAtomBinders mctx.mcGraph spine
      ++ auths
  let bounds =
    writtenBinderBounds
      mctx.mcGraph
      spine
      (map fst stated ++ map fst (authorityNamesWritten mctx.mcGraph spine))
  (stated ++ map ((n, (top, _)) => (n, top)) bounds, bounds)

-- `signatureSpine`, with an alias its declaration was refused for left as written: the
-- text of one is no part of what a signature that uses it is judged by.
standingSpine : ModuleCtx -> Ty -> Ty
standingSpine mctx ty =
  let refused = mctx.mcGraph.graphRun.refusedAliasesRef.value
  let stands (key, _) = not (omHasKey (aliasNode key) refused)
  let rows = filterList stands mctx.mcCells.aliasTableRef.value.atRows
  signatureSpineIn mctx (aliasTable rows) ty

-- [binder] with the bound a named argument of the signature writes on it.
withWrittenBound : List (String, (Param, Authority)) ->
  (String, Ref Authvar) ->
  (String, Ref Authvar)
withWrittenBound bounds (n, cell) =
  each ((_, bound) => boundAuthvar cell bound) (lookupAssoc n bounds)
  (n, cell)

-- The type-variable names a signature quantifies as ORDINARY type variables:
-- everything written bare that is neither a row argument nor an authority
-- index argument (`Handle p` — kind-directed, like `Async e a`'s `e`).
sigTyVarNames : Ty -> List String -> List String -> List String
sigTyVarNames ty rows authNames =
  removeAllS (rows ++ authNames) (tyVarNamesWithConstraints ty)

-- Whether a signature's binder ranges over patterns (EFFECTS-SEMANTICS
-- §4.1).  A named argument says so itself, with the `*` of its written
-- domain; one without it ranges over the whole domain wherever it is used,
-- and a pattern slot it fills refuses it (`authArgOf`).  A bare name nothing
-- writes a range for inherits the range of the slots it fills: a pattern
-- slot anywhere makes it pattern-ranging, the meet of its slots' ranges.
binderIsPattern : GraphCtx ->
  List (String, Option EffAtomTy) ->
  List String ->
  String ->
  Bool
binderIsPattern gctx domains pats n = match lookupAssoc n domains
  Some (Some d) =>
    rangedOver gctx (EffLabel d.eatLabel d.eatOrigin) d.eatPattern
  Some None => False
  None => contains n pats

-- ── #2110: `rowArgNamesIn` with the head'S declared atom guarantee ────────
-- Structurally identical to `rowArgNamesIn` (`tc_decls_types`) — same arms, same spine
-- match, same arity guard, same fallback — but each KRow-slot occurrence is
-- reported as a PAIR `(var, atoms this head's declaration charges at that
-- slot)` instead of a bare name, and an occurrence at a slot the head's values
-- never perform (`inferParamRowAtoms`) is not reported.
--
-- Why the atoms are needed (the #2110 over-rejection).  `methodEffRetOccs`
-- padded every such occurrence to `(e, [])` — "this return position carries `e`
-- and guarantees nothing" — which is right for an ABSTRACT head and wrong for a
-- declared one.  `data Slot e = Slot (Unit -> <Stdout | e> Unit)` re-supplies
-- <Stdout> at every use of `Slot e`, including `Slot <>`, so the point-free
-- relay `stash : (Unit -> <Stdout | e> Unit) -> Slot e` launders nothing and
-- must be accepted.  `data Bare e = Bare (Unit -> <e> Unit)` guarantees
-- nothing, so the same relay into `Bare e` DOES launder (at `e := <>` the field
-- reads back `Unit -> <> Unit` and prints) and must stay rejected.  The two
-- differ ONLY in the declaration, which is why the evidence has to come from
-- the table and cannot be read off the use site.
--
-- An ABSTRACT head (the graded [scope] arm) guarantees nothing and keeps `[]`:
-- what `f e a` charges depends on the impl, so the declaration cannot say.
export
rowArgAtomsIn : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List (String, List Atom)
rowArgAtomsIn mctx scope x0 = go x0
  where
    go (TyApp a b) =
      let kinded = match tyAppSpine (TyApp a b)
        (TyCon { tyConName = n, tyConOrigin = o }, args) =>
          rowArgAtomsApp mctx scope o n args
        (TyVar h, args) => rowArgAtomsVarApp mctx scope h args
        _ => None
      match kinded
        Some occs => occs
        None => go a ++ go b
    go (TyFun a b) = go a ++ go b
    go (TyTuple ts) = flatMap (rowArgAtomsIn mctx scope) ts
    go (TyEffect _ _ t) = go t
    go (TyConstrained _ t) = go t
    go (TyNamed _ t _) = go t
    go (TyQual t _ _) = go t
    go (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

rowArgAtomsApp : ModuleCtx ->
  List (String, List Kind) ->
  TyConOrigin ->
  String ->
  List Ty ->
  Option (List (String, List Atom))
rowArgAtomsApp mctx scope o n args =
  match (appliedKinds
    mctx.mcCells.dataParamNameIndexRef.value
    (tyTabKey o n)
    args)
    Some kinds =>
      Some
        (krowArgVarAtoms
            mctx.mcGraph
            kinds
            (optionOr [] (paramRowAtomsOf mctx (tyTabKey o n)))
            args
          ++ flatMap (rowArgAtomsIn mctx scope) args)
    _ => None

rowArgAtomsVarApp : ModuleCtx ->
  List (String, List Kind) ->
  String ->
  List Ty ->
  Option (List (String, List Atom))
rowArgAtomsVarApp mctx scope h args = match lookupAssoc h scope
  Some kinds if listLen args <= listLen kinds =>
    Some
      (krowArgVarAtoms mctx.mcGraph kinds [] args
        ++ flatMap (rowArgAtomsIn mctx scope) args)
  _ => None

-- `krowArgVarNames`' pair-returning twin.  [decls] is the head's per-parameter
-- guarantee list, walked in lockstep with the kinds and the args; it runs out
-- (or was never registered) into `[]`, the no-guarantee verdict.
export
krowArgVarAtoms : GraphCtx ->
  List Kind ->
  List (Option (List Atom)) ->
  List Ty ->
  List (String, List Atom)
krowArgVarAtoms _gctx [] _ _ = []
krowArgVarAtoms _gctx _ _ [] = []
krowArgVarAtoms gctx (KRow :: ks) decls ((TyVar n) :: as2) =
  slotAtoms [n] [] decls ++ krowArgVarAtoms gctx ks (restAtoms decls) as2
krowArgVarAtoms gctx (KRow :: ks) decls ((TyRow labels tails _) :: as2) =
  slotAtoms tails (atomsOfWritten gctx labels) decls
    ++ krowArgVarAtoms gctx ks (restAtoms decls) as2
krowArgVarAtoms gctx (_ :: ks) decls (_ :: as2) =
  krowArgVarAtoms gctx ks (restAtoms decls) as2

-- [tails], written in the slot [decls] starts at beside the atoms [written], each with
-- those atoms and the ones the declaration guarantees there; nothing for a slot whose
-- row its values never perform.
slotAtoms : List String ->
  List Atom ->
  List (Option (List Atom)) ->
  List (String, List Atom)
slotAtoms tails written decls = match optionOr (Some []) (head decls)
  None => []
  Some declared => map (n => (n, atomsNorm (written ++ declared))) tails

restAtoms : List (Option (List Atom)) -> List (Option (List Atom))
restAtoms [] = []
restAtoms (_ :: rest) = rest

-- ONE walk over a PRELUDE declaration list, picking up each built-in class's declared
-- origin and its presence.  Only `DInterface` decls contribute, and only the four fixed
-- spellings — so the population is closed even though the walk is over a decl list.
export
builtinClassesOf : List Decl -> BuiltinClasses
builtinClassesOf decls = builtinClassesGo decls emptyBuiltinClasses

-- The presence bit is set only by a declaration with at least one method, so a
-- methodless `interface Num a` leaves its class absent and the three gates (#1539)
-- OFF.  A bare non-empty-declarations test (`≥1 declaration` rather than `≥1 method`)
-- would turn them ON for that declaration.  The ORIGIN is still set unconditionally:
-- the origin half's population is #1446's.
export
builtinClassesGo : List Decl -> BuiltinClasses -> BuiltinClasses
builtinClassesGo [] acc = acc
builtinClassesGo ((DAttrib _ d) :: rest) acc =
  builtinClassesGo rest (builtinClassesGo [d] acc)
builtinClassesGo ((DInterface { name, ifaceOrigin = o, methods, ... }) :: rest) acc =
  builtinClassesGo rest (builtinClassSet name o (isNonEmptyL methods) acc)
builtinClassesGo (_ :: rest) acc = builtinClassesGo rest acc

-- the CLOSED spelling→member map, written once.  A name that is not one of the four
-- contributes nothing, which is what makes `builtinClassesGo` safe to run over a decl
-- list that may contain user declarations (the flattened-prelude arm).
-- Presence and identity accumulate together: once a method-bearing declaration has
-- established a class, later modules cannot replace that identity. A methodless
-- declaration leaves the slot open for a later method-bearing declaration.
builtinClassSet : String ->
  TyConOrigin ->
  Bool ->
  BuiltinClasses ->
  BuiltinClasses
builtinClassSet "Num" _ _ acc
  | acc.bcNumPresent = acc
builtinClassSet "Num" o p acc =
  BuiltinClasses { acc | bcNum = o, bcNumPresent = acc.bcNumPresent || p }
builtinClassSet "Eq" _ _ acc
  | acc.bcEqPresent = acc
builtinClassSet "Eq" o p acc =
  BuiltinClasses { acc | bcEq = o, bcEqPresent = acc.bcEqPresent || p }
builtinClassSet "Ord" _ _ acc
  | acc.bcOrdPresent = acc
builtinClassSet "Ord" o p acc =
  BuiltinClasses { acc | bcOrd = o, bcOrdPresent = acc.bcOrdPresent || p }
builtinClassSet "Semigroup" _ _ acc
  | acc.bcSemigroupPresent = acc
builtinClassSet "Semigroup" o p acc = BuiltinClasses { acc |
  bcSemigroup = o,
  bcSemigroupPresent = acc.bcSemigroupPresent || p,
}
builtinClassSet _ _ _ acc = acc

-- ── data declarations → constructor schemes ───────────────────────────────
export
registerData : TcEnv -> Decl -> TcEnv
-- An attributed declaration registers as the one it wraps, as `dataEnvAddDecl` indexes it.
registerData env (DAttrib _ d) = registerData env d
registerData env (DData { dataName = name, dataParams = params, dataParamKinds = anns, dataCtors = variants, dataCtorBinders = binders, dataOrigin = o, dataNameLoc = nloc }) = registeringAt
  nloc
  env
  (at => registerVariants o at name params anns variants binders)
-- DECLARATION MINT: `tyAliasOrigin` is the alias's own
-- identity, stamped by `stampDeclOrigins` at the module that declared it — the
-- same source `registerVariants` takes `dataOrigin`/`newtypeOrigin` from, and
-- for the same reason (see its note: it must not come from ambient state).
registerData env (DTypeAlias { tyAliasName = name, tyAliasParams = params, tyAliasRhs = rhs, tyAliasOrigin = o }) =
  -- #2121 / EFFECTS-SEMANTICS §6.2: an alias head's DECLARED kinds are recorded
  -- like a data head's (`recordDeclKinds`), so `type BoxAlias (e : Effect) a =
  -- Box e a` accepts a row at its `e` slot.  `headRemainingKinds` still
  -- abstains on an alias (it checks `aliasTableRef` first), so the
  -- graded-instance-head check is unaffected; only the row-slot readers see
  -- the entry.
  env.teDyn.dcModule.mcCells.aliasTableRef :=
    aliasTableWith
      (tyTabKey o name, (params, rhs))
      env.teDyn.dcModule.mcCells.aliasTableRef.value
  env
registerData env (DNewtype { newtypeName = name, newtypeParams = params, newtypeParamKinds = anns, newtypeCtor = con, newtypeCtorBinders = binders, newtypeFieldTy = fty, newtypeOrigin = o, newtypeNameLoc = nloc }) = registeringAt
  nloc
  env
  (at =>
    registerVariants
      o
      at
      name
      params
      anns
      [Variant con (ConPos [fty])]
      [binders])
-- THE `DInterface` arm is gone, and its absence is the point.
-- #822 registered each interface type-parameter's slot kinds here, into
-- a ref table, *"because every consumer must see the table BEFORE the first
-- signature is elaborated, which is exactly registerAllData's slot"*.  That timing
-- constraint dissolved with the table: neither surviving consumer reads a ref at all
-- — `declGradedScope` computes the kinds from the very declaration it is elaborating,
-- and stage K's `CE` computes them once in the driver PREAMBLE, before any module
-- walks.  An interface therefore contributes nothing to `registerData` and falls
-- through to the catch-all below.
registerData env _ = env

-- A declaration's field types are read outside every construct, so a report
-- raised while reading them is placed at the declaration's name. The
-- environment handed back is at the caller's position again.
registeringAt : Option Loc -> TcEnv -> (TcEnv -> TcEnv) -> TcEnv
registeringAt loc env register =
  envAt env.teDyn.dcModule.mcLoc (register (envAtIfSome loc env))

-- ── record metadata registration & instantiation ──────────────────────────
-- `registerRecordInfoKeyed` is the sole registration writer of `recordPopRef` and
-- `fieldOwnersRef`, which `freshModuleCtx` clears together.  `fieldOwnersRef` is
-- keyed by field and lists constructor spellings, so a key it lists may hold a
-- declaration without the field beside the one with it.
-- registerRecordInfoKeyed uses a distinct registry KEY and result TYPE name:
-- for a record they coincide, but a named-field data variant is keyed by its
-- constructor (DInterface) while its values have the data type (Decl).
-- ([refused] are the variables that stand for field types the declaration's check
-- refuses, `recoveredVariants`.)
-- (`o` is the DECLARATION's identity, carried down from `registerVariants` — see
-- its note.  It belongs to `typeName`, not to `key`: the result type is the data
-- type, and a named-field variant is keyed by its constructor.)
registerRecordInfoKeyed : ModuleCtx ->
  TyConOrigin ->
  String ->
  String ->
  List String ->
  List Kind ->
  List String ->
  List (String, KindAnn) ->
  List Field ->
  Unit
registerRecordInfoKeyed mctx o key typeName params kinds refused binders fields =
  let paramReprs = mintParamReprs mctx params kinds
  let refusedTvs = refusedTvMap mctx refused
  let tvs = refusedTvs ++ ktypeTvs params kinds paramReprs
  let opened = existentialCells mctx binders
  recordExistentials mctx.mcGraph opened
  let etbl = sigVarsWithAuths opened (paramEtbl params kinds paramReprs)
  let result = applyParams (tconFrom o typeName) paramReprs
  let fieldMonos = map (recFieldMono mctx etbl tvs) fields
  let ri =
    RecordInfo
      (collectTyIds (paramReprs ++ map snd refusedTvs))
      (collectAuthvarIds paramReprs ++ map (c => authvarId (snd c)) opened)
      result
      fieldMonos
      (omFromPairs (reverseL fieldMonos) omEmpty)
  mctx.mcCells.recordPopRef :=
    spInsert
      (mkIdent NsCtor o key)
      key
      typeName
      ri
      mctx.mcCells.recordPopRef.value
  mctx.mcCells.fieldOwnersRef :=
    addFieldOwners key (map fst fieldMonos) mctx.mcCells.fieldOwnersRef.value

-- Add `key` as an owner of each of its field names in the field→owners multimap.
-- Order/dedup is not maintained here — fieldOwnerNames `sortUniqS`es the value on
-- read — so this only needs to preserve the SET of owner keys per field.
export
addFieldOwners : String ->
  List String ->
  OrdMap (List String) ->
  OrdMap (List String)
addFieldOwners key fields m =
  fold
    (owners fn => omInsert fn (key :: optionOr [] (omLookup fn owners)) owners)
    m
    fields

-- DECLARATION MINT (#1110).  This head Mono becomes every constructor's scheme
-- RETURN type, so it is the head `headTyconMono` reads at every dispatch goal —
-- the goal side of the key whose impl side (`headTyconTy`) has had identity
-- since resolve started stamping.  `o` is `DData.dataOrigin` /
-- `DNewtype.newtypeOrigin`, threaded from `registerData`'s record pattern.
--
-- It must come from the decl, not from ambient state.  `registerAllData` runs
-- over the imported ctor type decls — OTHER modules' decls — so a "current module"
-- id would attribute every imported type to the importer.  That is the same
-- class of wrongness #1219 eliminated on the flat path, and it is why this unit
-- was blocked until the decl-layer carriers landed (#1225).
registerVariants : TyConOrigin ->
  TcEnv ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (List (String, KindAnn)) ->
  TcEnv
registerVariants o env name params anns written binders =
  -- the head's kinds were recorded ahead of every declaration (`recordDeclKinds`)
  let kinds = declParamKinds env.teDyn.dcModule.mcGraph params anns
  -- a field type the declaration's check refuses is any type to its uses
  let (variants, refused) =
    recoveredVariants env.teDyn.dcModule o name params written
  -- The VARIANCE row is not written here: `seedParamPolarityFixpointScoped` runs over
  -- every declaration list before its declarations are registered, and a single pass
  -- would read a self or forward reference as an unknown variance.
  -- #2110: the atom-guarantee twin, from the same decl-borne identity.  It reads the
  -- polarity table that fixpoint wrote.
  recordParamRowAtoms
    env.teDyn.dcModule
    o
    name
    (inferParamRowAtoms
      env.teDyn.dcModule.mcGraph
      env.teDyn.dcModule.mcCells.dataParamPolarityRef.value
      params
      anns
      variants)
  let paramReprs = mintParamReprs env.teDyn.dcModule params kinds
  let refusedTvs = refusedTvMap env.teDyn.dcModule refused
  let tvs = refusedTvs ++ ktypeTvs params kinds paramReprs
  let etbl = paramEtbl params kinds paramReprs
  let paramTyIds = collectTyIds (paramReprs ++ map snd refusedTvs)
  let rowEffvarIds = collectRowEffvarIds paramReprs
  let authvarIds = collectAuthvarIds paramReprs
  let result = applyParams (tconFrom o name) paramReprs
  registerNamedFieldVariants
    env.teDyn.dcModule
    o
    name
    params
    kinds
    refused
    variants
    binders
  addVariants
    env
    o
    name
    tvs
    etbl
    paramTyIds
    rowEffvarIds
    authvarIds
    result
    variants
    (padCtorBinders variants binders)

-- The sole place that registers a type in `dataParamKindsRef`; `declEnvSeedDataUniverse`
-- and `freshModuleCtx` replace the whole table.  Prepends, so a later
-- registration shadows an earlier one
-- under `lookupAssoc`'s first-match — the module's own decls are registered as a FRONT
-- overlay over the data universe and therefore win, which is the ordering every reader
-- assumes (see the data-env binding in checkBodyImpl).
-- (`o` is the DECLARATION's identity; see `tyTabKey`.)
recordCtors : GraphCtx ->
  TyConOrigin ->
  String ->
  DataVis ->
  List String ->
  List Variant ->
  Unit
recordCtors gctx o name vis params variants =
  gctx.crossRun.universeDataCtors :=
    (tyTabKey o name, (vis, params, variants))
      :: gctx.crossRun.universeDataCtors.value

-- Called once per head, by `recordDeclKinds` ahead of the declarations
-- (`registerAllData`): a constant-time prepend, never a scan of the table,
-- which grows with every imported module.
recordParamKinds : ModuleCtx -> TyConOrigin -> String -> List Kind -> Unit
recordParamKinds mctx o name kinds =
  let entry = (tyTabKey o name, kinds)
  mctx.mcCells.dataParamKindsRef :=
    entry :: mctx.mcCells.dataParamKindsRef.value
  -- #2158: keep the name-only index in lockstep — an insert here because this
  -- call only ADDS one key, where `declEnvSeedDataUniverse` REPLACES the whole
  -- table (it reads its module's whole prefix out of `deNameIndexBefore` in one
  -- `omLookup`).  A duplicate name insert is a harmless no-op (Set semantics),
  -- which is what makes "own registrations on TOP of the universe" work here
  -- without the index needing the list's ordering.
  mctx.mcCells.dataParamNameIndexRef :=
    tabNameIndexOnto [entry] mctx.mcCells.dataParamNameIndexRef.value

-- ── #2110: the ATOM-GUARANTEE half, third sibling of the two above ────────
-- Same key (`tyTabKey o name`), same prepend, same first-match read.  Per
-- parameter, the atoms this DECLARATION charges at every occurrence of that
-- parameter — the coverage evidence `methodEffRetOccs` needs to tell a wrapper
-- that re-supplies an atom (`data Slot e = Slot (Unit -> <Stdout | e> Unit)`,
-- where `Slot <>` still unfolds to a `<Stdout>`-performing field) from one that
-- swallows it (`data Bare e = Bare (Unit -> <e> Unit)`, where `Bare <>` hands
-- back a pure-typed function that prints).
--
-- The key is identity-bearing (`tyTabKey` carries the DECLARATION's
-- `TyConOrigin`), so a row can only ever answer for the very
-- declaration that wrote it.  An entry written while checking one module is not
-- visible to an importer (`publicDataDecls` drops `VisAbstract` before an
-- importer's `registerVariants` sees the decl), so the table is seeded per
-- module by `declEnvSeedDataUniverse` from `deAtomsBefore`, exactly like its
-- two siblings; see `declEnvRowAtomsChain`.  A MISS reads as "no guarantee"
-- (`[]`): an over-rejection, loud, never a launder.
recordParamRowAtoms : ModuleCtx ->
  TyConOrigin ->
  String ->
  List (Option (List Atom)) ->
  Unit
recordParamRowAtoms mctx o name atomss =
  let entry = (tyTabKey o name, atomss)
  mctx.mcCells.dataParamRowAtomsRef :=
    tabNameIndexOnto [entry] mctx.mcCells.dataParamRowAtomsRef.value

-- Per `Effect` parameter, the atoms guaranteed at every one of its occurrences in the
-- declaration's fields that a value of the type performs, and `None` when no field
-- performs it.  Mirrors the kind pass and `inferParamPolarities`' shape: one pass over
-- `payloadAstTypes`, positional result.
--
-- Intersection, not union, and every performed occurrence counts, one that carries no
-- labels included.  `data D (e : Effect) = D (Unit -> <Stdout | e> Unit) (Inner e)`
-- guarantees nothing about `e`: a caller at `e := <>` can project the second field and
-- observe `e` through whatever `Inner`'s own slot is.  So a bare `TyVar e` occurrence
-- contributes the empty atom list and drives the intersection to empty; no other
-- declaration's atoms are read, which can only under-report.
--
-- An occurrence at a contravariant position (`polMul` over [tab], the polarity table) is
-- no guarantee either way: the callback in `data Demand (e : Effect) =
-- Demand ((Unit -> <Stdout | e> Unit) -> Unit)` is run by whoever supplies it, and no
-- `Demand e` performs `e`.  A declaration that writes no constructor (an `extern data`)
-- says nothing of its values, so it guarantees nothing and may perform every parameter.
inferParamRowAtoms : GraphCtx ->
  List (TabKey, List Polarity) ->
  List String ->
  List (Option KindAnn) ->
  List Variant ->
  List (Option (List Atom))
inferParamRowAtoms gctx tab params anns variants =
  let fieldTys = flatMap (v => payloadAstTypes (variantPayload v)) variants
  map
    ((p, ann) =>
      if isEffectKind ann && isNonEmptyL variants then
        performedAtoms
          gctx
          (flatMap (t => paramOccurrences tab p PCo t) fieldTys)
      else
        Some [])
    (zipL params (padAnns params anns))

performedAtoms : GraphCtx ->
  List (Polarity, List EffAtomTy) ->
  Option (List Atom)
performedAtoms gctx occs = match filterMap performedLabels occs
  [] => None
  performed =>
    Some (intersectDeclAtoms gctx (map (atomsOfWritten gctx) performed))

-- The labels beside an occurrence a value of the type may perform.
performedLabels : (Polarity, List EffAtomTy) -> Option (List EffAtomTy)
performedLabels (PCo | PInv, labels) = Some labels
performedLabels (PContra | PPhantom, _) = None

-- The atoms present at EVERY occurrence, under the same subsumption relation
-- the coverage check itself uses (`atomsEscape`, so a whole label at one
-- occurrence covers a narrow atom at another, and a parameterized atom is kept only where
-- every occurrence's row admits it).
intersectDeclAtoms : GraphCtx -> List (List Atom) -> List Atom
intersectDeclAtoms _gctx [] = []
intersectDeclAtoms gctx (first :: rest) =
  filterList (x => allList (b => isEmptyL (atomsEscape gctx [x] b)) rest) first

-- one representation per param shared across all ctors: KType (or an arrow
-- over it) → fresh TVar,
-- KRow → a TEff wrapping a fresh effvar (the row the param stands for),
-- KAuth → a TAuth over a fresh authority variable named after the parameter.
mintParamReprs : ModuleCtx -> List String -> List Kind -> List Mono
mintParamReprs mctx (_ :: ps) (KType :: ks) =
  freshVar mctx () :: mintParamReprs mctx ps ks
mintParamReprs mctx (_ :: ps) ((KArrow _ _) :: ks) =
  freshVar mctx () :: mintParamReprs mctx ps ks
mintParamReprs mctx (_ :: ps) (KRow :: ks) =
  TEff (EffRow [] (Some (freshEffvar mctx ()))) :: mintParamReprs mctx ps ks
mintParamReprs mctx (p :: ps) ((KAuth l pat) :: ks) =
  TAuth
      (AVar
        (freshAuthvarRanged
          mctx
          (dtopFor mctx.mcGraph l)
          pat
          (Some (plainBinder p))))
    :: mintParamReprs mctx ps ks
mintParamReprs _mctx _ _ = []

-- KType and KArrow param names → their TVar (the tvs map fromAstTypeE consults
-- for tyvars)
ktypeTvs : List String -> List Kind -> List Mono -> List (String, Mono)
ktypeTvs (p :: ps) (KType :: ks) (r :: rs) = (p, r) :: ktypeTvs ps ks rs
ktypeTvs (p :: ps) ((KArrow _ _) :: ks) (r :: rs) = (p, r) :: ktypeTvs ps ks rs
ktypeTvs (_p :: ps) (_ :: ks) (_ :: rs) = ktypeTvs ps ks rs
ktypeTvs _ _ _ = []

-- KRow param names → the effvar cell inside their TEff repr, so a field's `<e>`
-- and a nested `Async e a` row-arg resolve to the SAME cell the result carries;
-- KAuth param names → the authority cell inside their TAuth repr, so a field's
-- `String @p`, `<L p>` and `Other p` all name the cell the result carries.
paramEtbl : List String -> List Kind -> List Mono -> SigVars
paramEtbl params kinds reprs = SigVars {
  svRows = krowRows params kinds reprs,
  svAuths = kauthCells params kinds reprs,
  svKinds = [],
  svAlias = None,
}

kauthCells : List String -> List Kind -> List Mono -> List (String, Ref Authvar)
kauthCells (p :: ps) ((KAuth _ _) :: ks) ((TAuth (AVar cell)) :: rs) =
  (p, cell) :: kauthCells ps ks rs
kauthCells (_p :: ps) (_ :: ks) (_ :: rs) = kauthCells ps ks rs
kauthCells _ _ _ = []

-- A constructor's existential binders (`C (p : Authority L) …`): each a fresh
-- authority the constructor's scheme quantifies beside the head's, and whose
-- id is recorded as existential so a PATTERN opens it rigid rather than
-- instantiating it flexible (`instantiateCtorPattern`).
existentialCells : ModuleCtx ->
  List (String, KindAnn) ->
  List (String, Ref Authvar)
existentialCells mctx binders =
  map
    (b => match snd b
      KindAuthority l o pat _ => (
        fst b,
        freshAuthvarRanged
          mctx
          (dtopFor mctx.mcGraph (EffLabel l o))
          (rangedOver mctx.mcGraph (EffLabel l o) pat)
          (Some (plainBinder (fst b))),
      )
      _ => (fst b, freshAuthvar mctx PUnit (Some (fst b))))
    binders

recordExistentials : GraphCtx -> List (String, Ref Authvar) -> Unit
recordExistentials _gctx [] = ()
recordExistentials gctx cells =
  gctx.graphRun.anyExistentialsRef := True
  gctx.graphRun.ctorExistentialsRef :=
    fold
      (m c => IdMap.insert (authvarId (snd c)) () m)
      gctx.graphRun.ctorExistentialsRef.value
      cells

-- positional with the variants; a short list (a decl synthesised without
-- one) reads as "no binders".
padCtorBinders : List Variant ->
  List (List (String, KindAnn)) ->
  List (List (String, KindAnn))
padCtorBinders [] _ = []
padCtorBinders (_ :: vs) (b :: bs) = b :: padCtorBinders vs bs
padCtorBinders (_ :: vs) [] = [] :: padCtorBinders vs []

krowRows : List String -> List Kind -> List Mono -> List (String, Ref Effvar)
krowRows (p :: ps) (KRow :: ks) ((TEff (EffRow _ (Some cell))) :: rs) =
  (p, cell) :: krowRows ps ks rs
krowRows (_p :: ps) (_ :: ks) (_ :: rs) = krowRows ps ks rs
krowRows _ _ _ = []

-- a named-field data variant (`C { f : T, … }`, e.g. ast's DInterface) carries a
-- record-shaped payload: register its field layout keyed by the CONSTRUCTOR name
-- but with the DATA TYPE as result type, so `C { f, … }` patterns / `C { … }`
-- literals resolve (the positional ctor scheme is still added by addVariants).
-- (`o` is `tyName`'s declaration identity, carried from `registerVariants`.)
registerNamedFieldVariants : ModuleCtx ->
  TyConOrigin ->
  String ->
  List String ->
  List Kind ->
  List String ->
  List Variant ->
  List (List (String, KindAnn)) ->
  Unit
registerNamedFieldVariants mctx o tyName params kinds refused variants binders =
  registerNamedFieldVariantsGo
    mctx
    o
    tyName
    params
    kinds
    refused
    variants
    (padCtorBinders variants binders)

registerNamedFieldVariantsGo : ModuleCtx ->
  TyConOrigin ->
  String ->
  List String ->
  List Kind ->
  List String ->
  List Variant ->
  List (List (String, KindAnn)) ->
  Unit
registerNamedFieldVariantsGo mctx o tyName params kinds refused xs0 xs1 = go xs0 xs1
  where
    go ((Variant cname (ConNamed fields _)) :: rest) (bs :: brest) =
      registerRecordInfoKeyed mctx o cname tyName params kinds refused bs fields
      go rest brest
    go (_ :: rest) (_ :: brest) = go rest brest
    go _ _ = ()

addVariants : TcEnv ->
  TyConOrigin ->
  String ->
  List (String, Mono) ->
  SigVars ->
  List Int ->
  List Int ->
  List Int ->
  Mono ->
  List Variant ->
  List (List (String, KindAnn)) ->
  TcEnv
addVariants env0 o tyName tvs etbl pIds rIds aIds res vs0 bs0 = go env0 vs0 bs0
  where
    go env ((Variant cname payload) :: rest) (binders :: brest) =
      let opened = existentialCells env.teDyn.dcModule binders
      recordExistentials env.teDyn.dcModule.mcGraph opened
      let ctorEtbl = sigVarsWithAuths opened etbl
      reportUnboundAuthorityNamesIn
        env.teDyn.dcModule
        (payloadAstTypes payload)
        ctorEtbl
      -- a report from elaborating a field (a pattern slot a binder cannot fill)
      -- points at the constructor's fields
      let ctorType =
        foldrFun
          (payloadTypesE
            (mctxAtIfSome
              (firstTyLocList (payloadAstTypes payload))
              env.teDyn.dcModule)
            ctorEtbl
            tvs
            payload)
          res
      let env2 =
        addCtor
          env
          o
          tyName
          cname
          (Forall
            pIds
            rIds
            (aIds ++ map (c => authvarId (snd c)) opened)
            []
            pureRow
            ctorType)
      go env2 rest brest
    go env _ _ = env

-- [key] is a `methodSlotKey`.
export
methodDictArityOf : ModuleCtx -> String -> Int
methodDictArityOf mctx key =
  listLen (optionOr [] (methodPredicateSlotsFor mctx.mcCells key))

export
constraintIface : Constraint -> String
constraintIface (Constraint { constraintHead = n }) = n

constraintVarNames : Constraint -> List String
constraintVarNames (Constraint { constraintArgs = args }) =
  flatMap tyVarNames args

-- A type with every saturated alias occurrence replaced by its expansion, top
-- down, so an alias inside an expansion expands too: the type the written one
-- denotes (DICT-SEMANTICS §8 I4.3).  Type constructors keep the identity resolve
-- stamped on them, and an expansion is located at the occurrence it replaces.
-- An alias applied at the wrong arity stays as written, as `fromAstTypeApp`
-- leaves it, so its `T-ALIAS-ARITY` is still reported where the head elaborates.
-- [seen] holds the aliases expanded on the current path, so a cyclic alias
-- stops; `rejectCyclicAliases` reports it.
tyAliasNormalForm : GraphAliases -> List TabKey -> Ty -> Ty
tyAliasNormalForm aliases seen ty = match aliasExpansionStep aliases ty
  Some (key, rhs) if not (anyList (k => tabKeyEq k key) seen) =>
    tyAliasNormalForm aliases (key :: seen) (locateTyAt (firstTyLoc ty) rhs)
  _ => tyAliasNormalFormKids aliases seen ty

-- The children of a type that is not itself an alias occurrence.  An applied
-- constructor's arguments are visited but its partial applications are not,
-- since `fromAstTypeApp` reads an alias's arity off the whole spine.
tyAliasNormalFormKids : GraphAliases -> List TabKey -> Ty -> Ty
tyAliasNormalFormKids aliases seen (TyApp a b) = match tyAppSpine (TyApp a b)
  (h@(TyCon { tyConName = _ }), args) =>
    fold (acc arg => TyApp acc (tyAliasNormalForm aliases seen arg)) h args
  _ =>
    TyApp (tyAliasNormalForm aliases seen a) (tyAliasNormalForm aliases seen b)
tyAliasNormalFormKids aliases seen (TyFun a b) =
  TyFun (tyAliasNormalForm aliases seen a) (tyAliasNormalForm aliases seen b)
tyAliasNormalFormKids aliases seen (TyTuple ts) =
  TyTuple (map (tyAliasNormalForm aliases seen) ts)
tyAliasNormalFormKids aliases seen (TyEffect es tails t) =
  TyEffect es tails (tyAliasNormalForm aliases seen t)
tyAliasNormalFormKids aliases seen (TyNamed n t d) =
  TyNamed n (tyAliasNormalForm aliases seen t) d
tyAliasNormalFormKids aliases seen (TyQual t ps l) =
  TyQual (tyAliasNormalForm aliases seen t) ps l
tyAliasNormalFormKids aliases seen (TyConstrained cs t) =
  TyConstrained
    (map (constraintAliasNormalForm aliases seen) cs)
    (tyAliasNormalForm aliases seen t)
tyAliasNormalFormKids _ _ t = t

constraintAliasNormalForm : GraphAliases ->
  List TabKey ->
  Constraint ->
  Constraint
constraintAliasNormalForm aliases seen (c@(Constraint { constraintArgs = args })) =
  Constraint { c | constraintArgs = map (tyAliasNormalForm aliases seen) args }

-- One saturated alias application at the root of [ty], expanded once: the
-- alias's key and its right-hand side with the arguments substituted.
aliasExpansionStep : GraphAliases -> Ty -> Option (TabKey, Ty)
aliasExpansionStep aliases ty = match tyAppSpine ty
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    let key = tyTabKey o n
    match aliasRow aliases.gaTable key
      Some (params, rhs) if listLen params == listLen args =>
        -- An atom of an alias of the module being read keeps its span, since
        -- what is wrong with it is reported at the alias.  One of another
        -- module's alias has a span in another file, and is placed where the
        -- alias is used.
        let own = isSome aliases.gaHome && tabKeyModule key == aliases.gaHome
        let written = if own then unlocatedTy rhs else spanlessTy rhs
        let auths = optionOr [] (tabNameLookup aliases.gaLabels key)
        Some (key, aliasExpansion auths (zipL params args) written)
      _ => None
  _ => None

-- An alias's right-hand side without its spans, which are the alias declaration's.
unlocatedTy : Ty -> Ty
unlocatedTy = mapTyLocs (_ => None)

-- [ty] with no span at all, an effect atom's included: an alias's right-hand side
-- as a module other than its own reads it.
spanlessTy : Ty -> Ty
spanlessTy ty =
  fst
    (mapTyFull
      (t => (mapRowAtomLocs (_ => None) (tyWithLoc (_ => None) t), True))
      ty)

-- An effect atom keeps its span: what is wrong with it is reported at the alias.
mapTyLocs : (Option Loc -> Option Loc) -> Ty -> Ty
mapTyLocs f ty = fst (mapTyFull (t => (tyWithLoc f t, True)) ty)

-- Interface method rows: each method's declaration identity, bare scheme, and
-- method-level predicate slots are constructed together.  The walk deliberately admits
-- only direct DInterface declarations; attributed-only interfaces retain their historical
-- absence from the method scheme environment.
export
ifaceMethodSchemeRows : ModuleCtx -> List Decl -> List MethodSchemeRow
ifaceMethodSchemeRows mctx decls =
  flatMap (directIfaceSchemeRows mctx) (directInterfaceDecls decls)

-- The environment and exported supplier tags must admit exactly the same
-- declarations, including the historical attributed-interface exclusion.
directInterfaceDecls : List Decl -> List Decl
directInterfaceDecls decls = filterList isDirectInterfaceDecl decls

isDirectInterfaceDecl : Decl -> Bool
isDirectInterfaceDecl (DInterface {}) = True
isDirectInterfaceDecl _ = False

directIfaceSchemeRows : ModuleCtx -> Decl -> List MethodSchemeRow
directIfaceSchemeRows mctx (DInterface { name, typarams, typaramKinds, methods, ifaceOrigin, ... }) =
  methodSchemeRows
    mctx
    (declGradedScope mctx.mcGraph typarams typaramKinds)
    IfaceRef { irName = name, irOrigin = ifaceOrigin }
    typarams
    methods
directIfaceSchemeRows _mctx _ = []

-- Exactly one `sigToSchemeTvsIn` allocation per row.  Slots are computed from that
-- allocation's tv map and quantified-id order, then installed at the same construction
-- point before the row is exposed to any projection.
methodSchemeRows : ModuleCtx ->
  List (String, List Kind) ->
  IfaceRef ->
  List String ->
  List IfaceMethod ->
  List MethodSchemeRow
methodSchemeRows mctx scope iface typarams xs0 = go xs0
  where
    go [] = []
    go ((IfaceMethod mname mty _ _) :: rest) =
      let SigScheme { ssScheme = scheme, ssVars = tvs, ssSigVars = sigVars } =
        sigToSchemeTvsIn mctx scope mty
      let slots =
        methodPredicateSlotsOfType mctx mty tvs sigVars (schemeIds scheme)
      installMethodPredicateSlots mctx (methodSlotKey iface mname) slots
      MethodSchemeRow {
          msrIface = iface,
          msrName = mname,
          msrTyparams = typarams,
          msrType = mty,
          msrScheme = scheme,
          msrPredicateTemplate = MethodPredicateTemplate {
            mptInterface = iface,
            mptArguments = methodInterfacePredicateTemplate typarams tvs,
          },
          msrMethodSlots = slots,
        }
        :: go rest

-- The context of each method of [rows]: the interface's predicate at the method's own
-- variables, then what the method's type writes.  A parameter of the interface that the
-- method's type never mentions is a variable of its own.
export
methodContexts : ModuleCtx -> List MethodSchemeRow -> OrdMap (List VecObl)
methodContexts mctx rows = omFromPairs (map (row => (methodContextKey row.msrName row.msrScheme, contextOf row)) rows) omEmpty
  where
    contextOf row =
      let own =
        map
          (optionOrElse (_ => freshVar mctx ()))
          row.msrPredicateTemplate.mptArguments
      vecOblAt row.msrIface own
        :: map
          (s => vecOblAt s.mpsPredicate.psIface (match s.mpsPredicate.psArgs
            PSArgsKnown args => args
            PSArgsUnknown => []))
          row.msrMethodSlots

vecOblAt : IfaceRef -> List Mono -> VecObl
vecOblAt iface args = VecObl {
  voIface = iface,
  voIds = map monoTyvarId (filterList isUnboundTvar args),
  voArgs = args,
}

methodInterfacePredicateTemplate : List String ->
  List (String, Mono) ->
  List (Option Mono)
methodInterfacePredicateTemplate params tvs =
  map (param => lookupAssoc param tvs) params

-- ── #259 / DICT §8 I7 (literals): the numeric literal's anchor ──────────────────
--
-- I7 fixes the class a numeric literal demands to the prelude's `Num`, and therefore
-- fixes the method it is modelled through to that interface's own `fromInt`: the row
-- whose key is (an interface decl-identical to `builtinIfaceRef BNum`, `fromInt`), out
-- of the rows env setup built.  A user's term binding contributes no row to that list,
-- so a binding spelled `fromInt` cannot re-anchor the literals in its scope.
--
-- Selected from the already-minted rows, never re-elaborated.  A second
-- `sigToSchemeTvsIn` here would hand `recordMethodDicts` a scheme whose ids no constraint
-- row is keyed by, besides shifting every downstream id.
--
-- Identity, not spelling: `sameIfaceDecl` (the one total mint, #1647) — two STAMPED
-- occurrences match on `(module, name)`, two UNSTAMPED ones by spelling, stamped never
-- matches unstamped.  A MISS is loud in the honest direction: `inferNumLit` falls to
-- `inferNumLitBare`, which is exactly the no-prelude arm (a fresh `Num`-obligated var,
-- route RNone ⇒ Int), never a user binding's type.
--
-- The literal's impl-coverage obligation is recorded against the interface selected
-- by identity here, not by a method-name lookup (#2157).  A user module declaring
-- `interface Buildable c where fromInt : Int -> c` registers a second row under the
-- key "fromInt" in the per-module table, and a by-name lookup would then demand
-- `Buildable` instead of `Num` for every numeric literal in that module, on a program
-- with no shadow of any kind.  The misfire needs only the interface declaration, no
-- impl and no use (`test/shadow_fixtures/x9_*`, `x10_*`).  The selected row is the
-- only source for the occurrence's scheme, declared type, interface identity and
-- method-level slots: a second declaration walk could pair those fields from
-- different duplicate declarations.
export
numLitRowIn : ModuleCtx -> List MethodSchemeRow -> Option MethodSchemeRow
numLitRowIn mctx rows =
  pickNumLitRow (builtinIfaceRef mctx.mcGraph BNum) "fromInt" rows

-- Numeric seeding retains the stricter declaration-identity comparison.  The general
-- admitted-method lookup below deliberately uses `sameTyConHead`; these policies serve
-- different compatibility paths and must not be merged.
pickNumLitRow : IfaceRef ->
  String ->
  List MethodSchemeRow ->
  Option MethodSchemeRow
pickNumLitRow iface mname xs0 = go xs0
  where
    go [] = None
    go (row :: rest)
      | row.msrName == mname && sameIfaceDecl row.msrIface iface = Some row
      | otherwise = go rest

-- Like the row builder but WITHOUT the installMethodPredicateSlots side effect — for
-- callers (inferOneIfaceDefaults) that only need the schemes to look up a method's
-- own type and must not double-register methodPredicateSlotsRef entries (those are
-- registered once during ifaceMethodSchemeRows at env setup).
export
methodSchemesPure : ModuleCtx ->
  List (String, List Kind) ->
  List IfaceMethod ->
  List (String, Scheme)
methodSchemesPure mctx scope xs0 = go xs0
  where
    go [] = []
    go ((IfaceMethod mname mty _ _) :: rest) =
      (mname, (sigToSchemeTvsIn mctx scope mty).ssScheme) :: go rest

-- Install the precomputed row slots through the historical first-write guard.  Empty
-- method contexts remain absent, and the preserved Flat second row construction cannot
-- replace the first build's allocation-local ids.  [key] is a `methodSlotKey`.
installMethodPredicateSlots : ModuleCtx ->
  String ->
  List MethodPredicateSlot ->
  Unit
installMethodPredicateSlots mctx key slots =
  if isEmptyL slots || isSome (methodPredicateSlotsFor mctx.mcCells key) then
    ()
  else
    setMethodPredicateSlotEntry mctx key slots

-- The sole per-run method-carrier writer.  Predicate identity, bound ids, and stable
-- positions arrive in one record-valued payload, so no split writer or absence-based
-- fallback can disagree about slot count or order.
setMethodPredicateSlotEntry : ModuleCtx ->
  String ->
  List MethodPredicateSlot ->
  Unit
setMethodPredicateSlotEntry mctx key slots =
  mctx.mcCells.methodPredicateSlotsRef :=
    (key, slots) :: mctx.mcCells.methodPredicateSlotsRef.value
  mctx.mcCells.methodPredicateSlotsMemoRef :=
    omInsert key (Some slots) mctx.mcCells.methodPredicateSlotsMemoRef.value

methodPredicateSlotsOfType : ModuleCtx ->
  Ty ->
  List (String, Mono) ->
  SigVars ->
  List Int ->
  List MethodPredicateSlot
methodPredicateSlotsOfType mctx mty tvs sigVars fullIds =
  map
    (constraintMethodPredicateSlot mctx tvs sigVars fullIds)
    (methodLevelConstraints mty)

constraintMethodPredicateSlot : ModuleCtx ->
  List (String, Mono) ->
  SigVars ->
  List Int ->
  Constraint ->
  MethodPredicateSlot
constraintMethodPredicateSlot mctx tvs sigVars fullIds c =
  let bound = constraintNameMonos (constraintVarNames c) tvs
  let ids = map monoTyvarId bound
  MethodPredicateSlot {
    mpsPredicate = PredicateSlot {
      psIface = IfaceRef {
        irName = constraintIface c,
        irOrigin = c.constraintOrigin,
      },
      psArgs =
        PSArgsKnown (map (fromAstTypeE mctx sigVars tvs) c.constraintArgs),
      psBoundIds = ids,
    },
    mpsPositions = map (id => optionOr (0 - 1) (elemIndex id fullIds)) ids,
    mpsRowIds = map effvarIdOf sigVars.svRows,
    mpsAuthIds = map authvarIdOf sigVars.svAuths,
  }

-- The polarity seed runs here, once per call, over THIS CALL'S OWN decl list and ahead
-- of every registration: a wrapper may stand above the type it wraps, and only the
-- fixpoint (`declEnvPolarityEntriesFix`) reads both in either order.  It is the only
-- writer of a declaration's variance row; `registerVariants` writes none.
--
-- The fixpoint scope is exactly the registration scope — [ds], never `prog`
-- reached from ambient state.  Two of this function's four call sites pass a
-- SUBSET (`importedCtorTypeDecls …` on the Module arm's `base`, and
-- `publicDataDecls prog0` in `appendDataUniverse`), and seeding from a subset
-- is safe: an entry whose head is outside [ds] reads
-- whatever the incoming table holds, and a head neither holds is invariant.  A
-- caller that filtered its list passes the whole one beside it
-- (`registerAllDataScoped`).
export
registerAllData : TcEnv -> List Decl -> TcEnv
registerAllData env ds =
  let aliased = registerAliases env ds ds
  judgeAliases aliased.teDyn.dcModule ds
  registerPastAliases aliased ds

-- #2112: register [ds], but run the polarity fixpoint over [allDs] — the
-- WHOLE declaration list [ds] was filtered from — and keep only [ds]'s own
-- keys.  `appendDataUniverse` registers a module's PUBLIC data into the
-- universe; a public wrapper over a PRIVATE write/contra-channel type must
-- still compose against the private declaration (the fixpoint's INPUT set is
-- not its EXPORT set — the same split `declEnvRowPolarityEntries` makes on the
-- cross-module chain), or the universe holds an invariant row for the
-- wrapper that every importer then reads first.
export
registerAllDataScoped : TcEnv -> List Decl -> List Decl -> TcEnv
registerAllDataScoped env ds allDs =
  registerPastAliases (registerAliases env ds allDs) ds

-- What precedes every field's elaboration.  Every head's declared kinds are
-- recorded, so a field may name a head declared later in the same list
-- (`data A (p : Authority L) = A (H p)` above `data H (p : Authority L)`).
-- Aliases enter the alias table ahead of every other declaration, so a field
-- naming an alias declared later in the list expands the same as one naming an
-- alias declared above it.  An alias adds no env entry, so the split fold only
-- changes the table's contents by the time fields elaborate.  The table then
-- holds every alias the fields can name, cyclic ones included, so cycles are
-- rejected here: a field naming a cyclic alias would otherwise expand it
-- forever.
registerAliases : TcEnv -> List Decl -> List Decl -> TcEnv
registerAliases env ds allDs =
  let mctx = env.teDyn.dcModule
  seedParamPolarityFixpointScoped mctx ds allDs
  recordDeclKinds mctx ds
  let env1 = fold (e d => if isAliasDecl d then registerData e d else e) env ds
  rejectCyclicAliases mctx ds
  env1

registerPastAliases : TcEnv -> List Decl -> TcEnv
registerPastAliases env ds =
  fold (e d => if isAliasDecl d then e else registerData e d) env ds

-- Judges each alias of [ds] as it is declared, whether or not anything uses it, and
-- records those it refuses.  A use reads the right-hand side again and says nothing of
-- what is inside a refused one (`throughUses`), so this runs before any field or
-- signature converts, and an alias is judged after those its right-hand side names.
judgeAliases : ModuleCtx -> List Decl -> Unit
judgeAliases mctx ds =
  let aliases = filterList isAliasDecl ds
  if isNonEmptyL aliases then
    let sc = kindScopeOf mctx
    let refused = mctx.mcGraph.graphRun.refusedAliasesRef
    each
      (node =>
        if findsErrors mctx (_ =>
          checkAliasKinds mctx sc node.anDecl
          checkAliasText mctx node.anDecl
          judgeAliasRhs mctx node.anDecl) then
          refused := omInsert node.anNode () refused.value)
      (namedFirst (flatMap aliasNodes aliases))

-- An alias declaration, the key it is known by and those its right-hand side names.
data AliasNode = AliasNode {
  anNode : String,
  anNames : List String,
  anDecl : Decl,
}

aliasNodes : Decl -> List AliasNode
aliasNodes d =
  map
    ((key, (_, rhs)) => AliasNode {
      anNode = aliasNode key,
      anNames = map aliasNode (typeHeadsOf rhs),
      anDecl = d,
    })
    (graphAliasRow d)

-- [nodes] with each after those of them that its right-hand side names.
namedFirst : List AliasNode -> List AliasNode
namedFirst nodes = reverseL (snd (fold visit (omEmpty, []) nodes))
  where
    byNode = omFromPairs (map (n => (n.anNode, n)) nodes) omEmpty
    visit (seen, done) node =
      if omHasKey node.anNode seen then
        (seen, done)
      else
        let below = filterMap (k => omLookup k byNode) node.anNames
        let (seen2, done2) =
          fold visit (omInsert node.anNode () seen, done) below
        (seen2, node :: done2)

-- The right-hand side as a use at the alias's own parameters reads it, standing as an
-- arrow's result, where a row it leads with has a reader.  A cyclic alias is out of the
-- table and has no reading.  The text is read as this declaration's own and not as one
-- an alias brings, so a part with no place of its own is placed at the right-hand side.
judgeAliasRhs : ModuleCtx -> Decl -> Unit
judgeAliasRhs mctx (DAttrib _ d) = judgeAliasRhs mctx d
judgeAliasRhs outer (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasRhs = text, tyAliasOrigin = o, tyAliasNameLoc = loc, ... }) =
  let mctx = mctxAtIfSome (orElseLoc (firstTyLoc text) loc) outer
  let named = TyCon { tyConName = n, tyConLoc = loc, tyConOrigin = o }
  let use = fold (f p => TyApp f (TyVar p)) named ps
  let kinds = qualifiedKindScope mctx [] use
  let (tyVars, rows, auths) = signatureNames mctx kinds use
  -- `checkDeclAuthorityUses` judges the parameters' domains, at the atoms.
  let etbl = sigVarsBeside ps mctx kinds use rows auths
  match aliasScopeE mctx etbl (freshTvMap mctx tyVars) use
    Some scoped =>
      let (rhs, tvs) = recoveredScope mctx scoped.stVars scoped.stTy
      reported
        (fromAstTypeE
          mctx
          SigVars { scoped.stSigVars | svAlias = None }
          tvs
          (TyFun (tyConBuiltin "Unit" None) rhs))
    None => ()
judgeAliasRhs _ _ = ()

-- Only `type` declares an alias, so the wildcard is right for every other Decl.
export
isAliasDecl : Decl -> Bool
isAliasDecl (DAttrib _ d) = isAliasDecl d
isAliasDecl (DTypeAlias { ... }) = True
isAliasDecl _ = False

-- The heads of [ds] are solved together (`declKindsIn`), against the heads the
-- table already holds, so a head may pass a parameter on to one in [ds] or to
-- one imported.
export
recordDeclKinds : ModuleCtx -> List Decl -> Unit
recordDeclKinds mctx ds =
  let solved = declKindsIn mctx.mcGraph mctx.mcCells.dataParamKindsRef.value ds
  each (p => recordDeclKindsAs mctx (snd p) (fst p)) (zipL ds solved)

recordDeclKindsAs : ModuleCtx -> Option (TabKey, List Kind) -> Decl -> Unit
recordDeclKindsAs mctx solved x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DData { dataVis = vis, dataName = name, dataParams = params, dataCtors = variants, dataOrigin = o }) =
      recordCtors mctx.mcGraph o name vis params variants
      recordSolvedKinds mctx o name solved
    go (DNewtype { newtypePub = pub, newtypeName = name, newtypeParams = params, newtypeCtor = con, newtypeFieldTy = fty, newtypeOrigin = o }) =
      let vis = if pub then VisPublic else VisAbstract
      recordCtors mctx.mcGraph o name vis params [Variant con (ConPos [fty])]
      recordSolvedKinds mctx o name solved
    go (DTypeAlias { tyAliasName = name, tyAliasOrigin = o }) =
      recordSolvedKinds mctx o name solved
    go _ = ()

recordSolvedKinds : ModuleCtx ->
  TyConOrigin ->
  String ->
  Option (TabKey, List Kind) ->
  Unit
recordSolvedKinds mctx o name (Some (_, kinds)) =
  recordParamKinds mctx o name kinds
recordSolvedKinds _mctx _ _ None = ()

-- Only a data, newtype or alias head declares parameter kinds; every other
-- declaration has none to record.
declKindEntry : GraphCtx -> Decl -> Option (TyConOrigin, String, List Kind)
declKindEntry gctx (DAttrib _ d) = declKindEntry gctx d
declKindEntry gctx (DData { dataName = name, dataParams = params, dataParamKinds = anns, dataOrigin = o }) =
  Some (o, name, declParamKinds gctx params anns)
declKindEntry gctx (DNewtype { newtypeName = name, newtypeParams = params, newtypeParamKinds = anns, newtypeOrigin = o }) =
  Some (o, name, declParamKinds gctx params anns)
declKindEntry gctx (DTypeAlias { tyAliasName = name, tyAliasParams = params, tyAliasParamKinds = anns, tyAliasOrigin = o }) =
  Some (o, name, declParamKinds gctx params anns)
declKindEntry _gctx _ = None

-- Runs [k] on the prelude of the drive over [coreDecls] and [modules], with its declared
-- kinds in the table of [mctx], the current record, then puts the table back as it was.
-- The extern catalog's signatures are elaborated against the prelude, whose own pass comes
-- later: they see its kinds, and that later pass still records each head once, so no
-- lookup scans a duplicate row. Only a head with a parameter whose kind is
-- not `Type` is recorded: every other head reads as it does with no entry,
-- which is how the catalog read before any prelude head declared a kind.
export
withDeclParamKinds : ModuleCtx ->
  List Decl ->
  List (String, List Decl) ->
  (List Decl -> a) ->
  a
withDeclParamKinds mctx coreDecls modules k =
  let prelude = drivenPrelude coreDecls modules
  withDeclaredKinds mctx prelude (_ => k prelude)

-- Runs [k] with the kinds the heads among [decls] declare in the table of
-- [mctx], then puts the table back as it was.
export
withDeclaredKinds : ModuleCtx -> List Decl -> (Unit -> a) -> a
withDeclaredKinds mctx decls k =
  let kinds = mctx.mcCells.dataParamKindsRef.value
  let names = mctx.mcCells.dataParamNameIndexRef.value
  each (recordDeclaredKinds mctx) decls
  let result = k ()
  mctx.mcCells.dataParamKindsRef := kinds
  mctx.mcCells.dataParamNameIndexRef := names
  result

-- The prelude of a drive: when the prelude is the program, the drive's one module.
drivenPrelude : List Decl -> List (String, List Decl) -> List Decl
drivenPrelude [] [("core", prog)] = prog
drivenPrelude coreDecls _ = coreDecls

recordDeclaredKinds : ModuleCtx -> Decl -> Unit
recordDeclaredKinds mctx d = match declKindEntry mctx.mcGraph d
  Some (o, name, kinds) if anyList kindIsDeclared kinds =>
    recordParamKinds mctx o name kinds
  _ => ()

export
kindIsDeclared : Kind -> Bool
kindIsDeclared KType = False
kindIsDeclared (KArrow d r) = kindIsDeclared d || kindIsDeclared r
kindIsDeclared (KRow | KAuth _ _) = True

-- The variables a signature or an impl head declares, of every sort, under
-- their written names.
export
declaredVarMonos : List (String, Mono) -> SigVars -> List (String, Mono)
declaredVarMonos tvs vars =
  tvs
    ++ map ((n, cell) => (n, TEff (EffRow [] (Some cell)))) vars.svRows
    ++ map ((n, cell) => (n, TAuth (AVar cell))) vars.svAuths

-- [vars] without a variable the signature writes only on its leading row.  That
-- row bounds evaluating the binding and is no part of the value's type, so
-- nothing instantiates its tail (EFFECTS-SEMANTICS §4.1).
export
sigVarsIn : Map Int Unit -> Map Int Unit -> SigVars -> SigVars
sigVarsIn rows auths vars = SigVars {
  svRows = filterList (p => IdMap.has (effvarIdOf p) rows) vars.svRows,
  svAuths = filterList (p => IdMap.has (authvarIdOf p) auths) vars.svAuths,
  svKinds = vars.svKinds,
  svAlias = None,
}

-- [ty] converted with fresh variables, and the variables of the instance, as
-- `sigToSchemeTvs` returns them
export
instantiateSigTracked : ModuleCtx ->
  Ty ->
  (Mono, List (String, Mono), SigVars, Option EffRow)
instantiateSigTracked outer ty = atSignature outer ty (mctx =>
  let kinds = qualifiedKindScope mctx [] ty
  let (tyVars, rows, auths) = signatureNames mctx kinds ty
  let tvs = freshTvMap mctx tyVars
  let etbl = sigVarsForWith mctx kinds ty rows auths
  let (written, scope) = recoveredScope mctx tvs ty
  (
    fromAstTypeE mctx etbl scope written,
    tvs,
    etbl,
    writtenBindingForce mctx etbl tvs ty,
  ))

export
constraintNameMonos : List String -> List (String, Mono) -> List Mono
constraintNameMonos names tvMap = filterMap (n => lookupAssoc n tvMap) names

-- #154 PR-A: grow the persistent DATA-universe by [pubDecls] (THIS module's public data).
-- `registerData` / `registerVariants` hardcode the working table refs, so grow by
-- pointing those refs at the persistent values, registering pubDecls over the accumulated
-- constructors, and reading the results back into the two populations.  Called at the END
-- of checkBodyImpl's Module arm, where the working table refs are DEAD (this module's
-- inference is done and the next module's `freshModuleCtx` wipes them), so the clobber is
-- invisible.  Registers each public decl exactly ONCE across the whole run — the O(N)
-- fold, which does not re-register earlier modules' data per module.  Only
-- publicDataDecls are folded in (private data stays module-local).
--
-- The data universe has two halves, and only one of them is cross-run:
--   * CROSS-RUN: `universeCtorPop` and `universeRecordPop`, one `SpellingPop` per table.
--     Their payload is ELABORATED (`Scheme`, `RecordInfo`), which stage K, being
--     syntactic, cannot hold.  A module starts from the populations as they stand: the
--     constructors are the base env of the Module arm's data env (`withCtors`), the
--     records are loaded into `recordPopRef` below.  Nothing copies a per-run table back:
--     `appendDataUniverse` inserts into the populations directly.
--   * STAGE K: a PROJECTION at the reader's own ordinal, with nothing to write back.
--     Only one of the three is seeded in the body below.  The other two are seeded at
--     the one call of `declEnvSeedDataUniverse mid envs`, in `checkBodyImpl`'s Module
--     arm.  Anchor on the seeder, not on a line number:
--       `aliasTableRef`      ← `deAliasesBefore`  — HERE
--       `dataParamKindsRef`  ← `declEnvSeedDataUniverse mid …`
--       `fieldOwnersRef`     ← `declEnvSeedDataUniverse mid …`
-- Do NOT add a `GraphCtx.crossRun` copy of any stage-K table "for symmetry".  That is design law
-- L1's divergence: K and a cross-run copy become two answers to one question, and the
-- copy is always the one that drifts — it would carry `rejectCyclicAliases`' per-module
-- alias deletions, and it would carry the DOUBLED owner keys `appendDataUniverse` leaves
-- behind (see its own note).
export
loadDataUniverse : ModuleCtx -> String -> Unit
loadDataUniverse mctx mid =
  mctx.mcCells.recordPopRef := mctx.mcGraph.crossRun.universeRecordPop.value
  mctx.mcCells.aliasTableRef :=
    optionOrElse
      (_ => aliasTable [])
      (omLookup mid mctx.mcGraph.declEnvsRef.value.deAliasesBefore)

graphAliasRow : Decl -> List (TabKey, (List String, Ty))
graphAliasRow (DAttrib _ d) = graphAliasRow d
graphAliasRow (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasRhs = rhs, tyAliasOrigin = o }) =
  [(tyTabKey o n, (ps, rhs))]
graphAliasRow _ = []

-- The graph's aliases as an occurrence is expanded from them: each one's
-- parameters and right-hand side, and for each `Authority` parameter its
-- label and whether it is a pattern parameter, which say how its argument is
-- read (`aliasExpansion`).
-- [gaHome] is the module whose declarations are being read, when one is.
data GraphAliases = GraphAliases {
  gaTable : AliasTable,
  gaLabels : OrdMap (List (TabKey, AuthorityParams)),
  gaHome : Option String,
}

graphAliases : List Decl -> GraphAliases
graphAliases decls = GraphAliases {
  gaTable = aliasTable (flatMap graphAliasRow decls),
  gaLabels = tabNameIndex (flatMap graphAliasLabels decls),
  gaHome = None,
}

graphAliasLabels : Decl -> List (TabKey, AuthorityParams)
graphAliasLabels (DAttrib _ d) = graphAliasLabels d
graphAliasLabels (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = kinds, tyAliasOrigin = o }) =
  [(tyTabKey o n, flatMap authorityParamLabel (zipL ps kinds))]
graphAliasLabels _ = []

authorityParamLabel : (String, Option KindAnn) -> AuthorityParams
authorityParamLabel (p, Some (KindAuthority l o pat _)) =
  [(p, (EffLabel l o, pat))]
authorityParamLabel _ = []

-- An instance's head and context, and an interface's method types with the contexts
-- they write, each as the type it denotes.  A superinterface's arguments are the
-- interface's own parameters, so they name no alias.
aliasNormalDecl : GraphAliases -> Decl -> Decl
aliasNormalDecl aliases (DAttrib a d) = DAttrib a (aliasNormalDecl aliases d)
aliasNormalDecl aliases (d@(DImpl { tys = tys, reqs = reqs })) = DImpl { d |
  tys = map (tyAliasNormalForm aliases []) tys,
  reqs = map (aliasNormalRequire aliases) reqs,
}
aliasNormalDecl aliases (d@(DInterface { methods = methods })) =
  DInterface { d | methods = map (aliasNormalMethod aliases) methods }
aliasNormalDecl _ (d@(DTypeSig _ _ _ _ | DExtern _ | DFunDef _ _ _ _ _ _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DProp _ _ _ _ _ | DTest _ _ _ _ | DTypeAlias {} | DNewtype {} | DLetGroup _ _)) =
  d

aliasNormalRequire : GraphAliases -> Require -> Require
aliasNormalRequire aliases (r@(Require { requireArgs = args })) =
  Require { r | requireArgs = map (tyAliasNormalForm aliases []) args }

aliasNormalMethod : GraphAliases -> IfaceMethod -> IfaceMethod
aliasNormalMethod aliases (IfaceMethod name ty body loc) =
  IfaceMethod name (tyAliasNormalForm aliases [] ty) body loc

-- The alias occurrences with arguments that `aliasNormalDecl` expands in [d], the
-- outermost ones: an occurrence inside an argument is read with the argument.
aliasOccurrencesOf : GraphAliases -> Decl -> List AliasOccurrence
aliasOccurrencesOf aliases (DAttrib _ d) = aliasOccurrencesOf aliases d
aliasOccurrencesOf aliases (DImpl { tys = tys, reqs = reqs }) =
  flatMap
    (aliasOccurrencesIn aliases True)
    (tys ++ flatMap (r => r.requireArgs) reqs)
aliasOccurrencesOf aliases (DInterface { methods = methods }) =
  flatMap
    ((IfaceMethod _ ty _ _) => aliasOccurrencesIn aliases False ty)
    methods
aliasOccurrencesOf _ _ = []

-- Those of [ty], which is a head's or a predicate's whole argument when [whole].
aliasOccurrencesIn : GraphAliases -> Bool -> Ty -> List AliasOccurrence
aliasOccurrencesIn aliases whole ty = match (aliasExpansionStep aliases ty, ty)
  (Some _, TyApp _ _) => [AliasOccurrence { aoWritten = ty, aoWhole = whole }]
  (_, TyApp _ _) => match tyAppSpine ty
    (TyCon {}, args) => flatMap (aliasOccurrencesIn aliases False) args
    (hd, args) => flatMap (aliasOccurrencesIn aliases False) (hd :: args)
  (_, TyFun a b) =>
    aliasOccurrencesIn aliases False a ++ aliasOccurrencesIn aliases False b
  (_, TyTuple ts) => flatMap (aliasOccurrencesIn aliases False) ts
  (_, TyEffect _ _ t | TyNamed _ t _ | TyQual t _ _) =>
    aliasOccurrencesIn aliases False t
  (_, TyConstrained cs t) =>
    flatMap
        (aliasOccurrencesIn aliases True)
        (flatMap (c => c.constraintArgs) cs)
      ++ aliasOccurrencesIn aliases whole t
  (_, TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) => []

-- The graph every Module-mode driver typechecks: type-constructor identity
-- acquired over the whole graph (`stampGraphTyOrigins`), then every impl head and
-- context and every interface method's type in alias normal form
-- (`tyAliasNormalForm`).  An impl head enters the instance environment here, once,
-- as the type it denotes, so instance selection, coherence, the super-context checks
-- and both engines read the same head, and none of them expands an alias on it.  Its
-- context is discharged at a use in any module, whose own alias table need not hold
-- the alias the impl's module wrote it with.  A method's type is read the
-- same way: an occurrence's interface arguments are matched out of it
-- (`occurrenceParamMonos`), and the engines count its arguments and find its
-- dispatch positions in it.  The alias table is the whole graph's,
-- keyed by declaration identity, so a head expands with the aliases of the
-- module that wrote it.  [inputs] gives what each module's scope answers: the
-- declaration a spelling names in a namespace (`saNamespace`), which every head,
-- label and interface occurrence is stamped from and the strip reads, and which
-- an alias-qualified constructor or head the strip shortens is stamped with, from
-- the same answer at `NsCtor`.  A drive whose inputs carry no answers is refused
-- (`driveScopeAnswers`).  The inputs come back with the alias occurrences the normal
-- form replaced, which the module that wrote each judges (`checkAliasOccurrences`).
export
stampGraphDecls : DriveInputs ->
  List Decl ->
  List (String, List Decl) ->
  (DriveInputs, List Decl, List (String, List Decl))
stampGraphDecls inputs coreDecls0 modules0 =
  let answers = driveScopeAnswers inputs.diScopeAnswers
  let (coreDecls, modules) =
    stampGraphTyOrigins answers.saNamespace coreDecls0 modules0
  let aliases = graphAliases (coreDecls ++ flatMap snd modules)
  if isEmptyL aliases.gaTable.atRows then
    (inputs, coreDecls, modules)
  else
    let occurrences =
      omFromPairs
        (map
          ((mid, decls) => (mid, flatMap (aliasOccurrencesOf aliases) decls))
          modules)
        omEmpty
    (
      { inputs | diAliasOccurrences = occurrences },
      map (aliasNormalDecl aliases) coreDecls,
      map
        ((mid, decls) =>
          (mid, map (aliasNormalDecl { aliases | gaHome = Some mid }) decls))
        modules,
    )

export
declEnvModulesFrom : GraphCtx ->
  Int ->
  List (String, List Decl) ->
  List DeclEnvModule
declEnvModulesFrom gctx k mods =
  withSiblingOrd gctx.config.value.tcSibling (declEnvRowsFrom gctx k mods)

-- The only way to build a row, so that what it computes in advance agrees with
-- `demDecls`, which holds every declaration of the module: `demPubDecls` is the public
-- ones, and `demKindEntries` the kinds that a reader may see (`kindPublicDataDecl`), each
-- worked out once for the run.  `declEnvRowVisible` picks which one a reader gets.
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

declEnvRowsFrom : GraphCtx ->
  Int ->
  List (String, List Decl) ->
  List DeclEnvModule
declEnvRowsFrom _gctx _ [] = []
declEnvRowsFrom gctx k ((mid, decls) :: rest) =
  declEnvModule gctx k mid decls :: declEnvRowsFrom gctx (k + 1) rest

-- [rows] with each test subject's row naming its sibling's ordinal
-- (`declEnvSiblingSees`).  A pair whose sibling has no row changes nothing.
withSiblingOrd : List SiblingPair -> List DeclEnvModule -> List DeclEnvModule
withSiblingOrd [] rows = rows
withSiblingOrd siblings rows =
  let ords = omFromPairs (map (m => (m.demId, m.demOrd)) rows) omEmpty
  let siblingOf =
    omFromPairs (map (p => (p.spSubject, p.spSibling)) siblings) omEmpty
  map
    (m => match omLookup m.demId siblingOf
      Some sib => match omLookup sib ords
        Some ord => { m | demSiblingOrd = Some ord }
        None => m
      None => m)
    rows

declEnvOrdIndex : OrdMap Int -> List DeclEnvModule -> OrdMap Int
declEnvOrdIndex acc modules =
  fold (index m => omInsert m.demId m.demOrd index) acc modules

-- The visibility rows share a dependency’s transitive import set wherever
-- possible. Each row also includes its reader and the implicit prelude.
declEnvReachIndex : List DeclEnvModule -> OrdMap (OrdMap Unit)
declEnvReachIndex mods =
  declEnvReachGo (declEnvImportIndex mods omEmpty) mods omEmpty

-- A type or constructor name → every pool decl declaring it under that name, in
-- pool order (rows by ordinal, decls in row order).  A decl is listed once per
-- distinct name, so a record whose sole constructor carries the type's name has
-- one hit.  `findOverlayDecl` folds a member's hits instead of walking the pool;
-- every decl it would have walked past names something else and leaves its
-- accumulator unchanged.
declEnvOverlayIndex : List DeclEnvModule -> OrdMap (List OverlayHit)
declEnvOverlayIndex mods =
  omMapValues reverseL (fold overlayIndexRow omEmpty mods)

overlayIndexRow : OrdMap (List OverlayHit) ->
  DeclEnvModule ->
  OrdMap (List OverlayHit)
overlayIndexRow acc m = fold (overlayIndexDecl m) acc m.demDecls

-- [d]'s hit under each name it answers to; a decl that names no type adds nothing.
overlayIndexDecl : DeclEnvModule ->
  OrdMap (List OverlayHit) ->
  Decl ->
  OrdMap (List OverlayHit)
overlayIndexDecl m acc d =
  let bare = overlayUnattributed d
  match overlayNamesOf bare
    [] => acc
    names =>
      let hit =
        OverlayHit { ohRow = m, ohPublic = publicDataDecl d, ohDecl = bare }
      fold (a n => omInsert n (hit :: optionOr [] (omLookup n a)) a) acc names

overlayUnattributed : Decl -> Decl
overlayUnattributed (DAttrib _ d) = overlayUnattributed d
overlayUnattributed d = d

-- The type name and constructor names a data or newtype decl answers to.
overlayNamesOf : Decl -> List String
overlayNamesOf (DData { dataName = tn, dataCtors = vs }) =
  dedup (tn :: map variantName vs)
overlayNamesOf (DNewtype { newtypeName = tn, newtypeCtor = cn }) =
  if tn == cn then [tn] else [tn, cn]
overlayNamesOf _ = []

-- Module id → its direct `DUse` edges, one row per module.  FIRST row wins, which is
-- the same tie-break the linear scan this replaces had (it returned the first
-- `demId` match), and an absent id yields `[]` for the same reason it did there.
declEnvImportIndex : List DeclEnvModule ->
  OrdMap (List String) ->
  OrdMap (List String)
declEnvImportIndex [] acc = acc
declEnvImportIndex (m :: rest) acc
  | omHasKey m.demId acc = declEnvImportIndex rest acc
  | otherwise =
    declEnvImportIndex
      rest
      (omInsert m.demId (flatMap useModuleId m.demDecls) acc)

-- A module reaches itself and the prelude, which no module writes a `DUse` for: a
-- closure without the prelude would drop every prelude record's vote in silence.
declEnvReachGo : OrdMap (List String) ->
  List DeclEnvModule ->
  OrdMap (OrdMap Unit) ->
  OrdMap (OrdMap Unit)
declEnvReachGo edges modules acc =
  fold
    (reach m =>
      omInsert
        m.demId
        (declEnvImportClosure
          edges
          reach
          m.demId
          (omInsert m.demId () (omInsert preludeModuleId () omEmpty)))
        reach)
    acc
    modules

-- ── the per-graph derivation of `deDefiners`, built once by `buildDeclEnvs` ────────────
--
-- This is a field of the value it is a function of, and not a memo cell of `GraphCtx`,
-- which has no reset point: a cell filled for one graph would answer for the next one in
-- the same process.
--
-- one forward fold, dependency-first.  [acc] holds the finished rows of every module of a
-- LOWER ordinal, and a re-export target is a DEPENDENCY, so it is always already in [acc]
-- — `deModules` is the loader's dependency-first order (see `DeclEnvModule.demOrd`), the
-- same premise `deKindsBefore`/`deOwnersBefore`/`declEnvSeedChain` are built on.  So the
-- transitive answer falls out of a single linear pass with no recursion, and therefore no
-- fuel: a fold over a finite list terminates outright, whatever the loader rejects.
--
-- UNGATED: nothing in this fold checks that [deModules] really is dependency-first — it's
-- enforced upstream by the loader's topo-sort, not verified locally. A violation fails
-- CLOSED: the not-yet-inserted dependency's `omLookup` misses, yielding a partial/missing
-- row, never a crash or a wrong-but-plausible answer.
declEnvDefinerIndex : OrdMap (List (String, (String, String))) ->
  OrdMap (List (String, List String)) ->
  List DeclEnvModule ->
  (OrdMap (List (String, (String, String))), OrdMap (List (String, List String)))
declEnvDefinerIndex acc amb [] = (acc, amb)
declEnvDefinerIndex acc amb (m :: rest) =
  let rows = modulePubDefiners acc m.demId m.demDecls
  let grouped = groupDefinerPairs omEmpty rows
  declEnvDefinerIndex
    (omInsert m.demId (settledDefinerRows m.demId grouped rows) acc)
    (omInsert m.demId (ambiguousExportRows m.demId grouped) amb)
    rest

-- A module's table: every DISTINCT declaration each name carries, names in
-- first-occurrence order, each name's declarations in first-occurrence order.  So the
-- first row per name is the one a first-match reader always read, and a name with two
-- declarations keeps both, which the next hop's `ambiguousExportRows` has to see: a
-- wildcard hop copies this table, and a table holding one row per name made two
-- declarations one at the second hop.  Duplicates go, which keeps a branching
-- wildcard DAG from making the table Fibonacci-sized: each module re-exporting its two
-- predecessors would otherwise carry |rows(k-1)| + |rows(k-2)| rows, while the distinct
-- declarations are only the handful the graph declares.
settledDefinerRows : String ->
  OrdMap (List (String, String)) ->
  List (String, (String, String)) ->
  List (String, (String, String))
settledDefinerRows mid grouped rows =
  flatMap
    (r =>
      map (p => (fst r, p)) (settledPairs mid (definerPairsOf (fst r) grouped)))
    (firstRowPerName omEmpty rows)

-- A module's own declaration settles its name (see `ambiguousExportRows`), so what it
-- carries under that name is not part of its surface.
settledPairs : String -> List (String, String) -> List (String, String)
settledPairs mid pairs = match filterList (p => fst p == mid) pairs
  [] => pairs
  own => own

-- ── #1675: which of a module's exported VALUE names have more than one denotation ──
-- For a re-export HUB — `export import lib.pa.{g}` and `export import lib.pb.{g}` in one
-- module — the two rows name two DIFFERENT definitions, and keeping the first is a
-- silent verdict decided by the order of two `export import` lines.  This records
-- exactly those names so an IMPORTER of the hub can reject them (`reportAmbiguousImport`);
-- nothing rejects the hub itself, which is the decided USE-SITE ambiguity model
-- (#1070's reject-at-declaration remedy is superseded).
--
-- identity, not module id, is the discriminator — the same rule
-- `tc_scope.aliasMethodKeyApply` states for methods.  The rows are deduped on the whole
-- `(definer module, name at the definer)` pair, so a DIAMOND (one definition reached
-- through two re-export hops) collapses to one denotation and is NOT ambiguous; only
-- genuinely distinct definitions collide.
--
-- A module's OWN declaration SETTLES the name rather than participating in the
-- ambiguity — `graphPubDefiners`' "declared names come first" and resolve's
-- scope (the module's own rung answers before any import's) already decide it that way, and a hub that both declares `g` and
-- re-exports someone else's `g` must keep meaning its own.
--
-- Grouped through an `OrdMap` rather than a per-name rescan: the grouped rows are the
-- UNCOLLAPSED list, which for a wildcard re-export is the whole of its dependency's
-- export table, and a rescan is quadratic in it, which shows on
-- `diff_compiler_perf_scaling.sh`'s 400-module `modules` chain.
ambiguousExportRows : String ->
  OrdMap (List (String, String)) ->
  List (String, List String)
ambiguousExportRows mid grouped = ambigRowsOf mid grouped (omKeys grouped)

groupDefinerPairs : OrdMap (List (String, String)) ->
  List (String, (String, String)) ->
  OrdMap (List (String, String))
groupDefinerPairs acc [] = acc
groupDefinerPairs acc ((n, pair) :: rest) = match omLookup n acc
  None => groupDefinerPairs (omInsert n [pair] acc) rest
  Some seen =>
    if anyList (p => fst p == fst pair && snd p == snd pair) seen then
      groupDefinerPairs acc rest
    else
      groupDefinerPairs (omInsert n (seen ++ [pair]) acc) rest

ambigRowsOf : String ->
  OrdMap (List (String, String)) ->
  List String ->
  List (String, List String)
ambigRowsOf mid grouped xs0 = go xs0
  where
    go [] = []
    go (n :: rest) =
      let pairs = definerPairsOf n grouped
      if listLen pairs >= 2 && not (anyList (p => fst p == mid) pairs) then
        (n, map fst pairs) :: go rest
      else
        go rest

definerPairsOf : String ->
  OrdMap (List (String, String)) ->
  List (String, String)
definerPairsOf n grouped = match omLookup n grouped
  Some ps => ps
  None => []

-- The FIRST row per local spelling, in first-occurrence order: the row a first-match
-- reader takes (`resolveMemberRows` takes `lookupAssoc`'s first hit, `importDefinersOf`
-- drops a wildcard row whose name is already spoken for, and the three refs the rows
-- land in are read first-match).  It orders the names of a table; it never stands for
-- the table, which keeps every distinct declaration a name carries
-- (`settledDefinerRows`).
firstRowPerName : OrdMap Unit ->
  List (String, (String, String)) ->
  List (String, (String, String))
firstRowPerName _ [] = []
firstRowPerName seen ((k, v) :: rest) =
  if omHasKey k seen then
    firstRowPerName seen rest
  else
    (k, v) :: firstRowPerName (omInsert k () seen) rest

modulePubDefiners : OrdMap (List (String, (String, String))) ->
  String ->
  List Decl ->
  List (String, (String, String))
modulePubDefiners before mid decls =
  moduleDefinersUnder ExportedView before mid decls

-- A module's definer rows under [view]: its own functions and externs, then the rows
-- its carried paths add.  A method it declares settles that name, as a function does
-- by its row in front: a carried value of the name is not what the module exports.
moduleDefinersUnder : ExportView ->
  OrdMap (List (String, (String, String))) ->
  String ->
  List Decl ->
  List (String, (String, String))
moduleDefinersUnder view before mid decls =
  let methods =
    omFromNames (flatMap snd (directUnder view nsIfaceMethods decls)) omEmpty
  map (n => (n, (mid, n))) (topValueNamesUnder view decls)
    ++ filterList
      (row => not (omHasKey (fst row) methods))
      (reexportDefiners before (carriedPaths view decls))

-- the rows a module's carried paths (`carriedPaths`: its `export import`s, or every
-- import for the full view) add to its table.  A plain `import` is not re-exported,
-- so under the exported view it contributes nothing downstream.
reexportDefiners : OrdMap (List (String, (String, String))) ->
  List UsePath ->
  List (String, (String, String))
reexportDefiners before =
  carriedRows fst namesWritten (reexportDefinersOf before)

-- What importer [importer] reads of [depId]'s export table: `graphPubDefiners`, or,
-- when [importer] is [depId]'s test sibling, the rows of [depId]'s full view, so a
-- name the subject imports keeps the module that defines it (and with it the
-- constraint a call to it passes a dictionary for).
export
importerDefiners : GraphCtx ->
  String ->
  String ->
  List (String, (String, String))
importerDefiners gctx importer depId =
  match viewFor gctx.config.value.tcSibling importer depId
    ExportedView => graphPubDefiners gctx depId
    FullView =>
      let envs = gctx.declEnvsRef.value
      match head (filterList (m => m.demId == depId) envs.deModules)
        Some m =>
          firstRowPerName
            omEmpty
            (moduleDefinersUnder FullView envs.deDefiners depId m.demDecls)
        None => graphPubDefiners gctx depId

reexportDefinersOf : OrdMap (List (String, (String, String))) ->
  UsePath ->
  List (String, (String, String))
-- The rows [path] re-exports.  A member list selects by name, so the source's rows are
-- grouped per name first: naming `foo` carries every declaration `foo` has there, not
-- its first.
reexportDefinersOf before path =
  let rows = definersIn before (useModId path)
  let grouped = groupDefinerPairs omEmpty rows
  let byName =
    map
      (r => (fst r, definerPairsOf (fst r) grouped))
      (firstRowPerName omEmpty rows)
  flatMap (g => map (p => (fst g, p)) (snd g)) (importFormRows path byName)

-- `declTopFnNames` restricted to the EXPORTED bindings — what a wildcard import can
-- actually bind.  A private binding must not enter the definer map: it is unreachable
-- from the importer, and a row for it could shadow a genuine wildcard row of the same
-- name from a second dependency.
--
-- Standalone visibility includes an exported signature with a private body,
-- but never visibility donated by a same-named public interface method.
-- Intersect with actual function definitions to exclude extern declarations.
-- Each name is listed once, though its signature and each of its clauses declare it.
pubTopFnNames : List Decl -> List String
pubTopFnNames decls = topFnNamesUnder ExportedView decls

topFnNamesUnder : ExportView -> List Decl -> List String
topFnNamesUnder view decls = valuesAmong (declTopFnNames decls) view decls

-- `topFnNamesUnder` with the externs: every standalone value a module declares.  An
-- extern left out here has no declaration to compare by, so one reached through two
-- imports reads as two (`importSupplierKey`, `types/typecheck.mdk`).
topValueNamesUnder : ExportView -> List Decl -> List String
topValueNamesUnder view decls =
  let externs = map (ed => ed.edName) (externDecls decls)
  valuesAmong (declTopFnNames decls ++ externs) view decls

valuesAmong : List String -> ExportView -> List Decl -> List String
valuesAmong names view decls =
  let wanted = namesToSet names omEmpty
  dedup (filterList (n => omHasKey n wanted) (directUnder view nsValues decls))

-- The ordinary winner and standalone alternative travel together through
-- import selection, aliases, re-exports, and graph memoization.
export
tagModuleExports : OrdMap Unit ->
  OrdMap Scheme ->
  List (String, Scheme) ->
  List (String, ExportBinding)
tagModuleExports dictionaries standalones schemes =
  map
    ((name, scheme) => (
      name,
      ExportBinding {
        xbScheme = scheme,
        xbStandalone = omLookup name standalones,
        xbExtern = False,
        xbDictionary = omHasKey name standalones && omHasKey name dictionaries,
      },
    ))
    schemes

-- [prog]'s own export bindings, out of the bindings its check produced.
export
publicModuleExports : OrdMap Unit ->
  List Decl ->
  ModuleBindings ->
  List (String, ExportBinding)
publicModuleExports dictionaries prog bindings =
  moduleBindingsUnder
    dictionaries
    ExportedView
    (pubTopFnNames prog)
    prog
    bindings

-- The bindings of [prog]'s full view that its exports [own] leave out.
export
privateModuleExports : OrdMap Unit ->
  List Decl ->
  ModuleBindings ->
  List (String, ExportBinding) ->
  List (String, ExportBinding)
privateModuleExports dictionaries prog bindings own =
  let exported = omFromNames (map fst own) omEmpty
  filterList
    (b => not (omHasKey (fst b) exported))
    (moduleBindingsUnder
      dictionaries
      FullView
      (declTopFnNames prog)
      prog
      bindings)

-- The export bindings of the modules so far, of each its own view and the full one,
-- before the first.
export
noExportsSeen : (OrdMap (List (String, ExportBinding)), OrdMap (List (String, ExportBinding)))
noExportsSeen = (omEmpty, omEmpty)

-- The export bindings of the modules so far, with [mid]'s test subject's under the
-- full view when [mid] is a test sibling.
export
siblingDepEnv : ModuleCtx ->
  String ->
  (OrdMap (List (String, ExportBinding)), OrdMap (List (String, ExportBinding))) ->
  OrdMap (List (String, ExportBinding))
siblingDepEnv prev mid (depEnv, fullEnv) =
  let full = do
    subject <- subjectOf prev.mcGraph.config.value.tcSibling mid
    rows <- omLookup subject fullEnv
    Some (subject, rows)
  match full
    Some (subject, rows) => omInsert subject rows depEnv
    None => depEnv

-- [prog]'s value bindings under [view], [fns] the functions among them whose
-- standalone alternative travels with them.
moduleBindingsUnder : OrdMap Unit ->
  ExportView ->
  List String ->
  List Decl ->
  ModuleBindings ->
  List (String, ExportBinding)
moduleBindingsUnder dictionaries view fns prog bindings =
  let standalones = omRestrict fns bindings.mbStandaloneSchemes
  let externs = omFromNames (map (e => e.edName) (externDecls prog)) omEmpty
  map
    ((name, binding) => (
      name,
      ExportBinding { binding | xbExtern = omHasKey name externs },
    ))
    (tagModuleExports
      dictionaries
      standalones
      (restrictedPairs
        (valueNamesUnder view prog)
        (omFromPairs (reverseL bindings.mbSchemes) omEmpty)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "declEnvPolarityChain" false) (mem "declEnvPolarityEntriesFix" false) (mem "paramOccurrences" false) (mem "payloadAstTypes" false) (mem "seedParamPolarityFixpointScoped" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "ScopeAnswers" true) (mem "driveScopeAnswers" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "addCtor" false))))
(DUse false (UseGroup ("types" "tc_decls_kinds") ((mem "kindScopeOf" false) (mem "reportWrittenKinds" false) (mem "recoveredVariants" false) (mem "recoveredScope" false))))
(DUse false (UseGroup ("types" "tc_malformed_heads") ((mem "markMalformedHeads" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "namedArgDomains" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "methodPredicateSlotsFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "findsErrors" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "atomsEscape" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "MethodPredicateSlot" true) (mem "MethodPredicateTemplate" true) (mem "MethodSchemeRow" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "appliedKinds" false) (mem "padAnns" false) (mem "declGradedScope" false) (mem "declKindEntriesIn" false) (mem "declKindsReadKnown" false) (mem "declKindEntriesPublicIn" false) (mem "declKindsIn" false) (mem "declParamKinds" false) (mem "kindHasArrow" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "buildClassEnvGo" false) (mem "ceRowDoneKey" false) (mem "ceRowSupers" false) (mem "classEnvFinish" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "AliasTable" false) (mem "OverlayHit" true) (mem "AliasDecl" true) (mem "BuiltinClass" true) (mem "BuiltinClasses" true) (mem "DataEnv" true) (mem "DataTypeDecl" true) (mem "DeclEnvAcc" true) (mem "DeclEnvs" true) (mem "DeclEnvSeedAcc" true) (mem "Kind" true) (mem "Polarity" true) (mem "PolarityTable" false) (mem "SigVars" true) (mem "DeclEnvModule" true) (mem "RecordInfo" true) (mem "AliasOccurrence" true) (mem "AuthorityParams" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodEnvGo" false) (mem "methodSlotKey" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "authArgBindersIn" false) (mem "authorityBinderBound" false) (mem "authorityNamesWritten" false) (mem "binderDomainsIn" false) (mem "writtenBinderBounds" false) (mem "bindingForceFromAst" false) (mem "fromAstTypeE" false) (mem "namedArgTypes" false) (mem "namedAtomBinders" false) (mem "patternSlotNamesIn" false) (mem "payloadTypesE" false) (mem "ScopedTy" true) (mem "readAliasArguments" false) (mem "aliasNode" false) (mem "aliasScopeE" false) (mem "qualifiedKindScope" false) (mem "recFieldMono" false) (mem "checkAliasText" false) (mem "checkAliasKinds" false) (mem "checkBinderDomains" false) (mem "reportBinderDomains" false) (mem "reported" false) (mem "reportUnboundAuthorityNames" false) (mem "reportUnboundAuthorityNamesIn" false) (mem "rowArgNames" false) (mem "sigConstraintsOf" false) (mem "rowArgNamesIn" false) (mem "sigVarsWithAuths" false) (mem "typeHeadsOf" false) (mem "writtenBindingForce" false) (mem "reportMixedVariables" false) (mem "dedupByName" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false) (mem "signatureSpineIn" false) (mem "aliasExpansion" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyBuiltinClasses" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "applyParams" false) (mem "authvarIdOf" false) (mem "collectAuthvarIds" false) (mem "collectRowEffvarIds" false) (mem "collectTyIds" false) (mem "effvarIdOf" false) (mem "foldrFun" false) (mem "isUnboundTvar" false) (mem "monoTyvarId" false) (mem "schemeIds" false) (mem "sourcesBeside" false) (mem "boundsOf" false) (mem "tconFrom" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "importFormRows" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "buildImplEnvGo" false) (mem "implAccFinish" false) (mem "implScopesOf" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "publicDataDecls" false) (mem "aliasRow" false) (mem "aliasTable" false) (mem "aliasTableWith" false) (mem "tabNameLookup" false) (mem "tabNameIndex" false) (mem "tabNameIndexOnto" false) (mem "builtinIfaceRef" false) (mem "declEnvDeclsOf" false) (mem "declEnvImportClosure" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declTopFnNames" false) (mem "definersIn" false) (mem "graphPubDefiners" false) (mem "dtopFor" false) (mem "effTailNames" false) (mem "importLocFor" false) (mem "moduleReaches" false) (mem "kindPublicDataDecl" false) (mem "namesToSet" false) (mem "publicDataDecl" false) (mem "rangedOver" false) (mem "removeAllS" false) (mem "sameIfaceDecl" false) (mem "tyTabKey" false) (mem "useModuleId" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true) (mem "ModuleBindings" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthBinderRanged" false) (mem "freshAuthvar" false) (mem "freshAuthvarRanged" false) (mem "withWrittenDomain" false) (mem "freshEffMap" false) (mem "freshEffvar" false) (mem "freshTvMap" false) (mem "refusedTvMap" false) (mem "freshVar" false) (mem "freshVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "setPolarityTable" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarBound" false) (mem "boundAuthvar" false) (mem "plainBinder" false) (mem "unboundAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomsNorm" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "orElseLoc" false) (mem "methodLevelConstraints" false) (mem "UsePath" true) (mem "Ns" true) (mem "Lit" true) (mem "Expr" true) (mem "Attr" true) (mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "ExternDecl" true) (mem "Field" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Loc" true) (mem "Require" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "Variant" true) (mem "variantName" false) (mem "externDecls" false) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "identOriginFold" false) (mem "locateTyAt" false) (mem "mapRowAtomLocs" false) (mem "mapTyFull" false) (mem "mkIdent" false) (mem "tyConBuiltin" false) (mem "tyWithLoc" false) (mem "tabKeyEq" false) (mem "tabKeyName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "methodContextKey" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omRestrict" false) (mem "restrictedPairs" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "filterMap" false) (mem "head" false))))
(DUse false (UseGroup ("types" "registry") ((mem "spInsert" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "useModId" false) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "namesWritten" false) (mem "directUnder" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "subjectOf" false) (mem "valueNamesUnder" false) (mem "viewFor" false))))
(DUse false (UseGroup ("frontend" "resolve_origins") ((mem "stampGraphTyOrigins" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "declEnvAccOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DeclEnvAcc") (TyCon "DeclEnvAcc")))))
(DFunDef false "declEnvAccOf" ((PVar "_gctx") (PList) (PVar "a")) (EVar "a"))
(DFunDef false "declEnvAccOf" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "a")) (EBlock (DoLet false false (PVar "definers") (EApp (EApp (EApp (EVar "declEnvDefinerIndex") (EFieldAccess (EVar "a") "daDefiners")) (EFieldAccess (EVar "a") "daAmbig")) (EListLit (EVar "m")))) (DoLet false false (PVar "ifaces") (EApp (EApp (EApp (EApp (EApp (EVar "buildClassEnvGo") (EVar "gctx")) (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsKAcc")) (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsNAcc")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daIfaces"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvAccOf") (EVar "gctx")) (EVar "rest")) (ERecordCreate "DeclEnvAcc" ((fa "daOrdIndex" (EApp (EApp (EVar "declEnvOrdIndex") (EFieldAccess (EVar "a") "daOrdIndex")) (EListLit (EVar "m")))) (fa "daDefiners" (EApp (EVar "fst") (EVar "definers"))) (fa "daAmbig" (EApp (EVar "snd") (EVar "definers"))) (fa "daData" (EApp (EApp (EVar "dataEnvFromRowsGo") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daData"))) (fa "daImpls" (EApp (EApp (EApp (EVar "buildImplEnvGo") (EVar "ifaces")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daImpls"))) (fa "daIfaces" (EVar "ifaces")) (fa "daMethods" (EApp (EApp (EApp (EVar "methodEnvGo") (EVar "gctx")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daMethods"))) (fa "daSeeds" (EApp (EApp (EApp (EVar "declEnvSeedChain") (EVar "gctx")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daSeeds"))) (fa "daPolarity" (EApp (EApp (EVar "declEnvPolarityChain") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daPolarity"))) (fa "daOwnerModules" (EApp (EApp (EVar "declEnvOwnerModules") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daOwnerModules")))))))))
(DTypeSig true "buildDeclEnvs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "DeclEnvAcc") (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyCon "DeclEnvs"))))))
(DFunDef false "buildDeclEnvs" ((PVar "gctx") (PVar "acc") (PVar "coreRow") (PVar "modRows")) (EBlock (DoLet false false (PVar "mods") (EBinOp "::" (EVar "coreRow") (EVar "modRows"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "declEnvAccOf") (EVar "gctx")) (EVar "modRows")) (EVar "acc"))) (DoLet false false (PVar "deData") (EApp (EVar "dataEnvFinish") (EFieldAccess (EVar "a") "daData"))) (DoLet false false (PVar "reach") (EApp (EVar "declEnvReachIndex") (EVar "mods"))) (DoLet false false (PVar "aliasesByName") (EApp (EVar "tabNameIndex") (EFieldAccess (EVar "deData") "deAliases"))) (DoExpr (ERecordCreate "DeclEnvs" ((fa "deModules" (EVar "mods")) (fa "deOrdIndex" (EFieldAccess (EVar "a") "daOrdIndex")) (fa "deDefiners" (EFieldAccess (EVar "a") "daDefiners")) (fa "deAmbigValues" (EFieldAccess (EVar "a") "daAmbig")) (fa "deAllDecls" (EApp (EVar "declEnvDeclsOf") (EVar "mods"))) (fa "deData" (EVar "deData")) (fa "deImpls" (EApp (EApp (EVar "markMalformedHeads") (EVar "aliasesByName")) (EApp (EVar "implAccFinish") (EFieldAccess (EVar "a") "daImpls")))) (fa "deIfaces" (EApp (EVar "decideIfaceCycles") (EApp (EVar "classEnvFinish") (EFieldAccess (EVar "a") "daIfaces")))) (fa "deMethods" (EFieldAccess (EVar "a") "daMethods")) (fa "deKindsBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsKinds")) (fa "deNameIndexBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsNames")) (fa "dePolaritiesBefore" (EApp (EVar "snd") (EFieldAccess (EVar "a") "daPolarity"))) (fa "deAtomsBefore" (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "declEnvRowAtomsChain") (EVar "gctx")) (EApp (EVar "snd") (EFieldAccess (EVar "a") "daPolarity"))) (EVar "mods")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))))) (fa "deOwnersBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsOwners")) (fa "deOwnerModules" (EFieldAccess (EVar "a") "daOwnerModules")) (fa "deReach" (EVar "reach")) (fa "deScopes" (EApp (EApp (EVar "implScopesOf") (EFieldAccess (EVar "a") "daOrdIndex")) (EVar "reach"))) (fa "deAliasesBefore" (EApp (EApp (EVar "aliasSeedChain") (EVar "mods")) (EApp (EVar "reverseL") (EFieldAccess (EVar "deData") "deAliases")))) (fa "deAliasesByName" (EVar "aliasesByName")) (fa "deAliasesAcyclic" (EApp (EVar "isEmptyL") (EApp (EVar "cyclicAliases") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "ad"))) (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))))) (EFieldAccess (EVar "deData") "deAliases"))))) (fa "deOverlayIdx" (EApp (EVar "declEnvOverlayIndex") (EVar "mods"))))))))
(DTypeSig false "aliasSeedChain" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "OrdMap") (TyCon "AliasTable")))))
(DFunDef false "aliasSeedChain" ((PVar "mods0") (PVar "aliases0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "aliases") (PVar "table") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "table2") (PVar "later")) (EApp (EApp (EApp (EVar "declared") (EFieldAccess (EVar "m") "demOrd")) (EVar "aliases")) (EVar "table"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "later")) (EVar "table2")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "table")) (EVar "acc"))))))) (lgb "declared" (clause ((PVar "ord") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest")) (PVar "table")) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "ord")) (EApp (EApp (EApp (EVar "declared") (EVar "ord")) (EVar "rest")) (EApp (EApp (EVar "aliasTableWith") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EApp (EVar "spanlessTy") (EFieldAccess (EVar "ad") "adRhs"))))) (EVar "table"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause (PWild (PVar "rest") (PVar "table")) (ETuple (EVar "table") (EVar "rest"))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "mods0")) (EVar "aliases0")) (EApp (EVar "aliasTable") (EListLit))) (EVar "omEmpty"))))
(DTypeSig false "decideIfaceCycles" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "decideIfaceCycles" ((PVar "env")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "ceRowDoneKey") (EVar "r")) (EVar "r")))) (EFieldAccess (EVar "env") "ceRows"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "keyed"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EVar "omEmpty"))) (DoLet false true (PVar "superKeys") (ELam ((PVar "r")) (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "known")))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))))) (EApp (EVar "ceRowSupers") (EVar "r")))))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "r"))) (ETuple (EVar "k") (EApp (EVar "superKeys") (EVar "r"))))) (EVar "keyed")))) (EVar "omEmpty"))) (DoExpr (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceAcyclic" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "cyclicNodes") (EVar "graph")) (EVar "keys")))))))))
(DTypeSig false "declEnvRowKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declEnvRowKindEntries" ((PVar "gctx") (PVar "cur") (PVar "m") (PVar "known")) (EIf (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls"))) (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls")) (EFieldAccess (EVar "m") "demKindEntries")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "declEnvSeedChain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DeclEnvSeedAcc") (TyCon "DeclEnvSeedAcc")))))
(DFunDef false "declEnvSeedChain" ((PVar "_gctx") (PList) (PVar "s")) (EVar "s"))
(DFunDef false "declEnvSeedChain" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "kents") (EApp (EApp (EApp (EApp (EVar "declEnvRowKindEntries") (EVar "gctx")) (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m")) (EFieldAccess (EVar "s") "dsKAcc"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvSeedChain") (EVar "gctx")) (EVar "rest")) (ERecordCreate "DeclEnvSeedAcc" ((fa "dsKAcc" (EBinOp "++" (EVar "kents") (EFieldAccess (EVar "s") "dsKAcc"))) (fa "dsOAcc" (EApp (EApp (EVar "declEnvDeclFieldOwners") (EApp (EApp (EVar "declEnvRowVisible") (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m"))) (EFieldAccess (EVar "s") "dsOAcc"))) (fa "dsNAcc" (EApp (EApp (EVar "tabNameIndexOnto") (EVar "kents")) (EFieldAccess (EVar "s") "dsNAcc"))) (fa "dsKinds" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsKAcc")) (EFieldAccess (EVar "s") "dsKinds"))) (fa "dsOwners" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsOAcc")) (EFieldAccess (EVar "s") "dsOwners"))) (fa "dsNames" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsNAcc")) (EFieldAccess (EVar "s") "dsNames")))))))))
(DTypeSig false "declEnvRowAtomsChain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))))))
(DFunDef false "declEnvRowAtomsChain" ((PVar "gctx") (PVar "polarities") (PVar "mods0") (PVar "s0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "s")) (EVar "s")) (clause ((PCons (PVar "m") (PVar "rest")) (PTuple (PVar "aacc") (PVar "am"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EVar "declEnvRowAtomsEntries") (EVar "gctx")) (EVar "polarities")) (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ETuple (EApp (EApp (EVar "tabNameIndexOnto") (EVar "entries")) (EVar "aacc")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "aacc")) (EVar "am"))))))))) (EApp (EApp (EVar "go") (EVar "mods0")) (EVar "s0"))))
(DTypeSig false "declEnvRowAtomsEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "declEnvRowAtomsEntries" ((PVar "gctx") (PVar "polarities") (PVar "cur") (PVar "m")) (ELetGroup ((lgb "entriesOf" (clause ((PVar "ds")) (EIf (EApp (EApp (EVar "anyList") (EVar "hasEffectParam")) (EVar "ds")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "demId")) (EVar "polarities"))))) (DoExpr (EApp (EApp (EApp (EVar "declEnvRowAtomEntries") (EVar "gctx")) (EBinOp "++" (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "before")) (EFieldAccess (EVar "m") "demDecls")) (EVar "before"))) (EVar "ds")))) (EListLit))))) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EVar "entriesOf") (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EApp (EVar "entriesOf") (EApp (EApp (EVar "filterList") (EVar "kindPublicDataDecl")) (EFieldAccess (EVar "m") "demDecls"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hasEffectParam" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasEffectParam" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "hasEffectParam") (EVar "d")))
(DFunDef false "hasEffectParam" ((POr (PRec "DData" ((rf "dataParamKinds" (PVar "ks"))) true) (PRec "DNewtype" ((rf "newtypeParamKinds" (PVar "ks"))) true))) (EApp (EApp (EVar "anyList") (EVar "isEffectKind")) (EVar "ks")))
(DFunDef false "hasEffectParam" (PWild) (EVar "False"))
(DTypeSig false "isEffectKind" (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Bool")))
(DFunDef false "isEffectKind" ((PCon "Some" (PCon "KindEffect"))) (EVar "True"))
(DFunDef false "isEffectKind" (PWild) (EVar "False"))
(DTypeSig false "declEnvRowAtomEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "declEnvRowAtomEntries" ((PVar "gctx") (PVar "tab") (PVar "ds0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EVar "gctx")) (EVar "tab")) (EVar "ps")) (EVar "ks")) (EVar "vs"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "vs") (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EVar "gctx")) (EVar "tab")) (EVar "ps")) (EVar "ks")) (EVar "vs"))) (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "ds0"))))
(DTypeSig false "declEnvDeclFieldOwners" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvDeclFieldOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvDeclFieldOwners" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "declEnvDeclFieldOwners" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EVar "rest")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "vs")) (EVar "acc"))))
(DFunDef false "declEnvDeclFieldOwners" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EVar "rest")) (EVar "acc")))
(DTypeSig false "declEnvVariantFieldOwners" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvVariantFieldOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvVariantFieldOwners" ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "cn")) (EApp (EApp (EVar "map") (EVar "fieldNameOf")) (EVar "fields"))) (EVar "acc"))))
(DFunDef false "declEnvVariantFieldOwners" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "rest")) (EVar "acc")))
(DTypeSig false "fieldNameOf" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldNameOf" ((PCon "Field" (PVar "fn") PWild)) (EVar "fn"))
(DTypeSig false "declEnvOwnerModules" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvOwnerModules" ((PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "owners") (PVar "m")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demDecls")) (EVar "owners")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvDeclOwnerModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "declEnvDeclOwnerModules" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EVar "rest")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "vs")) (EVar "acc"))))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "declEnvVariantOwnerModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "declEnvVariantOwnerModules" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvVariantOwnerModules" ((PVar "mid") (PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" PWild PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EBinOp "::" (EVar "mid") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EVar "acc"))))) (EVar "acc"))))
(DFunDef false "declEnvVariantOwnerModules" ((PVar "mid") (PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "rest")) (EVar "acc")))
(DTypeSig true "declEnvSeedDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "Unit")))))
(DFunDef false "declEnvSeedDataUniverse" ((PVar "mctx") (PVar "mid") (PVar "envs")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deKindsBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deNameIndexBefore"))))) (DoExpr (EApp (EApp (EVar "setPolarityTable") (EVar "mctx")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "omEmpty"))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "dePolaritiesBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deAtomsBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deOwnersBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerModulesRef")) (EFieldAccess (EVar "envs") "deOwnerModules"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))))))
(DTypeSig false "dataEnvFinish" (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))
(DFunDef false "dataEnvFinish" ((PVar "env")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deRecordIdents" (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EFieldAccess (EVar "env") "deRecordIdents"))) (fa "deFieldOwnerIdents" (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))))
(DTypeSig false "dataEnvFromRowsGo" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))
(DFunDef false "dataEnvFromRowsGo" ((PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "env") (PVar "m")) (EApp (EApp (EApp (EVar "dataEnvFromDeclsGo") (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demDecls")) (EVar "env")))) (EVar "acc")) (EVar "modules")))
(DTypeSig true "dataEnvFromDeclsGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))
(DFunDef false "dataEnvFromDeclsGo" ((PVar "ord") (PVar "decls") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "env") (PVar "d")) (EApp (EApp (EApp (EVar "dataEnvAddDecl") (EVar "ord")) (EVar "d")) (EVar "env")))) (EVar "acc")) (EVar "decls")))
(DTypeSig false "dataEnvAddDecl" (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))
(DFunDef false "dataEnvAddDecl" ((PVar "ord") (PVar "d0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" None) (rf "dataParams" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "addDataTypeDecl") (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataParams")) (EVar "dataCtors")) (EVar "acc"))) (clause ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeParams" None) (rf "newtypeCtor" None) (rf "newtypeFieldTy" None) (rf "newtypeOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "addDataTypeDecl") (EVar "newtypeName")) (EVar "newtypeOrigin")) (EVar "newtypeParams")) (EListLit (EApp (EApp (EVar "Variant") (EVar "newtypeCtor")) (EApp (EVar "ConPos") (EListLit (EVar "newtypeFieldTy")))))) (EVar "acc"))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasParams" None) (rf "tyAliasRhs" None) (rf "tyAliasOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addAliasDecl") (EVar "tyAliasName")) (EVar "tyAliasOrigin")) (EVar "tyAliasParams")) (EVar "tyAliasRhs")) (EVar "ord")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "addDataTypeDecl" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addDataTypeDecl" ((PVar "name") (PVar "o") (PVar "params") (PVar "variants") (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name"))) (DoLet false false (PVar "dt") (ERecordCreate "DataTypeDecl" ((fa "dtKey" (EVar "key")) (fa "dtName" (EVar "name")) (fa "dtOrigin" (EVar "o")) (fa "dtParams" (EVar "params")) (fa "dtVariants" (EVar "variants"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addVariantIdentsRaw") (EVar "name")) (EVar "o")) (EVar "variants")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deTypes" (EBinOp "::" (ETuple (EVar "key") (EVar "dt")) (EFieldAccess (EVar "env") "deTypes")))))))))
(DTypeSig false "addVariantIdentsRaw" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))
(DFunDef false "addVariantIdentsRaw" ((PVar "tyName") (PVar "o") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addCtorIdentRaw") (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "payload")) (EVar "env")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "addCtorIdentRaw" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addCtorIdentRaw" ((PVar "tyName") (PVar "o") (PVar "cn") (PVar "payload") (PVar "env")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EFieldAccess (EVar "env") "deCtorIdents"))) (EListLit (ETuple (EVar "ident") (EVar "tyName") (EApp (EApp (EVar "Variant") (EVar "cn")) (EVar "payload")))))) (DoLet false false (PVar "env2") (EVariantUpdate "DataEnv" (EVar "env") ((fa "deCtorIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EVar "next")) (EFieldAccess (EVar "env") "deCtorIdents")))))) (DoExpr (EMatch (EVar "payload") (arm (PCon "ConNamed" (PVar "fields") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "addRecordIdentRaw") (EVar "tyName")) (EVar "cn")) (EVar "ident")) (EVar "fields")) (EVar "env2"))) (arm (PCon "ConPos" PWild) () (EVar "env2"))))))))
(DTypeSig false "addRecordIdentRaw" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addRecordIdentRaw" ((PVar "tyName") (PVar "cn") (PVar "ident") (PVar "fields") (PVar "env")) (EBlock (DoLet false false (PVar "next") (EBinOp "::" (ETuple (EVar "ident") (EVar "tyName") (EVar "fields")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EFieldAccess (EVar "env") "deRecordIdents"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addFieldOwnerIdents") (EVar "ident")) (EVar "cn")) (EVar "fields")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deRecordIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EVar "next")) (EFieldAccess (EVar "env") "deRecordIdents")))))))))
(DTypeSig false "addFieldOwnerIdents" (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))
(DFunDef false "addFieldOwnerIdents" ((PVar "ident") (PVar "cn") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PCon "Field" (PVar "fn") PWild) (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "next") (EBinOp "::" (ETuple (EVar "ident") (EVar "cn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deFieldOwnerIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EVar "next")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "addAliasDecl" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))))
(DFunDef false "addAliasDecl" ((PVar "name") (PVar "o") (PVar "params") (PVar "rhs") (PVar "ord") (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name"))) (DoLet false false (PVar "ad") (ERecordCreate "AliasDecl" ((fa "adKey" (EVar "key")) (fa "adName" (EVar "name")) (fa "adParams" (EVar "params")) (fa "adRhs" (EVar "rhs")) (fa "adOrd" (EVar "ord"))))) (DoExpr (EVariantUpdate "DataEnv" (EVar "env") ((fa "deAliases" (EBinOp "::" (ETuple (EVar "key") (EVar "ad")) (EFieldAccess (EVar "env") "deAliases"))))))))
(DTypeSig true "paramRowAtomsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "paramRowAtomsOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef") "value")) (EVar "key")))
(DTypeSig false "constraintVarNamesTy" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintVarNamesTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "constraintArgVarNames")) (EVar "cs")) (EApp (EVar "constraintVarNamesTy") (EVar "t"))))
(DFunDef false "constraintVarNamesTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintVarNamesTy") (EVar "t")))
(DFunDef false "constraintVarNamesTy" (PWild) (EListLit))
(DTypeSig false "constraintArgVarNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintArgVarNames" ((PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys")))
(DTypeSig false "tyVarNamesWithConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarNamesWithConstraints" ((PVar "ty")) (EApp (EVar "dedup") (EBinOp "++" (EApp (EVar "tyVarNames") (EVar "ty")) (EApp (EVar "constraintVarNamesTy") (EVar "ty")))))
(DTypeSig true "tyConNamesInTy" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyConNamesInTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "tyConNamesInTy" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyConNamesInTy") (EVar "a")) (EApp (EVar "tyConNamesInTy") (EVar "b"))))
(DFunDef false "tyConNamesInTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyConNamesInTy") (EVar "a")) (EApp (EVar "tyConNamesInTy") (EVar "b"))))
(DFunDef false "tyConNamesInTy" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "tyConNamesInTy")) (EVar "ts")))
(DFunDef false "tyConNamesInTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyRow" PWild PWild PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "tyConNamesInConstraint")) (EVar "cs")) (EApp (EVar "tyConNamesInTy") (EVar "t"))))
(DTypeSig false "tyConNamesInConstraint" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyConNamesInConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iname")) (rf "constraintArgs" (PVar "tys"))) false)) (EBinOp "::" (EVar "iname") (EApp (EApp (EVar "flatMap") (EVar "tyConNamesInTy")) (EVar "tys"))))
(DTypeSig false "buildAliasGraphEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "buildAliasGraphEntry" ((PVar "aliasSet") (PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (ETuple (EApp (EVar "aliasNode") (EVar "key")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "typeHeadsOf") (EVar "rhs")) (EApp (EVar "map") (EVar "aliasNode"))) (EVar "dedup")) (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "aliasSet")))))))
(DTypeSig false "cyclicNodes" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cyclicNodes" ((PVar "graph") (PVar "nodes")) (EBlock (DoLet false true (PVar "onCycle") (ELam ((PVar "group")) (EMatch (EVar "group") (arm (PList (PVar "n")) () (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "graph")))) (EListLit (EVar "n")) (EListLit))) (arm PWild () (EVar "group"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "onCycle")) (EApp (EApp (EVar "tarjanSCCs") (EVar "nodes")) (EVar "graph"))))))
(DTypeSig false "emitCyclicAliasErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyCon "Unit")))))
(DFunDef false "emitCyclicAliasErrors" ((PVar "mctx") (PVar "prog") (PVar "cyclic")) (ELetGroup ((lgb "report" (clause ((PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (EBlock (DoLet false false (PVar "loc") (EIf (EApp (EApp (EVar "aliasDeclaredBy") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "key")) (EApp (EVar "firstTyLoc") (EVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tabKeyModule") (EVar "key"))) (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "importLocFor") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach")) (EVar "prog")) (EVar "owner")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRecursiveAlias")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (ELit (LString "type alias `")) (EApp (EVar "$core.display") (EApp (EVar "tabKeyName") (EVar "key")))) (ELit (LString "` is recursive; a type alias cannot refer to itself, so declare a `data` type instead"))))))))) (EApp (EApp (EVar "each") (EVar "report")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "reportsAlias") (EVar "mctx")) (EVar "key")))) (EVar "cyclic")))))
(DTypeSig false "reportsAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "reportsAlias" ((PVar "mctx") (PVar "key")) (EBlock (DoLet false false (PVar "cur") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoExpr (EBinOp "||" (EApp (EApp (EVar "aliasDeclaredBy") (EVar "cur")) (EVar "key")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EFieldAccess (EVar "m") "demId")) (EApp (EVar "tabKeyModule") (EVar "key"))) (EApp (EApp (EApp (EVar "moduleReaches") (EFieldAccess (EVar "envs") "deReach")) (EVar "cur")) (EFieldAccess (EVar "m") "demId"))) (EApp (EApp (EVar "anyList") (EApp (EVar "declaresAlias") (EApp (EVar "tabKeyName") (EVar "key")))) (EFieldAccess (EVar "m") "demPubDecls"))))) (EFieldAccess (EVar "envs") "deModules"))))))
(DTypeSig false "declaresAlias" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresAlias" ((PVar "name") (PVar "d")) (EMatch (EApp (EVar "overlayUnattributed") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None)) true) () (EBinOp "==" (EVar "tyAliasName") (EVar "name"))) (arm PWild () (EVar "False"))))
(DTypeSig false "aliasDeclaredBy" (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "aliasDeclaredBy" ((PVar "reader") (PVar "key")) (EMatch (EApp (EVar "tabKeyModule") (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "reader"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "tabKeyModule" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tabKeyModule" ((PCon "TkIdent" (PCon "Ident" PWild (PVar "origin") PWild))) (EApp (EApp (EApp (EVar "identOriginFold") (EVar "None")) (ELam ((PVar "mid")) (EApp (EVar "Some") (EVar "mid")))) (EVar "origin")))
(DFunDef false "tabKeyModule" ((PCon "TkBare" PWild PWild)) (EVar "None"))
(DTypeSig true "rejectCyclicAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "rejectCyclicAliases" ((PVar "mctx") (PVar "prog")) (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesAcyclic") (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "whole") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows")) (DoExpr (EMatch (EApp (EVar "cyclicAliases") (EVar "whole")) (arm (PList) () (ELit LUnit)) (arm (PVar "cyclic") () (EBlock (DoLet false false (PVar "cyclicSet") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e"))))) (EVar "cyclic"))) (EVar "omEmpty"))) (DoLet false true (PVar "isCyclic") (ELam ((PVar "entry")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "entry")))) (EVar "cyclicSet")))) (DoExpr (EApp (EApp (EApp (EVar "emitCyclicAliasErrors") (EVar "mctx")) (EVar "prog")) (EApp (EVar "reverseL") (EVar "cyclic")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef")) (EApp (EVar "aliasTable") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isCyclic") (EVar "e"))))) (EVar "whole")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cyclicAliases" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "cyclicAliases" ((PVar "whole")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "aliasesNamingAliases") (EVar "whole"))) (DoLet false false (PVar "aliasKeys") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e"))))) (EVar "table"))) (DoLet false false (PVar "aliasSet") (EApp (EApp (EVar "omFromNames") (EVar "aliasKeys")) (EVar "omEmpty"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (EApp (EVar "buildAliasGraphEntry") (EVar "aliasSet"))) (EVar "table")))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EVar "cyclicNodes") (EVar "graph")) (EVar "aliasKeys")) (arm (PList) () (EListLit)) (arm (PVar "cyclic") () (EBlock (DoLet false false (PVar "cyclicSet") (EApp (EApp (EVar "omFromNames") (EVar "cyclic")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e")))) (EVar "cyclicSet")))) (EVar "table")))))))))
(DTypeSig false "aliasesNamingAliases" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "aliasesNamingAliases" ((PVar "table")) (EBlock (DoLet false true (PVar "nameOf") (ELam ((PVar "entry")) (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "entry"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "nameOf")) (EVar "table"))) (EVar "omEmpty"))) (DoLet false false (PVar "naming") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple PWild (PVar "rhs")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "tabKeyName") (EVar "k"))) (EVar "names")))) (EApp (EVar "typeHeadsOf") (EVar "rhs"))))) (EVar "table"))) (DoLet false false (PVar "linked") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "nameOf")) (EVar "naming"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "entry"))) (EVar "linked")))) (EVar "table")))))
(DData Public "ConvertedTy" () ((variant "ConvertedTy" (ConNamed (field "ctMono" (TyCon "Mono")) (field "ctVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ctSigVars" (TyCon "SigVars"))))) ())
(DData Public "SigScheme" () ((variant "SigScheme" (ConNamed (field "ssScheme" (TyCon "Scheme")) (field "ssVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ssSigVars" (TyCon "SigVars"))))) ())
(DTypeSig true "astTypeFreshTbl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "ConvertedTy"))))
(DFunDef false "astTypeFreshTbl" ((PVar "mctx") (PVar "ty")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EVar "None")) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EListLit)) (EVar "None")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "checkBinderDomains") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "freshTblWith") (EVar "recoveredScope")) (EVar "mctx")) (EVar "ty")))))
(DTypeSig false "freshTblWith" (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "ConvertedTy")))))
(DFunDef false "freshTblWith" ((PVar "written") (PVar "outer") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PTuple (PVar "converted") (PVar "scope")) (EApp (EApp (EApp (EVar "written") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "mono") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "scope")) (EVar "converted"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "wantBinderBound") (EVar "mctx"))) (EFieldAccess (EVar "etbl") "svAuths"))) (DoExpr (ERecordCreate "ConvertedTy" ((fa "ctMono" (EVar "mono")) (fa "ctVars" (EVar "tvs")) (fa "ctSigVars" (EVar "etbl")))))))))
(DTypeSig false "wantBinderBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "wantBinderBound" ((PVar "mctx") (PTuple PWild (PVar "cell"))) (EMatch (EApp (EVar "authvarBound") (EVar "cell")) (arm (PCon "Some" (PVar "bound")) () (EBlock (DoExpr (EApp (EVar "unboundAuthvar") (EVar "cell"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EApp (EVar "AVar") (EVar "cell"))) (EVar "bound"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "headAnnotTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Mono"))))
(DFunDef false "headAnnotTy" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) PWild) () (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EApp (EVar "listLen") (EVar "kinds"))))) (arm (PCon "None") () (EApp (EApp (EVar "writtenMono") (EVar "mctx")) (EVar "ty"))))) (arm PWild () (EApp (EApp (EVar "writtenMono") (EVar "mctx")) (EVar "ty")))))
(DTypeSig false "writtenMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Mono"))))
(DFunDef false "writtenMono" ((PVar "mctx") (PVar "ty")) (EFieldAccess (EApp (EApp (EApp (EVar "freshTblWith") (EVar "asWritten")) (EVar "mctx")) (EVar "ty")) "ctMono"))
(DTypeSig false "asWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "asWritten" (PWild (PVar "tvs") (PVar "ty")) (ETuple (EVar "ty") (EVar "tvs")))
(DTypeSig false "atSignature" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyFun (TyCon "ModuleCtx") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atSignature" ((PVar "mctx") (PVar "ty") (PVar "body")) (EApp (EVar "body") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "mctx"))))
(DTypeSig true "sigToScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Scheme"))))
(DFunDef false "sigToScheme" ((PVar "mctx") (PVar "ty")) (EFieldAccess (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty")) "ssScheme"))
(DTypeSig true "sigToSchemeTvs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "SigScheme"))))
(DFunDef false "sigToSchemeTvs" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EListLit)) (EVar "ty")))
(DTypeSig true "sigToSchemeTvsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyCon "SigScheme")))))
(DFunDef false "sigToSchemeTvsIn" ((PVar "outer") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EVar "scope")) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PTuple (PVar "written") (PVar "quantified")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "force") (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "quantified")) (EVar "written"))) (DoLet false false (PVar "binders") (EApp (EVar "IdMap.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "authvarIdOf") (EVar "b")) (EApp (EVar "snd") (EVar "b"))))) (EFieldAccess (EVar "etbl") "svAuths")))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "snd") (EVar "monoTyvarId"))) (EVar "quantified"))) (EApp (EApp (EVar "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "etbl") "svRows"))) (EApp (EApp (EVar "map") (EVar "authvarIdOf")) (EFieldAccess (EVar "etbl") "svAuths"))) (EBinOp "++" (EApp (EApp (EApp (EVar "sourcesBeside") (EVar "force")) (EVar "body")) (EVar "binders")) (EApp (EVar "boundsOf") (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "etbl") "svAuths"))))) (EVar "force")) (EVar "body"))) (DoExpr (ERecordCreate "SigScheme" ((fa "ssScheme" (EVar "scheme")) (fa "ssVars" (EVar "tvs")) (fa "ssSigVars" (EVar "etbl")))))))))
(DData Public "ImplHeadVars" () ((variant "ImplHeadVars" (ConNamed (field "tvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "vars" (TyCon "SigVars")) (field "types" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "implHeadScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplHeadVars"))))
(DFunDef false "implHeadScope" ((PVar "mctx") (PVar "tys")) (EBlock (DoLet false false (PTuple (PVar "tvMap") (PVar "vars")) (EApp (EApp (EVar "ownScopeOf") (EVar "mctx")) (EVar "tys"))) (DoExpr (ERecordCreate "ImplHeadVars" ((fa "tvMap" (EVar "tvMap")) (fa "vars" (EVar "vars")) (fa "types" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "vars")) (EVar "tvMap"))) (EVar "tys"))))))))
(DTypeSig false "ownScopeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars")))))
(DFunDef false "ownScopeOf" ((PVar "mctx") (PVar "tys")) (EBlock (DoLet false false (PVar "auths") (EApp (EApp (EVar "dedupByName") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit))) (EVar "tys"))) (EListLit))) (DoLet false false (PVar "pats") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit))) (EVar "tys"))) (DoLet false false (PVar "rows") (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "ty")) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "ty")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "ty"))))) (EVar "tys")))) (DoLet false false (PVar "tvMap") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "auths")) (EVar "rows"))) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "tys")))))) (DoLet false false (PVar "etbl") (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rows"))) (fa "svAuths" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "pats"))) (EVar "b")))) (EVar "auths"))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None"))))) (DoExpr (ETuple (EVar "tvMap") (EVar "etbl")))))
(DTypeSig true "checkAliasOccurrences" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "checkAliasOccurrences" ((PVar "mctx")) (EBlock (DoLet false false (PVar "module") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "given")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "given") "aoWritten"))) (EVar "mctx"))) (DoLet false false (PTuple (PVar "tvMap") (PVar "vars")) (EApp (EApp (EVar "ownScopeOf") (EVar "here")) (EListLit (EFieldAccess (EVar "given") "aoWritten")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAliasArguments") (EVar "here")) (EVar "vars")) (EVar "tvMap")) (EVar "given")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "module")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphAliasOccurrences")))))))
(DTypeSig false "signatureTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "signatureTypes" ((PVar "ty")) (EBinOp "::" (EVar "ty") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DTypeSig true "signatureNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))))
(DFunDef false "signatureNames" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "signatureTypes") (EVar "ty"))) (DoLet false false (PVar "rowArgs") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "written"))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EVar "scope"))) (EVar "written"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "sigTyVarNames") (EVar "ty")) (EVar "rowArgs")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "auths"))) (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "effTailNames")) (EVar "written")) (EVar "rowArgs"))) (EVar "auths")))))
(DTypeSig true "sigVarsForWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "SigVars")))))))
(DFunDef false "sigVarsForWith" () (EApp (EVar "sigVarsBeside") (EListLit)))
(DTypeSig false "sigVarsBeside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "SigVars"))))))))
(DFunDef false "sigVarsBeside" ((PVar "judged") (PVar "mctx") (PVar "kinds") (PVar "ty") (PVar "rowNames") (PVar "auths")) (EBlock (DoLet false false (PVar "spine") (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "spine"))) (DoLet false false (PVar "authNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "auths"))) (DoLet false false (PTuple (PVar "uses") (PVar "bounds")) (EApp (EApp (EApp (EVar "binderUsesOf") (EVar "mctx")) (EVar "spine")) (EVar "auths"))) (DoLet false false (PTuple (PVar "usesToJudge") PWild) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef") "value")) (ELit (LInt 0))) (ETuple (EVar "uses") (EVar "bounds")) (EApp (EApp (EApp (EVar "binderUsesOf") (EVar "mctx")) (EApp (EApp (EVar "standingSpine") (EVar "mctx")) (EVar "ty"))) (EVar "auths")))) (DoExpr (EApp (EApp (EApp (EVar "reportBinderDomains") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "u"))) (EVar "judged"))))) (EVar "usesToJudge")))) (DoLet false false (PVar "written") (EApp (EVar "namedArgDomains") (EVar "spine"))) (DoLet false false (PVar "ranged") (EApp (EApp (EApp (EVar "binderIsPattern") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "written")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EVar "kinds"))) (EApp (EVar "signatureTypes") (EVar "ty"))))) (DoLet false false (PVar "sv") (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rowNames"))) (fa "svAuths" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "withWrittenBound") (EVar "bounds")) (EApp (EApp (EVar "withWrittenDomain") (EVar "written")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EVar "ranged") (EApp (EVar "fst") (EVar "b")))) (EVar "b")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "authorityBinderBound") (EVar "named")) (EVar "authNames")) (EApp (EVar "fst") (EVar "b"))))) (EApp (EApp (EVar "dedupByName") (EVar "uses")) (EListLit))))) (fa "svKinds" (EVar "kinds")) (fa "svAlias" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "reportUnboundAuthorityNames") (EVar "mctx")) (EVar "ty")) (EVar "sv"))) (DoExpr (EVar "sv"))))
(DTypeSig false "binderUsesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority")))))))))
(DFunDef false "binderUsesOf" ((PVar "mctx") (PVar "spine") (PVar "auths")) (EBlock (DoLet false false (PVar "stated") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (EApp (EApp (EVar "namedAtomBinders") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine"))) (EVar "auths"))) (DoLet false false (PVar "bounds") (EApp (EApp (EApp (EVar "writtenBinderBounds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "stated")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")))))) (DoExpr (ETuple (EBinOp "++" (EVar "stated") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "top") PWild))) (ETuple (EVar "n") (EVar "top")))) (EVar "bounds"))) (EVar "bounds")))))
(DTypeSig false "standingSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "standingSpine" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "refused") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef") "value")) (DoLet false true (PVar "stands") (ELam ((PTuple (PVar "key") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EVar "key"))) (EVar "refused"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EVar "stands")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows"))) (DoExpr (EApp (EApp (EApp (EVar "signatureSpineIn") (EVar "mctx")) (EApp (EVar "aliasTable") (EVar "rows"))) (EVar "ty")))))
(DTypeSig false "withWrittenBound" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenBound" ((PVar "bounds") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "bound"))) (EApp (EApp (EVar "boundAuthvar") (EVar "cell")) (EVar "bound")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "bounds")))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig false "sigTyVarNames" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sigTyVarNames" ((PVar "ty") (PVar "rows") (PVar "authNames")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EVar "rows") (EVar "authNames"))) (EApp (EVar "tyVarNamesWithConstraints") (EVar "ty"))))
(DTypeSig false "binderIsPattern" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "binderIsPattern" ((PVar "gctx") (PVar "domains") (PVar "pats") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "d") "eatLabel")) (EFieldAccess (EVar "d") "eatOrigin"))) (EFieldAccess (EVar "d") "eatPattern"))) (arm (PCon "Some" (PCon "None")) () (EVar "False")) (arm (PCon "None") () (EApp (EApp (EVar "contains") (EVar "n")) (EVar "pats")))))
(DTypeSig true "rowArgAtomsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "rowArgAtomsIn" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "kinded") (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "rowArgAtomsApp") (EVar "mctx")) (EVar "scope")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "rowArgAtomsVarApp") (EVar "mctx")) (EVar "scope")) (EVar "h")) (EVar "args"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "kinded") (arm (PCon "Some" (PVar "occs")) () (EVar "occs")) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "ts"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "rowArgAtomsApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "rowArgAtomsApp" ((PVar "mctx") (PVar "scope") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramRowAtomsOf") (EVar "mctx")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "rowArgAtomsVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "rowArgAtomsVarApp" ((PVar "mctx") (PVar "scope") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EListLit)) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "krowArgVarAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))
(DFunDef false "krowArgVarAtoms" ((PVar "_gctx") (PList) PWild PWild) (EListLit))
(DFunDef false "krowArgVarAtoms" ((PVar "_gctx") PWild PWild (PList)) (EListLit))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons (PCon "KRow") (PVar "ks")) (PVar "decls") (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EVar "slotAtoms") (EListLit (EVar "n"))) (EListLit)) (EVar "decls")) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2"))))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons (PCon "KRow") (PVar "ks")) (PVar "decls") (PCons (PCon "TyRow" (PVar "labels") (PVar "tails") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EVar "slotAtoms") (EVar "tails")) (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "labels"))) (EVar "decls")) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2"))))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons PWild (PVar "ks")) (PVar "decls") (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2")))
(DTypeSig false "slotAtoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "slotAtoms" ((PVar "tails") (PVar "written") (PVar "decls")) (EMatch (EApp (EApp (EVar "optionOr") (EApp (EVar "Some") (EListLit))) (EApp (EVar "head") (EVar "decls"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "declared")) () (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "atomsNorm") (EBinOp "++" (EVar "written") (EVar "declared")))))) (EVar "tails")))))
(DTypeSig false "restAtoms" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "restAtoms" ((PList)) (EListLit))
(DFunDef false "restAtoms" ((PCons PWild (PVar "rest"))) (EVar "rest"))
(DTypeSig true "builtinClassesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "BuiltinClasses")))
(DFunDef false "builtinClassesOf" ((PVar "decls")) (EApp (EApp (EVar "builtinClassesGo") (EVar "decls")) (EVar "emptyBuiltinClasses")))
(DTypeSig true "builtinClassesGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BuiltinClasses") (TyCon "BuiltinClasses"))))
(DFunDef false "builtinClassesGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "builtinClassesGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EApp (EApp (EVar "builtinClassesGo") (EListLit (EVar "d"))) (EVar "acc"))))
(DFunDef false "builtinClassesGo" ((PCons (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "builtinClassSet") (EVar "name")) (EVar "o")) (EApp (EVar "isNonEmptyL") (EVar "methods"))) (EVar "acc"))))
(DFunDef false "builtinClassesGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "builtinClassSet" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Bool") (TyFun (TyCon "BuiltinClasses") (TyCon "BuiltinClasses"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Num")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcNumPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Num")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcNum" (EVar "o")) (fa "bcNumPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcNumPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Eq")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcEqPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Eq")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcEq" (EVar "o")) (fa "bcEqPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcEqPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Ord")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcOrdPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Ord")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcOrd" (EVar "o")) (fa "bcOrdPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcOrdPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Semigroup")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcSemigroupPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Semigroup")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcSemigroup" (EVar "o")) (fa "bcSemigroupPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcSemigroupPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig true "registerData" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Decl") (TyCon "TcEnv"))))
(DFunDef false "registerData" ((PVar "env") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "registerData") (EVar "env")) (EVar "d")))
(DFunDef false "registerData" ((PVar "env") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "anns")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataOrigin" (PVar "o")) (rf "dataNameLoc" (PVar "nloc"))) false)) (EApp (EApp (EApp (EVar "registeringAt") (EVar "nloc")) (EVar "env")) (ELam ((PVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerVariants") (EVar "o")) (EVar "at")) (EVar "name")) (EVar "params")) (EVar "anns")) (EVar "variants")) (EVar "binders")))))
(DFunDef false "registerData" ((PVar "env") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "aliasTableRef")) (EApp (EApp (EVar "aliasTableWith") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (ETuple (EVar "params") (EVar "rhs")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "aliasTableRef") "value")))) (DoExpr (EVar "env"))))
(DFunDef false "registerData" ((PVar "env") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "anns")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeNameLoc" (PVar "nloc"))) false)) (EApp (EApp (EApp (EVar "registeringAt") (EVar "nloc")) (EVar "env")) (ELam ((PVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerVariants") (EVar "o")) (EVar "at")) (EVar "name")) (EVar "params")) (EVar "anns")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))) (EListLit (EVar "binders"))))))
(DFunDef false "registerData" ((PVar "env") PWild) (EVar "env"))
(DTypeSig false "registeringAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyFun (TyFun (TyCon "TcEnv") (TyCon "TcEnv")) (TyCon "TcEnv")))))
(DFunDef false "registeringAt" ((PVar "loc") (PVar "env") (PVar "register")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EApp (EVar "register") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env")))))
(DTypeSig false "registerRecordInfoKeyed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))))))))
(DFunDef false "registerRecordInfoKeyed" ((PVar "mctx") (PVar "o") (PVar "key") (PVar "typeName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "binders") (PVar "fields")) (EBlock (DoLet false false (PVar "paramReprs") (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "params")) (EVar "kinds"))) (DoLet false false (PVar "refusedTvs") (EApp (EApp (EVar "refusedTvMap") (EVar "mctx")) (EVar "refused"))) (DoLet false false (PVar "tvs") (EBinOp "++" (EVar "refusedTvs") (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "existentialCells") (EVar "mctx")) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "recordExistentials") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "opened"))) (DoLet false false (PVar "etbl") (EApp (EApp (EVar "sigVarsWithAuths") (EVar "opened")) (EApp (EApp (EApp (EVar "paramEtbl") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "typeName"))) (EVar "paramReprs"))) (DoLet false false (PVar "fieldMonos") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "recFieldMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "fields"))) (DoLet false false (PVar "ri") (EApp (EApp (EApp (EApp (EApp (EVar "RecordInfo") (EApp (EVar "collectTyIds") (EBinOp "++" (EVar "paramReprs") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "refusedTvs"))))) (EBinOp "++" (EApp (EVar "collectAuthvarIds") (EVar "paramReprs")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c"))))) (EVar "opened")))) (EVar "result")) (EVar "fieldMonos")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "fieldMonos"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "typeName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "fieldMonos"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig true "addFieldOwners" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addFieldOwners" ((PVar "key") (PVar "fields") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "owners") (PVar "fn")) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "owners"))))) (EVar "owners")))) (EVar "m")) (EVar "fields")))
(DTypeSig false "registerVariants" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "TcEnv")))))))))
(DFunDef false "registerVariants" ((PVar "o") (PVar "env") (PVar "name") (PVar "params") (PVar "anns") (PVar "written") (PVar "binders")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "declParamKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "params")) (EVar "anns"))) (DoLet false false (PTuple (PVar "variants") (PVar "refused")) (EApp (EApp (EApp (EApp (EApp (EVar "recoveredVariants") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EVar "params")) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordParamRowAtoms") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "dataParamPolarityRef") "value")) (EVar "params")) (EVar "anns")) (EVar "variants")))) (DoLet false false (PVar "paramReprs") (EApp (EApp (EApp (EVar "mintParamReprs") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "params")) (EVar "kinds"))) (DoLet false false (PVar "refusedTvs") (EApp (EApp (EVar "refusedTvMap") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "refused"))) (DoLet false false (PVar "tvs") (EBinOp "++" (EVar "refusedTvs") (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EVar "paramEtbl") (EVar "params")) (EVar "kinds")) (EVar "paramReprs"))) (DoLet false false (PVar "paramTyIds") (EApp (EVar "collectTyIds") (EBinOp "++" (EVar "paramReprs") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "refusedTvs"))))) (DoLet false false (PVar "rowEffvarIds") (EApp (EVar "collectRowEffvarIds") (EVar "paramReprs"))) (DoLet false false (PVar "authvarIds") (EApp (EVar "collectAuthvarIds") (EVar "paramReprs"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "name"))) (EVar "paramReprs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerNamedFieldVariants") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "variants")) (EVar "binders"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addVariants") (EVar "env")) (EVar "o")) (EVar "name")) (EVar "tvs")) (EVar "etbl")) (EVar "paramTyIds")) (EVar "rowEffvarIds")) (EVar "authvarIds")) (EVar "result")) (EVar "variants")) (EApp (EApp (EVar "padCtorBinders") (EVar "variants")) (EVar "binders"))))))
(DTypeSig false "recordCtors" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "DataVis") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit"))))))))
(DFunDef false "recordCtors" ((PVar "gctx") (PVar "o") (PVar "name") (PVar "vis") (PVar "params") (PVar "variants")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeDataCtors")) (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (ETuple (EVar "vis") (EVar "params") (EVar "variants"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeDataCtors") "value"))))
(DTypeSig false "recordParamKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit"))))))
(DFunDef false "recordParamKinds" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "kinds")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (EVar "kinds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EBinOp "::" (EVar "entry") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "entry"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))))))
(DTypeSig false "recordParamRowAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyCon "Unit"))))))
(DFunDef false "recordParamRowAtoms" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "atomss")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (EVar "atomss"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef")) (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "entry"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef") "value"))))))
(DTypeSig false "inferParamRowAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "inferParamRowAtoms" ((PVar "gctx") (PVar "tab") (PVar "params") (PVar "anns") (PVar "variants")) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "p") (PVar "ann"))) (EIf (EBinOp "&&" (EApp (EVar "isEffectKind") (EVar "ann")) (EApp (EVar "isNonEmptyL") (EVar "variants"))) (EApp (EApp (EVar "performedAtoms") (EVar "gctx")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "paramOccurrences") (EVar "tab")) (EVar "p")) (EVar "PCo")) (EVar "t")))) (EVar "fieldTys"))) (EApp (EVar "Some") (EListLit))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))))
(DTypeSig false "performedAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "performedAtoms" ((PVar "gctx") (PVar "occs")) (EMatch (EApp (EApp (EVar "filterMap") (EVar "performedLabels")) (EVar "occs")) (arm (PList) () (EVar "None")) (arm (PVar "performed") () (EApp (EVar "Some") (EApp (EApp (EVar "intersectDeclAtoms") (EVar "gctx")) (EApp (EApp (EVar "map") (EApp (EVar "atomsOfWritten") (EVar "gctx"))) (EVar "performed")))))))
(DTypeSig false "performedLabels" (TyFun (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "performedLabels" ((PTuple (POr (PCon "PCo") (PCon "PInv")) (PVar "labels"))) (EApp (EVar "Some") (EVar "labels")))
(DFunDef false "performedLabels" ((PTuple (POr (PCon "PContra") (PCon "PPhantom")) PWild)) (EVar "None"))
(DTypeSig false "intersectDeclAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "intersectDeclAtoms" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "intersectDeclAtoms" ((PVar "gctx") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EListLit (EVar "x"))) (EVar "b"))))) (EVar "rest")))) (EVar "first")))
(DTypeSig false "mintParamReprs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KType") (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KArrow" PWild PWild) (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KRow") (PVar "ks"))) (EBinOp "::" (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "ks"))) (EBinOp "::" (EApp (EVar "TAuth") (EApp (EVar "AVar") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "p")))))) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "_mctx") PWild PWild) (EListLit))
(DTypeSig false "ktypeTvs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "ktypeTvs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KType") (PVar "ks")) (PCons (PVar "r") (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "r")) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "ktypeTvs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KArrow" PWild PWild) (PVar "ks")) (PCons (PVar "r") (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "r")) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "ktypeTvs" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "ktypeTvs" (PWild PWild PWild) (EListLit))
(DTypeSig false "paramEtbl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "SigVars")))))
(DFunDef false "paramEtbl" ((PVar "params") (PVar "kinds") (PVar "reprs")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EApp (EVar "krowRows") (EVar "params")) (EVar "kinds")) (EVar "reprs"))) (fa "svAuths" (EApp (EApp (EApp (EVar "kauthCells") (EVar "params")) (EVar "kinds")) (EVar "reprs"))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None")))))
(DTypeSig false "kauthCells" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "kauthCells" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TAuth" (PCon "AVar" (PVar "cell"))) (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "cell")) (EApp (EApp (EApp (EVar "kauthCells") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "kauthCells" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "kauthCells") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "kauthCells" (PWild PWild PWild) (EListLit))
(DTypeSig false "existentialCells" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "existentialCells" ((PVar "mctx") (PVar "binders")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EMatch (EApp (EVar "snd") (EVar "b")) (arm (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild) () (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o")))) (EApp (EApp (EApp (EVar "rangedOver") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EApp (EVar "fst") (EVar "b"))))))) (arm PWild () (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "b"))))))))) (EVar "binders")))
(DTypeSig false "recordExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))) (TyCon "Unit"))))
(DFunDef false "recordExistentials" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "recordExistentials" ((PVar "gctx") (PVar "cells")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "anyExistentialsRef")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c")))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef") "value")) (EVar "cells"))))))
(DTypeSig false "padCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padCtorBinders" ((PList) PWild) (EListLit))
(DFunDef false "padCtorBinders" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padCtorBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padCtorBinders" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padCtorBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "krowRows" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "krowRows" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TEff" (PCon "EffRow" PWild (PCon "Some" (PVar "cell")))) (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "cell")) (EApp (EApp (EApp (EVar "krowRows") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "krowRows" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "krowRows") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "krowRows" (PWild PWild PWild) (EListLit))
(DTypeSig false "registerNamedFieldVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "Unit"))))))))))
(DFunDef false "registerNamedFieldVariants" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "variants") (PVar "binders")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerNamedFieldVariantsGo") (EVar "mctx")) (EVar "o")) (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "variants")) (EApp (EApp (EVar "padCtorBinders") (EVar "variants")) (EVar "binders"))))
(DTypeSig false "registerNamedFieldVariantsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "Unit"))))))))))
(DFunDef false "registerNamedFieldVariantsGo" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") PWild)) (PVar "rest")) (PCons (PVar "bs") (PVar "brest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerRecordInfoKeyed") (EVar "mctx")) (EVar "o")) (EVar "cname")) (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "bs")) (EVar "fields"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "brest"))))) (clause ((PCons PWild (PVar "rest")) (PCons PWild (PVar "brest"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "brest"))) (clause (PWild PWild) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "addVariants" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "TcEnv")))))))))))))
(DFunDef false "addVariants" ((PVar "env0") (PVar "o") (PVar "tyName") (PVar "tvs") (PVar "etbl") (PVar "pIds") (PVar "rIds") (PVar "aIds") (PVar "res") (PVar "vs0") (PVar "bs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCons (PCon "Variant" (PVar "cname") (PVar "payload")) (PVar "rest")) (PCons (PVar "binders") (PVar "brest"))) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "existentialCells") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "recordExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "opened"))) (DoLet false false (PVar "ctorEtbl") (EApp (EApp (EVar "sigVarsWithAuths") (EVar "opened")) (EVar "etbl"))) (DoExpr (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesIn") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "payloadAstTypes") (EVar "payload"))) (EVar "ctorEtbl"))) (DoLet false false (PVar "ctorType") (EApp (EApp (EVar "foldrFun") (EApp (EApp (EApp (EApp (EVar "payloadTypesE") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLocList") (EApp (EVar "payloadAstTypes") (EVar "payload")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "ctorEtbl")) (EVar "tvs")) (EVar "payload"))) (EVar "res"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "pIds")) (EVar "rIds")) (EBinOp "++" (EVar "aIds") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c"))))) (EVar "opened")))) (EListLit)) (EVar "pureRow")) (EVar "ctorType")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EVar "brest"))))) (clause ((PVar "env") PWild PWild) (EVar "env")))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "vs0")) (EVar "bs0"))))
(DTypeSig true "methodDictArityOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "methodDictArityOf" ((PVar "mctx") (PVar "key")) (EApp (EVar "listLen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")))))
(DTypeSig true "constraintIface" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "constraintIface" ((PRec "Constraint" ((rf "constraintHead" (PVar "n"))) false)) (EVar "n"))
(DTypeSig false "constraintVarNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintVarNames" ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "args")))
(DTypeSig false "tyAliasNormalForm" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "tyAliasNormalForm" ((PVar "aliases") (PVar "seen") (PVar "ty")) (EMatch (EApp (EApp (EVar "aliasExpansionStep") (EVar "aliases")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "rhs"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "seen"))))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EBinOp "::" (EVar "key") (EVar "seen"))) (EApp (EApp (EVar "locateTyAt") (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "rhs")))) (arm PWild () (EApp (EApp (EApp (EVar "tyAliasNormalFormKids") (EVar "aliases")) (EVar "seen")) (EVar "ty")))))
(DTypeSig false "tyAliasNormalFormKids" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PAs "h" (PRec "TyCon" ((rf "tyConName" PWild)) false)) (PVar "args")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "arg"))))) (EVar "h")) (EVar "args"))) (arm PWild () (EApp (EApp (EVar "TyApp") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "a"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "b"))))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "a"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "b"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "ts"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))) (EVar "d")))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))) (EVar "ps")) (EVar "l")))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EVar "map") (EApp (EApp (EVar "constraintAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "cs"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))))
(DFunDef false "tyAliasNormalFormKids" (PWild PWild (PVar "t")) (EVar "t"))
(DTypeSig false "constraintAliasNormalForm" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Constraint") (TyCon "Constraint")))))
(DFunDef false "constraintAliasNormalForm" ((PVar "aliases") (PVar "seen") (PAs "c" (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "args"))))))
(DTypeSig false "aliasExpansionStep" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyCon "Ty"))))))
(DFunDef false "aliasExpansionStep" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EVar "aliases") "gaTable")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "own") (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "aliases") "gaHome")) (EBinOp "==" (EApp (EVar "tabKeyModule") (EVar "key")) (EFieldAccess (EVar "aliases") "gaHome")))) (DoLet false false (PVar "written") (EIf (EVar "own") (EApp (EVar "unlocatedTy") (EVar "rhs")) (EApp (EVar "spanlessTy") (EVar "rhs")))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EVar "aliases") "gaLabels")) (EVar "key")))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EApp (EApp (EVar "aliasExpansion") (EVar "auths")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "written"))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "unlocatedTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "unlocatedTy" () (EApp (EVar "mapTyLocs") (ELam (PWild) (EVar "None"))))
(DTypeSig false "spanlessTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "spanlessTy" ((PVar "ty")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "mapRowAtomLocs") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "tyWithLoc") (ELam (PWild) (EVar "None"))) (EVar "t"))) (EVar "True")))) (EVar "ty"))))
(DTypeSig false "mapTyLocs" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapTyLocs" ((PVar "f") (PVar "ty")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "tyWithLoc") (EVar "f")) (EVar "t")) (EVar "True")))) (EVar "ty"))))
(DTypeSig true "ifaceMethodSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodSchemeRow")))))
(DFunDef false "ifaceMethodSchemeRows" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EVar "flatMap") (EApp (EVar "directIfaceSchemeRows") (EVar "mctx"))) (EApp (EVar "directInterfaceDecls") (EVar "decls"))))
(DTypeSig false "directInterfaceDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "directInterfaceDecls" ((PVar "decls")) (EApp (EApp (EVar "filterList") (EVar "isDirectInterfaceDecl")) (EVar "decls")))
(DTypeSig false "isDirectInterfaceDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isDirectInterfaceDecl" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "isDirectInterfaceDecl" (PWild) (EVar "False"))
(DTypeSig false "directIfaceSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodSchemeRow")))))
(DFunDef false "directIfaceSchemeRows" ((PVar "mctx") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "methodSchemeRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EVar "typarams")) (EVar "methods")))
(DFunDef false "directIfaceSchemeRows" ((PVar "_mctx") PWild) (EListLit))
(DTypeSig false "methodSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "MethodSchemeRow"))))))))
(DFunDef false "methodSchemeRows" ((PVar "mctx") (PVar "scope") (PVar "iface") (PVar "typarams") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PRec "SigScheme" ((rf "ssScheme" (PVar "scheme")) (rf "ssVars" (PVar "tvs")) (rf "ssSigVars" (PVar "sigVars"))) false) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EApp (EVar "methodPredicateSlotsOfType") (EVar "mctx")) (EVar "mty")) (EVar "tvs")) (EVar "sigVars")) (EApp (EVar "schemeIds") (EVar "scheme")))) (DoExpr (EApp (EApp (EApp (EVar "installMethodPredicateSlots") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "mname"))) (EVar "slots"))) (DoExpr (EBinOp "::" (ERecordCreate "MethodSchemeRow" ((fa "msrIface" (EVar "iface")) (fa "msrName" (EVar "mname")) (fa "msrTyparams" (EVar "typarams")) (fa "msrType" (EVar "mty")) (fa "msrScheme" (EVar "scheme")) (fa "msrPredicateTemplate" (ERecordCreate "MethodPredicateTemplate" ((fa "mptInterface" (EVar "iface")) (fa "mptArguments" (EApp (EApp (EVar "methodInterfacePredicateTemplate") (EVar "typarams")) (EVar "tvs")))))) (fa "msrMethodSlots" (EVar "slots")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "methodContexts" ((PVar "mctx") (PVar "rows")) (ELetGroup ((lgb "contextOf" (clause ((PVar "row")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EFieldAccess (EFieldAccess (EVar "row") "msrPredicateTemplate") "mptArguments"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "vecOblAt") (EFieldAccess (EVar "row") "msrIface")) (EVar "own")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "vecOblAt") (EFieldAccess (EFieldAccess (EVar "s") "mpsPredicate") "psIface")) (EMatch (EFieldAccess (EFieldAccess (EVar "s") "mpsPredicate") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EVar "args")) (arm (PCon "PSArgsUnknown") () (EListLit)))))) (EFieldAccess (EVar "row") "msrMethodSlots")))))))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EApp (EVar "methodContextKey") (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "contextOf") (EVar "row"))))) (EVar "rows"))) (EVar "omEmpty"))))
(DTypeSig false "vecOblAt" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "vecOblAt" ((PVar "iface") (PVar "args")) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EApp (EApp (EVar "map") (EVar "monoTyvarId")) (EApp (EApp (EVar "filterList") (EVar "isUnboundTvar")) (EVar "args")))) (fa "voArgs" (EVar "args")))))
(DTypeSig false "methodInterfacePredicateTemplate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "methodInterfacePredicateTemplate" ((PVar "params") (PVar "tvs")) (EApp (EApp (EVar "map") (ELam ((PVar "param")) (EApp (EApp (EVar "lookupAssoc") (EVar "param")) (EVar "tvs")))) (EVar "params")))
(DTypeSig true "numLitRowIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "numLitRowIn" ((PVar "mctx") (PVar "rows")) (EApp (EApp (EApp (EVar "pickNumLitRow") (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum"))) (ELit (LString "fromInt"))) (EVar "rows")))
(DTypeSig false "pickNumLitRow" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "pickNumLitRow" ((PVar "iface") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "msrName") (EVar "mname")) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "row") "msrIface")) (EVar "iface"))) (EApp (EVar "Some") (EVar "row")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodSchemesPure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "methodSchemesPure" ((PVar "mctx") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "mname") (EFieldAccess (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "scope")) (EVar "mty")) "ssScheme")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "installMethodPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyCon "Unit")))))
(DFunDef false "installMethodPredicateSlots" ((PVar "mctx") (PVar "key") (PVar "slots")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "slots")) (EApp (EVar "isSome") (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")))) (ELit LUnit) (EApp (EApp (EApp (EVar "setMethodPredicateSlotEntry") (EVar "mctx")) (EVar "key")) (EVar "slots"))))
(DTypeSig false "setMethodPredicateSlotEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setMethodPredicateSlotEntry" ((PVar "mctx") (PVar "key") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "key") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "Some") (EVar "slots"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsMemoRef") "value"))))))
(DTypeSig false "methodPredicateSlotsOfType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "methodPredicateSlotsOfType" ((PVar "mctx") (PVar "mty") (PVar "tvs") (PVar "sigVars") (PVar "fullIds")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "constraintMethodPredicateSlot") (EVar "mctx")) (EVar "tvs")) (EVar "sigVars")) (EVar "fullIds"))) (EApp (EVar "methodLevelConstraints") (EVar "mty"))))
(DTypeSig false "constraintMethodPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Constraint") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "constraintMethodPredicateSlot" ((PVar "mctx") (PVar "tvs") (PVar "sigVars") (PVar "fullIds") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "constraintNameMonos") (EApp (EVar "constraintVarNames") (EVar "c"))) (EVar "tvs"))) (DoLet false false (PVar "ids") (EApp (EApp (EVar "map") (EVar "monoTyvarId")) (EVar "bound"))) (DoExpr (ERecordCreate "MethodPredicateSlot" ((fa "mpsPredicate" (ERecordCreate "PredicateSlot" ((fa "psIface" (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "constraintIface") (EVar "c"))) (fa "irOrigin" (EFieldAccess (EVar "c") "constraintOrigin"))))) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvs"))) (EFieldAccess (EVar "c") "constraintArgs")))) (fa "psBoundIds" (EVar "ids"))))) (fa "mpsPositions" (EApp (EApp (EVar "map") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "elemIndex") (EVar "id")) (EVar "fullIds"))))) (EVar "ids"))) (fa "mpsRowIds" (EApp (EApp (EVar "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "sigVars") "svRows"))) (fa "mpsAuthIds" (EApp (EApp (EVar "map") (EVar "authvarIdOf")) (EFieldAccess (EVar "sigVars") "svAuths"))))))))
(DTypeSig true "registerAllData" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv"))))
(DFunDef false "registerAllData" ((PVar "env") (PVar "ds")) (EBlock (DoLet false false (PVar "aliased") (EApp (EApp (EApp (EVar "registerAliases") (EVar "env")) (EVar "ds")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "judgeAliases") (EFieldAccess (EFieldAccess (EVar "aliased") "teDyn") "dcModule")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "registerPastAliases") (EVar "aliased")) (EVar "ds")))))
(DTypeSig true "registerAllDataScoped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerAllDataScoped" ((PVar "env") (PVar "ds") (PVar "allDs")) (EApp (EApp (EVar "registerPastAliases") (EApp (EApp (EApp (EVar "registerAliases") (EVar "env")) (EVar "ds")) (EVar "allDs"))) (EVar "ds")))
(DTypeSig false "registerAliases" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerAliases" ((PVar "env") (PVar "ds") (PVar "allDs")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EVar "mctx")) (EVar "ds")) (EVar "allDs"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EVar "mctx")) (EVar "ds"))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "d")) (EIf (EApp (EVar "isAliasDecl") (EVar "d")) (EApp (EApp (EVar "registerData") (EVar "e")) (EVar "d")) (EVar "e")))) (EVar "env")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EVar "mctx")) (EVar "ds"))) (DoExpr (EVar "env1"))))
(DTypeSig false "registerPastAliases" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv"))))
(DFunDef false "registerPastAliases" ((PVar "env") (PVar "ds")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "d")) (EIf (EApp (EVar "isAliasDecl") (EVar "d")) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EVar "d"))))) (EVar "env")) (EVar "ds")))
(DTypeSig false "judgeAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "judgeAliases" ((PVar "mctx") (PVar "ds")) (EBlock (DoLet false false (PVar "aliases") (EApp (EApp (EVar "filterList") (EVar "isAliasDecl")) (EVar "ds"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "aliases")) (EBlock (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoLet false false (PVar "refused") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "node")) (EIf (EApp (EApp (EVar "findsErrors") (EVar "mctx")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkAliasKinds") (EVar "mctx")) (EVar "sc")) (EFieldAccess (EVar "node") "anDecl"))) (DoExpr (EApp (EApp (EVar "checkAliasText") (EVar "mctx")) (EFieldAccess (EVar "node") "anDecl"))) (DoExpr (EApp (EApp (EVar "judgeAliasRhs") (EVar "mctx")) (EFieldAccess (EVar "node") "anDecl")))))) (EApp (EApp (EVar "$setRef") (EVar "refused")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "node") "anNode")) (ELit LUnit)) (EFieldAccess (EVar "refused") "value"))) (ELit LUnit)))) (EApp (EVar "namedFirst") (EApp (EApp (EVar "flatMap") (EVar "aliasNodes")) (EVar "aliases")))))) (ELit LUnit)))))
(DData Private "AliasNode" () ((variant "AliasNode" (ConNamed (field "anNode" (TyCon "String")) (field "anNames" (TyApp (TyCon "List") (TyCon "String"))) (field "anDecl" (TyCon "Decl"))))) ())
(DTypeSig false "aliasNodes" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "AliasNode"))))
(DFunDef false "aliasNodes" ((PVar "d")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (ERecordCreate "AliasNode" ((fa "anNode" (EApp (EVar "aliasNode") (EVar "key"))) (fa "anNames" (EApp (EApp (EVar "map") (EVar "aliasNode")) (EApp (EVar "typeHeadsOf") (EVar "rhs")))) (fa "anDecl" (EVar "d")))))) (EApp (EVar "graphAliasRow") (EVar "d"))))
(DTypeSig false "namedFirst" (TyFun (TyApp (TyCon "List") (TyCon "AliasNode")) (TyApp (TyCon "List") (TyCon "AliasNode"))))
(DFunDef false "namedFirst" ((PVar "nodes")) (ELetGroup ((lgb "byNode" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "anNode") (EVar "n")))) (EVar "nodes"))) (EVar "omEmpty")))) (lgb "visit" (clause ((PTuple (PVar "seen") (PVar "done")) (PVar "node")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "node") "anNode")) (EVar "seen")) (ETuple (EVar "seen") (EVar "done")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byNode")))) (EFieldAccess (EVar "node") "anNames"))) (DoLet false false (PTuple (PVar "seen2") (PVar "done2")) (EApp (EApp (EApp (EVar "fold") (EVar "visit")) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "node") "anNode")) (ELit LUnit)) (EVar "seen")) (EVar "done"))) (EVar "below"))) (DoExpr (ETuple (EVar "seen2") (EBinOp "::" (EVar "node") (EVar "done2"))))))))) (EApp (EVar "reverseL") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "fold") (EVar "visit")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "nodes"))))))
(DTypeSig false "judgeAliasRhs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "judgeAliasRhs" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "judgeAliasRhs") (EVar "mctx")) (EVar "d")))
(DFunDef false "judgeAliasRhs" ((PVar "outer") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "text")) (rf "tyAliasOrigin" (PVar "o")) (rf "tyAliasNameLoc" (PVar "loc"))) true)) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "text"))) (EVar "loc"))) (EVar "outer"))) (DoLet false false (PVar "named") (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "loc")) (fa "tyConOrigin" (EVar "o"))))) (DoLet false false (PVar "use") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "f") (PVar "p")) (EApp (EApp (EVar "TyApp") (EVar "f")) (EApp (EVar "TyVar") (EVar "p"))))) (EVar "named")) (EVar "ps"))) (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "use"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "use"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsBeside") (EVar "ps")) (EVar "mctx")) (EVar "kinds")) (EVar "use")) (EVar "rows")) (EVar "auths"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "aliasScopeE") (EVar "mctx")) (EVar "etbl")) (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (EVar "use")) (arm (PCon "Some" (PVar "scoped")) () (EBlock (DoLet false false (PTuple (PVar "rhs") (PVar "tvs")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EFieldAccess (EVar "scoped") "stVars")) (EFieldAccess (EVar "scoped") "stTy"))) (DoExpr (EApp (EVar "reported") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVariantUpdate "SigVars" (EFieldAccess (EVar "scoped") "stSigVars") ((fa "svAlias" (EVar "None"))))) (EVar "tvs")) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Unit"))) (EVar "None"))) (EVar "rhs"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DFunDef false "judgeAliasRhs" (PWild PWild) (ELit LUnit))
(DTypeSig true "isAliasDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isAliasDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isAliasDecl") (EVar "d")))
(DFunDef false "isAliasDecl" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "isAliasDecl" (PWild) (EVar "False"))
(DTypeSig true "recordDeclKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "recordDeclKinds" ((PVar "mctx") (PVar "ds")) (EBlock (DoLet false false (PVar "solved") (EApp (EApp (EApp (EVar "declKindsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "recordDeclKindsAs") (EVar "mctx")) (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "fst") (EVar "p"))))) (EApp (EApp (EVar "zipL") (EVar "ds")) (EVar "solved"))))))
(DTypeSig false "recordDeclKindsAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordDeclKindsAs" ((PVar "mctx") (PVar "solved") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataCtors" (PVar "variants")) (rf "dataOrigin" (PVar "o"))) false)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordCtors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "name")) (EVar "vis")) (EVar "params")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EBlock (DoLet false false (PVar "vis") (EIf (EVar "pub") (EVar "VisPublic") (EVar "VisAbstract"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordCtors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "name")) (EVar "vis")) (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "recordSolvedKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyCon "Unit"))))))
(DFunDef false "recordSolvedKinds" ((PVar "mctx") (PVar "o") (PVar "name") (PCon "Some" (PTuple PWild (PVar "kinds")))) (EApp (EApp (EApp (EApp (EVar "recordParamKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "kinds")))
(DFunDef false "recordSolvedKinds" ((PVar "_mctx") PWild PWild (PCon "None")) (ELit LUnit))
(DTypeSig false "declKindEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declKindEntry") (EVar "gctx")) (EVar "d")))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "anns")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "anns")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "anns")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "_gctx") PWild) (EVar "None"))
(DTypeSig true "withDeclParamKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "a")) (TyVar "a"))))))
(DFunDef false "withDeclParamKinds" ((PVar "mctx") (PVar "coreDecls") (PVar "modules") (PVar "k")) (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "drivenPrelude") (EVar "coreDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "withDeclaredKinds") (EVar "mctx")) (EVar "prelude")) (ELam (PWild) (EApp (EVar "k") (EVar "prelude")))))))
(DTypeSig true "withDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "withDeclaredKinds" ((PVar "mctx") (PVar "decls") (PVar "k")) (EBlock (DoLet false false (PVar "kinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")) (DoLet false false (PVar "names") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordDeclaredKinds") (EVar "mctx"))) (EVar "decls"))) (DoLet false false (PVar "result") (EApp (EVar "k") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EVar "kinds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EVar "names"))) (DoExpr (EVar "result"))))
(DTypeSig false "drivenPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "drivenPrelude" ((PList) (PList (PTuple (PLit (LString "core")) (PVar "prog")))) (EVar "prog"))
(DFunDef false "drivenPrelude" ((PVar "coreDecls") PWild) (EVar "coreDecls"))
(DTypeSig false "recordDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordDeclaredKinds" ((PVar "mctx") (PVar "d")) (EMatch (EApp (EApp (EVar "declKindEntry") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "d")) (arm (PCon "Some" (PTuple (PVar "o") (PVar "name") (PVar "kinds"))) ((GBool (EApp (EApp (EVar "anyList") (EVar "kindIsDeclared")) (EVar "kinds")))) (EApp (EApp (EApp (EApp (EVar "recordParamKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "kinds"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "kindIsDeclared" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsDeclared" ((PCon "KType")) (EVar "False"))
(DFunDef false "kindIsDeclared" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "||" (EApp (EVar "kindIsDeclared") (EVar "d")) (EApp (EVar "kindIsDeclared") (EVar "r"))))
(DFunDef false "kindIsDeclared" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DTypeSig true "declaredVarMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "declaredVarMonos" ((PVar "tvs") (PVar "vars")) (EBinOp "++" (EBinOp "++" (EVar "tvs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EFieldAccess (EVar "vars") "svRows"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EFieldAccess (EVar "vars") "svAuths"))))
(DTypeSig true "sigVarsIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "SigVars") (TyCon "SigVars")))))
(DFunDef false "sigVarsIn" ((PVar "rows") (PVar "auths") (PVar "vars")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarIdOf") (EVar "p"))) (EVar "rows")))) (EFieldAccess (EVar "vars") "svRows"))) (fa "svAuths" (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarIdOf") (EVar "p"))) (EVar "auths")))) (EFieldAccess (EVar "vars") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "vars") "svKinds")) (fa "svAlias" (EVar "None")))))
(DTypeSig true "instantiateSigTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "Option") (TyCon "EffRow"))))))
(DFunDef false "instantiateSigTracked" ((PVar "outer") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PTuple (PVar "written") (PVar "scope")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "scope")) (EVar "written")) (EVar "tvs") (EVar "etbl") (EApp (EApp (EApp (EApp (EVar "writtenBindingForce") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))))))
(DTypeSig true "constraintNameMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "constraintNameMonos" ((PVar "names") (PVar "tvMap")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvMap")))) (EVar "names")))
(DTypeSig true "loadDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "loadDataUniverse" ((PVar "mctx") (PVar "mid")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "aliasTable") (EListLit)))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesBefore")))))))
(DTypeSig false "graphAliasRow" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "graphAliasRow" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "graphAliasRow") (EVar "d")))
(DFunDef false "graphAliasRow" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EListLit (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (ETuple (EVar "ps") (EVar "rhs")))))
(DFunDef false "graphAliasRow" (PWild) (EListLit))
(DData Private "GraphAliases" () ((variant "GraphAliases" (ConNamed (field "gaTable" (TyCon "AliasTable")) (field "gaLabels" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AuthorityParams"))))) (field "gaHome" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "graphAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "GraphAliases")))
(DFunDef false "graphAliases" ((PVar "decls")) (ERecordCreate "GraphAliases" ((fa "gaTable" (EApp (EVar "aliasTable") (EApp (EApp (EVar "flatMap") (EVar "graphAliasRow")) (EVar "decls")))) (fa "gaLabels" (EApp (EVar "tabNameIndex") (EApp (EApp (EVar "flatMap") (EVar "graphAliasLabels")) (EVar "decls")))) (fa "gaHome" (EVar "None")))))
(DTypeSig false "graphAliasLabels" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AuthorityParams")))))
(DFunDef false "graphAliasLabels" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "graphAliasLabels") (EVar "d")))
(DFunDef false "graphAliasLabels" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EListLit (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EVar "flatMap") (EVar "authorityParamLabel")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))))
(DFunDef false "graphAliasLabels" (PWild) (EListLit))
(DTypeSig false "authorityParamLabel" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "AuthorityParams")))
(DFunDef false "authorityParamLabel" ((PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)))) (EListLit (ETuple (EVar "p") (ETuple (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o")) (EVar "pat")))))
(DFunDef false "authorityParamLabel" (PWild) (EListLit))
(DTypeSig false "aliasNormalDecl" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PCon "DAttrib" (PVar "a") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "a")) (EApp (EApp (EVar "aliasNormalDecl") (EVar "aliases")) (EVar "d"))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PAs "d" (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs"))) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit))) (EVar "tys"))) (fa "reqs" (EApp (EApp (EVar "map") (EApp (EVar "aliasNormalRequire") (EVar "aliases"))) (EVar "reqs"))))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PAs "d" (PRec "DInterface" ((rf "methods" (PVar "methods"))) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EVar "aliasNormalMethod") (EVar "aliases"))) (EVar "methods"))))))
(DFunDef false "aliasNormalDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "aliasNormalRequire" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "aliasNormalRequire" ((PVar "aliases") (PAs "r" (PRec "Require" ((rf "requireArgs" (PVar "args"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireArgs" (EApp (EApp (EVar "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit))) (EVar "args"))))))
(DTypeSig false "aliasNormalMethod" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "aliasNormalMethod" ((PVar "aliases") (PCon "IfaceMethod" (PVar "name") (PVar "ty") (PVar "body") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit)) (EVar "ty"))) (EVar "body")) (EVar "loc")))
(DTypeSig false "aliasOccurrencesOf" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "aliasOccurrencesOf") (EVar "aliases")) (EVar "d")))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs"))) false)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "True"))) (EBinOp "++" (EVar "tys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "requireArgs"))) (EVar "reqs")))))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PRec "DInterface" ((rf "methods" (PVar "methods"))) false)) (EApp (EApp (EVar "flatMap") (ELam ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "ty")))) (EVar "methods")))
(DFunDef false "aliasOccurrencesOf" (PWild PWild) (EListLit))
(DTypeSig false "aliasOccurrencesIn" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "AliasOccurrence"))))))
(DFunDef false "aliasOccurrencesIn" ((PVar "aliases") (PVar "whole") (PVar "ty")) (EMatch (ETuple (EApp (EApp (EVar "aliasExpansionStep") (EVar "aliases")) (EVar "ty")) (EVar "ty")) (arm (PTuple (PCon "Some" PWild) (PCon "TyApp" PWild PWild)) () (EListLit (ERecordCreate "AliasOccurrence" ((fa "aoWritten" (EVar "ty")) (fa "aoWhole" (EVar "whole")))))) (arm (PTuple PWild (PCon "TyApp" PWild PWild)) () (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" () false) (PVar "args")) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EVar "args"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EBinOp "::" (EVar "hd") (EVar "args")))))) (arm (PTuple PWild (PCon "TyFun" (PVar "a") (PVar "b"))) () (EBinOp "++" (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "a")) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "b")))) (arm (PTuple PWild (PCon "TyTuple" (PVar "ts"))) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EVar "ts"))) (arm (PTuple PWild (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) () (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "t"))) (arm (PTuple PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) () (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "True"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EVar "cs"))) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "whole")) (EVar "t")))) (arm (PTuple PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) () (EListLit))))
(DTypeSig true "stampGraphDecls" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyCon "DriveInputs") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "stampGraphDecls" ((PVar "inputs") (PVar "coreDecls0") (PVar "modules0")) (EBlock (DoLet false false (PVar "answers") (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers"))) (DoLet false false (PTuple (PVar "coreDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "stampGraphTyOrigins") (EFieldAccess (EVar "answers") "saNamespace")) (EVar "coreDecls0")) (EVar "modules0"))) (DoLet false false (PVar "aliases") (EApp (EVar "graphAliases") (EBinOp "++" (EVar "coreDecls") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modules"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "aliases") "gaTable") "atRows")) (ETuple (EVar "inputs") (EVar "coreDecls") (EVar "modules")) (EBlock (DoLet false false (PVar "occurrences") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasOccurrencesOf") (EVar "aliases"))) (EVar "decls"))))) (EVar "modules"))) (EVar "omEmpty"))) (DoExpr (ETuple (ERecordUpdate (EVar "inputs") ((fa "diAliasOccurrences" (EVar "occurrences")))) (EApp (EApp (EVar "map") (EApp (EVar "aliasNormalDecl") (EVar "aliases"))) (EVar "coreDecls")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EVar "map") (EApp (EVar "aliasNormalDecl") (ERecordUpdate (EVar "aliases") ((fa "gaHome" (EApp (EVar "Some") (EVar "mid"))))))) (EVar "decls"))))) (EVar "modules")))))))))
(DTypeSig true "declEnvModulesFrom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModulesFrom" ((PVar "gctx") (PVar "k") (PVar "mods")) (EApp (EApp (EVar "withSiblingOrd") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EApp (EApp (EApp (EVar "declEnvRowsFrom") (EVar "gctx")) (EVar "k")) (EVar "mods"))))
(DTypeSig true "declEnvModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModule" ((PVar "gctx") (PVar "k") (PVar "mid") (PVar "decls")) (ERecordCreate "DeclEnvModule" ((fa "demOrd" (EVar "k")) (fa "demId" (EVar "mid")) (fa "demDecls" (EVar "decls")) (fa "demPubDecls" (EApp (EVar "publicDataDecls") (EVar "decls"))) (fa "demKindEntries" (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EListLit)) (EVar "decls"))) (fa "demSiblingOrd" (EVar "None")))))
(DTypeSig false "declEnvRowsFrom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvRowsFrom" ((PVar "_gctx") PWild (PList)) (EListLit))
(DFunDef false "declEnvRowsFrom" ((PVar "gctx") (PVar "k") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "declEnvModule") (EVar "gctx")) (EVar "k")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "declEnvRowsFrom") (EVar "gctx")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "withSiblingOrd" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "DeclEnvModule")))))
(DFunDef false "withSiblingOrd" ((PList) (PVar "rows")) (EVar "rows"))
(DFunDef false "withSiblingOrd" ((PVar "siblings") (PVar "rows")) (EBlock (DoLet false false (PVar "ords") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "demId") (EFieldAccess (EVar "m") "demOrd")))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "siblingOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EFieldAccess (EVar "p") "spSubject") (EFieldAccess (EVar "p") "spSibling")))) (EVar "siblings"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "demId")) (EVar "siblingOf")) (arm (PCon "Some" (PVar "sib")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "sib")) (EVar "ords")) (arm (PCon "Some" (PVar "ord")) () (ERecordUpdate (EVar "m") ((fa "demSiblingOrd" (EApp (EVar "Some") (EVar "ord")))))) (arm (PCon "None") () (EVar "m")))) (arm (PCon "None") () (EVar "m"))))) (EVar "rows")))))
(DTypeSig false "declEnvOrdIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "declEnvOrdIndex" ((PVar "acc") (PVar "modules")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "index") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EVar "index")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvReachIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declEnvReachIndex" ((PVar "mods")) (EApp (EApp (EApp (EVar "declEnvReachGo") (EApp (EApp (EVar "declEnvImportIndex") (EVar "mods")) (EVar "omEmpty"))) (EVar "mods")) (EVar "omEmpty")))
(DTypeSig false "declEnvOverlayIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit")))))
(DFunDef false "declEnvOverlayIndex" ((PVar "mods")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EApp (EVar "fold") (EVar "overlayIndexRow")) (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig false "overlayIndexRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))
(DFunDef false "overlayIndexRow" ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "overlayIndexDecl") (EVar "m"))) (EVar "acc")) (EFieldAccess (EVar "m") "demDecls")))
(DTypeSig false "overlayIndexDecl" (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "Decl") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit")))))))
(DFunDef false "overlayIndexDecl" ((PVar "m") (PVar "acc") (PVar "d")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "overlayUnattributed") (EVar "d"))) (DoExpr (EMatch (EApp (EVar "overlayNamesOf") (EVar "bare")) (arm (PList) () (EVar "acc")) (arm (PVar "names") () (EBlock (DoLet false false (PVar "hit") (ERecordCreate "OverlayHit" ((fa "ohRow" (EVar "m")) (fa "ohPublic" (EApp (EVar "publicDataDecl") (EVar "d"))) (fa "ohDecl" (EVar "bare"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "hit") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "a"))))) (EVar "a")))) (EVar "acc")) (EVar "names")))))))))
(DTypeSig false "overlayUnattributed" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "overlayUnattributed" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "overlayUnattributed") (EVar "d")))
(DFunDef false "overlayUnattributed" ((PVar "d")) (EVar "d"))
(DTypeSig false "overlayNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "overlayNamesOf" ((PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataCtors" (PVar "vs"))) false)) (EApp (EVar "dedup") (EBinOp "::" (EVar "tn") (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs")))))
(DFunDef false "overlayNamesOf" ((PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeCtor" (PVar "cn"))) false)) (EIf (EBinOp "==" (EVar "tn") (EVar "cn")) (EListLit (EVar "tn")) (EListLit (EVar "tn") (EVar "cn"))))
(DFunDef false "overlayNamesOf" (PWild) (EListLit))
(DTypeSig false "declEnvImportIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvImportIndex" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvImportIndex" ((PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "demId")) (EVar "acc")) (EApp (EApp (EVar "declEnvImportIndex") (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "declEnvImportIndex") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EVar "flatMap") (EVar "useModuleId")) (EFieldAccess (EVar "m") "demDecls"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declEnvReachGo" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvReachGo" ((PVar "edges") (PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "reach") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EApp (EVar "declEnvImportClosure") (EVar "edges")) (EVar "reach")) (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (ELit LUnit)) (EApp (EApp (EApp (EVar "omInsert") (EVar "preludeModuleId")) (ELit LUnit)) (EVar "omEmpty"))))) (EVar "reach")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvDefinerIndex" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "declEnvDefinerIndex" ((PVar "acc") (PVar "amb") (PList)) (ETuple (EVar "acc") (EVar "amb")))
(DFunDef false "declEnvDefinerIndex" ((PVar "acc") (PVar "amb") (PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "modulePubDefiners") (EVar "acc")) (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demDecls"))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupDefinerPairs") (EVar "omEmpty")) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvDefinerIndex") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "settledDefinerRows") (EFieldAccess (EVar "m") "demId")) (EVar "grouped")) (EVar "rows"))) (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EVar "ambiguousExportRows") (EFieldAccess (EVar "m") "demId")) (EVar "grouped"))) (EVar "amb"))) (EVar "rest")))))
(DTypeSig false "settledDefinerRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "settledDefinerRows" ((PVar "mid") (PVar "grouped") (PVar "rows")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "r")) (EVar "p")))) (EApp (EApp (EVar "settledPairs") (EVar "mid")) (EApp (EApp (EVar "definerPairsOf") (EApp (EVar "fst") (EVar "r"))) (EVar "grouped")))))) (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EVar "rows"))))
(DTypeSig false "settledPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "settledPairs" ((PVar "mid") (PVar "pairs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "mid")))) (EVar "pairs")) (arm (PList) () (EVar "pairs")) (arm (PVar "own") () (EVar "own"))))
(DTypeSig false "ambiguousExportRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ambiguousExportRows" ((PVar "mid") (PVar "grouped")) (EApp (EApp (EApp (EVar "ambigRowsOf") (EVar "mid")) (EVar "grouped")) (EApp (EVar "omKeys") (EVar "grouped"))))
(DTypeSig false "groupDefinerPairs" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "groupDefinerPairs" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "groupDefinerPairs" ((PVar "acc") (PCons (PTuple (PVar "n") (PVar "pair")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EVar "groupDefinerPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "pair"))) (EVar "acc"))) (EVar "rest"))) (arm (PCon "Some" (PVar "seen")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EApp (EVar "fst") (EVar "pair"))) (EBinOp "==" (EApp (EVar "snd") (EVar "p")) (EApp (EVar "snd") (EVar "pair")))))) (EVar "seen")) (EApp (EApp (EVar "groupDefinerPairs") (EVar "acc")) (EVar "rest")) (EApp (EApp (EVar "groupDefinerPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "seen") (EListLit (EVar "pair")))) (EVar "acc"))) (EVar "rest"))))))
(DTypeSig false "ambigRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ambigRowsOf" ((PVar "mid") (PVar "grouped") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "definerPairsOf") (EVar "n")) (EVar "grouped"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "pairs")) (ELit (LInt 2))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "mid")))) (EVar "pairs")))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pairs"))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "definerPairsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "definerPairsOf" ((PVar "n") (PVar "grouped")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "grouped")) (arm (PCon "Some" (PVar "ps")) () (EVar "ps")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "firstRowPerName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "firstRowPerName" (PWild (PList)) (EListLit))
(DFunDef false "firstRowPerName" ((PVar "seen") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EVar "firstRowPerName") (EVar "seen")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "firstRowPerName") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))
(DTypeSig false "modulePubDefiners" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "modulePubDefiners" ((PVar "before") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "moduleDefinersUnder") (EVar "ExportedView")) (EVar "before")) (EVar "mid")) (EVar "decls")))
(DTypeSig false "moduleDefinersUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "moduleDefinersUnder" ((PVar "view") (PVar "before") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "mid") (EVar "n"))))) (EApp (EApp (EVar "topValueNamesUnder") (EVar "view")) (EVar "decls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "methods"))))) (EApp (EApp (EVar "reexportDefiners") (EVar "before")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls"))))))))
(DTypeSig false "reexportDefiners" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "reexportDefiners" ((PVar "before")) (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EVar "namesWritten")) (EApp (EVar "reexportDefinersOf") (EVar "before"))))
(DTypeSig true "importerDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importerDefiners" ((PVar "gctx") (PVar "importer") (PVar "depId")) (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (EVar "depId")) (arm (PCon "ExportedView") () (EApp (EApp (EVar "graphPubDefiners") (EVar "gctx")) (EVar "depId"))) (arm (PCon "FullView") () (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (EMatch (EApp (EVar "head") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "depId")))) (EFieldAccess (EVar "envs") "deModules"))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "moduleDefinersUnder") (EVar "FullView")) (EFieldAccess (EVar "envs") "deDefiners")) (EVar "depId")) (EFieldAccess (EVar "m") "demDecls")))) (arm (PCon "None") () (EApp (EApp (EVar "graphPubDefiners") (EVar "gctx")) (EVar "depId")))))))))
(DTypeSig false "reexportDefinersOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "reexportDefinersOf" ((PVar "before") (PVar "path")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "definersIn") (EVar "before")) (EApp (EVar "useModId") (EVar "path")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupDefinerPairs") (EVar "omEmpty")) (EVar "rows"))) (DoLet false false (PVar "byName") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EApp (EVar "definerPairsOf") (EApp (EVar "fst") (EVar "r"))) (EVar "grouped"))))) (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EVar "rows")))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "g")) (EVar "p")))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "importFormRows") (EVar "path")) (EVar "byName"))))))
(DTypeSig false "pubTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pubTopFnNames" ((PVar "decls")) (EApp (EApp (EVar "topFnNamesUnder") (EVar "ExportedView")) (EVar "decls")))
(DTypeSig false "topFnNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "topFnNamesUnder" ((PVar "view") (PVar "decls")) (EApp (EApp (EApp (EVar "valuesAmong") (EApp (EVar "declTopFnNames") (EVar "decls"))) (EVar "view")) (EVar "decls")))
(DTypeSig false "topValueNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "topValueNamesUnder" ((PVar "view") (PVar "decls")) (EBlock (DoLet false false (PVar "externs") (EApp (EApp (EVar "map") (ELam ((PVar "ed")) (EFieldAccess (EVar "ed") "edName"))) (EApp (EVar "externDecls") (EVar "decls")))) (DoExpr (EApp (EApp (EApp (EVar "valuesAmong") (EBinOp "++" (EApp (EVar "declTopFnNames") (EVar "decls")) (EVar "externs"))) (EVar "view")) (EVar "decls")))))
(DTypeSig false "valuesAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "valuesAmong" ((PVar "names") (PVar "view") (PVar "decls")) (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EVar "namesToSet") (EVar "names")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "wanted")))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls")))))))
(DTypeSig true "tagModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "tagModuleExports" ((PVar "dictionaries") (PVar "standalones") (PVar "schemes")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (ETuple (EVar "name") (ERecordCreate "ExportBinding" ((fa "xbScheme" (EVar "scheme")) (fa "xbStandalone" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "standalones"))) (fa "xbExtern" (EVar "False")) (fa "xbDictionary" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "standalones")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "dictionaries"))))))))) (EVar "schemes")))
(DTypeSig true "publicModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "publicModuleExports" ((PVar "dictionaries") (PVar "prog") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EVar "moduleBindingsUnder") (EVar "dictionaries")) (EVar "ExportedView")) (EApp (EVar "pubTopFnNames") (EVar "prog"))) (EVar "prog")) (EVar "bindings")))
(DTypeSig true "privateModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))))
(DFunDef false "privateModuleExports" ((PVar "dictionaries") (PVar "prog") (PVar "bindings") (PVar "own")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "exported"))))) (EApp (EApp (EApp (EApp (EApp (EVar "moduleBindingsUnder") (EVar "dictionaries")) (EVar "FullView")) (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "prog")) (EVar "bindings"))))))
(DTypeSig true "noExportsSeen" (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))
(DFunDef false "noExportsSeen" () (ETuple (EVar "omEmpty") (EVar "omEmpty")))
(DTypeSig true "siblingDepEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))))
(DFunDef false "siblingDepEnv" ((PVar "prev") (PVar "mid") (PTuple (PVar "depEnv") (PVar "fullEnv"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "subjectOf") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EVar "mid"))) (ELam ((PVar "subject")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EVar "fullEnv"))) (ELam ((PVar "rows")) (EApp (EVar "Some") (ETuple (EVar "subject") (EVar "rows")))))))) (DoExpr (EMatch (EVar "full") (arm (PCon "Some" (PTuple (PVar "subject") (PVar "rows"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "rows")) (EVar "depEnv"))) (arm (PCon "None") () (EVar "depEnv"))))))
(DTypeSig false "moduleBindingsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))))
(DFunDef false "moduleBindingsUnder" ((PVar "dictionaries") (PVar "view") (PVar "fns") (PVar "prog") (PVar "bindings")) (EBlock (DoLet false false (PVar "standalones") (EApp (EApp (EVar "omRestrict") (EVar "fns")) (EFieldAccess (EVar "bindings") "mbStandaloneSchemes"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "edName"))) (EApp (EVar "externDecls") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "binding"))) (ETuple (EVar "name") (EVariantUpdate "ExportBinding" (EVar "binding") ((fa "xbExtern" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "externs")))))))) (EApp (EApp (EApp (EVar "tagModuleExports") (EVar "dictionaries")) (EVar "standalones")) (EApp (EApp (EVar "restrictedPairs") (EApp (EApp (EVar "valueNamesUnder") (EVar "view")) (EVar "prog"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EVar "bindings") "mbSchemes"))) (EVar "omEmpty"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "declEnvPolarityChain" false) (mem "declEnvPolarityEntriesFix" false) (mem "paramOccurrences" false) (mem "payloadAstTypes" false) (mem "seedParamPolarityFixpointScoped" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "tc_mark_sets") ((mem "ScopeAnswers" true) (mem "driveScopeAnswers" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "addCtor" false))))
(DUse false (UseGroup ("types" "tc_decls_kinds") ((mem "kindScopeOf" false) (mem "reportWrittenKinds" false) (mem "recoveredVariants" false) (mem "recoveredScope" false))))
(DUse false (UseGroup ("types" "tc_malformed_heads") ((mem "markMalformedHeads" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "namedArgDomains" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "methodPredicateSlotsFor" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "findsErrors" false) (mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "atomsEscape" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlotArgs" true) (mem "MethodPredicateSlot" true) (mem "MethodPredicateTemplate" true) (mem "MethodSchemeRow" true) (mem "PredicateSlot" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "appliedKinds" false) (mem "padAnns" false) (mem "declGradedScope" false) (mem "declKindEntriesIn" false) (mem "declKindsReadKnown" false) (mem "declKindEntriesPublicIn" false) (mem "declKindsIn" false) (mem "declParamKinds" false) (mem "kindHasArrow" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "buildClassEnvGo" false) (mem "ceRowDoneKey" false) (mem "ceRowSupers" false) (mem "classEnvFinish" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ClassEnv" true) (mem "AliasTable" false) (mem "OverlayHit" true) (mem "AliasDecl" true) (mem "BuiltinClass" true) (mem "BuiltinClasses" true) (mem "DataEnv" true) (mem "DataTypeDecl" true) (mem "DeclEnvAcc" true) (mem "DeclEnvs" true) (mem "DeclEnvSeedAcc" true) (mem "Kind" true) (mem "Polarity" true) (mem "PolarityTable" false) (mem "SigVars" true) (mem "DeclEnvModule" true) (mem "RecordInfo" true) (mem "AliasOccurrence" true) (mem "AuthorityParams" false))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "methodEnvGo" false) (mem "methodSlotKey" false))))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "authArgBindersIn" false) (mem "authorityBinderBound" false) (mem "authorityNamesWritten" false) (mem "binderDomainsIn" false) (mem "writtenBinderBounds" false) (mem "bindingForceFromAst" false) (mem "fromAstTypeE" false) (mem "namedArgTypes" false) (mem "namedAtomBinders" false) (mem "patternSlotNamesIn" false) (mem "payloadTypesE" false) (mem "ScopedTy" true) (mem "readAliasArguments" false) (mem "aliasNode" false) (mem "aliasScopeE" false) (mem "qualifiedKindScope" false) (mem "recFieldMono" false) (mem "checkAliasText" false) (mem "checkAliasKinds" false) (mem "checkBinderDomains" false) (mem "reportBinderDomains" false) (mem "reported" false) (mem "reportUnboundAuthorityNames" false) (mem "reportUnboundAuthorityNamesIn" false) (mem "rowArgNames" false) (mem "sigConstraintsOf" false) (mem "rowArgNamesIn" false) (mem "sigVarsWithAuths" false) (mem "typeHeadsOf" false) (mem "writtenBindingForce" false) (mem "reportMixedVariables" false) (mem "dedupByName" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false) (mem "signatureSpineIn" false) (mem "aliasExpansion" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptyBuiltinClasses" false) (mem "envAt" false) (mem "envAtIfSome" false) (mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "applyParams" false) (mem "authvarIdOf" false) (mem "collectAuthvarIds" false) (mem "collectRowEffvarIds" false) (mem "collectTyIds" false) (mem "effvarIdOf" false) (mem "foldrFun" false) (mem "isUnboundTvar" false) (mem "monoTyvarId" false) (mem "schemeIds" false) (mem "sourcesBeside" false) (mem "boundsOf" false) (mem "tconFrom" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "importFormRows" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "buildImplEnvGo" false) (mem "implAccFinish" false) (mem "implScopesOf" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_drive") ((mem "DriveInputs" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "publicDataDecls" false) (mem "aliasRow" false) (mem "aliasTable" false) (mem "aliasTableWith" false) (mem "tabNameLookup" false) (mem "tabNameIndex" false) (mem "tabNameIndexOnto" false) (mem "builtinIfaceRef" false) (mem "declEnvDeclsOf" false) (mem "declEnvImportClosure" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declTopFnNames" false) (mem "definersIn" false) (mem "graphPubDefiners" false) (mem "dtopFor" false) (mem "effTailNames" false) (mem "importLocFor" false) (mem "moduleReaches" false) (mem "kindPublicDataDecl" false) (mem "namesToSet" false) (mem "publicDataDecl" false) (mem "rangedOver" false) (mem "removeAllS" false) (mem "sameIfaceDecl" false) (mem "tyTabKey" false) (mem "useModuleId" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "ExportBinding" true) (mem "ModuleBindings" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthBinderRanged" false) (mem "freshAuthvar" false) (mem "freshAuthvarRanged" false) (mem "withWrittenDomain" false) (mem "freshEffMap" false) (mem "freshEffvar" false) (mem "freshTvMap" false) (mem "refusedTvMap" false) (mem "freshVar" false) (mem "freshVars" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "invocation_basis") ((mem "setPolarityTable" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authvarId" false) (mem "authvarBound" false) (mem "boundAuthvar" false) (mem "plainBinder" false) (mem "unboundAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomsNorm" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "orElseLoc" false) (mem "methodLevelConstraints" false) (mem "UsePath" true) (mem "Ns" true) (mem "Lit" true) (mem "Expr" true) (mem "Attr" true) (mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "ExternDecl" true) (mem "Field" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Loc" true) (mem "Require" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "Variant" true) (mem "variantName" false) (mem "externDecls" false) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "identOriginFold" false) (mem "locateTyAt" false) (mem "mapRowAtomLocs" false) (mem "mapTyFull" false) (mem "mkIdent" false) (mem "tyConBuiltin" false) (mem "tyWithLoc" false) (mem "tabKeyEq" false) (mem "tabKeyName" false))))
(DUse false (UseGroup ("types" "publish") ((mem "methodContextKey" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omRestrict" false) (mem "restrictedPairs" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "filterMap" false) (mem "head" false))))
(DUse false (UseGroup ("types" "registry") ((mem "spInsert" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "SiblingPair" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "useModId" false) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "namesWritten" false) (mem "directUnder" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "subjectOf" false) (mem "valueNamesUnder" false) (mem "viewFor" false))))
(DUse false (UseGroup ("frontend" "resolve_origins") ((mem "stampGraphTyOrigins" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "declEnvAccOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DeclEnvAcc") (TyCon "DeclEnvAcc")))))
(DFunDef false "declEnvAccOf" ((PVar "_gctx") (PList) (PVar "a")) (EVar "a"))
(DFunDef false "declEnvAccOf" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "a")) (EBlock (DoLet false false (PVar "definers") (EApp (EApp (EApp (EVar "declEnvDefinerIndex") (EFieldAccess (EVar "a") "daDefiners")) (EFieldAccess (EVar "a") "daAmbig")) (EListLit (EVar "m")))) (DoLet false false (PVar "ifaces") (EApp (EApp (EApp (EApp (EApp (EVar "buildClassEnvGo") (EVar "gctx")) (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsKAcc")) (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsNAcc")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daIfaces"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvAccOf") (EVar "gctx")) (EVar "rest")) (ERecordCreate "DeclEnvAcc" ((fa "daOrdIndex" (EApp (EApp (EVar "declEnvOrdIndex") (EFieldAccess (EVar "a") "daOrdIndex")) (EListLit (EVar "m")))) (fa "daDefiners" (EApp (EVar "fst") (EVar "definers"))) (fa "daAmbig" (EApp (EVar "snd") (EVar "definers"))) (fa "daData" (EApp (EApp (EVar "dataEnvFromRowsGo") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daData"))) (fa "daImpls" (EApp (EApp (EApp (EVar "buildImplEnvGo") (EVar "ifaces")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daImpls"))) (fa "daIfaces" (EVar "ifaces")) (fa "daMethods" (EApp (EApp (EApp (EVar "methodEnvGo") (EVar "gctx")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daMethods"))) (fa "daSeeds" (EApp (EApp (EApp (EVar "declEnvSeedChain") (EVar "gctx")) (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daSeeds"))) (fa "daPolarity" (EApp (EApp (EVar "declEnvPolarityChain") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daPolarity"))) (fa "daOwnerModules" (EApp (EApp (EVar "declEnvOwnerModules") (EListLit (EVar "m"))) (EFieldAccess (EVar "a") "daOwnerModules")))))))))
(DTypeSig true "buildDeclEnvs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "DeclEnvAcc") (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyCon "DeclEnvs"))))))
(DFunDef false "buildDeclEnvs" ((PVar "gctx") (PVar "acc") (PVar "coreRow") (PVar "modRows")) (EBlock (DoLet false false (PVar "mods") (EBinOp "::" (EVar "coreRow") (EVar "modRows"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "declEnvAccOf") (EVar "gctx")) (EVar "modRows")) (EVar "acc"))) (DoLet false false (PVar "deData") (EApp (EVar "dataEnvFinish") (EFieldAccess (EVar "a") "daData"))) (DoLet false false (PVar "reach") (EApp (EVar "declEnvReachIndex") (EVar "mods"))) (DoLet false false (PVar "aliasesByName") (EApp (EVar "tabNameIndex") (EFieldAccess (EVar "deData") "deAliases"))) (DoExpr (ERecordCreate "DeclEnvs" ((fa "deModules" (EVar "mods")) (fa "deOrdIndex" (EFieldAccess (EVar "a") "daOrdIndex")) (fa "deDefiners" (EFieldAccess (EVar "a") "daDefiners")) (fa "deAmbigValues" (EFieldAccess (EVar "a") "daAmbig")) (fa "deAllDecls" (EApp (EVar "declEnvDeclsOf") (EVar "mods"))) (fa "deData" (EVar "deData")) (fa "deImpls" (EApp (EApp (EVar "markMalformedHeads") (EVar "aliasesByName")) (EApp (EVar "implAccFinish") (EFieldAccess (EVar "a") "daImpls")))) (fa "deIfaces" (EApp (EVar "decideIfaceCycles") (EApp (EVar "classEnvFinish") (EFieldAccess (EVar "a") "daIfaces")))) (fa "deMethods" (EFieldAccess (EVar "a") "daMethods")) (fa "deKindsBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsKinds")) (fa "deNameIndexBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsNames")) (fa "dePolaritiesBefore" (EApp (EVar "snd") (EFieldAccess (EVar "a") "daPolarity"))) (fa "deAtomsBefore" (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "declEnvRowAtomsChain") (EVar "gctx")) (EApp (EVar "snd") (EFieldAccess (EVar "a") "daPolarity"))) (EVar "mods")) (ETuple (EVar "omEmpty") (EVar "omEmpty"))))) (fa "deOwnersBefore" (EFieldAccess (EFieldAccess (EVar "a") "daSeeds") "dsOwners")) (fa "deOwnerModules" (EFieldAccess (EVar "a") "daOwnerModules")) (fa "deReach" (EVar "reach")) (fa "deScopes" (EApp (EApp (EVar "implScopesOf") (EFieldAccess (EVar "a") "daOrdIndex")) (EVar "reach"))) (fa "deAliasesBefore" (EApp (EApp (EVar "aliasSeedChain") (EVar "mods")) (EApp (EVar "reverseL") (EFieldAccess (EVar "deData") "deAliases")))) (fa "deAliasesByName" (EVar "aliasesByName")) (fa "deAliasesAcyclic" (EApp (EVar "isEmptyL") (EApp (EVar "cyclicAliases") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "ad"))) (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs"))))) (EFieldAccess (EVar "deData") "deAliases"))))) (fa "deOverlayIdx" (EApp (EVar "declEnvOverlayIndex") (EVar "mods"))))))))
(DTypeSig false "aliasSeedChain" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "OrdMap") (TyCon "AliasTable")))))
(DFunDef false "aliasSeedChain" ((PVar "mods0") (PVar "aliases0")) (ELetGroup ((lgb "go" (clause ((PList) PWild PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "m") (PVar "rest")) (PVar "aliases") (PVar "table") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "table2") (PVar "later")) (EApp (EApp (EApp (EVar "declared") (EFieldAccess (EVar "m") "demOrd")) (EVar "aliases")) (EVar "table"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "later")) (EVar "table2")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "table")) (EVar "acc"))))))) (lgb "declared" (clause ((PVar "ord") (PCons (PTuple (PVar "key") (PVar "ad")) (PVar "rest")) (PVar "table")) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "ord")) (EApp (EApp (EApp (EVar "declared") (EVar "ord")) (EVar "rest")) (EApp (EApp (EVar "aliasTableWith") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EApp (EVar "spanlessTy") (EFieldAccess (EVar "ad") "adRhs"))))) (EVar "table"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause (PWild (PVar "rest") (PVar "table")) (ETuple (EVar "table") (EVar "rest"))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "mods0")) (EVar "aliases0")) (EApp (EVar "aliasTable") (EListLit))) (EVar "omEmpty"))))
(DTypeSig false "decideIfaceCycles" (TyFun (TyCon "ClassEnv") (TyCon "ClassEnv")))
(DFunDef false "decideIfaceCycles" ((PVar "env")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "ceRowDoneKey") (EVar "r")) (EVar "r")))) (EFieldAccess (EVar "env") "ceRows"))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "keyed"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EVar "omEmpty"))) (DoLet false true (PVar "superKeys") (ELam ((PVar "r")) (EApp (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "known")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "regKeyRender") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "s") "superOrigin")) (EFieldAccess (EVar "s") "superHead")))))) (EApp (EVar "ceRowSupers") (EVar "r")))))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "r"))) (ETuple (EVar "k") (EApp (EVar "superKeys") (EVar "r"))))) (EVar "keyed")))) (EVar "omEmpty"))) (DoExpr (EVariantUpdate "ClassEnv" (EVar "env") ((fa "ceAcyclic" (EApp (EVar "isEmptyL") (EApp (EApp (EVar "cyclicNodes") (EVar "graph")) (EVar "keys")))))))))
(DTypeSig false "declEnvRowKindEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declEnvRowKindEntries" ((PVar "gctx") (PVar "cur") (PVar "m") (PVar "known")) (EIf (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EApp (EApp (EApp (EVar "declKindEntriesIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EIf (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EApp (EApp (EVar "declKindsReadKnown") (EVar "gctx")) (EFieldAccess (EVar "m") "demDecls"))) (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EVar "known")) (EFieldAccess (EVar "m") "demDecls")) (EFieldAccess (EVar "m") "demKindEntries")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "declEnvSeedChain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DeclEnvSeedAcc") (TyCon "DeclEnvSeedAcc")))))
(DFunDef false "declEnvSeedChain" ((PVar "_gctx") (PList) (PVar "s")) (EVar "s"))
(DFunDef false "declEnvSeedChain" ((PVar "gctx") (PCons (PVar "m") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "kents") (EApp (EApp (EApp (EApp (EVar "declEnvRowKindEntries") (EVar "gctx")) (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m")) (EFieldAccess (EVar "s") "dsKAcc"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvSeedChain") (EVar "gctx")) (EVar "rest")) (ERecordCreate "DeclEnvSeedAcc" ((fa "dsKAcc" (EBinOp "++" (EVar "kents") (EFieldAccess (EVar "s") "dsKAcc"))) (fa "dsOAcc" (EApp (EApp (EVar "declEnvDeclFieldOwners") (EApp (EApp (EVar "declEnvRowVisible") (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m"))) (EFieldAccess (EVar "s") "dsOAcc"))) (fa "dsNAcc" (EApp (EApp (EVar "tabNameIndexOnto") (EVar "kents")) (EFieldAccess (EVar "s") "dsNAcc"))) (fa "dsKinds" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsKAcc")) (EFieldAccess (EVar "s") "dsKinds"))) (fa "dsOwners" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsOAcc")) (EFieldAccess (EVar "s") "dsOwners"))) (fa "dsNames" (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "s") "dsNAcc")) (EFieldAccess (EVar "s") "dsNames")))))))))
(DTypeSig false "declEnvRowAtomsChain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))))))
(DFunDef false "declEnvRowAtomsChain" ((PVar "gctx") (PVar "polarities") (PVar "mods0") (PVar "s0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "s")) (EVar "s")) (clause ((PCons (PVar "m") (PVar "rest")) (PTuple (PVar "aacc") (PVar "am"))) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EApp (EApp (EVar "declEnvRowAtomsEntries") (EVar "gctx")) (EVar "polarities")) (EBinOp "+" (EFieldAccess (EVar "m") "demOrd") (ELit (LInt 1)))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (ETuple (EApp (EApp (EVar "tabNameIndexOnto") (EVar "entries")) (EVar "aacc")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EVar "aacc")) (EVar "am"))))))))) (EApp (EApp (EVar "go") (EVar "mods0")) (EVar "s0"))))
(DTypeSig false "declEnvRowAtomsEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "declEnvRowAtomsEntries" ((PVar "gctx") (PVar "polarities") (PVar "cur") (PVar "m")) (ELetGroup ((lgb "entriesOf" (clause ((PVar "ds")) (EIf (EApp (EApp (EVar "anyList") (EVar "hasEffectParam")) (EVar "ds")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "demId")) (EVar "polarities"))))) (DoExpr (EApp (EApp (EApp (EVar "declEnvRowAtomEntries") (EVar "gctx")) (EBinOp "++" (EApp (EApp (EVar "declEnvPolarityEntriesFix") (EVar "before")) (EFieldAccess (EVar "m") "demDecls")) (EVar "before"))) (EVar "ds")))) (EListLit))))) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EVar "entriesOf") (EFieldAccess (EVar "m") "demDecls")) (EIf (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EApp (EVar "entriesOf") (EApp (EApp (EVar "filterList") (EVar "kindPublicDataDecl")) (EFieldAccess (EVar "m") "demDecls"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hasEffectParam" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "hasEffectParam" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "hasEffectParam") (EVar "d")))
(DFunDef false "hasEffectParam" ((POr (PRec "DData" ((rf "dataParamKinds" (PVar "ks"))) true) (PRec "DNewtype" ((rf "newtypeParamKinds" (PVar "ks"))) true))) (EApp (EApp (EVar "anyList") (EVar "isEffectKind")) (EVar "ks")))
(DFunDef false "hasEffectParam" (PWild) (EVar "False"))
(DTypeSig false "isEffectKind" (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Bool")))
(DFunDef false "isEffectKind" ((PCon "Some" (PCon "KindEffect"))) (EVar "True"))
(DFunDef false "isEffectKind" (PWild) (EVar "False"))
(DTypeSig false "declEnvRowAtomEntries" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "declEnvRowAtomEntries" ((PVar "gctx") (PVar "tab") (PVar "ds0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EVar "gctx")) (EVar "tab")) (EVar "ps")) (EVar "ks")) (EVar "vs"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "vs") (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EVar "gctx")) (EVar "tab")) (EVar "ps")) (EVar "ks")) (EVar "vs"))) (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "ds0"))))
(DTypeSig false "declEnvDeclFieldOwners" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvDeclFieldOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvDeclFieldOwners" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "declEnvDeclFieldOwners" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EVar "rest")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "vs")) (EVar "acc"))))
(DFunDef false "declEnvDeclFieldOwners" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvDeclFieldOwners") (EVar "rest")) (EVar "acc")))
(DTypeSig false "declEnvVariantFieldOwners" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvVariantFieldOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvVariantFieldOwners" ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" (PVar "fields") PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "cn")) (EApp (EApp (EMethodRef "map") (EVar "fieldNameOf")) (EVar "fields"))) (EVar "acc"))))
(DFunDef false "declEnvVariantFieldOwners" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "declEnvVariantFieldOwners") (EVar "rest")) (EVar "acc")))
(DTypeSig false "fieldNameOf" (TyFun (TyCon "Field") (TyCon "String")))
(DFunDef false "fieldNameOf" ((PCon "Field" (PVar "fn") PWild)) (EVar "fn"))
(DTypeSig false "declEnvOwnerModules" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvOwnerModules" ((PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "owners") (PVar "m")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demDecls")) (EVar "owners")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvDeclOwnerModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "declEnvDeclOwnerModules" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "acc")))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EVar "rest")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "vs")) (EVar "acc"))))
(DFunDef false "declEnvDeclOwnerModules" ((PVar "mid") (PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvDeclOwnerModules") (EVar "mid")) (EVar "rest")) (EVar "acc")))
(DTypeSig false "declEnvVariantOwnerModules" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "declEnvVariantOwnerModules" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvVariantOwnerModules" ((PVar "mid") (PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" PWild PWild)) (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EBinOp "::" (EVar "mid") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EVar "acc"))))) (EVar "acc"))))
(DFunDef false "declEnvVariantOwnerModules" ((PVar "mid") (PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "declEnvVariantOwnerModules") (EVar "mid")) (EVar "rest")) (EVar "acc")))
(DTypeSig true "declEnvSeedDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "DeclEnvs") (TyCon "Unit")))))
(DFunDef false "declEnvSeedDataUniverse" ((PVar "mctx") (PVar "mid") (PVar "envs")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deKindsBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deNameIndexBefore"))))) (DoExpr (EApp (EApp (EVar "setPolarityTable") (EVar "mctx")) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "omEmpty"))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "dePolaritiesBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deAtomsBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deOwnersBefore"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerModulesRef")) (EFieldAccess (EVar "envs") "deOwnerModules"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnerReachRef")) (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "envs") "deReach")))))))
(DTypeSig false "dataEnvFinish" (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))
(DFunDef false "dataEnvFinish" ((PVar "env")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deRecordIdents" (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EFieldAccess (EVar "env") "deRecordIdents"))) (fa "deFieldOwnerIdents" (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))))
(DTypeSig false "dataEnvFromRowsGo" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))
(DFunDef false "dataEnvFromRowsGo" ((PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "env") (PVar "m")) (EApp (EApp (EApp (EVar "dataEnvFromDeclsGo") (EFieldAccess (EVar "m") "demOrd")) (EFieldAccess (EVar "m") "demDecls")) (EVar "env")))) (EVar "acc")) (EVar "modules")))
(DTypeSig true "dataEnvFromDeclsGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))
(DFunDef false "dataEnvFromDeclsGo" ((PVar "ord") (PVar "decls") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "env") (PVar "d")) (EApp (EApp (EApp (EVar "dataEnvAddDecl") (EVar "ord")) (EVar "d")) (EVar "env")))) (EVar "acc")) (EVar "decls")))
(DTypeSig false "dataEnvAddDecl" (TyFun (TyCon "Int") (TyFun (TyCon "Decl") (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))
(DFunDef false "dataEnvAddDecl" ((PVar "ord") (PVar "d0") (PVar "acc")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" None) (rf "dataParams" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "addDataTypeDecl") (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataParams")) (EVar "dataCtors")) (EVar "acc"))) (clause ((PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeParams" None) (rf "newtypeCtor" None) (rf "newtypeFieldTy" None) (rf "newtypeOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "addDataTypeDecl") (EVar "newtypeName")) (EVar "newtypeOrigin")) (EVar "newtypeParams")) (EListLit (EApp (EApp (EVar "Variant") (EVar "newtypeCtor")) (EApp (EVar "ConPos") (EListLit (EVar "newtypeFieldTy")))))) (EVar "acc"))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" None) (rf "tyAliasParams" None) (rf "tyAliasRhs" None) (rf "tyAliasOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addAliasDecl") (EVar "tyAliasName")) (EVar "tyAliasOrigin")) (EVar "tyAliasParams")) (EVar "tyAliasRhs")) (EVar "ord")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "d0"))))
(DTypeSig false "addDataTypeDecl" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addDataTypeDecl" ((PVar "name") (PVar "o") (PVar "params") (PVar "variants") (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name"))) (DoLet false false (PVar "dt") (ERecordCreate "DataTypeDecl" ((fa "dtKey" (EVar "key")) (fa "dtName" (EVar "name")) (fa "dtOrigin" (EVar "o")) (fa "dtParams" (EVar "params")) (fa "dtVariants" (EVar "variants"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addVariantIdentsRaw") (EVar "name")) (EVar "o")) (EVar "variants")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deTypes" (EBinOp "::" (ETuple (EVar "key") (EVar "dt")) (EFieldAccess (EVar "env") "deTypes")))))))))
(DTypeSig false "addVariantIdentsRaw" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))
(DFunDef false "addVariantIdentsRaw" ((PVar "tyName") (PVar "o") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "addCtorIdentRaw") (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "payload")) (EVar "env")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "addCtorIdentRaw" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addCtorIdentRaw" ((PVar "tyName") (PVar "o") (PVar "cn") (PVar "payload") (PVar "env")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "next") (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EFieldAccess (EVar "env") "deCtorIdents"))) (EListLit (ETuple (EVar "ident") (EVar "tyName") (EApp (EApp (EVar "Variant") (EVar "cn")) (EVar "payload")))))) (DoLet false false (PVar "env2") (EVariantUpdate "DataEnv" (EVar "env") ((fa "deCtorIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EVar "next")) (EFieldAccess (EVar "env") "deCtorIdents")))))) (DoExpr (EMatch (EVar "payload") (arm (PCon "ConNamed" (PVar "fields") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "addRecordIdentRaw") (EVar "tyName")) (EVar "cn")) (EVar "ident")) (EVar "fields")) (EVar "env2"))) (arm (PCon "ConPos" PWild) () (EVar "env2"))))))))
(DTypeSig false "addRecordIdentRaw" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv")))))))
(DFunDef false "addRecordIdentRaw" ((PVar "tyName") (PVar "cn") (PVar "ident") (PVar "fields") (PVar "env")) (EBlock (DoLet false false (PVar "next") (EBinOp "::" (ETuple (EVar "ident") (EVar "tyName") (EVar "fields")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "cn")) (EFieldAccess (EVar "env") "deRecordIdents"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addFieldOwnerIdents") (EVar "ident")) (EVar "cn")) (EVar "fields")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deRecordIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "cn")) (EVar "next")) (EFieldAccess (EVar "env") "deRecordIdents")))))))))
(DTypeSig false "addFieldOwnerIdents" (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))
(DFunDef false "addFieldOwnerIdents" ((PVar "ident") (PVar "cn") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PCon "Field" (PVar "fn") PWild) (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "next") (EBinOp "::" (ETuple (EVar "ident") (EVar "cn")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVariantUpdate "DataEnv" (EVar "env") ((fa "deFieldOwnerIdents" (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EVar "next")) (EFieldAccess (EVar "env") "deFieldOwnerIdents"))))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "addAliasDecl" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Int") (TyFun (TyCon "DataEnv") (TyCon "DataEnv"))))))))
(DFunDef false "addAliasDecl" ((PVar "name") (PVar "o") (PVar "params") (PVar "rhs") (PVar "ord") (PVar "env")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name"))) (DoLet false false (PVar "ad") (ERecordCreate "AliasDecl" ((fa "adKey" (EVar "key")) (fa "adName" (EVar "name")) (fa "adParams" (EVar "params")) (fa "adRhs" (EVar "rhs")) (fa "adOrd" (EVar "ord"))))) (DoExpr (EVariantUpdate "DataEnv" (EVar "env") ((fa "deAliases" (EBinOp "::" (ETuple (EVar "key") (EVar "ad")) (EFieldAccess (EVar "env") "deAliases"))))))))
(DTypeSig true "paramRowAtomsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "paramRowAtomsOf" ((PVar "mctx") (PVar "key")) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef") "value")) (EVar "key")))
(DTypeSig false "constraintVarNamesTy" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintVarNamesTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "constraintArgVarNames")) (EVar "cs")) (EApp (EVar "constraintVarNamesTy") (EVar "t"))))
(DFunDef false "constraintVarNamesTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintVarNamesTy") (EVar "t")))
(DFunDef false "constraintVarNamesTy" (PWild) (EListLit))
(DTypeSig false "constraintArgVarNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintArgVarNames" ((PRec "Constraint" ((rf "constraintArgs" (PVar "tys"))) false)) (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys")))
(DTypeSig false "tyVarNamesWithConstraints" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyVarNamesWithConstraints" ((PVar "ty")) (EApp (EVar "dedup") (EBinOp "++" (EApp (EVar "tyVarNames") (EVar "ty")) (EApp (EVar "constraintVarNamesTy") (EVar "ty")))))
(DTypeSig true "tyConNamesInTy" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyConNamesInTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EListLit (EVar "n")))
(DFunDef false "tyConNamesInTy" ((PCon "TyVar" PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyConNamesInTy") (EVar "a")) (EApp (EVar "tyConNamesInTy") (EVar "b"))))
(DFunDef false "tyConNamesInTy" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "tyConNamesInTy") (EVar "a")) (EApp (EVar "tyConNamesInTy") (EVar "b"))))
(DFunDef false "tyConNamesInTy" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "tyConNamesInTy")) (EVar "ts")))
(DFunDef false "tyConNamesInTy" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyRow" PWild PWild PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "tyConNamesInTy" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "tyConNamesInTy") (EVar "t")))
(DFunDef false "tyConNamesInTy" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "tyConNamesInConstraint")) (EVar "cs")) (EApp (EVar "tyConNamesInTy") (EVar "t"))))
(DTypeSig false "tyConNamesInConstraint" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tyConNamesInConstraint" ((PRec "Constraint" ((rf "constraintHead" (PVar "iname")) (rf "constraintArgs" (PVar "tys"))) false)) (EBinOp "::" (EVar "iname") (EApp (EApp (EDictApp "flatMap") (EVar "tyConNamesInTy")) (EVar "tys"))))
(DTypeSig false "buildAliasGraphEntry" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "buildAliasGraphEntry" ((PVar "aliasSet") (PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (ETuple (EApp (EVar "aliasNode") (EVar "key")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "typeHeadsOf") (EVar "rhs")) (EApp (EMethodRef "map") (EVar "aliasNode"))) (EVar "dedup")) (EApp (EVar "filterList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "aliasSet")))))))
(DTypeSig false "cyclicNodes" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cyclicNodes" ((PVar "graph") (PVar "nodes")) (EBlock (DoLet false true (PVar "onCycle") (ELam ((PVar "group")) (EMatch (EVar "group") (arm (PList (PVar "n")) () (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "graph")))) (EListLit (EVar "n")) (EListLit))) (arm PWild () (EVar "group"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "onCycle")) (EApp (EApp (EVar "tarjanSCCs") (EVar "nodes")) (EVar "graph"))))))
(DTypeSig false "emitCyclicAliasErrors" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyCon "Unit")))))
(DFunDef false "emitCyclicAliasErrors" ((PVar "mctx") (PVar "prog") (PVar "cyclic")) (ELetGroup ((lgb "report" (clause ((PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (EBlock (DoLet false false (PVar "loc") (EIf (EApp (EApp (EVar "aliasDeclaredBy") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "key")) (EApp (EVar "firstTyLoc") (EVar "rhs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tabKeyModule") (EVar "key"))) (ELam ((PVar "owner")) (EApp (EApp (EApp (EVar "importLocFor") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deReach")) (EVar "prog")) (EVar "owner")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TRecursiveAlias")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (ELit (LString "type alias `")) (EApp (EVar "$core.display") (EApp (EVar "tabKeyName") (EVar "key")))) (ELit (LString "` is recursive; a type alias cannot refer to itself, so declare a `data` type instead"))))))))) (EApp (EApp (EDictApp "each") (EVar "report")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "reportsAlias") (EVar "mctx")) (EVar "key")))) (EVar "cyclic")))))
(DTypeSig false "reportsAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "reportsAlias" ((PVar "mctx") (PVar "key")) (EBlock (DoLet false false (PVar "cur") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoExpr (EBinOp "||" (EApp (EApp (EVar "aliasDeclaredBy") (EVar "cur")) (EVar "key")) (EApp (EApp (EVar "anyList") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EFieldAccess (EVar "m") "demId")) (EApp (EVar "tabKeyModule") (EVar "key"))) (EApp (EApp (EApp (EVar "moduleReaches") (EFieldAccess (EVar "envs") "deReach")) (EVar "cur")) (EFieldAccess (EVar "m") "demId"))) (EApp (EApp (EVar "anyList") (EApp (EVar "declaresAlias") (EApp (EVar "tabKeyName") (EVar "key")))) (EFieldAccess (EVar "m") "demPubDecls"))))) (EFieldAccess (EVar "envs") "deModules"))))))
(DTypeSig false "declaresAlias" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declaresAlias" ((PVar "name") (PVar "d")) (EMatch (EApp (EVar "overlayUnattributed") (EVar "d")) (arm (PRec "DTypeAlias" ((rf "tyAliasName" None)) true) () (EBinOp "==" (EVar "tyAliasName") (EVar "name"))) (arm PWild () (EVar "False"))))
(DTypeSig false "aliasDeclaredBy" (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyCon "Bool"))))
(DFunDef false "aliasDeclaredBy" ((PVar "reader") (PVar "key")) (EMatch (EApp (EVar "tabKeyModule") (EVar "key")) (arm (PCon "Some" (PVar "owner")) () (EBinOp "==" (EVar "owner") (EVar "reader"))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "tabKeyModule" (TyFun (TyCon "TabKey") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "tabKeyModule" ((PCon "TkIdent" (PCon "Ident" PWild (PVar "origin") PWild))) (EApp (EApp (EApp (EVar "identOriginFold") (EVar "None")) (ELam ((PVar "mid")) (EApp (EVar "Some") (EVar "mid")))) (EVar "origin")))
(DFunDef false "tabKeyModule" ((PCon "TkBare" PWild PWild)) (EVar "None"))
(DTypeSig true "rejectCyclicAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "rejectCyclicAliases" ((PVar "mctx") (PVar "prog")) (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesAcyclic") (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "whole") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows")) (DoExpr (EMatch (EApp (EVar "cyclicAliases") (EVar "whole")) (arm (PList) () (ELit LUnit)) (arm (PVar "cyclic") () (EBlock (DoLet false false (PVar "cyclicSet") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e"))))) (EVar "cyclic"))) (EVar "omEmpty"))) (DoLet false true (PVar "isCyclic") (ELam ((PVar "entry")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "entry")))) (EVar "cyclicSet")))) (DoExpr (EApp (EApp (EApp (EVar "emitCyclicAliasErrors") (EVar "mctx")) (EVar "prog")) (EApp (EVar "reverseL") (EVar "cyclic")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef")) (EApp (EVar "aliasTable") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EVar "isCyclic") (EVar "e"))))) (EVar "whole")))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "cyclicAliases" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "cyclicAliases" ((PVar "whole")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "aliasesNamingAliases") (EVar "whole"))) (DoLet false false (PVar "aliasKeys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e"))))) (EVar "table"))) (DoLet false false (PVar "aliasSet") (EApp (EApp (EVar "omFromNames") (EVar "aliasKeys")) (EVar "omEmpty"))) (DoLet false false (PVar "graph") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (EApp (EVar "buildAliasGraphEntry") (EVar "aliasSet"))) (EVar "table")))) (EVar "omEmpty"))) (DoExpr (EMatch (EApp (EApp (EVar "cyclicNodes") (EVar "graph")) (EVar "aliasKeys")) (arm (PList) () (EListLit)) (arm (PVar "cyclic") () (EBlock (DoLet false false (PVar "cyclicSet") (EApp (EApp (EVar "omFromNames") (EVar "cyclic")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EApp (EVar "fst") (EVar "e")))) (EVar "cyclicSet")))) (EVar "table")))))))))
(DTypeSig false "aliasesNamingAliases" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "aliasesNamingAliases" ((PVar "table")) (EBlock (DoLet false true (PVar "nameOf") (ELam ((PVar "entry")) (EApp (EVar "tabKeyName") (EApp (EVar "fst") (EVar "entry"))))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EVar "table"))) (EVar "omEmpty"))) (DoLet false false (PVar "naming") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple PWild (PVar "rhs")))) (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "tabKeyName") (EVar "k"))) (EVar "names")))) (EApp (EVar "typeHeadsOf") (EVar "rhs"))))) (EVar "table"))) (DoLet false false (PVar "linked") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EVar "naming"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "entry"))) (EVar "linked")))) (EVar "table")))))
(DData Public "ConvertedTy" () ((variant "ConvertedTy" (ConNamed (field "ctMono" (TyCon "Mono")) (field "ctVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ctSigVars" (TyCon "SigVars"))))) ())
(DData Public "SigScheme" () ((variant "SigScheme" (ConNamed (field "ssScheme" (TyCon "Scheme")) (field "ssVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "ssSigVars" (TyCon "SigVars"))))) ())
(DTypeSig true "astTypeFreshTbl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "ConvertedTy"))))
(DFunDef false "astTypeFreshTbl" ((PVar "mctx") (PVar "ty")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EVar "None")) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EListLit)) (EVar "None")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "checkBinderDomains") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "freshTblWith") (EVar "recoveredScope")) (EVar "mctx")) (EVar "ty")))))
(DTypeSig false "freshTblWith" (TyFun (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "ConvertedTy")))))
(DFunDef false "freshTblWith" ((PVar "written") (PVar "outer") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PTuple (PVar "converted") (PVar "scope")) (EApp (EApp (EApp (EVar "written") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "mono") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "scope")) (EVar "converted"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "wantBinderBound") (EVar "mctx"))) (EFieldAccess (EVar "etbl") "svAuths"))) (DoExpr (ERecordCreate "ConvertedTy" ((fa "ctMono" (EVar "mono")) (fa "ctVars" (EVar "tvs")) (fa "ctSigVars" (EVar "etbl")))))))))
(DTypeSig false "wantBinderBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyCon "Unit"))))
(DFunDef false "wantBinderBound" ((PVar "mctx") (PTuple PWild (PVar "cell"))) (EMatch (EApp (EVar "authvarBound") (EVar "cell")) (arm (PCon "Some" (PVar "bound")) () (EBlock (DoExpr (EApp (EVar "unboundAuthvar") (EVar "cell"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EApp (EVar "AVar") (EVar "cell"))) (EVar "bound"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "headAnnotTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Mono"))))
(DFunDef false "headAnnotTy" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) PWild) () (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EApp (EVar "listLen") (EVar "kinds"))))) (arm (PCon "None") () (EApp (EApp (EVar "writtenMono") (EVar "mctx")) (EVar "ty"))))) (arm PWild () (EApp (EApp (EVar "writtenMono") (EVar "mctx")) (EVar "ty")))))
(DTypeSig false "writtenMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Mono"))))
(DFunDef false "writtenMono" ((PVar "mctx") (PVar "ty")) (EFieldAccess (EApp (EApp (EApp (EVar "freshTblWith") (EVar "asWritten")) (EVar "mctx")) (EVar "ty")) "ctMono"))
(DTypeSig false "asWritten" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "asWritten" (PWild (PVar "tvs") (PVar "ty")) (ETuple (EVar "ty") (EVar "tvs")))
(DTypeSig false "atSignature" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyFun (TyCon "ModuleCtx") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atSignature" ((PVar "mctx") (PVar "ty") (PVar "body")) (EApp (EVar "body") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "mctx"))))
(DTypeSig true "sigToScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Scheme"))))
(DFunDef false "sigToScheme" ((PVar "mctx") (PVar "ty")) (EFieldAccess (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty")) "ssScheme"))
(DTypeSig true "sigToSchemeTvs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "SigScheme"))))
(DFunDef false "sigToSchemeTvs" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EListLit)) (EVar "ty")))
(DTypeSig true "sigToSchemeTvsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyCon "SigScheme")))))
(DFunDef false "sigToSchemeTvsIn" ((PVar "outer") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EVar "scope")) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PTuple (PVar "written") (PVar "quantified")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "force") (EApp (EApp (EApp (EApp (EVar "bindingForceFromAst") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "quantified")) (EVar "written"))) (DoLet false false (PVar "binders") (EApp (EVar "IdMap.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "authvarIdOf") (EVar "b")) (EApp (EVar "snd") (EVar "b"))))) (EFieldAccess (EVar "etbl") "svAuths")))) (DoLet false false (PVar "scheme") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "snd") (EVar "monoTyvarId"))) (EVar "quantified"))) (EApp (EApp (EMethodRef "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "etbl") "svRows"))) (EApp (EApp (EMethodRef "map") (EVar "authvarIdOf")) (EFieldAccess (EVar "etbl") "svAuths"))) (EBinOp "++" (EApp (EApp (EApp (EVar "sourcesBeside") (EVar "force")) (EVar "body")) (EVar "binders")) (EApp (EVar "boundsOf") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "etbl") "svAuths"))))) (EVar "force")) (EVar "body"))) (DoExpr (ERecordCreate "SigScheme" ((fa "ssScheme" (EVar "scheme")) (fa "ssVars" (EVar "tvs")) (fa "ssSigVars" (EVar "etbl")))))))))
(DData Public "ImplHeadVars" () ((variant "ImplHeadVars" (ConNamed (field "tvMap" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))) (field "vars" (TyCon "SigVars")) (field "types" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DTypeSig true "implHeadScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "ImplHeadVars"))))
(DFunDef false "implHeadScope" ((PVar "mctx") (PVar "tys")) (EBlock (DoLet false false (PTuple (PVar "tvMap") (PVar "vars")) (EApp (EApp (EVar "ownScopeOf") (EVar "mctx")) (EVar "tys"))) (DoExpr (ERecordCreate "ImplHeadVars" ((fa "tvMap" (EVar "tvMap")) (fa "vars" (EVar "vars")) (fa "types" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "vars")) (EVar "tvMap"))) (EVar "tys"))))))))
(DTypeSig false "ownScopeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars")))))
(DFunDef false "ownScopeOf" ((PVar "mctx") (PVar "tys")) (EBlock (DoLet false false (PVar "auths") (EApp (EApp (EVar "dedupByName") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit))) (EVar "tys"))) (EListLit))) (DoLet false false (PVar "pats") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit))) (EVar "tys"))) (DoLet false false (PVar "rows") (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ty")) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "ty")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "ty"))))) (EVar "tys")))) (DoLet false false (PVar "tvMap") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "auths")) (EVar "rows"))) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "tys")))))) (DoLet false false (PVar "etbl") (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rows"))) (fa "svAuths" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "pats"))) (EVar "b")))) (EVar "auths"))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None"))))) (DoExpr (ETuple (EVar "tvMap") (EVar "etbl")))))
(DTypeSig true "checkAliasOccurrences" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "checkAliasOccurrences" ((PVar "mctx")) (EBlock (DoLet false false (PVar "module") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "given")) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EFieldAccess (EVar "given") "aoWritten"))) (EVar "mctx"))) (DoLet false false (PTuple (PVar "tvMap") (PVar "vars")) (EApp (EApp (EVar "ownScopeOf") (EVar "here")) (EListLit (EFieldAccess (EVar "given") "aoWritten")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "readAliasArguments") (EVar "here")) (EVar "vars")) (EVar "tvMap")) (EVar "given")))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "module")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphAliasOccurrences")))))))
(DTypeSig false "signatureTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "signatureTypes" ((PVar "ty")) (EBinOp "::" (EVar "ty") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "sigConstraintsOf") (EVar "ty")))))
(DTypeSig true "signatureNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))))
(DFunDef false "signatureNames" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "signatureTypes") (EVar "ty"))) (DoLet false false (PVar "rowArgs") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "written"))) (DoLet false false (PVar "auths") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EVar "scope"))) (EVar "written"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "sigTyVarNames") (EVar "ty")) (EVar "rowArgs")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "auths"))) (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "effTailNames")) (EVar "written")) (EVar "rowArgs"))) (EVar "auths")))))
(DTypeSig true "sigVarsForWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "SigVars")))))))
(DFunDef false "sigVarsForWith" () (EApp (EVar "sigVarsBeside") (EListLit)))
(DTypeSig false "sigVarsBeside" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "SigVars"))))))))
(DFunDef false "sigVarsBeside" ((PVar "judged") (PVar "mctx") (PVar "kinds") (PVar "ty") (PVar "rowNames") (PVar "auths")) (EBlock (DoLet false false (PVar "spine") (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "spine"))) (DoLet false false (PVar "authNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "auths"))) (DoLet false false (PTuple (PVar "uses") (PVar "bounds")) (EApp (EApp (EApp (EVar "binderUsesOf") (EVar "mctx")) (EVar "spine")) (EVar "auths"))) (DoLet false false (PTuple (PVar "usesToJudge") PWild) (EIf (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef") "value")) (ELit (LInt 0))) (ETuple (EVar "uses") (EVar "bounds")) (EApp (EApp (EApp (EVar "binderUsesOf") (EVar "mctx")) (EApp (EApp (EVar "standingSpine") (EVar "mctx")) (EVar "ty"))) (EVar "auths")))) (DoExpr (EApp (EApp (EApp (EVar "reportBinderDomains") (EVar "mctx")) (EVar "ty")) (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "u"))) (EVar "judged"))))) (EVar "usesToJudge")))) (DoLet false false (PVar "written") (EApp (EVar "namedArgDomains") (EVar "spine"))) (DoLet false false (PVar "ranged") (EApp (EApp (EApp (EVar "binderIsPattern") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "written")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EVar "kinds"))) (EApp (EVar "signatureTypes") (EVar "ty"))))) (DoLet false false (PVar "sv") (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rowNames"))) (fa "svAuths" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "withWrittenBound") (EVar "bounds")) (EApp (EApp (EVar "withWrittenDomain") (EVar "written")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EVar "ranged") (EApp (EVar "fst") (EVar "b")))) (EVar "b")))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "authorityBinderBound") (EVar "named")) (EVar "authNames")) (EApp (EVar "fst") (EVar "b"))))) (EApp (EApp (EVar "dedupByName") (EVar "uses")) (EListLit))))) (fa "svKinds" (EVar "kinds")) (fa "svAlias" (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "reportUnboundAuthorityNames") (EVar "mctx")) (EVar "ty")) (EVar "sv"))) (DoExpr (EVar "sv"))))
(DTypeSig false "binderUsesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority")))))))))
(DFunDef false "binderUsesOf" ((PVar "mctx") (PVar "spine") (PVar "auths")) (EBlock (DoLet false false (PVar "stated") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (EApp (EApp (EVar "namedAtomBinders") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine"))) (EVar "auths"))) (DoLet false false (PVar "bounds") (EApp (EApp (EApp (EVar "writtenBinderBounds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "stated")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine")))))) (DoExpr (ETuple (EBinOp "++" (EVar "stated") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "top") PWild))) (ETuple (EVar "n") (EVar "top")))) (EVar "bounds"))) (EVar "bounds")))))
(DTypeSig false "standingSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "standingSpine" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "refused") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef") "value")) (DoLet false true (PVar "stands") (ELam ((PTuple (PVar "key") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasNode") (EVar "key"))) (EVar "refused"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EVar "stands")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows"))) (DoExpr (EApp (EApp (EApp (EVar "signatureSpineIn") (EVar "mctx")) (EApp (EVar "aliasTable") (EVar "rows"))) (EVar "ty")))))
(DTypeSig false "withWrittenBound" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenBound" ((PVar "bounds") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "bound"))) (EApp (EApp (EVar "boundAuthvar") (EVar "cell")) (EVar "bound")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "bounds")))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig false "sigTyVarNames" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "sigTyVarNames" ((PVar "ty") (PVar "rows") (PVar "authNames")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EVar "rows") (EVar "authNames"))) (EApp (EVar "tyVarNamesWithConstraints") (EVar "ty"))))
(DTypeSig false "binderIsPattern" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "binderIsPattern" ((PVar "gctx") (PVar "domains") (PVar "pats") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "d") "eatLabel")) (EFieldAccess (EVar "d") "eatOrigin"))) (EFieldAccess (EVar "d") "eatPattern"))) (arm (PCon "Some" (PCon "None")) () (EVar "False")) (arm (PCon "None") () (EApp (EApp (EVar "contains") (EVar "n")) (EVar "pats")))))
(DTypeSig true "rowArgAtomsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "rowArgAtomsIn" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "kinded") (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "rowArgAtomsApp") (EVar "mctx")) (EVar "scope")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "rowArgAtomsVarApp") (EVar "mctx")) (EVar "scope")) (EVar "h")) (EVar "args"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "kinded") (arm (PCon "Some" (PVar "occs")) () (EVar "occs")) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "ts"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "rowArgAtomsApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))))
(DFunDef false "rowArgAtomsApp" ((PVar "mctx") (PVar "scope") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "paramRowAtomsOf") (EVar "mctx")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))))) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "rowArgAtomsVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "rowArgAtomsVarApp" ((PVar "mctx") (PVar "scope") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "kinds")) (EListLit)) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgAtomsIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "krowArgVarAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom")))))))))
(DFunDef false "krowArgVarAtoms" ((PVar "_gctx") (PList) PWild PWild) (EListLit))
(DFunDef false "krowArgVarAtoms" ((PVar "_gctx") PWild PWild (PList)) (EListLit))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons (PCon "KRow") (PVar "ks")) (PVar "decls") (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EVar "slotAtoms") (EListLit (EVar "n"))) (EListLit)) (EVar "decls")) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2"))))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons (PCon "KRow") (PVar "ks")) (PVar "decls") (PCons (PCon "TyRow" (PVar "labels") (PVar "tails") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EVar "slotAtoms") (EVar "tails")) (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EVar "labels"))) (EVar "decls")) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2"))))
(DFunDef false "krowArgVarAtoms" ((PVar "gctx") (PCons PWild (PVar "ks")) (PVar "decls") (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EApp (EVar "krowArgVarAtoms") (EVar "gctx")) (EVar "ks")) (EApp (EVar "restAtoms") (EVar "decls"))) (EVar "as2")))
(DTypeSig false "slotAtoms" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))))
(DFunDef false "slotAtoms" ((PVar "tails") (PVar "written") (PVar "decls")) (EMatch (EApp (EApp (EVar "optionOr") (EApp (EVar "Some") (EListLit))) (EApp (EVar "head") (EVar "decls"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "declared")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "atomsNorm") (EBinOp "++" (EVar "written") (EVar "declared")))))) (EVar "tails")))))
(DTypeSig false "restAtoms" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "restAtoms" ((PList)) (EListLit))
(DFunDef false "restAtoms" ((PCons PWild (PVar "rest"))) (EVar "rest"))
(DTypeSig true "builtinClassesOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "BuiltinClasses")))
(DFunDef false "builtinClassesOf" ((PVar "decls")) (EApp (EApp (EVar "builtinClassesGo") (EVar "decls")) (EVar "emptyBuiltinClasses")))
(DTypeSig true "builtinClassesGo" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BuiltinClasses") (TyCon "BuiltinClasses"))))
(DFunDef false "builtinClassesGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "builtinClassesGo" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EApp (EApp (EVar "builtinClassesGo") (EListLit (EVar "d"))) (EVar "acc"))))
(DFunDef false "builtinClassesGo" ((PCons (PRec "DInterface" ((rf "name" None) (rf "ifaceOrigin" (PVar "o")) (rf "methods" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "builtinClassSet") (EVar "name")) (EVar "o")) (EApp (EVar "isNonEmptyL") (EVar "methods"))) (EVar "acc"))))
(DFunDef false "builtinClassesGo" ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "builtinClassesGo") (EVar "rest")) (EVar "acc")))
(DTypeSig false "builtinClassSet" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Bool") (TyFun (TyCon "BuiltinClasses") (TyCon "BuiltinClasses"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Num")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcNumPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Num")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcNum" (EVar "o")) (fa "bcNumPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcNumPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Eq")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcEqPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Eq")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcEq" (EVar "o")) (fa "bcEqPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcEqPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Ord")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcOrdPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Ord")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcOrd" (EVar "o")) (fa "bcOrdPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcOrdPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" ((PLit (LString "Semigroup")) PWild PWild (PVar "acc")) (EIf (EFieldAccess (EVar "acc") "bcSemigroupPresent") (EVar "acc") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "builtinClassSet" ((PLit (LString "Semigroup")) (PVar "o") (PVar "p") (PVar "acc")) (EVariantUpdate "BuiltinClasses" (EVar "acc") ((fa "bcSemigroup" (EVar "o")) (fa "bcSemigroupPresent" (EBinOp "||" (EFieldAccess (EVar "acc") "bcSemigroupPresent") (EVar "p"))))))
(DFunDef false "builtinClassSet" (PWild PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig true "registerData" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Decl") (TyCon "TcEnv"))))
(DFunDef false "registerData" ((PVar "env") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "registerData") (EVar "env")) (EVar "d")))
(DFunDef false "registerData" ((PVar "env") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "anns")) (rf "dataCtors" (PVar "variants")) (rf "dataCtorBinders" (PVar "binders")) (rf "dataOrigin" (PVar "o")) (rf "dataNameLoc" (PVar "nloc"))) false)) (EApp (EApp (EApp (EVar "registeringAt") (EVar "nloc")) (EVar "env")) (ELam ((PVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerVariants") (EVar "o")) (EVar "at")) (EVar "name")) (EVar "params")) (EVar "anns")) (EVar "variants")) (EVar "binders")))))
(DFunDef false "registerData" ((PVar "env") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "aliasTableRef")) (EApp (EApp (EVar "aliasTableWith") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (ETuple (EVar "params") (EVar "rhs")))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "aliasTableRef") "value")))) (DoExpr (EVar "env"))))
(DFunDef false "registerData" ((PVar "env") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "anns")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeCtorBinders" (PVar "binders")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeNameLoc" (PVar "nloc"))) false)) (EApp (EApp (EApp (EVar "registeringAt") (EVar "nloc")) (EVar "env")) (ELam ((PVar "at")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerVariants") (EVar "o")) (EVar "at")) (EVar "name")) (EVar "params")) (EVar "anns")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))) (EListLit (EVar "binders"))))))
(DFunDef false "registerData" ((PVar "env") PWild) (EVar "env"))
(DTypeSig false "registeringAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "TcEnv") (TyFun (TyFun (TyCon "TcEnv") (TyCon "TcEnv")) (TyCon "TcEnv")))))
(DFunDef false "registeringAt" ((PVar "loc") (PVar "env") (PVar "register")) (EApp (EApp (EVar "envAt") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EApp (EVar "register") (EApp (EApp (EVar "envAtIfSome") (EVar "loc")) (EVar "env")))))
(DTypeSig false "registerRecordInfoKeyed" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Field")) (TyCon "Unit")))))))))))
(DFunDef false "registerRecordInfoKeyed" ((PVar "mctx") (PVar "o") (PVar "key") (PVar "typeName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "binders") (PVar "fields")) (EBlock (DoLet false false (PVar "paramReprs") (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "params")) (EVar "kinds"))) (DoLet false false (PVar "refusedTvs") (EApp (EApp (EVar "refusedTvMap") (EVar "mctx")) (EVar "refused"))) (DoLet false false (PVar "tvs") (EBinOp "++" (EVar "refusedTvs") (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "opened") (EApp (EApp (EVar "existentialCells") (EVar "mctx")) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "recordExistentials") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "opened"))) (DoLet false false (PVar "etbl") (EApp (EApp (EVar "sigVarsWithAuths") (EVar "opened")) (EApp (EApp (EApp (EVar "paramEtbl") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "typeName"))) (EVar "paramReprs"))) (DoLet false false (PVar "fieldMonos") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "recFieldMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "fields"))) (DoLet false false (PVar "ri") (EApp (EApp (EApp (EApp (EApp (EVar "RecordInfo") (EApp (EVar "collectTyIds") (EBinOp "++" (EVar "paramReprs") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "refusedTvs"))))) (EBinOp "++" (EApp (EVar "collectAuthvarIds") (EVar "paramReprs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c"))))) (EVar "opened")))) (EVar "result")) (EVar "fieldMonos")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EVar "fieldMonos"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "typeName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "fieldMonos"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig true "addFieldOwners" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addFieldOwners" ((PVar "key") (PVar "fields") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "owners") (PVar "fn")) (EApp (EApp (EApp (EVar "omInsert") (EVar "fn")) (EBinOp "::" (EVar "key") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "owners"))))) (EVar "owners")))) (EVar "m")) (EVar "fields")))
(DTypeSig false "registerVariants" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "TcEnv")))))))))
(DFunDef false "registerVariants" ((PVar "o") (PVar "env") (PVar "name") (PVar "params") (PVar "anns") (PVar "written") (PVar "binders")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "declParamKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "params")) (EVar "anns"))) (DoLet false false (PTuple (PVar "variants") (PVar "refused")) (EApp (EApp (EApp (EApp (EApp (EVar "recoveredVariants") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EVar "params")) (EVar "written"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordParamRowAtoms") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EVar "inferParamRowAtoms") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "dataParamPolarityRef") "value")) (EVar "params")) (EVar "anns")) (EVar "variants")))) (DoLet false false (PVar "paramReprs") (EApp (EApp (EApp (EVar "mintParamReprs") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "params")) (EVar "kinds"))) (DoLet false false (PVar "refusedTvs") (EApp (EApp (EVar "refusedTvMap") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "refused"))) (DoLet false false (PVar "tvs") (EBinOp "++" (EVar "refusedTvs") (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "params")) (EVar "kinds")) (EVar "paramReprs")))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EVar "paramEtbl") (EVar "params")) (EVar "kinds")) (EVar "paramReprs"))) (DoLet false false (PVar "paramTyIds") (EApp (EVar "collectTyIds") (EBinOp "++" (EVar "paramReprs") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "refusedTvs"))))) (DoLet false false (PVar "rowEffvarIds") (EApp (EVar "collectRowEffvarIds") (EVar "paramReprs"))) (DoLet false false (PVar "authvarIds") (EApp (EVar "collectAuthvarIds") (EVar "paramReprs"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "applyParams") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "name"))) (EVar "paramReprs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerNamedFieldVariants") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "name")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "variants")) (EVar "binders"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "addVariants") (EVar "env")) (EVar "o")) (EVar "name")) (EVar "tvs")) (EVar "etbl")) (EVar "paramTyIds")) (EVar "rowEffvarIds")) (EVar "authvarIds")) (EVar "result")) (EVar "variants")) (EApp (EApp (EVar "padCtorBinders") (EVar "variants")) (EVar "binders"))))))
(DTypeSig false "recordCtors" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "DataVis") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Unit"))))))))
(DFunDef false "recordCtors" ((PVar "gctx") (PVar "o") (PVar "name") (PVar "vis") (PVar "params") (PVar "variants")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeDataCtors")) (EBinOp "::" (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (ETuple (EVar "vis") (EVar "params") (EVar "variants"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "crossRun") "universeDataCtors") "value"))))
(DTypeSig false "recordParamKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Unit"))))))
(DFunDef false "recordParamKinds" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "kinds")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (EVar "kinds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EBinOp "::" (EVar "entry") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "entry"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value"))))))
(DTypeSig false "recordParamRowAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom")))) (TyCon "Unit"))))))
(DFunDef false "recordParamRowAtoms" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "atomss")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "name")) (EVar "atomss"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef")) (EApp (EApp (EVar "tabNameIndexOnto") (EListLit (EVar "entry"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamRowAtomsRef") "value"))))))
(DTypeSig false "inferParamRowAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))))
(DFunDef false "inferParamRowAtoms" ((PVar "gctx") (PVar "tab") (PVar "params") (PVar "anns") (PVar "variants")) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "p") (PVar "ann"))) (EIf (EBinOp "&&" (EApp (EVar "isEffectKind") (EVar "ann")) (EApp (EVar "isNonEmptyL") (EVar "variants"))) (EApp (EApp (EVar "performedAtoms") (EVar "gctx")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EVar "paramOccurrences") (EVar "tab")) (EVar "p")) (EVar "PCo")) (EVar "t")))) (EVar "fieldTys"))) (EApp (EVar "Some") (EListLit))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))))
(DTypeSig false "performedAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy")))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "performedAtoms" ((PVar "gctx") (PVar "occs")) (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "performedLabels")) (EVar "occs")) (arm (PList) () (EVar "None")) (arm (PVar "performed") () (EApp (EVar "Some") (EApp (EApp (EVar "intersectDeclAtoms") (EVar "gctx")) (EApp (EApp (EMethodRef "map") (EApp (EVar "atomsOfWritten") (EVar "gctx"))) (EVar "performed")))))))
(DTypeSig false "performedLabels" (TyFun (TyTuple (TyCon "Polarity") (TyApp (TyCon "List") (TyCon "EffAtomTy"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "performedLabels" ((PTuple (POr (PCon "PCo") (PCon "PInv")) (PVar "labels"))) (EApp (EVar "Some") (EVar "labels")))
(DFunDef false "performedLabels" ((PTuple (POr (PCon "PContra") (PCon "PPhantom")) PWild)) (EVar "None"))
(DTypeSig false "intersectDeclAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Atom"))) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "intersectDeclAtoms" ((PVar "_gctx") (PList)) (EListLit))
(DFunDef false "intersectDeclAtoms" ((PVar "gctx") (PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "x")) (EApp (EApp (EVar "allList") (ELam ((PVar "b")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EVar "gctx")) (EListLit (EVar "x"))) (EVar "b"))))) (EVar "rest")))) (EVar "first")))
(DTypeSig false "mintParamReprs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KType") (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KArrow" PWild PWild) (PVar "ks"))) (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons PWild (PVar "ps")) (PCons (PCon "KRow") (PVar "ks"))) (EBinOp "::" (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "mctx") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "ks"))) (EBinOp "::" (EApp (EVar "TAuth") (EApp (EVar "AVar") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "p")))))) (EApp (EApp (EApp (EVar "mintParamReprs") (EVar "mctx")) (EVar "ps")) (EVar "ks"))))
(DFunDef false "mintParamReprs" ((PVar "_mctx") PWild PWild) (EListLit))
(DTypeSig false "ktypeTvs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "ktypeTvs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KType") (PVar "ks")) (PCons (PVar "r") (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "r")) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "ktypeTvs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KArrow" PWild PWild) (PVar "ks")) (PCons (PVar "r") (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "r")) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "ktypeTvs" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "ktypeTvs") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "ktypeTvs" (PWild PWild PWild) (EListLit))
(DTypeSig false "paramEtbl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "SigVars")))))
(DFunDef false "paramEtbl" ((PVar "params") (PVar "kinds") (PVar "reprs")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EApp (EVar "krowRows") (EVar "params")) (EVar "kinds")) (EVar "reprs"))) (fa "svAuths" (EApp (EApp (EApp (EVar "kauthCells") (EVar "params")) (EVar "kinds")) (EVar "reprs"))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None")))))
(DTypeSig false "kauthCells" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))))
(DFunDef false "kauthCells" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TAuth" (PCon "AVar" (PVar "cell"))) (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "cell")) (EApp (EApp (EApp (EVar "kauthCells") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "kauthCells" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "kauthCells") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "kauthCells" (PWild PWild PWild) (EListLit))
(DTypeSig false "existentialCells" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "existentialCells" ((PVar "mctx") (PVar "binders")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EMatch (EApp (EVar "snd") (EVar "b")) (arm (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild) () (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o")))) (EApp (EApp (EApp (EVar "rangedOver") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EApp (EVar "fst") (EVar "b"))))))) (arm PWild () (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EApp (EApp (EVar "freshAuthvar") (EVar "mctx")) (EVar "PUnit")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "b"))))))))) (EVar "binders")))
(DTypeSig false "recordExistentials" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))) (TyCon "Unit"))))
(DFunDef false "recordExistentials" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "recordExistentials" ((PVar "gctx") (PVar "cells")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "anyExistentialsRef")) (EVar "True"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c")))) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "ctorExistentialsRef") "value")) (EVar "cells"))))))
(DTypeSig false "padCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))))))
(DFunDef false "padCtorBinders" ((PList) PWild) (EListLit))
(DFunDef false "padCtorBinders" ((PCons PWild (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (EVar "b") (EApp (EApp (EVar "padCtorBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "padCtorBinders" ((PCons PWild (PVar "vs")) (PList)) (EBinOp "::" (EListLit) (EApp (EApp (EVar "padCtorBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "krowRows" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "krowRows" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TEff" (PCon "EffRow" PWild (PCon "Some" (PVar "cell")))) (PVar "rs"))) (EBinOp "::" (ETuple (EVar "p") (EVar "cell")) (EApp (EApp (EApp (EVar "krowRows") (EVar "ps")) (EVar "ks")) (EVar "rs"))))
(DFunDef false "krowRows" ((PCons (PVar "_p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons PWild (PVar "rs"))) (EApp (EApp (EApp (EVar "krowRows") (EVar "ps")) (EVar "ks")) (EVar "rs")))
(DFunDef false "krowRows" (PWild PWild PWild) (EListLit))
(DTypeSig false "registerNamedFieldVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "Unit"))))))))))
(DFunDef false "registerNamedFieldVariants" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "variants") (PVar "binders")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerNamedFieldVariantsGo") (EVar "mctx")) (EVar "o")) (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "variants")) (EApp (EApp (EVar "padCtorBinders") (EVar "variants")) (EVar "binders"))))
(DTypeSig false "registerNamedFieldVariantsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "Unit"))))))))))
(DFunDef false "registerNamedFieldVariantsGo" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "params") (PVar "kinds") (PVar "refused") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fields") PWild)) (PVar "rest")) (PCons (PVar "bs") (PVar "brest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "registerRecordInfoKeyed") (EVar "mctx")) (EVar "o")) (EVar "cname")) (EVar "tyName")) (EVar "params")) (EVar "kinds")) (EVar "refused")) (EVar "bs")) (EVar "fields"))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "brest"))))) (clause ((PCons PWild (PVar "rest")) (PCons PWild (PVar "brest"))) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "brest"))) (clause (PWild PWild) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "addVariants" (TyFun (TyCon "TcEnv") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyCon "TcEnv")))))))))))))
(DFunDef false "addVariants" ((PVar "env0") (PVar "o") (PVar "tyName") (PVar "tvs") (PVar "etbl") (PVar "pIds") (PVar "rIds") (PVar "aIds") (PVar "res") (PVar "vs0") (PVar "bs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCons (PCon "Variant" (PVar "cname") (PVar "payload")) (PVar "rest")) (PCons (PVar "binders") (PVar "brest"))) (EBlock (DoLet false false (PVar "opened") (EApp (EApp (EVar "existentialCells") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "recordExistentials") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "opened"))) (DoLet false false (PVar "ctorEtbl") (EApp (EApp (EVar "sigVarsWithAuths") (EVar "opened")) (EVar "etbl"))) (DoExpr (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesIn") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EVar "payloadAstTypes") (EVar "payload"))) (EVar "ctorEtbl"))) (DoLet false false (PVar "ctorType") (EApp (EApp (EVar "foldrFun") (EApp (EApp (EApp (EApp (EVar "payloadTypesE") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLocList") (EApp (EVar "payloadAstTypes") (EVar "payload")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "ctorEtbl")) (EVar "tvs")) (EVar "payload"))) (EVar "res"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "pIds")) (EVar "rIds")) (EBinOp "++" (EVar "aIds") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "authvarId") (EApp (EVar "snd") (EVar "c"))))) (EVar "opened")))) (EListLit)) (EVar "pureRow")) (EVar "ctorType")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")) (EVar "brest"))))) (clause ((PVar "env") PWild PWild) (EVar "env")))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (EVar "vs0")) (EVar "bs0"))))
(DTypeSig true "methodDictArityOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "methodDictArityOf" ((PVar "mctx") (PVar "key")) (EApp (EVar "listLen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")))))
(DTypeSig true "constraintIface" (TyFun (TyCon "Constraint") (TyCon "String")))
(DFunDef false "constraintIface" ((PRec "Constraint" ((rf "constraintHead" (PVar "n"))) false)) (EVar "n"))
(DTypeSig false "constraintVarNames" (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintVarNames" ((PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "args")))
(DTypeSig false "tyAliasNormalForm" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "tyAliasNormalForm" ((PVar "aliases") (PVar "seen") (PVar "ty")) (EMatch (EApp (EApp (EVar "aliasExpansionStep") (EVar "aliases")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "key") (PVar "rhs"))) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "seen"))))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EBinOp "::" (EVar "key") (EVar "seen"))) (EApp (EApp (EVar "locateTyAt") (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "rhs")))) (arm PWild () (EApp (EApp (EApp (EVar "tyAliasNormalFormKids") (EVar "aliases")) (EVar "seen")) (EVar "ty")))))
(DTypeSig false "tyAliasNormalFormKids" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PAs "h" (PRec "TyCon" ((rf "tyConName" PWild)) false)) (PVar "args")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "arg")) (EApp (EApp (EVar "TyApp") (EVar "acc")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "arg"))))) (EVar "h")) (EVar "args"))) (arm PWild () (EApp (EApp (EVar "TyApp") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "a"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "b"))))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "a"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "b"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "ts"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))) (EVar "d")))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))) (EVar "ps")) (EVar "l")))
(DFunDef false "tyAliasNormalFormKids" ((PVar "aliases") (PVar "seen") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "constraintAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "cs"))) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen")) (EVar "t"))))
(DFunDef false "tyAliasNormalFormKids" (PWild PWild (PVar "t")) (EVar "t"))
(DTypeSig false "constraintAliasNormalForm" (TyFun (TyCon "GraphAliases") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "Constraint") (TyCon "Constraint")))))
(DFunDef false "constraintAliasNormalForm" ((PVar "aliases") (PVar "seen") (PAs "c" (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false))) (EVariantUpdate "Constraint" (EVar "c") ((fa "constraintArgs" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EVar "seen"))) (EVar "args"))))))
(DTypeSig false "aliasExpansionStep" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyCon "Ty"))))))
(DFunDef false "aliasExpansionStep" ((PVar "aliases") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EVar "aliases") "gaTable")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "own") (EBinOp "&&" (EApp (EVar "isSome") (EFieldAccess (EVar "aliases") "gaHome")) (EBinOp "==" (EApp (EVar "tabKeyModule") (EVar "key")) (EFieldAccess (EVar "aliases") "gaHome")))) (DoLet false false (PVar "written") (EIf (EVar "own") (EApp (EVar "unlocatedTy") (EVar "rhs")) (EApp (EVar "spanlessTy") (EVar "rhs")))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EVar "aliases") "gaLabels")) (EVar "key")))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EApp (EApp (EVar "aliasExpansion") (EVar "auths")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "written"))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None"))))
(DTypeSig false "unlocatedTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "unlocatedTy" () (EApp (EVar "mapTyLocs") (ELam (PWild) (EVar "None"))))
(DTypeSig false "spanlessTy" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "spanlessTy" ((PVar "ty")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "mapRowAtomLocs") (ELam (PWild) (EVar "None"))) (EApp (EApp (EVar "tyWithLoc") (ELam (PWild) (EVar "None"))) (EVar "t"))) (EVar "True")))) (EVar "ty"))))
(DTypeSig false "mapTyLocs" (TyFun (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "mapTyLocs" ((PVar "f") (PVar "ty")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "tyWithLoc") (EVar "f")) (EVar "t")) (EVar "True")))) (EVar "ty"))))
(DTypeSig true "ifaceMethodSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "MethodSchemeRow")))))
(DFunDef false "ifaceMethodSchemeRows" ((PVar "mctx") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "directIfaceSchemeRows") (EVar "mctx"))) (EApp (EVar "directInterfaceDecls") (EVar "decls"))))
(DTypeSig false "directInterfaceDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "directInterfaceDecls" ((PVar "decls")) (EApp (EApp (EVar "filterList") (EVar "isDirectInterfaceDecl")) (EVar "decls")))
(DTypeSig false "isDirectInterfaceDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isDirectInterfaceDecl" ((PRec "DInterface" () false)) (EVar "True"))
(DFunDef false "isDirectInterfaceDecl" (PWild) (EVar "False"))
(DTypeSig false "directIfaceSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "MethodSchemeRow")))))
(DFunDef false "directIfaceSchemeRows" ((PVar "mctx") (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true)) (EApp (EApp (EApp (EApp (EApp (EVar "methodSchemeRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "declGradedScope") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "typarams")) (EVar "typaramKinds"))) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EVar "typarams")) (EVar "methods")))
(DFunDef false "directIfaceSchemeRows" ((PVar "_mctx") PWild) (EListLit))
(DTypeSig false "methodSchemeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "MethodSchemeRow"))))))))
(DFunDef false "methodSchemeRows" ((PVar "mctx") (PVar "scope") (PVar "iface") (PVar "typarams") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PRec "SigScheme" ((rf "ssScheme" (PVar "scheme")) (rf "ssVars" (PVar "tvs")) (rf "ssSigVars" (PVar "sigVars"))) false) (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "scope")) (EVar "mty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EApp (EVar "methodPredicateSlotsOfType") (EVar "mctx")) (EVar "mty")) (EVar "tvs")) (EVar "sigVars")) (EApp (EVar "schemeIds") (EVar "scheme")))) (DoExpr (EApp (EApp (EApp (EVar "installMethodPredicateSlots") (EVar "mctx")) (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "mname"))) (EVar "slots"))) (DoExpr (EBinOp "::" (ERecordCreate "MethodSchemeRow" ((fa "msrIface" (EVar "iface")) (fa "msrName" (EVar "mname")) (fa "msrTyparams" (EVar "typarams")) (fa "msrType" (EVar "mty")) (fa "msrScheme" (EVar "scheme")) (fa "msrPredicateTemplate" (ERecordCreate "MethodPredicateTemplate" ((fa "mptInterface" (EVar "iface")) (fa "mptArguments" (EApp (EApp (EVar "methodInterfacePredicateTemplate") (EVar "typarams")) (EVar "tvs")))))) (fa "msrMethodSlots" (EVar "slots")))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodContexts" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "VecObl"))))))
(DFunDef false "methodContexts" ((PVar "mctx") (PVar "rows")) (ELetGroup ((lgb "contextOf" (clause ((PVar "row")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EFieldAccess (EFieldAccess (EVar "row") "msrPredicateTemplate") "mptArguments"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "vecOblAt") (EFieldAccess (EVar "row") "msrIface")) (EVar "own")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "vecOblAt") (EFieldAccess (EFieldAccess (EVar "s") "mpsPredicate") "psIface")) (EMatch (EFieldAccess (EFieldAccess (EVar "s") "mpsPredicate") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EVar "args")) (arm (PCon "PSArgsUnknown") () (EListLit)))))) (EFieldAccess (EVar "row") "msrMethodSlots")))))))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EApp (EVar "methodContextKey") (EFieldAccess (EVar "row") "msrName")) (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "contextOf") (EVar "row"))))) (EVar "rows"))) (EVar "omEmpty"))))
(DTypeSig false "vecOblAt" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "VecObl"))))
(DFunDef false "vecOblAt" ((PVar "iface") (PVar "args")) (ERecordCreate "VecObl" ((fa "voIface" (EVar "iface")) (fa "voIds" (EApp (EApp (EMethodRef "map") (EVar "monoTyvarId")) (EApp (EApp (EVar "filterList") (EVar "isUnboundTvar")) (EVar "args")))) (fa "voArgs" (EVar "args")))))
(DTypeSig false "methodInterfacePredicateTemplate" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Mono"))))))
(DFunDef false "methodInterfacePredicateTemplate" ((PVar "params") (PVar "tvs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "param")) (EApp (EApp (EVar "lookupAssoc") (EVar "param")) (EVar "tvs")))) (EVar "params")))
(DTypeSig true "numLitRowIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow")))))
(DFunDef false "numLitRowIn" ((PVar "mctx") (PVar "rows")) (EApp (EApp (EApp (EVar "pickNumLitRow") (EApp (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "BNum"))) (ELit (LString "fromInt"))) (EVar "rows")))
(DTypeSig false "pickNumLitRow" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "pickNumLitRow" ((PVar "iface") (PVar "mname") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "row") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "msrName") (EVar "mname")) (EApp (EApp (EVar "sameIfaceDecl") (EFieldAccess (EVar "row") "msrIface")) (EVar "iface"))) (EApp (EVar "Some") (EVar "row")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodSchemesPure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme")))))))
(DFunDef false "methodSchemesPure" ((PVar "mctx") (PVar "scope") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "mname") (EFieldAccess (EApp (EApp (EApp (EVar "sigToSchemeTvsIn") (EVar "mctx")) (EVar "scope")) (EVar "mty")) "ssScheme")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "installMethodPredicateSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyCon "Unit")))))
(DFunDef false "installMethodPredicateSlots" ((PVar "mctx") (PVar "key") (PVar "slots")) (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "slots")) (EApp (EVar "isSome") (EApp (EApp (EVar "methodPredicateSlotsFor") (EFieldAccess (EVar "mctx") "mcCells")) (EVar "key")))) (ELit LUnit) (EApp (EApp (EApp (EVar "setMethodPredicateSlotEntry") (EVar "mctx")) (EVar "key")) (EVar "slots"))))
(DTypeSig false "setMethodPredicateSlotEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")) (TyCon "Unit")))))
(DFunDef false "setMethodPredicateSlotEntry" ((PVar "mctx") (PVar "key") (PVar "slots")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef")) (EBinOp "::" (ETuple (EVar "key") (EVar "slots")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EApp (EVar "Some") (EVar "slots"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodPredicateSlotsMemoRef") "value"))))))
(DTypeSig false "methodPredicateSlotsOfType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "methodPredicateSlotsOfType" ((PVar "mctx") (PVar "mty") (PVar "tvs") (PVar "sigVars") (PVar "fullIds")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "constraintMethodPredicateSlot") (EVar "mctx")) (EVar "tvs")) (EVar "sigVars")) (EVar "fullIds"))) (EApp (EVar "methodLevelConstraints") (EVar "mty"))))
(DTypeSig false "constraintMethodPredicateSlot" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Constraint") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "constraintMethodPredicateSlot" ((PVar "mctx") (PVar "tvs") (PVar "sigVars") (PVar "fullIds") (PVar "c")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "constraintNameMonos") (EApp (EVar "constraintVarNames") (EVar "c"))) (EVar "tvs"))) (DoLet false false (PVar "ids") (EApp (EApp (EMethodRef "map") (EVar "monoTyvarId")) (EVar "bound"))) (DoExpr (ERecordCreate "MethodPredicateSlot" ((fa "mpsPredicate" (ERecordCreate "PredicateSlot" ((fa "psIface" (ERecordCreate "IfaceRef" ((fa "irName" (EApp (EVar "constraintIface") (EVar "c"))) (fa "irOrigin" (EFieldAccess (EVar "c") "constraintOrigin"))))) (fa "psArgs" (EApp (EVar "PSArgsKnown") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "sigVars")) (EVar "tvs"))) (EFieldAccess (EVar "c") "constraintArgs")))) (fa "psBoundIds" (EVar "ids"))))) (fa "mpsPositions" (EApp (EApp (EMethodRef "map") (ELam ((PVar "id")) (EApp (EApp (EVar "optionOr") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "elemIndex") (EVar "id")) (EVar "fullIds"))))) (EVar "ids"))) (fa "mpsRowIds" (EApp (EApp (EMethodRef "map") (EVar "effvarIdOf")) (EFieldAccess (EVar "sigVars") "svRows"))) (fa "mpsAuthIds" (EApp (EApp (EMethodRef "map") (EVar "authvarIdOf")) (EFieldAccess (EVar "sigVars") "svAuths"))))))))
(DTypeSig true "registerAllData" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv"))))
(DFunDef false "registerAllData" ((PVar "env") (PVar "ds")) (EBlock (DoLet false false (PVar "aliased") (EApp (EApp (EApp (EVar "registerAliases") (EVar "env")) (EVar "ds")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "judgeAliases") (EFieldAccess (EFieldAccess (EVar "aliased") "teDyn") "dcModule")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "registerPastAliases") (EVar "aliased")) (EVar "ds")))))
(DTypeSig true "registerAllDataScoped" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerAllDataScoped" ((PVar "env") (PVar "ds") (PVar "allDs")) (EApp (EApp (EVar "registerPastAliases") (EApp (EApp (EApp (EVar "registerAliases") (EVar "env")) (EVar "ds")) (EVar "allDs"))) (EVar "ds")))
(DTypeSig false "registerAliases" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerAliases" ((PVar "env") (PVar "ds") (PVar "allDs")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EVar "mctx")) (EVar "ds")) (EVar "allDs"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EVar "mctx")) (EVar "ds"))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "d")) (EIf (EApp (EVar "isAliasDecl") (EVar "d")) (EApp (EApp (EVar "registerData") (EVar "e")) (EVar "d")) (EVar "e")))) (EVar "env")) (EVar "ds"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EVar "mctx")) (EVar "ds"))) (DoExpr (EVar "env1"))))
(DTypeSig false "registerPastAliases" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv"))))
(DFunDef false "registerPastAliases" ((PVar "env") (PVar "ds")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "d")) (EIf (EApp (EVar "isAliasDecl") (EVar "d")) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EVar "d"))))) (EVar "env")) (EVar "ds")))
(DTypeSig false "judgeAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "judgeAliases" ((PVar "mctx") (PVar "ds")) (EBlock (DoLet false false (PVar "aliases") (EApp (EApp (EVar "filterList") (EVar "isAliasDecl")) (EVar "ds"))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "aliases")) (EBlock (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoLet false false (PVar "refused") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "refusedAliasesRef")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "node")) (EIf (EApp (EApp (EVar "findsErrors") (EVar "mctx")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkAliasKinds") (EVar "mctx")) (EVar "sc")) (EFieldAccess (EVar "node") "anDecl"))) (DoExpr (EApp (EApp (EVar "checkAliasText") (EVar "mctx")) (EFieldAccess (EVar "node") "anDecl"))) (DoExpr (EApp (EApp (EVar "judgeAliasRhs") (EVar "mctx")) (EFieldAccess (EVar "node") "anDecl")))))) (EApp (EApp (EVar "$setRef") (EVar "refused")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "node") "anNode")) (ELit LUnit)) (EFieldAccess (EVar "refused") "value"))) (ELit LUnit)))) (EApp (EVar "namedFirst") (EApp (EApp (EDictApp "flatMap") (EVar "aliasNodes")) (EVar "aliases")))))) (ELit LUnit)))))
(DData Private "AliasNode" () ((variant "AliasNode" (ConNamed (field "anNode" (TyCon "String")) (field "anNames" (TyApp (TyCon "List") (TyCon "String"))) (field "anDecl" (TyCon "Decl"))))) ())
(DTypeSig false "aliasNodes" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "AliasNode"))))
(DFunDef false "aliasNodes" ((PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PTuple PWild (PVar "rhs")))) (ERecordCreate "AliasNode" ((fa "anNode" (EApp (EVar "aliasNode") (EVar "key"))) (fa "anNames" (EApp (EApp (EMethodRef "map") (EVar "aliasNode")) (EApp (EVar "typeHeadsOf") (EVar "rhs")))) (fa "anDecl" (EVar "d")))))) (EApp (EVar "graphAliasRow") (EVar "d"))))
(DTypeSig false "namedFirst" (TyFun (TyApp (TyCon "List") (TyCon "AliasNode")) (TyApp (TyCon "List") (TyCon "AliasNode"))))
(DFunDef false "namedFirst" ((PVar "nodes")) (ELetGroup ((lgb "byNode" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EFieldAccess (EVar "n") "anNode") (EVar "n")))) (EVar "nodes"))) (EVar "omEmpty")))) (lgb "visit" (clause ((PTuple (PVar "seen") (PVar "done")) (PVar "node")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "node") "anNode")) (EVar "seen")) (ETuple (EVar "seen") (EVar "done")) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byNode")))) (EFieldAccess (EVar "node") "anNames"))) (DoLet false false (PTuple (PVar "seen2") (PVar "done2")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "visit")) (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "node") "anNode")) (ELit LUnit)) (EVar "seen")) (EVar "done"))) (EVar "below"))) (DoExpr (ETuple (EVar "seen2") (EBinOp "::" (EVar "node") (EVar "done2"))))))))) (EApp (EVar "reverseL") (EApp (EVar "snd") (EApp (EApp (EApp (EMethodRef "fold") (EVar "visit")) (ETuple (EVar "omEmpty") (EListLit))) (EVar "nodes"))))))
(DTypeSig false "judgeAliasRhs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "judgeAliasRhs" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "judgeAliasRhs") (EVar "mctx")) (EVar "d")))
(DFunDef false "judgeAliasRhs" ((PVar "outer") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "text")) (rf "tyAliasOrigin" (PVar "o")) (rf "tyAliasNameLoc" (PVar "loc"))) true)) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "text"))) (EVar "loc"))) (EVar "outer"))) (DoLet false false (PVar "named") (ERecordCreate "TyCon" ((fa "tyConName" (EVar "n")) (fa "tyConLoc" (EVar "loc")) (fa "tyConOrigin" (EVar "o"))))) (DoLet false false (PVar "use") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "f") (PVar "p")) (EApp (EApp (EVar "TyApp") (EVar "f")) (EApp (EVar "TyVar") (EVar "p"))))) (EVar "named")) (EVar "ps"))) (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "use"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "use"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsBeside") (EVar "ps")) (EVar "mctx")) (EVar "kinds")) (EVar "use")) (EVar "rows")) (EVar "auths"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "aliasScopeE") (EVar "mctx")) (EVar "etbl")) (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (EVar "use")) (arm (PCon "Some" (PVar "scoped")) () (EBlock (DoLet false false (PTuple (PVar "rhs") (PVar "tvs")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EFieldAccess (EVar "scoped") "stVars")) (EFieldAccess (EVar "scoped") "stTy"))) (DoExpr (EApp (EVar "reported") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVariantUpdate "SigVars" (EFieldAccess (EVar "scoped") "stSigVars") ((fa "svAlias" (EVar "None"))))) (EVar "tvs")) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "tyConBuiltin") (ELit (LString "Unit"))) (EVar "None"))) (EVar "rhs"))))))) (arm (PCon "None") () (ELit LUnit))))))
(DFunDef false "judgeAliasRhs" (PWild PWild) (ELit LUnit))
(DTypeSig true "isAliasDecl" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isAliasDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "isAliasDecl") (EVar "d")))
(DFunDef false "isAliasDecl" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "isAliasDecl" (PWild) (EVar "False"))
(DTypeSig true "recordDeclKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "recordDeclKinds" ((PVar "mctx") (PVar "ds")) (EBlock (DoLet false false (PVar "solved") (EApp (EApp (EApp (EVar "declKindsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")) (EVar "ds"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "recordDeclKindsAs") (EVar "mctx")) (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "fst") (EVar "p"))))) (EApp (EApp (EVar "zipL") (EVar "ds")) (EVar "solved"))))))
(DTypeSig false "recordDeclKindsAs" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Decl") (TyCon "Unit")))))
(DFunDef false "recordDeclKindsAs" ((PVar "mctx") (PVar "solved") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataCtors" (PVar "variants")) (rf "dataOrigin" (PVar "o"))) false)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordCtors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "name")) (EVar "vis")) (EVar "params")) (EVar "variants"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))))) (clause ((PRec "DNewtype" ((rf "newtypePub" (PVar "pub")) (rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EBlock (DoLet false false (PVar "vis") (EIf (EVar "pub") (EVar "VisPublic") (EVar "VisAbstract"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordCtors") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o")) (EVar "name")) (EVar "vis")) (EVar "params")) (EListLit (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EVar "recordSolvedKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "solved"))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "recordSolvedKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyCon "Unit"))))))
(DFunDef false "recordSolvedKinds" ((PVar "mctx") (PVar "o") (PVar "name") (PCon "Some" (PTuple PWild (PVar "kinds")))) (EApp (EApp (EApp (EApp (EVar "recordParamKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "kinds")))
(DFunDef false "recordSolvedKinds" ((PVar "_mctx") PWild PWild (PCon "None")) (ELit LUnit))
(DTypeSig false "declKindEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declKindEntry") (EVar "gctx")) (EVar "d")))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DData" ((rf "dataName" (PVar "name")) (rf "dataParams" (PVar "params")) (rf "dataParamKinds" (PVar "anns")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DNewtype" ((rf "newtypeName" (PVar "name")) (rf "newtypeParams" (PVar "params")) (rf "newtypeParamKinds" (PVar "anns")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "gctx") (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "name")) (rf "tyAliasParams" (PVar "params")) (rf "tyAliasParamKinds" (PVar "anns")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EVar "Some") (ETuple (EVar "o") (EVar "name") (EApp (EApp (EApp (EVar "declParamKinds") (EVar "gctx")) (EVar "params")) (EVar "anns")))))
(DFunDef false "declKindEntry" ((PVar "_gctx") PWild) (EVar "None"))
(DTypeSig true "withDeclParamKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "a")) (TyVar "a"))))))
(DFunDef false "withDeclParamKinds" ((PVar "mctx") (PVar "coreDecls") (PVar "modules") (PVar "k")) (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "drivenPrelude") (EVar "coreDecls")) (EVar "modules"))) (DoExpr (EApp (EApp (EApp (EVar "withDeclaredKinds") (EVar "mctx")) (EVar "prelude")) (ELam (PWild) (EApp (EVar "k") (EVar "prelude")))))))
(DTypeSig true "withDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "withDeclaredKinds" ((PVar "mctx") (PVar "decls") (PVar "k")) (EBlock (DoLet false false (PVar "kinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef") "value")) (DoLet false false (PVar "names") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordDeclaredKinds") (EVar "mctx"))) (EVar "decls"))) (DoLet false false (PVar "result") (EApp (EVar "k") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamKindsRef")) (EVar "kinds"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef")) (EVar "names"))) (DoExpr (EVar "result"))))
(DTypeSig false "drivenPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "drivenPrelude" ((PList) (PList (PTuple (PLit (LString "core")) (PVar "prog")))) (EVar "prog"))
(DFunDef false "drivenPrelude" ((PVar "coreDecls") PWild) (EVar "coreDecls"))
(DTypeSig false "recordDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "recordDeclaredKinds" ((PVar "mctx") (PVar "d")) (EMatch (EApp (EApp (EVar "declKindEntry") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "d")) (arm (PCon "Some" (PTuple (PVar "o") (PVar "name") (PVar "kinds"))) ((GBool (EApp (EApp (EVar "anyList") (EVar "kindIsDeclared")) (EVar "kinds")))) (EApp (EApp (EApp (EApp (EVar "recordParamKinds") (EVar "mctx")) (EVar "o")) (EVar "name")) (EVar "kinds"))) (arm PWild () (ELit LUnit))))
(DTypeSig true "kindIsDeclared" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsDeclared" ((PCon "KType")) (EVar "False"))
(DFunDef false "kindIsDeclared" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "||" (EApp (EVar "kindIsDeclared") (EVar "d")) (EApp (EVar "kindIsDeclared") (EVar "r"))))
(DFunDef false "kindIsDeclared" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DTypeSig true "declaredVarMonos" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "declaredVarMonos" ((PVar "tvs") (PVar "vars")) (EBinOp "++" (EBinOp "++" (EVar "tvs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EApp (EVar "TEff") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))) (EFieldAccess (EVar "vars") "svRows"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "cell"))) (ETuple (EVar "n") (EApp (EVar "TAuth") (EApp (EVar "AVar") (EVar "cell")))))) (EFieldAccess (EVar "vars") "svAuths"))))
(DTypeSig true "sigVarsIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "SigVars") (TyCon "SigVars")))))
(DFunDef false "sigVarsIn" ((PVar "rows") (PVar "auths") (PVar "vars")) (ERecordCreate "SigVars" ((fa "svRows" (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarIdOf") (EVar "p"))) (EVar "rows")))) (EFieldAccess (EVar "vars") "svRows"))) (fa "svAuths" (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarIdOf") (EVar "p"))) (EVar "auths")))) (EFieldAccess (EVar "vars") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "vars") "svKinds")) (fa "svAlias" (EVar "None")))))
(DTypeSig true "instantiateSigTracked" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyTuple (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "SigVars") (TyApp (TyCon "Option") (TyCon "EffRow"))))))
(DFunDef false "instantiateSigTracked" ((PVar "outer") (PVar "ty")) (EApp (EApp (EApp (EVar "atSignature") (EVar "outer")) (EVar "ty")) (ELam ((PVar "mctx")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PTuple (PVar "tyVars") (PVar "rows") (PVar "auths")) (EApp (EApp (EApp (EVar "signatureNames") (EVar "mctx")) (EVar "kinds")) (EVar "ty"))) (DoLet false false (PVar "tvs") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "tyVars"))) (DoLet false false (PVar "etbl") (EApp (EApp (EApp (EApp (EApp (EVar "sigVarsForWith") (EVar "mctx")) (EVar "kinds")) (EVar "ty")) (EVar "rows")) (EVar "auths"))) (DoLet false false (PTuple (PVar "written") (PVar "scope")) (EApp (EApp (EApp (EVar "recoveredScope") (EVar "mctx")) (EVar "tvs")) (EVar "ty"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "scope")) (EVar "written")) (EVar "tvs") (EVar "etbl") (EApp (EApp (EApp (EApp (EVar "writtenBindingForce") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))))))
(DTypeSig true "constraintNameMonos" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "constraintNameMonos" ((PVar "names") (PVar "tvMap")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvMap")))) (EVar "names")))
(DTypeSig true "loadDataUniverse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "loadDataUniverse" ((PVar "mctx") (PVar "mid")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "aliasTable") (EListLit)))) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deAliasesBefore")))))))
(DTypeSig false "graphAliasRow" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))))
(DFunDef false "graphAliasRow" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "graphAliasRow") (EVar "d")))
(DFunDef false "graphAliasRow" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EListLit (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (ETuple (EVar "ps") (EVar "rhs")))))
(DFunDef false "graphAliasRow" (PWild) (EListLit))
(DData Private "GraphAliases" () ((variant "GraphAliases" (ConNamed (field "gaTable" (TyCon "AliasTable")) (field "gaLabels" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AuthorityParams"))))) (field "gaHome" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "graphAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "GraphAliases")))
(DFunDef false "graphAliases" ((PVar "decls")) (ERecordCreate "GraphAliases" ((fa "gaTable" (EApp (EVar "aliasTable") (EApp (EApp (EDictApp "flatMap") (EVar "graphAliasRow")) (EVar "decls")))) (fa "gaLabels" (EApp (EVar "tabNameIndex") (EApp (EApp (EDictApp "flatMap") (EVar "graphAliasLabels")) (EVar "decls")))) (fa "gaHome" (EVar "None")))))
(DTypeSig false "graphAliasLabels" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AuthorityParams")))))
(DFunDef false "graphAliasLabels" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "graphAliasLabels") (EVar "d")))
(DFunDef false "graphAliasLabels" ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "kinds")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EListLit (ETuple (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")) (EApp (EApp (EDictApp "flatMap") (EVar "authorityParamLabel")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))))
(DFunDef false "graphAliasLabels" (PWild) (EListLit))
(DTypeSig false "authorityParamLabel" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "AuthorityParams")))
(DFunDef false "authorityParamLabel" ((PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)))) (EListLit (ETuple (EVar "p") (ETuple (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o")) (EVar "pat")))))
(DFunDef false "authorityParamLabel" (PWild) (EListLit))
(DTypeSig false "aliasNormalDecl" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PCon "DAttrib" (PVar "a") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "a")) (EApp (EApp (EVar "aliasNormalDecl") (EVar "aliases")) (EVar "d"))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PAs "d" (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs"))) false))) (EVariantUpdate "DImpl" (EVar "d") ((fa "tys" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit))) (EVar "tys"))) (fa "reqs" (EApp (EApp (EMethodRef "map") (EApp (EVar "aliasNormalRequire") (EVar "aliases"))) (EVar "reqs"))))))
(DFunDef false "aliasNormalDecl" ((PVar "aliases") (PAs "d" (PRec "DInterface" ((rf "methods" (PVar "methods"))) false))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EVar "aliasNormalMethod") (EVar "aliases"))) (EVar "methods"))))))
(DFunDef false "aliasNormalDecl" (PWild (PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PCon "DFunDef" PWild PWild PWild PWild PWild PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PCon "DProp" PWild PWild PWild PWild PWild) (PCon "DTest" PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false) (PCon "DLetGroup" PWild PWild)))) (EVar "d"))
(DTypeSig false "aliasNormalRequire" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Require") (TyCon "Require"))))
(DFunDef false "aliasNormalRequire" ((PVar "aliases") (PAs "r" (PRec "Require" ((rf "requireArgs" (PVar "args"))) false))) (EVariantUpdate "Require" (EVar "r") ((fa "requireArgs" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit))) (EVar "args"))))))
(DTypeSig false "aliasNormalMethod" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod"))))
(DFunDef false "aliasNormalMethod" ((PVar "aliases") (PCon "IfaceMethod" (PVar "name") (PVar "ty") (PVar "body") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "name")) (EApp (EApp (EApp (EVar "tyAliasNormalForm") (EVar "aliases")) (EListLit)) (EVar "ty"))) (EVar "body")) (EVar "loc")))
(DTypeSig false "aliasOccurrencesOf" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "AliasOccurrence")))))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "aliasOccurrencesOf") (EVar "aliases")) (EVar "d")))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs"))) false)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "True"))) (EBinOp "++" (EVar "tys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "requireArgs"))) (EVar "reqs")))))
(DFunDef false "aliasOccurrencesOf" ((PVar "aliases") (PRec "DInterface" ((rf "methods" (PVar "methods"))) false)) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "IfaceMethod" PWild (PVar "ty") PWild PWild)) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "ty")))) (EVar "methods")))
(DFunDef false "aliasOccurrencesOf" (PWild PWild) (EListLit))
(DTypeSig false "aliasOccurrencesIn" (TyFun (TyCon "GraphAliases") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "AliasOccurrence"))))))
(DFunDef false "aliasOccurrencesIn" ((PVar "aliases") (PVar "whole") (PVar "ty")) (EMatch (ETuple (EApp (EApp (EVar "aliasExpansionStep") (EVar "aliases")) (EVar "ty")) (EVar "ty")) (arm (PTuple (PCon "Some" PWild) (PCon "TyApp" PWild PWild)) () (EListLit (ERecordCreate "AliasOccurrence" ((fa "aoWritten" (EVar "ty")) (fa "aoWhole" (EVar "whole")))))) (arm (PTuple PWild (PCon "TyApp" PWild PWild)) () (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" () false) (PVar "args")) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EVar "args"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EBinOp "::" (EVar "hd") (EVar "args")))))) (arm (PTuple PWild (PCon "TyFun" (PVar "a") (PVar "b"))) () (EBinOp "++" (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "a")) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "b")))) (arm (PTuple PWild (PCon "TyTuple" (PVar "ts"))) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False"))) (EVar "ts"))) (arm (PTuple PWild (POr (PCon "TyEffect" PWild PWild (PVar "t")) (PCon "TyNamed" PWild (PVar "t") PWild) (PCon "TyQual" (PVar "t") PWild PWild))) () (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "False")) (EVar "t"))) (arm (PTuple PWild (PCon "TyConstrained" (PVar "cs") (PVar "t"))) () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "True"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EVar "cs"))) (EApp (EApp (EApp (EVar "aliasOccurrencesIn") (EVar "aliases")) (EVar "whole")) (EVar "t")))) (arm (PTuple PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) () (EListLit))))
(DTypeSig true "stampGraphDecls" (TyFun (TyCon "DriveInputs") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyCon "DriveInputs") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "stampGraphDecls" ((PVar "inputs") (PVar "coreDecls0") (PVar "modules0")) (EBlock (DoLet false false (PVar "answers") (EApp (EVar "driveScopeAnswers") (EFieldAccess (EVar "inputs") "diScopeAnswers"))) (DoLet false false (PTuple (PVar "coreDecls") (PVar "modules")) (EApp (EApp (EApp (EVar "stampGraphTyOrigins") (EFieldAccess (EVar "answers") "saNamespace")) (EVar "coreDecls0")) (EVar "modules0"))) (DoLet false false (PVar "aliases") (EApp (EVar "graphAliases") (EBinOp "++" (EVar "coreDecls") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modules"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EVar "aliases") "gaTable") "atRows")) (ETuple (EVar "inputs") (EVar "coreDecls") (EVar "modules")) (EBlock (DoLet false false (PVar "occurrences") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasOccurrencesOf") (EVar "aliases"))) (EVar "decls"))))) (EVar "modules"))) (EVar "omEmpty"))) (DoExpr (ETuple (ERecordUpdate (EVar "inputs") ((fa "diAliasOccurrences" (EVar "occurrences")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "aliasNormalDecl") (EVar "aliases"))) (EVar "coreDecls")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EApp (EApp (EMethodRef "map") (EApp (EVar "aliasNormalDecl") (ERecordUpdate (EVar "aliases") ((fa "gaHome" (EApp (EVar "Some") (EVar "mid"))))))) (EVar "decls"))))) (EVar "modules")))))))))
(DTypeSig true "declEnvModulesFrom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModulesFrom" ((PVar "gctx") (PVar "k") (PVar "mods")) (EApp (EApp (EVar "withSiblingOrd") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EApp (EApp (EApp (EVar "declEnvRowsFrom") (EVar "gctx")) (EVar "k")) (EVar "mods"))))
(DTypeSig true "declEnvModule" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvModule" ((PVar "gctx") (PVar "k") (PVar "mid") (PVar "decls")) (ERecordCreate "DeclEnvModule" ((fa "demOrd" (EVar "k")) (fa "demId" (EVar "mid")) (fa "demDecls" (EVar "decls")) (fa "demPubDecls" (EApp (EVar "publicDataDecls") (EVar "decls"))) (fa "demKindEntries" (EApp (EApp (EApp (EVar "declKindEntriesPublicIn") (EVar "gctx")) (EListLit)) (EVar "decls"))) (fa "demSiblingOrd" (EVar "None")))))
(DTypeSig false "declEnvRowsFrom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "DeclEnvModule"))))))
(DFunDef false "declEnvRowsFrom" ((PVar "_gctx") PWild (PList)) (EListLit))
(DFunDef false "declEnvRowsFrom" ((PVar "gctx") (PVar "k") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "declEnvModule") (EVar "gctx")) (EVar "k")) (EVar "mid")) (EVar "decls")) (EApp (EApp (EApp (EVar "declEnvRowsFrom") (EVar "gctx")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "withSiblingOrd" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "DeclEnvModule")))))
(DFunDef false "withSiblingOrd" ((PList) (PVar "rows")) (EVar "rows"))
(DFunDef false "withSiblingOrd" ((PVar "siblings") (PVar "rows")) (EBlock (DoLet false false (PVar "ords") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "demId") (EFieldAccess (EVar "m") "demOrd")))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "siblingOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EFieldAccess (EVar "p") "spSubject") (EFieldAccess (EVar "p") "spSibling")))) (EVar "siblings"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "demId")) (EVar "siblingOf")) (arm (PCon "Some" (PVar "sib")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "sib")) (EVar "ords")) (arm (PCon "Some" (PVar "ord")) () (ERecordUpdate (EVar "m") ((fa "demSiblingOrd" (EApp (EVar "Some") (EVar "ord")))))) (arm (PCon "None") () (EVar "m")))) (arm (PCon "None") () (EVar "m"))))) (EVar "rows")))))
(DTypeSig false "declEnvOrdIndex" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "declEnvOrdIndex" ((PVar "acc") (PVar "modules")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "index") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demOrd")) (EMethodRef "index")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvReachIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declEnvReachIndex" ((PVar "mods")) (EApp (EApp (EApp (EVar "declEnvReachGo") (EApp (EApp (EVar "declEnvImportIndex") (EVar "mods")) (EVar "omEmpty"))) (EVar "mods")) (EVar "omEmpty")))
(DTypeSig false "declEnvOverlayIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit")))))
(DFunDef false "declEnvOverlayIndex" ((PVar "mods")) (EApp (EApp (EVar "omMapValues") (EVar "reverseL")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "overlayIndexRow")) (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig false "overlayIndexRow" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "DeclEnvModule") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))
(DFunDef false "overlayIndexRow" ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "overlayIndexDecl") (EVar "m"))) (EVar "acc")) (EFieldAccess (EVar "m") "demDecls")))
(DTypeSig false "overlayIndexDecl" (TyFun (TyCon "DeclEnvModule") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "Decl") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit")))))))
(DFunDef false "overlayIndexDecl" ((PVar "m") (PVar "acc") (PVar "d")) (EBlock (DoLet false false (PVar "bare") (EApp (EVar "overlayUnattributed") (EVar "d"))) (DoExpr (EMatch (EApp (EVar "overlayNamesOf") (EVar "bare")) (arm (PList) () (EVar "acc")) (arm (PVar "names") () (EBlock (DoLet false false (PVar "hit") (ERecordCreate "OverlayHit" ((fa "ohRow" (EVar "m")) (fa "ohPublic" (EApp (EVar "publicDataDecl") (EVar "d"))) (fa "ohDecl" (EVar "bare"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "a") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "hit") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "a"))))) (EVar "a")))) (EVar "acc")) (EVar "names")))))))))
(DTypeSig false "overlayUnattributed" (TyFun (TyCon "Decl") (TyCon "Decl")))
(DFunDef false "overlayUnattributed" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "overlayUnattributed") (EVar "d")))
(DFunDef false "overlayUnattributed" ((PVar "d")) (EVar "d"))
(DTypeSig false "overlayNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "overlayNamesOf" ((PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataCtors" (PVar "vs"))) false)) (EApp (EVar "dedup") (EBinOp "::" (EVar "tn") (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs")))))
(DFunDef false "overlayNamesOf" ((PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeCtor" (PVar "cn"))) false)) (EIf (EBinOp "==" (EVar "tn") (EVar "cn")) (EListLit (EVar "tn")) (EListLit (EVar "tn") (EVar "cn"))))
(DFunDef false "overlayNamesOf" (PWild) (EListLit))
(DTypeSig false "declEnvImportIndex" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declEnvImportIndex" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "declEnvImportIndex" ((PCons (PVar "m") (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "demId")) (EVar "acc")) (EApp (EApp (EVar "declEnvImportIndex") (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "declEnvImportIndex") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EDictApp "flatMap") (EVar "useModuleId")) (EFieldAccess (EVar "m") "demDecls"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declEnvReachGo" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvReachGo" ((PVar "edges") (PVar "modules") (PVar "acc")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "reach") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EApp (EVar "declEnvImportClosure") (EVar "edges")) (EVar "reach")) (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (ELit LUnit)) (EApp (EApp (EApp (EVar "omInsert") (EVar "preludeModuleId")) (ELit LUnit)) (EVar "omEmpty"))))) (EVar "reach")))) (EVar "acc")) (EVar "modules")))
(DTypeSig false "declEnvDefinerIndex" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "declEnvDefinerIndex" ((PVar "acc") (PVar "amb") (PList)) (ETuple (EVar "acc") (EVar "amb")))
(DFunDef false "declEnvDefinerIndex" ((PVar "acc") (PVar "amb") (PCons (PVar "m") (PVar "rest"))) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "modulePubDefiners") (EVar "acc")) (EFieldAccess (EVar "m") "demId")) (EFieldAccess (EVar "m") "demDecls"))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupDefinerPairs") (EVar "omEmpty")) (EVar "rows"))) (DoExpr (EApp (EApp (EApp (EVar "declEnvDefinerIndex") (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EApp (EVar "settledDefinerRows") (EFieldAccess (EVar "m") "demId")) (EVar "grouped")) (EVar "rows"))) (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "demId")) (EApp (EApp (EVar "ambiguousExportRows") (EFieldAccess (EVar "m") "demId")) (EVar "grouped"))) (EVar "amb"))) (EVar "rest")))))
(DTypeSig false "settledDefinerRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "settledDefinerRows" ((PVar "mid") (PVar "grouped") (PVar "rows")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "r")) (EVar "p")))) (EApp (EApp (EVar "settledPairs") (EVar "mid")) (EApp (EApp (EVar "definerPairsOf") (EApp (EVar "fst") (EVar "r"))) (EVar "grouped")))))) (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EVar "rows"))))
(DTypeSig false "settledPairs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "settledPairs" ((PVar "mid") (PVar "pairs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "mid")))) (EVar "pairs")) (arm (PList) () (EVar "pairs")) (arm (PVar "own") () (EVar "own"))))
(DTypeSig false "ambiguousExportRows" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ambiguousExportRows" ((PVar "mid") (PVar "grouped")) (EApp (EApp (EApp (EVar "ambigRowsOf") (EVar "mid")) (EVar "grouped")) (EApp (EVar "omKeys") (EVar "grouped"))))
(DTypeSig false "groupDefinerPairs" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "groupDefinerPairs" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "groupDefinerPairs" ((PVar "acc") (PCons (PTuple (PVar "n") (PVar "pair")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EVar "groupDefinerPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "pair"))) (EVar "acc"))) (EVar "rest"))) (arm (PCon "Some" (PVar "seen")) () (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EApp (EVar "fst") (EVar "pair"))) (EBinOp "==" (EApp (EVar "snd") (EVar "p")) (EApp (EVar "snd") (EVar "pair")))))) (EVar "seen")) (EApp (EApp (EVar "groupDefinerPairs") (EVar "acc")) (EVar "rest")) (EApp (EApp (EVar "groupDefinerPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "seen") (EListLit (EVar "pair")))) (EVar "acc"))) (EVar "rest"))))))
(DTypeSig false "ambigRowsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ambigRowsOf" ((PVar "mid") (PVar "grouped") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "definerPairsOf") (EVar "n")) (EVar "grouped"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "listLen") (EVar "pairs")) (ELit (LInt 2))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "fst") (EVar "p")) (EVar "mid")))) (EVar "pairs")))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pairs"))) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "definerPairsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "definerPairsOf" ((PVar "n") (PVar "grouped")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "grouped")) (arm (PCon "Some" (PVar "ps")) () (EVar "ps")) (arm (PCon "None") () (EListLit))))
(DTypeSig false "firstRowPerName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "firstRowPerName" (PWild (PList)) (EListLit))
(DFunDef false "firstRowPerName" ((PVar "seen") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EVar "seen")) (EApp (EApp (EVar "firstRowPerName") (EVar "seen")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "firstRowPerName") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (ELit LUnit)) (EVar "seen"))) (EVar "rest")))))
(DTypeSig false "modulePubDefiners" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "modulePubDefiners" ((PVar "before") (PVar "mid") (PVar "decls")) (EApp (EApp (EApp (EApp (EVar "moduleDefinersUnder") (EVar "ExportedView")) (EVar "before")) (EVar "mid")) (EVar "decls")))
(DTypeSig false "moduleDefinersUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "moduleDefinersUnder" ((PVar "view") (PVar "before") (PVar "mid") (PVar "decls")) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "mid") (EVar "n"))))) (EApp (EApp (EVar "topValueNamesUnder") (EVar "view")) (EVar "decls"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "row"))) (EVar "methods"))))) (EApp (EApp (EVar "reexportDefiners") (EVar "before")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls"))))))))
(DTypeSig false "reexportDefiners" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "reexportDefiners" ((PVar "before")) (EApp (EApp (EApp (EVar "carriedRows") (EVar "fst")) (EVar "namesWritten")) (EApp (EVar "reexportDefinersOf") (EVar "before"))))
(DTypeSig true "importerDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importerDefiners" ((PVar "gctx") (PVar "importer") (PVar "depId")) (EMatch (EApp (EApp (EApp (EVar "viewFor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcSibling")) (EVar "importer")) (EVar "depId")) (arm (PCon "ExportedView") () (EApp (EApp (EVar "graphPubDefiners") (EVar "gctx")) (EVar "depId"))) (arm (PCon "FullView") () (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value")) (DoExpr (EMatch (EApp (EVar "head") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "depId")))) (EFieldAccess (EVar "envs") "deModules"))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EApp (EApp (EApp (EApp (EVar "moduleDefinersUnder") (EVar "FullView")) (EFieldAccess (EVar "envs") "deDefiners")) (EVar "depId")) (EFieldAccess (EVar "m") "demDecls")))) (arm (PCon "None") () (EApp (EApp (EVar "graphPubDefiners") (EVar "gctx")) (EVar "depId")))))))))
(DTypeSig false "reexportDefinersOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "reexportDefinersOf" ((PVar "before") (PVar "path")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "definersIn") (EVar "before")) (EApp (EVar "useModId") (EVar "path")))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupDefinerPairs") (EVar "omEmpty")) (EVar "rows"))) (DoLet false false (PVar "byName") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EApp (EVar "fst") (EVar "r")) (EApp (EApp (EVar "definerPairsOf") (EApp (EVar "fst") (EVar "r"))) (EVar "grouped"))))) (EApp (EApp (EVar "firstRowPerName") (EVar "omEmpty")) (EVar "rows")))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "g")) (EVar "p")))) (EApp (EVar "snd") (EVar "g"))))) (EApp (EApp (EVar "importFormRows") (EVar "path")) (EVar "byName"))))))
(DTypeSig false "pubTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pubTopFnNames" ((PVar "decls")) (EApp (EApp (EVar "topFnNamesUnder") (EVar "ExportedView")) (EVar "decls")))
(DTypeSig false "topFnNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "topFnNamesUnder" ((PVar "view") (PVar "decls")) (EApp (EApp (EApp (EVar "valuesAmong") (EApp (EVar "declTopFnNames") (EVar "decls"))) (EVar "view")) (EVar "decls")))
(DTypeSig false "topValueNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "topValueNamesUnder" ((PVar "view") (PVar "decls")) (EBlock (DoLet false false (PVar "externs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ed")) (EFieldAccess (EVar "ed") "edName"))) (EApp (EVar "externDecls") (EVar "decls")))) (DoExpr (EApp (EApp (EApp (EVar "valuesAmong") (EBinOp "++" (EApp (EVar "declTopFnNames") (EVar "decls")) (EVar "externs"))) (EVar "view")) (EVar "decls")))))
(DTypeSig false "valuesAmong" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "valuesAmong" ((PVar "names") (PVar "view") (PVar "decls")) (EBlock (DoLet false false (PVar "wanted") (EApp (EApp (EVar "namesToSet") (EVar "names")) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "wanted")))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "decls")))))))
(DTypeSig true "tagModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Scheme")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "tagModuleExports" ((PVar "dictionaries") (PVar "standalones") (PVar "schemes")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "scheme"))) (ETuple (EVar "name") (ERecordCreate "ExportBinding" ((fa "xbScheme" (EVar "scheme")) (fa "xbStandalone" (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "standalones"))) (fa "xbExtern" (EVar "False")) (fa "xbDictionary" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "standalones")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "dictionaries"))))))))) (EVar "schemes")))
(DTypeSig true "publicModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))
(DFunDef false "publicModuleExports" ((PVar "dictionaries") (PVar "prog") (PVar "bindings")) (EApp (EApp (EApp (EApp (EApp (EVar "moduleBindingsUnder") (EVar "dictionaries")) (EVar "ExportedView")) (EApp (EVar "pubTopFnNames") (EVar "prog"))) (EVar "prog")) (EVar "bindings")))
(DTypeSig true "privateModuleExports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))))
(DFunDef false "privateModuleExports" ((PVar "dictionaries") (PVar "prog") (PVar "bindings") (PVar "own")) (EBlock (DoLet false false (PVar "exported") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "exported"))))) (EApp (EApp (EApp (EApp (EApp (EVar "moduleBindingsUnder") (EVar "dictionaries")) (EVar "FullView")) (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "prog")) (EVar "bindings"))))))
(DTypeSig true "noExportsSeen" (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))
(DFunDef false "noExportsSeen" () (ETuple (EVar "omEmpty") (EVar "omEmpty")))
(DTypeSig true "siblingDepEnv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding"))))))))
(DFunDef false "siblingDepEnv" ((PVar "prev") (PVar "mid") (PTuple (PVar "depEnv") (PVar "fullEnv"))) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "subjectOf") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "prev") "mcGraph") "config") "value") "tcSibling")) (EVar "mid"))) (ELam ((PVar "subject")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "subject")) (EVar "fullEnv"))) (ELam ((PVar "rows")) (EApp (EVar "Some") (ETuple (EVar "subject") (EVar "rows")))))))) (DoExpr (EMatch (EVar "full") (arm (PCon "Some" (PTuple (PVar "subject") (PVar "rows"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "subject")) (EVar "rows")) (EVar "depEnv"))) (arm (PCon "None") () (EVar "depEnv"))))))
(DTypeSig false "moduleBindingsUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleBindings") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ExportBinding")))))))))
(DFunDef false "moduleBindingsUnder" ((PVar "dictionaries") (PVar "view") (PVar "fns") (PVar "prog") (PVar "bindings")) (EBlock (DoLet false false (PVar "standalones") (EApp (EApp (EVar "omRestrict") (EVar "fns")) (EFieldAccess (EVar "bindings") "mbStandaloneSchemes"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "edName"))) (EApp (EVar "externDecls") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "binding"))) (ETuple (EVar "name") (EVariantUpdate "ExportBinding" (EVar "binding") ((fa "xbExtern" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "externs")))))))) (EApp (EApp (EApp (EVar "tagModuleExports") (EVar "dictionaries")) (EVar "standalones")) (EApp (EApp (EVar "restrictedPairs") (EApp (EApp (EVar "valueNamesUnder") (EVar "view")) (EVar "prog"))) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EVar "bindings") "mbSchemes"))) (EVar "omEmpty"))))))))
