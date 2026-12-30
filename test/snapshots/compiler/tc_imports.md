# META
source_lines=663
stages=DESUGAR,MARK
# SOURCE
-- tc_imports: what a module's import declarations bring into its check: the declarations whose
-- constructors an import binds (`importedCtorTypeDecls`) and their registration over the data the
-- earlier modules published (`registerImportOverlay`), the module and exported name each
-- imported value is defined under (`importDefinersOf`), and the contexts of the imported schemes
-- (`importedSchemeOblEntries`), each keyed by the name this module writes.
--
-- Spec: DICT section 4.2, section 7.1; SHADOW L2 (an alias binds no bare name).
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.

import frontend.ast.{
  ConPayload(..), Decl(..), Ident, Ns(..), TyConOrigin(..), UseMember(..),
  UsePath(..), Variant(..), mkIdent
}
import frontend.visibility.{explicitOverWild, useModId, writtenImportsOf}
import support.ordmap.{omEmpty, omHasKey, omLookup, OrdMap}
import support.util.{filterList, orElseOpt, preludeModuleId}
import types.registry.{SpellingPop, spInsert, spLookupIdent}
import types.repr.{Scheme, VecObl}
import types.tc_decls.{
  addFieldOwners, importerDefiners, isAliasDecl, recordDeclKinds, registerData,
  rejectCyclicAliases
}
import types.tc_decls_variance.{seedParamPolarityFixpointScoped}
import types.tc_env.{
  addCtor, declEnvRowVisible, declEnvSiblingSees, declEnvVisibleTo,
  declTopFnNames, importedBindings, namesToSet, publicDataDecl
}
import types.tc_infer_records.{recordFieldNames}
import types.tc_mark.{preludeDictNamesIn}
import types.tc_scope.{declCtorNamed, resolveMemberRows, schemeOblEntriesFor}
import types.tc_types.{
  DeclEnvModule(..), DeclEnvs(..), DynCtx(..), GraphCtx(..), ModuleCtx(..),
  OverlayHit(..), QualTable, RecordInfo, TcEnv(..)
}

-- ── import-scoped constructor overlay ─────────────────────────────────────────
-- The `data`/`newtype` decls (from the surrounding universe pool) whose
-- CONSTRUCTORS this module binds by name, read from its own DUse decls.  They carry
-- into the module's tables what the published populations lack: a type alias, a
-- `newtype`, and the private data a test sibling sees of its subject.
--
-- A `UseGroup` member contributes its owning decl when EITHER
--   (a) it carries the `(..)` flag and names the decl's TYPE (`import m.{T(..)}`); or
--   (b) it names one of the decl's constructors (`import m.{T, C}` — and, because a
--       record's sole variant carries the type's own name, `import m.{Cfg}` for a
--       `data Cfg = { … }`).
--
-- Rule (b) is a CONSTRUCTOR-name test, not a "not a type name" test, and the
-- difference is observable.  A member spelled like a TYPE contributes nothing only when
-- no decl of `mid` happens to have a constructor of that spelling; if one does, the
-- member matches by rule (b) and that SIBLING decl is overlaid.  Measured: pmod with
-- `data Wrap = T Int`, `import pmod.{T, pf}`, and a local `data Loc = T String` —
-- pinned as `test/llvm_fixtures_modules/ctor_scope_type_only_sibling_decl/`.
--
-- That contribution is harmless: its rows are the sibling's own.
--
-- The pool lookup is IDENTITY-scoped, not bare-name.  The pool is the WHOLE
-- universe, so a bare type name could answer with another module's declaration.
-- `declOwnedBy` compares the decl's own identity against
-- `OriginModule <this import's module id>`; `useModId` yields exactly the loader
-- mid that `stampDeclOrigins` stamped with.
--
-- PERF (issue #154) — the real bound, stated for the WORK and not just the RESULT.
-- The RESULT is bounded by import count x per-module public decl count: at most one
-- overlay decl per UseGroup member, and — since `wildOverlayDecls` — the wildcard-named
-- module's whole published row per `UseWild`.  It is still a per-module VIEW (the row is
-- the envelope's own memoized `demPubDecls`, not a copy), never a per-module rebuild of
-- the global universe.  A module importing no constructors AND no wildcard overlays
-- NOTHING and stays byte-identical.  A bare `import mod` (UseName) still contributes no
-- overlay: the bare form binds no ctors at all, so no ctor occurrence in the reader can
-- mean that module's declaration by that import.  A wildcard `import mod.*` does
-- contribute: every decl the module publishes is in scope by construction.
--
-- The WORK is bounded by members x hits, not members x pool: each member is looked up
-- in `deOverlayIdx`, the graph's name → declaring-decls index built once per drive
-- (`declEnvOverlayIndex`), and only the decls spelled like the member are folded
-- (see `findOverlayDecl`).  Scanning the pool per member made this the largest
-- O(modules x universe) term of a multi-module `check`.
--
-- The pool is not a materialised accumulator (which would carry no record of which module
-- contributed what, and no key beyond list position).  It is the whole-graph envelope
-- (`DeclEnvs.deModules`, stage K) read at the READER'S OWN ORDINAL through
-- `declEnvRowVisible`, i.e. through `declEnvVisibleTo`'s two conjuncts.  `cur` is
-- `declEnvsOrdOf mid` for the module being checked — a LOADER-derived identity, not a
-- spelling re-derived from import syntax, which is what makes it survive the emit path
-- (see the call site in `checkBodyImpl`).
--
-- The pool includes one row an accumulator over strictly earlier modules would not: the
-- READER'S OWN module.  `declEnvVisibleTo` admits it, privately, because `entryOrd == cur`
-- short-circuits the publicity conjunct.  That is the ruled predicate and it is
-- deliberately not special-cased away here.  Its reach is bounded: `ocOwnedType`/`ocOwnedCtor`
-- are scoped by `declOwnedBy mid` where `mid` comes from a `DUse` path, and no module
-- imports itself, so an own-module decl can only ever fill the `ocBareType` fallback — LAST
-- in a FIRST-wins walk, so it can only add a candidate where every earlier row supplied
-- none, never displace one.
-- The order of the result decides nothing: every table that reads it keys a
-- constructor by its declaration.
export
importedCtorTypeDecls : List Decl -> Int -> DeclEnvs -> List Decl
importedCtorTypeDecls unitDecls cur envs =
  flatMap (importOverlayDecls cur envs) unitDecls

-- One import's overlay rows.  A module alias import adds only the decls of the
-- aliased module the reader at ordinal `cur` sees beyond the `publicDataDecl`s the
-- populations already hold, which is what a test sibling sees of its subject's
-- private and newtype types.  For any other reader the visible row is the public
-- projection and an alias adds nothing.
importOverlayDecls : Int -> DeclEnvs -> Decl -> List Decl
importOverlayDecls cur envs x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DUse _ (p@(UseGroup _ ms)) _) =
      flatMap (memberOverlayDecl cur envs.deOverlayIdx (useModId p)) ms
    go (DUse _ (p@(UseWild _)) _) =
      wildOverlayDecls cur envs.deModules (useModId p)
    go (DUse _ (p@(UseAlias _ _)) _) =
      filterList
        (d => not (publicDataDecl d))
        (wildOverlayDecls cur envs.deModules (useModId p))
    go _ = []

-- A wildcard import's overlay: EVERY decl the named module publishes, as the reader at
-- ordinal `cur` may see it.  A wildcard names no member, so there is nothing to look up
-- by name — the whole published row IS the answer, and one row is all a module id can
-- have (`deOrdIndex` keys rows by `demId`), hence the stop at the first match.
--
-- `declEnvRowVisible`, NEVER `m.demDecls`.  The visible projection is what confines
-- this to `publicDataDecl`s — public `DData`/`DInterface`/`DImpl`/`DTypeAlias` — and
-- `DNewtype`'s ABSENCE from that predicate is deliberate (see `publicDataDecl`): reading
-- `demDecls` here would leak a wildcard-imported module's PRIVATE and NEWTYPE
-- constructors across the module boundary, draining #1311/#1305 in the loud→silent
-- direction, i.e. a severity INCREASE.  A wildcard-imported `newtype`'s ctors are
-- consequently NOT overlaid; that is the ruled behaviour, not an oversight.
--
-- The private branch of `declEnvRowVisible` (`entryOrd == cur`, the reader's own row) is
-- UNREACHABLE from here for the reason the pool note above already gives: `mid` comes
-- from a `DUse` path, and no module imports itself.
--
-- PERF: this returns the row's OWN memoized `demPubDecls` list — no filtered copy is
-- materialised, per `declEnvRowVisible`'s zero-allocation contract.  It does move the
-- RESULT bound: see the `the real bound` note above.
wildOverlayDecls : Int -> List DeclEnvModule -> String -> List Decl
wildOverlayDecls cur xs0 mid = go xs0
  where
    go [] = []
    go (m :: rest) = if m.demId == mid then declEnvRowVisible cur m else go rest

-- One member's overlay decl.  The bare-name fallback is kept for the `(..)` spelling
-- ALONE, so no overlay that fired on the bare name is lost where the identity cannot
-- match — a RE-EXPORTED type's decl names the ORIGINAL module, not the re-exporter
-- this import path names.  The (b) spellings are new, so they get no fallback: an
-- unscoped guess there would be the load-order coin flip this unit is removing.
-- (The fallback is collected in the same fold as the two identity-scoped
-- candidates; see `findOverlayDecl`.)
memberOverlayDecl : Int ->
  OrdMap (List OverlayHit) ->
  String ->
  UseMember ->
  List Decl
memberOverlayDecl cur idx mid (UseMember n ctors _ _) =
  match findOverlayDecl mid n ctors cur idx
    Some d => [d]
    None => []

-- The pool decl DECLARED BY `mid` that this member names.
--
-- TWO PASSES, not one first-match, and the order between them is the point.  A
-- module may declare BOTH a type `T` and, in an earlier decl, a constructor spelled
-- `T` (`data Wrap = T Int` above `data T = A | B`).  For `import m.{T(..)}` the member
-- means the TYPE — `(..)` is what makes it a type spelling — so the type-name match
-- must be tried over the WHOLE pool before any constructor-name match is considered.
--
-- A single first-match pass that accepted `variantNamed n vs || ctors && tn == n`
-- shipped and was wrong: `import m.{T(..)}` selected `Wrap` (whose ctor is `T`), so
-- `T`'s own `A`/`B` were never overlaid and a universe collision on `A` won instead —
-- `Type mismatch: T vs Other`.  `declOwnedBy` had removed the CROSS-module first-match
-- hazard; this WITHIN-module one is what `variantNamed` newly made reachable.  Pinned
-- by `test/llvm_fixtures_modules/ctor_scope_ctors_prefer_type_name/`.
--
-- The constructor pass is still the fallback for `(..)`, not dead: `import m.{C(..)}`
-- where `C` is a constructor and not a type name of `m` keeps its constructor meaning.
--
-- The three candidates are collected in one fold over the decls spelled `n`
-- (`deOverlayIdx`), in pool order, so first-wins per candidate is what a walk of the
-- whole pool would find: every other decl names neither a type nor a constructor `n`
-- and leaves the accumulator unchanged.
findOverlayDecl : String ->
  String ->
  Bool ->
  Int ->
  OrdMap (List OverlayHit) ->
  Option Decl
findOverlayDecl mid n ctors cur idx =
  overlayChoice
    ctors
    (overlayHits
      mid
      n
      ctors
      cur
      noOverlayCandidates
      (optionOr [] (omLookup n idx)))

-- The declaration a member names, among the candidates for it.
export
overlayChoice : Bool -> OverlayCandidates -> Option Decl
overlayChoice ctors found =
  if ctors then
    orElseOpt (orElseOpt found.ocOwnedType found.ocOwnedCtor) found.ocBareType
  else
    found.ocOwnedCtor

public export data OverlayCandidates = OverlayCandidates {
  ocOwnedType : Option Decl,
  ocOwnedCtor : Option Decl,
  ocBareType : Option Decl,
}

export
noOverlayCandidates : OverlayCandidates
noOverlayCandidates = OverlayCandidates {
  ocOwnedType = None,
  ocOwnedCtor = None,
  ocBareType = None,
}

-- The three first-wins candidates, in the precedence order `overlayChoice`
-- applies:
--
--   ownedType — first decl DECLARED BY `mid` whose TYPE name is `n`   (the `(..)` rule)
--   ownedCtor — first decl DECLARED BY `mid` with a CONSTRUCTOR named `n`  (rule (b))
--   bareType  — first decl of ANY owner whose TYPE name is `n`  (the `(..)` fallback,
--               a by-name lookup: a RE-EXPORTED type's decl names the
--               ORIGINAL module, so no identity-scoped pass can ever match it)
--
-- Each is recorded independently, so a decl can fill two of them at once (a
-- record's sole variant carries the type's own name).  The fold stops once the
-- candidate `findOverlayDecl` reads is filled: `ocOwnedType` with `(..)`, `ocOwnedCtor`
-- without.  A hit counts only where `declEnvRowVisible` would show its decl to the
-- reader at `cur`.
overlayHits : String ->
  String ->
  Bool ->
  Int ->
  OverlayCandidates ->
  List OverlayHit ->
  OverlayCandidates
overlayHits mid n ctors cur acc0 hits0 = go acc0 hits0
  where
    go acc [] = acc
    go acc (h :: rest) =
      let acc2 =
        if overlayHitVisible cur h then
          overlayScanOne mid n acc h.ohDecl
        else
          acc
      if overlayDecided ctors acc2 then acc2 else go acc2 rest

-- `declEnvRowVisible`'s choice of projection, for one decl of the row: the whole row
-- to the row's own module and its test sibling, the public projection to a later
-- module, nothing to an earlier one.
overlayHitVisible : Int -> OverlayHit -> Bool
overlayHitVisible cur h =
  let m = h.ohRow
  declEnvVisibleTo cur m.demOrd False
    || declEnvSiblingSees cur m
    || declEnvVisibleTo cur m.demOrd True && h.ohPublic

overlayDecided : Bool -> OverlayCandidates -> Bool
overlayDecided ctors found =
  if ctors then isSome found.ocOwnedType else isSome found.ocOwnedCtor

overlayScanOne : String ->
  String ->
  OverlayCandidates ->
  Decl ->
  OverlayCandidates
overlayScanOne mid n acc decl0 = go decl0
  where
    go (DAttrib _ d) = go d
    go (d@(DData { dataName = tn, dataOrigin = o })) =
      overlayNote mid n tn o d acc
    go (d@(DNewtype { newtypeName = tn, newtypeOrigin = o })) =
      overlayNote mid n tn o d acc
    go _ = acc

-- Name tests first, identity second.  `tn == n` / `declCtorNamed` compare fields
-- already in hand; `declOwnedBy` mints an identity on both sides, so it runs only for
-- a decl that names `n`.  The index hands this only such decls, but a decl listed
-- under its constructor name still fails `tn == n`, and the order keeps the mint
-- off that path.
overlayNote : String ->
  String ->
  String ->
  TyConOrigin ->
  Decl ->
  OverlayCandidates ->
  OverlayCandidates
overlayNote mid n tn o d acc =
  let hitType = tn == n
  let hitCtor = declCtorNamed n d
  if hitType || hitCtor then
    let owned = declOwnedBy mid tn o
    OverlayCandidates {
      ocOwnedType =
        if hitType && owned then
          orElseOpt acc.ocOwnedType (Some d)
        else
          acc.ocOwnedType,
      ocOwnedCtor =
        if hitCtor && owned then
          orElseOpt acc.ocOwnedCtor (Some d)
        else
          acc.ocOwnedCtor,
      ocBareType =
        if hitType then orElseOpt acc.ocBareType (Some d) else acc.ocBareType,
    }
  else
    acc

-- Does this decl's DECLARATION identity name module `mid`?  Both sides go through
-- `mkIdent`, so an ABSENT identity matches NOTHING — not even another absence.  That
-- polarity is deliberate: this answers a LOOKUP, where a
-- miss is recoverable (the universe fallback stands, i.e. today's behaviour) and a
-- false hit would silently overlay the wrong module's constructors.  It is why `mid`
-- being `""` (the I6.3 "origin not recorded" sentinel, which `identOriginOf` refuses)
-- cannot pair with an `OriginUnresolved` decl.
declOwnedBy : String -> String -> TyConOrigin -> Bool
declOwnedBy mid tyName o = match mkIdent NsType (OriginModule mid) tyName
  Some want => mkIdent NsType o tyName == Some want
  None => False

-- The Module arm's import overlay, registered over [env] without elaborating a
-- second time what the populations already hold.  A public data declaration is
-- elaborated once, by `appendDataUniverse` at the end of its own module's arm, and
-- an importer reads that payload back by declaration identity.  The overlay's other
-- decls (aliases, newtypes, attributed or private data, a declaration with no
-- identity) are registered exactly as `registerAllData` registers them.
--
-- A served declaration skips `recordDeclKinds` and `registerVariants`' kind, atom
-- and variance rows: it is public data of an earlier module, so stage K's seed
-- (`declEnvSeedDataUniverse`) already holds those rows under the same identity keys.
-- Its field-owner keys are still added, as `registerRecordInfoKeyed` adds them.
-- [prog] is the reading module's own declarations.
export
registerImportOverlay : TcEnv -> List Decl -> List Decl -> TcEnv
registerImportOverlay env prog overlay =
  seedParamPolarityFixpointScoped env.teDyn.dcModule overlay overlay
  let ctorPop = env.teDyn.dcModule.mcGraph.crossRun.universeCtorPop.value
  let recordPop = env.teDyn.dcModule.mcGraph.crossRun.universeRecordPop.value
  let served = map (d => (d, overlayCachedRows ctorPop recordPop d)) overlay
  recordDeclKinds
    env.teDyn.dcModule
    (filterMap (p => if isNone (snd p) then Some (fst p) else None) served)
  let env1 =
    fold
      (e p => if isAliasDecl (fst p) then registerData e (fst p) else e)
      env
      served
  -- Cycles out before any field elaborates, as in `registerDeclsAliasesFirst`.
  rejectCyclicAliases env.teDyn.dcModule prog
  fold
    (e p => match snd p
      None => if isAliasDecl (fst p) then e else registerData e (fst p)
      Some rows => registerCachedRows e rows)
    env1
    served

-- A data declaration served from the populations: its declaring module, its name
-- and its constructors, in variant order.
data ServedData = ServedData TyConOrigin String (List CachedCtor)

-- The cached constructor schemes and record infos of [d], in variant order, when
-- every one of its constructors has a population row under its own identity; any
-- miss declines for the whole declaration.  Only `DData` has rows to serve, and
-- declining is never wrong: a declined decl is registered by `registerData`,
-- which is where a new `Decl` constructor has to be decided, so the final
-- clause covers every other constructor rather than naming each.
overlayCachedRows : SpellingPop Scheme ->
  SpellingPop RecordInfo ->
  Decl ->
  Option ServedData
overlayCachedRows ctorPop recordPop (DData { dataName, dataCtors, dataOrigin, ... }) =
  map
    (ServedData dataOrigin dataName)
    (cachedVariantRows ctorPop recordPop dataOrigin dataCtors)
overlayCachedRows _ _ _ = None

-- One served constructor: its declared name, its scheme, and its record when its
-- fields are named.
data CachedCtor = CachedCtor String Scheme (Option RecordInfo)

cachedVariantRows : SpellingPop Scheme ->
  SpellingPop RecordInfo ->
  TyConOrigin ->
  List Variant ->
  Option (List CachedCtor)
cachedVariantRows ctorPop recordPop o xs0 = go xs0
  where
    go [] = Some []
    go ((Variant cn payload) :: rest) = do
      ident <- mkIdent NsCtor o cn
      s <- spLookupIdent ident cn ctorPop
      ri <- cachedRecordRow recordPop ident cn payload
      later <- go rest
      Some (CachedCtor cn s ri :: later)

-- A named-field variant's cached `RecordInfo`, `None` when the population lacks
-- it; a positional variant has none to look up.
cachedRecordRow : SpellingPop RecordInfo ->
  Ident ->
  String ->
  ConPayload ->
  Option (Option RecordInfo)
cachedRecordRow recordPop ident cn (ConNamed _ _) =
  map Some (spLookupIdent ident cn recordPop)
cachedRecordRow _ _ _ _ = Some None

registerCachedRows : TcEnv -> ServedData -> TcEnv
registerCachedRows env0 (ServedData o tyName ctors) =
  fold
    (env (CachedCtor cn s ri) =>
      each (registerCachedRecord env.teDyn.dcModule o tyName cn) ri
      addCtor env o tyName cn s)
    env0
    ctors

registerCachedRecord : ModuleCtx ->
  TyConOrigin ->
  String ->
  String ->
  RecordInfo ->
  Unit
registerCachedRecord mctx o tyName key ri =
  mctx.mcCells.recordPopRef :=
    spInsert
      (mkIdent NsCtor o key)
      key
      tyName
      ri
      mctx.mcCells.recordPopRef.value
  mctx.mcCells.fieldOwnersRef :=
    addFieldOwners key (recordFieldNames ri) mctx.mcCells.fieldOwnersRef.value

-- ── the local-spelling → DEFINER map, for EVERY import form ─────────────────────
-- This is the ONE representation the dict-arity identity seam resolves through:
-- `qualConstraintKey` turns a name into a `(definer, origin)` key with it, and
-- `hasImportDefiner` reads the same rows to decide that a qual MISS means "genuinely
-- unconstrained in its source module" rather than "look in the source-blind bare
-- table".  Every reader of that decision — `declaredConstraintFor`,
-- `declaredConstraintIds`, the pinned-var guard — takes its answer from here, and
-- none of them knows which import FORM produced a row.  So the forms are normalized
-- here, once, and a form whose rows are missing is not a gap in one arm: it is a
-- silent fall-through to bare-name first-match for that whole spelling.
--
-- `import m.*` must contribute rows.  `importedBindings` answers `None` for `UseWild`
-- because a wildcard's member list cannot be read off the `DUse` decl alone — it is every
-- public top-level binding the DEPENDENCY declares — so a walk over `DUse` decls alone
-- skips it and every wildcard-imported name falls to the bare table.  The bare table is
-- wrong on both sides of a same-name collision (a foreign constrained row sizes the define
-- AND the call), so the two errors cancel and the spelling looks correct; but once
-- `selfDeclArities` answers the DEFINE side by identity, the call side on the bare table
-- applies a dict its callee no longer abstracts — `E-NOT-A-FUNCTION: applied non-function:
-- <dict:>` on ordinary 3-line stdlib programs, in both import orders, behind a `check` that
-- exits 0.  An arm of this seam with no rows is a defect even when the other arm's rows
-- are right.
--
-- The graph is what supplies the missing member list, and it is already built and
-- already keyed by module id: `declEnvsRef.deModules`.  On the Flat/loader-less paths
-- that envelope is EMPTY, so the wildcard rows are empty and this is byte-identically
-- today's behaviour.
--
-- Order and shadowing.  Named-form rows come FIRST (every reader is first-match), and a
-- wildcard row is dropped when the name is already spoken for: by a named import in
-- this module (`import core.{…}` included), or by this module's OWN top-level
-- declaration, which shadows the wildcard binding and whose arity `selfDeclArities`
-- answers from its own qual row.
--
-- The supply side does not enumerate.  Separate walks for the named and the wildcard form,
-- each deciding for itself what a dependency "makes available", answer with the names a
-- dependency DECLARES, so a name it RE-EXPORTS (`export import u.{pick}` /
-- `export import u.*`, at any depth) would get no row and fall to the source-blind bare
-- table — the same `E-NOT-A-FUNCTION: applied non-function: <dict:>` on a well-typed
-- program, one hop further out.  The rows are DERIVED: `graphPubDefiners` answers "what
-- does module m export, and who DEFINED each of those names" (declared publics, plus
-- re-exports resolved through the same predicate, transitively), and `importFormRows` — the
-- one admission predicate, shared with `importFormSchemes` — answers "which of those does
-- this import form admit, under which local key".  A form or a re-export shape this seam
-- has never seen is covered by construction, not by a case.
--
-- The payload is a PAIR: `(definer module, origin name at the definer)`,
-- because an IMPORTER can rename a re-exported member (`import r1.{pick as pk}` — an
-- ordinary import with an as-alias on a name that happens to be re-exported).  A
-- RE-EXPORT hop itself cannot rename: `export import u.{pick as pk}` is a hard parse
-- error (`frontend/parse_imports.mdk`), so that is not the motivating shape.  The qual tables are
-- keyed `(definer, ORIGINAL exported name)`, so carrying only the definer would key them
-- with the local spelling, MISS, and — via `hasImportDefiner` — read that miss as
-- "genuinely unconstrained", silently dropping the callee's dict.  Both halves of the
-- key come out of one derivation; they cannot disagree.
--
-- Of the imports, only those the source wrote give rows (`writtenImportsOf`).  The method import
-- that `deAliasMethodImports` puts beside each `import m as A` names every method `m`
-- declares, and an alias binds no bare name (docs/spec/SHADOW-SEMANTICS.md L2).  A row
-- for it would name `m` as the definer of this module's own function of that name, and
-- `hasImportDefiner` would then read the function's missing entry under `m` as
-- "unconstrained" and pass its call no dictionary.
export
importDefinersOf : GraphCtx ->
  String ->
  List Decl ->
  List (String, (String, String))
importDefinersOf gctx mid prog0 =
  let prog = writtenImportsOf prog0
  let defs = importerDefiners gctx mid
  let named = useAdmittedRows defs False prog
  let taken = namesToSet (map fst named ++ declTopFnNames prog) omEmpty
  named
    ++ filterList
      (e => not (omHasKey (fst e) taken))
      (useAdmittedRows defs True prog)
    ++ preludeDefinerRows gctx mid

-- The implicit prelude's tier: a row for each constrained prelude function the scope of
-- [mid] binds, so no written import or own declaration of the name competes with it.
-- Without the row, a call reads the source-blind bare table, where any module of the
-- graph that exports a constrained function of that name answers first, imported or not.
-- An unconstrained prelude function needs no row: no call to it takes a dictionary.
preludeDefinerRows : GraphCtx -> String -> List (String, (String, String))
preludeDefinerRows gctx mid = match gctx.markSetsRef.value
  Some ms if mid /= preludeModuleId =>
    map (n => (n, (preludeModuleId, n))) (preludeDictNamesIn ms mid)
  _ => []

-- one precedence TIER of the walk above — [wild] selects the wildcard-form rows or the
-- named-form rows.  This is a precedence split, not a re-enumeration of the forms:
-- WHICH names a form admits is `importFormRows`' answer in both tiers.  [defs] is the
-- importing module's `importerDefiners`.
useAdmittedRows : (String -> List (String, (String, String))) ->
  Bool ->
  List Decl ->
  List (String, (String, String))
useAdmittedRows defs wild xs0 = go xs0
  where
    go [] = []
    go ((DAttrib _ d) :: rest) = go [d] ++ go rest
    go ((DUse _ path _) :: rest) = useDefinerRows defs wild path ++ go rest
    go (_ :: rest) = go rest

-- A written import of `core` is an explicit provenance like any other; the implicit
-- prelude, which no `DUse` names, is `preludeDefinerRows`.
--
-- Rows are keyed by the LOCAL name, because that is the name the call site writes: under
-- a member alias (`import m.{a as b}`) the call site says `b`.  A whole-module alias
-- (`import m as A`) binds no bare local and contributes no row here; its dotted call
-- sites resolve through `aliasConstraintEntries`' alias-local rows instead.
useDefinerRows : (String -> List (String, (String, String))) ->
  Bool ->
  UsePath ->
  List (String, (String, String))
useDefinerRows defs wild path =
  let depId = useModId path
  match importedBindings path
    None => if wild then defs depId else []
    Some bindings =>
      if wild then
        []
      else
        flatMap (memberDefinerRow depId (defs depId)) bindings

-- resolve ONE named member against the dependency's export table.  The fallback is the
-- load-bearing part: on the Flat / loader-less drivers `deModules` is EMPTY, so the
-- table is silent about every dependency, and a named import must keep contributing its
-- row (attributed to the SPELLED module, which is what it contributed before this
-- derivation existed) rather than vanish.  The wildcard form has no such fallback — it
-- cannot enumerate without the graph.
memberDefinerRow : String ->
  List (String, (String, String)) ->
  (String, String) ->
  List (String, (String, String))
memberDefinerRow depId pubs (origin, local) =
  match resolveMemberRows (origin, local) pubs
    [] => [(local, (depId, origin))]
    rows => rows

-- #739 fix follow-up: local-import-name → ORIGINAL exported name.  `importedBindings`
-- yields (origin, local) pairs, so an aliased member `{x as y}` gives (y ↦ x) and a plain
-- `{f}` gives (f ↦ f).  qualConstraintFor keys the (source, name) qual tables by the ORIGIN,
-- not the surface alias — the tables are attributed under the DEFINING name — so a constrained
-- aliased import (`hash_map.{set as hmSet}`) resolves its `Hash`/`Eq` dict instead of being
-- misclassified as unconstrained and short-circuited (which DROPPED the dict → dispatch panic).
--
-- This is a PROJECTION of `importDefinersOf`'s rows rather than its own
-- `DUse` walk.  Two walks over the import forms could disagree about which rows exist —
-- and a `(definer, origin)` key assembled from two disagreeing walks is exactly the
-- silent misroute this seam pays for.  `definerRowsOf` is its sibling projection; both
-- take the SAME rows, computed once at the single write site.
export
originRowsOf : List (String, (String, String)) -> List (String, String)
originRowsOf rows = map (e => (fst e, snd (snd e))) rows

export
definerRowsOf : List (String, (String, String)) -> List (String, String)
definerRowsOf rows = map (e => (fst e, fst (snd e))) rows

-- ── import aliasing: re-key the dict-arity / dict-iface tables ───────────────────
-- Both tables (funConstraintsRef, funConstraintIfacesRef) are keyed by the name a CALL
-- SITE writes.  An alias makes that name differ from the definition's, so without this
-- an aliased constrained callee gets zero dict routes and under-applies.  Generic over
-- the payload so the arity table (List Int) and the iface table (List String) share it.
--
-- [qual] is the (definerMid, name)-keyed table, which is what makes this exact: an
-- entry is copied only when its DEFINER is the very module the alias names.
-- #1114 (#845): THIS module's imported bindings' SCHEME CONTEXTS, keyed by the local
-- spelling the importer writes.  Structurally the sibling of `aliasConstraintEntries`
-- below — same `DUse` walk, same "copy an entry only when its DEFINER is the very module
-- this import names" precision, and the payload is likewise taken from the
-- `(definerMid, name)`-keyed qual table.
--
-- TWO deliberate differences from `aliasConstraintEntries`, both because that function
-- serves the DICT-ARITY tables on the emit path and this one serves the CHECK-time
-- obligation channel:
--   * it has a `UseWild` arm.  `aliasConstraintEntries` needs none — on the emit path a
--     wildcard-imported name keeps its own spelling and `funPredicateSlotsRef` is re-seeded
--     from the bare `crossModuleFunPredicateSlotsRef` accumulator, which already covers it.
--     The check path has no such bare re-seed (that ref is the emit path's), so without
--     this arm `import m.*` would be the one spelling that still dropped the obligation.
--   * it emits the UNALIASED member of a `UseGroup` too (`useMemberLocal`, not
--     `useMemberAlias`), because plain `import m.{f}` is the common spelling and is
--     exactly what #845 pins.
--
-- Kept SEPARATE from `aliasConstraintEntries` rather than generalizing it. Adding a
-- `UseWild` arm there would change what `funPredicateSlotsRef` holds on the emit path, i.e.
-- dict-passing arity — a different judgment, with a different blast radius, reached from
-- here only by the coincidence that both read the same qual-table shape.
--
-- The rows follow `explicitOverWild`, as the seed's schemes do: a name an explicit
-- import binds takes its context from that import, and has none here when that
-- import's binding is unconstrained, whatever a wildcard's same-named export carries.
export
importedSchemeOblEntries : List Decl ->
  QualTable (List VecObl) ->
  List (String, List VecObl)
importedSchemeOblEntries prog qual =
  flatMap
    ((n, context) => match context
      Some obs => [(n, obs)]
      None => [])
    (explicitOverWild fst (_ => True) (importedContextRows qual) prog)

-- One import's rows: each name it lists, then a row with a context for each
-- constrained binding it supplies.
importedContextRows : QualTable (List VecObl) ->
  Decl ->
  List (String, Option (List VecObl))
importedContextRows qual (DAttrib _ d) = importedContextRows qual d
importedContextRows qual (DUse _ path _) =
  map (b => (snd b, None)) (optionOr [] (importedBindings path))
    ++ map
      ((n, obs) => (n, Some obs))
      (schemeOblEntriesFor (useModId path) path qual)
importedContextRows _ _ = []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Ident" false) (mem "Ns" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "explicitOverWild" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "orElseOpt" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookupIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "addFieldOwners" false) (mem "importerDefiners" false) (mem "isAliasDecl" false) (mem "recordDeclKinds" false) (mem "registerData" false) (mem "rejectCyclicAliases" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "seedParamPolarityFixpointScoped" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "addCtor" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declTopFnNames" false) (mem "importedBindings" false) (mem "namesToSet" false) (mem "publicDataDecl" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "recordFieldNames" false))))
(DUse false (UseGroup ("types" "tc_mark") ((mem "preludeDictNamesIn" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "declCtorNamed" false) (mem "resolveMemberRows" false) (mem "schemeOblEntriesFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "DynCtx" true) (mem "GraphCtx" true) (mem "ModuleCtx" true) (mem "OverlayHit" true) (mem "QualTable" false) (mem "RecordInfo" false) (mem "TcEnv" true))))
(DTypeSig true "importedCtorTypeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importedCtorTypeDecls" ((PVar "unitDecls") (PVar "cur") (PVar "envs")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "importOverlayDecls") (EVar "cur")) (EVar "envs"))) (EVar "unitDecls")))
(DTypeSig false "importOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importOverlayDecls" ((PVar "cur") (PVar "envs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseGroup" PWild (PVar "ms"))) PWild)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "memberOverlayDecl") (EVar "cur")) (EFieldAccess (EVar "envs") "deOverlayIdx")) (EApp (EVar "useModId") (EVar "p")))) (EVar "ms"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseWild" PWild)) PWild)) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p")))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseAlias" PWild PWild)) PWild)) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "publicDataDecl") (EVar "d"))))) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p"))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "wildOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "wildOverlayDecls" ((PVar "cur") (PVar "xs0") (PVar "mid")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "mid")) (EApp (EApp (EVar "declEnvRowVisible") (EVar "cur")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberOverlayDecl" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "memberOverlayDecl" ((PVar "cur") (PVar "idx") (PVar "mid") (PCon "UseMember" (PVar "n") (PVar "ctors") PWild PWild)) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findOverlayDecl") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "idx")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "findOverlayDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "findOverlayDecl" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "idx")) (EApp (EApp (EVar "overlayChoice") (EVar "ctors")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayHits") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "noOverlayCandidates")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "idx"))))))
(DTypeSig true "overlayChoice" (TyFun (TyCon "Bool") (TyFun (TyCon "OverlayCandidates") (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "overlayChoice" ((PVar "ctors") (PVar "found")) (EIf (EVar "ctors") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "found") "ocOwnedType")) (EFieldAccess (EVar "found") "ocOwnedCtor"))) (EFieldAccess (EVar "found") "ocBareType")) (EFieldAccess (EVar "found") "ocOwnedCtor")))
(DData Public "OverlayCandidates" () ((variant "OverlayCandidates" (ConNamed (field "ocOwnedType" (TyApp (TyCon "Option") (TyCon "Decl"))) (field "ocOwnedCtor" (TyApp (TyCon "Option") (TyCon "Decl"))) (field "ocBareType" (TyApp (TyCon "Option") (TyCon "Decl")))))) ())
(DTypeSig true "noOverlayCandidates" (TyCon "OverlayCandidates"))
(DFunDef false "noOverlayCandidates" () (ERecordCreate "OverlayCandidates" ((fa "ocOwnedType" (EVar "None")) (fa "ocOwnedCtor" (EVar "None")) (fa "ocBareType" (EVar "None")))))
(DTypeSig false "overlayHits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "OverlayCandidates") (TyFun (TyApp (TyCon "List") (TyCon "OverlayHit")) (TyCon "OverlayCandidates"))))))))
(DFunDef false "overlayHits" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "acc0") (PVar "hits0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EApp (EVar "overlayHitVisible") (EVar "cur")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "overlayScanOne") (EVar "mid")) (EVar "n")) (EVar "acc")) (EFieldAccess (EVar "h") "ohDecl")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "overlayDecided") (EVar "ctors")) (EVar "acc2")) (EVar "acc2") (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "hits0"))))
(DTypeSig false "overlayHitVisible" (TyFun (TyCon "Int") (TyFun (TyCon "OverlayHit") (TyCon "Bool"))))
(DFunDef false "overlayHitVisible" ((PVar "cur") (PVar "h")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "h") "ohRow")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "h") "ohPublic"))))))
(DTypeSig false "overlayDecided" (TyFun (TyCon "Bool") (TyFun (TyCon "OverlayCandidates") (TyCon "Bool"))))
(DFunDef false "overlayDecided" ((PVar "ctors") (PVar "found")) (EIf (EVar "ctors") (EApp (EVar "isSome") (EFieldAccess (EVar "found") "ocOwnedType")) (EApp (EVar "isSome") (EFieldAccess (EVar "found") "ocOwnedCtor"))))
(DTypeSig false "overlayScanOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "OverlayCandidates") (TyFun (TyCon "Decl") (TyCon "OverlayCandidates"))))))
(DFunDef false "overlayScanOne" ((PVar "mid") (PVar "n") (PVar "acc") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "overlayNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Decl") (TyFun (TyCon "OverlayCandidates") (TyCon "OverlayCandidates"))))))))
(DFunDef false "overlayNote" ((PVar "mid") (PVar "n") (PVar "tn") (PVar "o") (PVar "d") (PVar "acc")) (EBlock (DoLet false false (PVar "hitType") (EBinOp "==" (EVar "tn") (EVar "n"))) (DoLet false false (PVar "hitCtor") (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EVar "hitType") (EVar "hitCtor")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "declOwnedBy") (EVar "mid")) (EVar "tn")) (EVar "o"))) (DoExpr (ERecordCreate "OverlayCandidates" ((fa "ocOwnedType" (EIf (EBinOp "&&" (EVar "hitType") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocOwnedType")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocOwnedType"))) (fa "ocOwnedCtor" (EIf (EBinOp "&&" (EVar "hitCtor") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocOwnedCtor")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocOwnedCtor"))) (fa "ocBareType" (EIf (EVar "hitType") (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocBareType")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocBareType"))))))) (EVar "acc")))))
(DTypeSig false "declOwnedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))))
(DFunDef false "declOwnedBy" ((PVar "mid") (PVar "tyName") (PVar "o")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "tyName")) (arm (PCon "Some" (PVar "want")) () (EBinOp "==" (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EVar "o")) (EVar "tyName")) (EApp (EVar "Some") (EVar "want")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "registerImportOverlay" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerImportOverlay" ((PVar "env") (PVar "prog") (PVar "overlay")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "overlay")) (EVar "overlay"))) (DoLet false false (PVar "ctorPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoLet false false (PVar "recordPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoLet false false (PVar "served") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EVar "overlayCachedRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "d"))))) (EVar "overlay"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EVar "served")))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "p")) (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))) (EVar "e")))) (EVar "env")) (EVar "served"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "e") (PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "None") () (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))))) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "registerCachedRows") (EVar "e")) (EVar "rows")))))) (EVar "env1")) (EVar "served")))))
(DData Private "ServedData" () ((variant "ServedData" (ConPos (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "CachedCtor"))))) ())
(DTypeSig false "overlayCachedRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ServedData"))))))
(DFunDef false "overlayCachedRows" ((PVar "ctorPop") (PVar "recordPop") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ServedData") (EVar "dataOrigin")) (EVar "dataName"))) (EApp (EApp (EApp (EApp (EVar "cachedVariantRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "dataOrigin")) (EVar "dataCtors"))))
(DFunDef false "overlayCachedRows" (PWild PWild PWild) (EVar "None"))
(DData Private "CachedCtor" () ((variant "CachedCtor" (ConPos (TyCon "String") (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))) ())
(DTypeSig false "cachedVariantRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CachedCtor"))))))))
(DFunDef false "cachedVariantRows" ((PVar "ctorPop") (PVar "recordPop") (PVar "o") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "ctorPop"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "cachedRecordRow") (EVar "recordPop")) (EVar "ident")) (EVar "cn")) (EVar "payload"))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "later")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EApp (EVar "CachedCtor") (EVar "cn")) (EVar "s")) (EVar "ri")) (EVar "later")))))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "cachedRecordRow" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))))
(DFunDef false "cachedRecordRow" ((PVar "recordPop") (PVar "ident") (PVar "cn") (PCon "ConNamed" PWild PWild)) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "recordPop"))))
(DFunDef false "cachedRecordRow" (PWild PWild PWild PWild) (EApp (EVar "Some") (EVar "None")))
(DTypeSig false "registerCachedRows" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ServedData") (TyCon "TcEnv"))))
(DFunDef false "registerCachedRows" ((PVar "env0") (PCon "ServedData" (PVar "o") (PVar "tyName") (PVar "ctors"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "env") (PCon "CachedCtor" (PVar "cn") (PVar "s") (PVar "ri"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "registerCachedRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "tyName")) (EVar "cn"))) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cn")) (EVar "s")))))) (EVar "env0")) (EVar "ctors")))
(DTypeSig false "registerCachedRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "Unit")))))))
(DFunDef false "registerCachedRecord" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "key") (PVar "ri")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "tyName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig true "importDefinersOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importDefinersOf" ((PVar "gctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoLet false false (PVar "defs") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "False")) (EVar "prog"))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "namesToSet") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "named")) (EApp (EVar "declTopFnNames") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "taken"))))) (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "True")) (EVar "prog")))) (EApp (EApp (EVar "preludeDefinerRows") (EVar "gctx")) (EVar "mid"))))))
(DTypeSig false "preludeDefinerRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefinerRows" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "/=" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "preludeModuleId") (EVar "n"))))) (EApp (EApp (EVar "preludeDictNamesIn") (EVar "ms")) (EVar "mid")))) (arm PWild () (EListLit))))
(DTypeSig false "useAdmittedRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useAdmittedRows" ((PVar "defs") (PVar "wild") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "useDefinerRows") (EVar "defs")) (EVar "wild")) (EVar "path")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "useDefinerRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useDefinerRows" ((PVar "defs") (PVar "wild") (PVar "path")) (EBlock (DoLet false false (PVar "depId") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EIf (EVar "wild") (EApp (EVar "defs") (EVar "depId")) (EListLit))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "wild") (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "memberDefinerRow") (EVar "depId")) (EApp (EVar "defs") (EVar "depId")))) (EVar "bindings"))))))))
(DTypeSig false "memberDefinerRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberDefinerRow" ((PVar "depId") (PVar "pubs") (PTuple (PVar "origin") (PVar "local"))) (EMatch (EApp (EApp (EVar "resolveMemberRows") (ETuple (EVar "origin") (EVar "local"))) (EVar "pubs")) (arm (PList) () (EListLit (ETuple (EVar "local") (ETuple (EVar "depId") (EVar "origin"))))) (arm (PVar "rows") () (EVar "rows"))))
(DTypeSig true "originRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "originRowsOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "definerRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "definerRowsOf" ((PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "importedSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "importedSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "n") (PVar "context"))) (EMatch (EVar "context") (arm (PCon "Some" (PVar "obs")) () (EListLit (ETuple (EVar "n") (EVar "obs")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importedContextRows") (EVar "qual"))) (EVar "prog"))))
(DTypeSig false "importedContextRows" (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedContextRows") (EVar "qual")) (EVar "d")))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DUse" PWild (PVar "path") PWild)) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "snd") (EVar "b")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "obs"))) (ETuple (EVar "n") (EApp (EVar "Some") (EVar "obs"))))) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))))
(DFunDef false "importedContextRows" (PWild PWild) (EListLit))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Ident" false) (mem "Ns" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "mkIdent" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "explicitOverWild" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "orElseOpt" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "SpellingPop" false) (mem "spInsert" false) (mem "spLookupIdent" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" false) (mem "VecObl" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "addFieldOwners" false) (mem "importerDefiners" false) (mem "isAliasDecl" false) (mem "recordDeclKinds" false) (mem "registerData" false) (mem "rejectCyclicAliases" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "seedParamPolarityFixpointScoped" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "addCtor" false) (mem "declEnvRowVisible" false) (mem "declEnvSiblingSees" false) (mem "declEnvVisibleTo" false) (mem "declTopFnNames" false) (mem "importedBindings" false) (mem "namesToSet" false) (mem "publicDataDecl" false))))
(DUse false (UseGroup ("types" "tc_infer_records") ((mem "recordFieldNames" false))))
(DUse false (UseGroup ("types" "tc_mark") ((mem "preludeDictNamesIn" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "declCtorNamed" false) (mem "resolveMemberRows" false) (mem "schemeOblEntriesFor" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "DynCtx" true) (mem "GraphCtx" true) (mem "ModuleCtx" true) (mem "OverlayHit" true) (mem "QualTable" false) (mem "RecordInfo" false) (mem "TcEnv" true))))
(DTypeSig true "importedCtorTypeDecls" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importedCtorTypeDecls" ((PVar "unitDecls") (PVar "cur") (PVar "envs")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "importOverlayDecls") (EVar "cur")) (EVar "envs"))) (EVar "unitDecls")))
(DTypeSig false "importOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "importOverlayDecls" ((PVar "cur") (PVar "envs") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseGroup" PWild (PVar "ms"))) PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "memberOverlayDecl") (EVar "cur")) (EFieldAccess (EVar "envs") "deOverlayIdx")) (EApp (EVar "useModId") (EVar "p")))) (EVar "ms"))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseWild" PWild)) PWild)) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p")))) (clause ((PCon "DUse" PWild (PAs "p" (PCon "UseAlias" PWild PWild)) PWild)) (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EVar "publicDataDecl") (EVar "d"))))) (EApp (EApp (EApp (EVar "wildOverlayDecls") (EVar "cur")) (EFieldAccess (EVar "envs") "deModules")) (EApp (EVar "useModId") (EVar "p"))))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "wildOverlayDecls" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "wildOverlayDecls" ((PVar "cur") (PVar "xs0") (PVar "mid")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EVar "m") "demId") (EVar "mid")) (EApp (EApp (EVar "declEnvRowVisible") (EVar "cur")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberOverlayDecl" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "memberOverlayDecl" ((PVar "cur") (PVar "idx") (PVar "mid") (PCon "UseMember" (PVar "n") (PVar "ctors") PWild PWild)) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "findOverlayDecl") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "idx")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "findOverlayDecl" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))) (TyApp (TyCon "Option") (TyCon "Decl"))))))))
(DFunDef false "findOverlayDecl" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "idx")) (EApp (EApp (EVar "overlayChoice") (EVar "ctors")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayHits") (EVar "mid")) (EVar "n")) (EVar "ctors")) (EVar "cur")) (EVar "noOverlayCandidates")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "idx"))))))
(DTypeSig true "overlayChoice" (TyFun (TyCon "Bool") (TyFun (TyCon "OverlayCandidates") (TyApp (TyCon "Option") (TyCon "Decl")))))
(DFunDef false "overlayChoice" ((PVar "ctors") (PVar "found")) (EIf (EVar "ctors") (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "found") "ocOwnedType")) (EFieldAccess (EVar "found") "ocOwnedCtor"))) (EFieldAccess (EVar "found") "ocBareType")) (EFieldAccess (EVar "found") "ocOwnedCtor")))
(DData Public "OverlayCandidates" () ((variant "OverlayCandidates" (ConNamed (field "ocOwnedType" (TyApp (TyCon "Option") (TyCon "Decl"))) (field "ocOwnedCtor" (TyApp (TyCon "Option") (TyCon "Decl"))) (field "ocBareType" (TyApp (TyCon "Option") (TyCon "Decl")))))) ())
(DTypeSig true "noOverlayCandidates" (TyCon "OverlayCandidates"))
(DFunDef false "noOverlayCandidates" () (ERecordCreate "OverlayCandidates" ((fa "ocOwnedType" (EVar "None")) (fa "ocOwnedCtor" (EVar "None")) (fa "ocBareType" (EVar "None")))))
(DTypeSig false "overlayHits" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "OverlayCandidates") (TyFun (TyApp (TyCon "List") (TyCon "OverlayHit")) (TyCon "OverlayCandidates"))))))))
(DFunDef false "overlayHits" ((PVar "mid") (PVar "n") (PVar "ctors") (PVar "cur") (PVar "acc0") (PVar "hits0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "acc2") (EIf (EApp (EApp (EVar "overlayHitVisible") (EVar "cur")) (EVar "h")) (EApp (EApp (EApp (EApp (EVar "overlayScanOne") (EVar "mid")) (EVar "n")) (EVar "acc")) (EFieldAccess (EVar "h") "ohDecl")) (EVar "acc"))) (DoExpr (EIf (EApp (EApp (EVar "overlayDecided") (EVar "ctors")) (EVar "acc2")) (EVar "acc2") (EApp (EApp (EVar "go") (EVar "acc2")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "hits0"))))
(DTypeSig false "overlayHitVisible" (TyFun (TyCon "Int") (TyFun (TyCon "OverlayHit") (TyCon "Bool"))))
(DFunDef false "overlayHitVisible" ((PVar "cur") (PVar "h")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "h") "ohRow")) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "False")) (EApp (EApp (EVar "declEnvSiblingSees") (EVar "cur")) (EVar "m"))) (EBinOp "&&" (EApp (EApp (EApp (EVar "declEnvVisibleTo") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd")) (EVar "True")) (EFieldAccess (EVar "h") "ohPublic"))))))
(DTypeSig false "overlayDecided" (TyFun (TyCon "Bool") (TyFun (TyCon "OverlayCandidates") (TyCon "Bool"))))
(DFunDef false "overlayDecided" ((PVar "ctors") (PVar "found")) (EIf (EVar "ctors") (EApp (EVar "isSome") (EFieldAccess (EVar "found") "ocOwnedType")) (EApp (EVar "isSome") (EFieldAccess (EVar "found") "ocOwnedCtor"))))
(DTypeSig false "overlayScanOne" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "OverlayCandidates") (TyFun (TyCon "Decl") (TyCon "OverlayCandidates"))))))
(DFunDef false "overlayScanOne" ((PVar "mid") (PVar "n") (PVar "acc") (PVar "decl0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PAs "d" (PRec "DData" ((rf "dataName" (PVar "tn")) (rf "dataOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause ((PAs "d" (PRec "DNewtype" ((rf "newtypeName" (PVar "tn")) (rf "newtypeOrigin" (PVar "o"))) false))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "overlayNote") (EVar "mid")) (EVar "n")) (EVar "tn")) (EVar "o")) (EVar "d")) (EVar "acc"))) (clause (PWild) (EVar "acc")))) (EApp (EVar "go") (EVar "decl0"))))
(DTypeSig false "overlayNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "Decl") (TyFun (TyCon "OverlayCandidates") (TyCon "OverlayCandidates"))))))))
(DFunDef false "overlayNote" ((PVar "mid") (PVar "n") (PVar "tn") (PVar "o") (PVar "d") (PVar "acc")) (EBlock (DoLet false false (PVar "hitType") (EBinOp "==" (EVar "tn") (EVar "n"))) (DoLet false false (PVar "hitCtor") (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EVar "hitType") (EVar "hitCtor")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EVar "declOwnedBy") (EVar "mid")) (EVar "tn")) (EVar "o"))) (DoExpr (ERecordCreate "OverlayCandidates" ((fa "ocOwnedType" (EIf (EBinOp "&&" (EVar "hitType") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocOwnedType")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocOwnedType"))) (fa "ocOwnedCtor" (EIf (EBinOp "&&" (EVar "hitCtor") (EVar "owned")) (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocOwnedCtor")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocOwnedCtor"))) (fa "ocBareType" (EIf (EVar "hitType") (EApp (EApp (EVar "orElseOpt") (EFieldAccess (EVar "acc") "ocBareType")) (EApp (EVar "Some") (EVar "d"))) (EFieldAccess (EVar "acc") "ocBareType"))))))) (EVar "acc")))))
(DTypeSig false "declOwnedBy" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))))
(DFunDef false "declOwnedBy" ((PVar "mid") (PVar "tyName") (PVar "o")) (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EApp (EVar "OriginModule") (EVar "mid"))) (EVar "tyName")) (arm (PCon "Some" (PVar "want")) () (EBinOp "==" (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsType")) (EVar "o")) (EVar "tyName")) (EApp (EVar "Some") (EVar "want")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "registerImportOverlay" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "TcEnv")))))
(DFunDef false "registerImportOverlay" ((PVar "env") (PVar "prog") (PVar "overlay")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "seedParamPolarityFixpointScoped") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "overlay")) (EVar "overlay"))) (DoLet false false (PVar "ctorPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoLet false false (PVar "recordPop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoLet false false (PVar "served") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "d") (EApp (EApp (EApp (EVar "overlayCachedRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "d"))))) (EVar "overlay"))) (DoExpr (EApp (EApp (EVar "recordDeclKinds") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isNone") (EApp (EVar "snd") (EVar "p"))) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "p"))) (EVar "None")))) (EVar "served")))) (DoLet false false (PVar "env1") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "p")) (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))) (EVar "e")))) (EVar "env")) (EVar "served"))) (DoExpr (EApp (EApp (EVar "rejectCyclicAliases") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "e") (PVar "p")) (EMatch (EApp (EVar "snd") (EVar "p")) (arm (PCon "None") () (EIf (EApp (EVar "isAliasDecl") (EApp (EVar "fst") (EVar "p"))) (EVar "e") (EApp (EApp (EVar "registerData") (EVar "e")) (EApp (EVar "fst") (EVar "p"))))) (arm (PCon "Some" (PVar "rows")) () (EApp (EApp (EVar "registerCachedRows") (EVar "e")) (EVar "rows")))))) (EVar "env1")) (EVar "served")))))
(DData Private "ServedData" () ((variant "ServedData" (ConPos (TyCon "TyConOrigin") (TyCon "String") (TyApp (TyCon "List") (TyCon "CachedCtor"))))) ())
(DTypeSig false "overlayCachedRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ServedData"))))))
(DFunDef false "overlayCachedRows" ((PVar "ctorPop") (PVar "recordPop") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ServedData") (EVar "dataOrigin")) (EVar "dataName"))) (EApp (EApp (EApp (EApp (EVar "cachedVariantRows") (EVar "ctorPop")) (EVar "recordPop")) (EVar "dataOrigin")) (EVar "dataCtors"))))
(DFunDef false "overlayCachedRows" (PWild PWild PWild) (EVar "None"))
(DData Private "CachedCtor" () ((variant "CachedCtor" (ConPos (TyCon "String") (TyCon "Scheme") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))) ())
(DTypeSig false "cachedVariantRows" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CachedCtor"))))))))
(DFunDef false "cachedVariantRows" ((PVar "ctorPop") (PVar "recordPop") (PVar "o") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Some") (EListLit))) (clause ((PCons (PCon "Variant" (PVar "cn") (PVar "payload")) (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "ctorPop"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "cachedRecordRow") (EVar "recordPop")) (EVar "ident")) (EVar "cn")) (EVar "payload"))) (ELam ((PVar "ri")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "rest"))) (ELam ((PVar "later")) (EApp (EVar "Some") (EBinOp "::" (EApp (EApp (EApp (EVar "CachedCtor") (EVar "cn")) (EVar "s")) (EVar "ri")) (EVar "later")))))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "cachedRecordRow" (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyFun (TyCon "Ident") (TyFun (TyCon "String") (TyFun (TyCon "ConPayload") (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "RecordInfo"))))))))
(DFunDef false "cachedRecordRow" ((PVar "recordPop") (PVar "ident") (PVar "cn") (PCon "ConNamed" PWild PWild)) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EVar "spLookupIdent") (EVar "ident")) (EVar "cn")) (EVar "recordPop"))))
(DFunDef false "cachedRecordRow" (PWild PWild PWild PWild) (EApp (EVar "Some") (EVar "None")))
(DTypeSig false "registerCachedRows" (TyFun (TyCon "TcEnv") (TyFun (TyCon "ServedData") (TyCon "TcEnv"))))
(DFunDef false "registerCachedRows" ((PVar "env0") (PCon "ServedData" (PVar "o") (PVar "tyName") (PVar "ctors"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "env") (PCon "CachedCtor" (PVar "cn") (PVar "s") (PVar "ri"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "registerCachedRecord") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "o")) (EVar "tyName")) (EVar "cn"))) (EVar "ri"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "o")) (EVar "tyName")) (EVar "cn")) (EVar "s")))))) (EVar "env0")) (EVar "ctors")))
(DTypeSig false "registerCachedRecord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "RecordInfo") (TyCon "Unit")))))))
(DFunDef false "registerCachedRecord" ((PVar "mctx") (PVar "o") (PVar "tyName") (PVar "key") (PVar "ri")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef")) (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "key"))) (EVar "key")) (EVar "tyName")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordPopRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef")) (EApp (EApp (EApp (EVar "addFieldOwners") (EVar "key")) (EApp (EVar "recordFieldNames") (EVar "ri"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fieldOwnersRef") "value"))))))
(DTypeSig true "importDefinersOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "importDefinersOf" ((PVar "gctx") (PVar "mid") (PVar "prog0")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoLet false false (PVar "defs") (EApp (EApp (EVar "importerDefiners") (EVar "gctx")) (EVar "mid"))) (DoLet false false (PVar "named") (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "False")) (EVar "prog"))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "namesToSet") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "named")) (EApp (EVar "declTopFnNames") (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "named") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "e"))) (EVar "taken"))))) (EApp (EApp (EApp (EVar "useAdmittedRows") (EVar "defs")) (EVar "True")) (EVar "prog")))) (EApp (EApp (EVar "preludeDefinerRows") (EVar "gctx")) (EVar "mid"))))))
(DTypeSig false "preludeDefinerRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "preludeDefinerRows" ((PVar "gctx") (PVar "mid")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "/=" (EVar "mid") (EVar "preludeModuleId")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "preludeModuleId") (EVar "n"))))) (EApp (EApp (EVar "preludeDictNamesIn") (EVar "ms")) (EVar "mid")))) (arm PWild () (EListLit))))
(DTypeSig false "useAdmittedRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useAdmittedRows" ((PVar "defs") (PVar "wild") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EVar "useDefinerRows") (EVar "defs")) (EVar "wild")) (EVar "path")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "useDefinerRows" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "Bool") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "useDefinerRows" ((PVar "defs") (PVar "wild") (PVar "path")) (EBlock (DoLet false false (PVar "depId") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EIf (EVar "wild") (EApp (EVar "defs") (EVar "depId")) (EListLit))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "wild") (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "memberDefinerRow") (EVar "depId")) (EApp (EVar "defs") (EVar "depId")))) (EVar "bindings"))))))))
(DTypeSig false "memberDefinerRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "memberDefinerRow" ((PVar "depId") (PVar "pubs") (PTuple (PVar "origin") (PVar "local"))) (EMatch (EApp (EApp (EVar "resolveMemberRows") (ETuple (EVar "origin") (EVar "local"))) (EVar "pubs")) (arm (PList) () (EListLit (ETuple (EVar "local") (ETuple (EVar "depId") (EVar "origin"))))) (arm (PVar "rows") () (EVar "rows"))))
(DTypeSig true "originRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "originRowsOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "definerRowsOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "definerRowsOf" ((PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "fst") (EVar "e")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "e")))))) (EVar "rows")))
(DTypeSig true "importedSchemeOblEntries" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "importedSchemeOblEntries" ((PVar "prog") (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "n") (PVar "context"))) (EMatch (EVar "context") (arm (PCon "Some" (PVar "obs")) () (EListLit (ETuple (EVar "n") (EVar "obs")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam (PWild) (EVar "True"))) (EApp (EVar "importedContextRows") (EVar "qual"))) (EVar "prog"))))
(DTypeSig false "importedContextRows" (TyFun (TyApp (TyCon "QualTable") (TyApp (TyCon "List") (TyCon "VecObl"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importedContextRows") (EVar "qual")) (EVar "d")))
(DFunDef false "importedContextRows" ((PVar "qual") (PCon "DUse" PWild (PVar "path") PWild)) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "snd") (EVar "b")) (EVar "None")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "obs"))) (ETuple (EVar "n") (EApp (EVar "Some") (EVar "obs"))))) (EApp (EApp (EApp (EVar "schemeOblEntriesFor") (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")))))
(DFunDef false "importedContextRows" (PWild PWild) (EListLit))
