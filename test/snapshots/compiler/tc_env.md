# META
source_lines=695
stages=DESUGAR,MARK
# SOURCE
-- What a module sees of the graph's declaration envelope (`DataEnv`, `DeclEnvs`): the rows
-- at its ordinal, its imports and the site of one, the names a module exports and who
-- defines them, and the aliases it reads.  Also the identity keys of a type and an interface
-- (`tyTabKey`, `ifaceTabKey`, `oblIfaceKeys`) and the built-in classes (`builtinIfaceRef`).
-- The envelope is built in `tc_decls`; which names an import makes visible is `tc_scope`.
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

import types.tc_types.{GraphCtx(..), ModuleCtx(..), TcEnv(..)}
import types.tc_slots.{MethodPredicateSlot(..), MethodSchemeRow(..)}
import types.tc_decl_envs.{
  AliasTable(..), DeclEnvModule(..), DeclEnvs(..), RecordInfo(..), AliasDecl,
  BuiltinClass(..), CeRow(..), ClassEnv(..), DeclEnvAcc(..), ImplAcc(..),
  ImplEnv(..), ImplRow(..), ImplScope(..), ImplUniverse(..), InstRef(..),
  Kind(..), MethodEnv(..), MethodRow(..), CeMethod(..), MethodTy(..),
  MethodEntry(..)
}
import types.tc_bindings.{EnvBinding(..), ValueScheme(..)}
import frontend.ast.{
  Decl(..), Expr(..), FunClause(..), Ident(..), LetBind(..), Loc(..), Ns(..),
  Pat(..), TabKey(..), Ty(..), TyConOrigin(..), UseMember(..), UsePath(..),
  Variant(..), lookupTab, orElseLoc, tabKeyEq, tabKeyName, tabKeyOf,
  useMemberLocal, useMemberOrigin
}
import types.repr.{IfaceRef(..)}
import types.effect_param_decode.{domainTop}
import types.effect_domain.{Param(..)}
import types.effect_rows.{EffLabel(..), labelKey}
import frontend.visibility.{
  useModId, declExportsIn, declExportsCtors, nsInterfaces, nsTypes
}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
  OrdMap,
}
import map as ScopeMap
import list.{
  drop,
  filterMap,
  findMap,
  last,
}
import support.util.{
  anyList,
  contains,
  filterList,
  reverseL,
  selfBinding,
}

-- ── the alias universe ────────────────────────────────────────────────────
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
aliasUniverseAt cur entries =
  filterMap
    ((key, ad) =>
      if aliasVisibleTo cur ad then
        Some (key, (ad.adParams, ad.adRhs))
      else
        None)
    entries

aliasVisibleTo : Int -> AliasDecl -> Bool
aliasVisibleTo cur ad = declEnvVisibleAt cur ad.adOrd && ad.adOrd /= cur

-- The current module's aliases arrive in front of its imported alias universe in
-- `checkBodyImpl`.  `DataEnv.deAliases` is already reverse declaration order, so
-- this filter preserves the exact first-match lookup order without rebuilding a
-- second registry.
export
aliasOwnAt : Int -> List (TabKey, AliasDecl) -> List (TabKey, (List String, Ty))
aliasOwnAt cur entries =
  filterMap
    ((key, ad) =>
      if ad.adOrd == cur then Some (key, (ad.adParams, ad.adRhs)) else None)
    entries

-- The values of [mid] that two imports bring in, and the modules that define them.  A
-- driver with no envelope reads the empty map: a single file has no such name.
export
graphAmbigValues : GraphCtx -> String -> List (String, List String)
graphAmbigValues gctx mid =
  match omLookup mid gctx.declEnvsRef.value.deAmbigValues
    None => []
    Some rows => rows

-- The top of the parameter domain [label] is declared with; a label with no entry in the
-- registry is atomic, and its parameter `PUnit`.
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
-- ── A miss is silent (`appFallback`) ──────────────────────────────────────
-- A lookup misses for one of these heads, and none of them can be reported here:
--   1. A builtin (`Int`, `List`, `Ref`, a tuple).  It has no declaration and so no row,
--      and it is by far the most common.
--   2. An alias looked up in `dataParamKindsRef`; T-ALIAS-ARITY judges its saturation.
--   3. A name that resolve has already rejected.
--   4. A head whose module declares no such type while another module does.  The key
--      keeps the two apart, and answering with the other module's row would be wrong.
--
-- `tabKeyEq` never equates a `TkIdent` with a `TkBare`, so a lookup with an identity
-- neither finds a bare row nor is found by one.  That loses nothing, because the two do
-- not mix within a run: an occurrence takes its identity from a module scope
-- (`name_scope`) whose layers come from declarations that the same pass stamps.
export
tyTabKey : TyConOrigin -> String -> TabKey
tyTabKey o n = tabKeyOf NsType o n

-- ── the INTERFACE-namespace table key ────────────────────────
-- `tyTabKey`'s peer for the `NsIface` namespace, and the ONE place a key in that
-- namespace is minted — on both the write side and the read side.
-- Its consumers are stage K's `CE` — `ceRowKey`/`ceLookupAt`, and through
-- it `ceRequiredAt` (impl completeness), `ceSlotKindsAt` (graded impl heads) and
-- `ifaceDfsCycleOneSuper`'s superinterface edge — and the variance table, where an
-- interface has a row beside the data types' (`tc_decls_variance`).
--
-- ── The two sides, and WHY they meet ──────────────────────────────────────
-- The WRITE side always passes a `DInterface`'s `ifaceOrigin`: the DECLARATION
-- layer, stamped by `stampDeclOrigins mid` (`frontend/resolve.mdk`) with the
-- module that declared it.  The READ side always passes a `DImpl`'s
-- `implOrigin`: the OCCURRENCE layer, stamped by `stampTyOrigins` from the module
-- scope's interface namespace (`name_scope.namespaceBinding`), which maps an
-- interface NAME to the module that DECLARED it (own rung, import rung).
-- So both sides name the DECLARING module and the two meet — that agreement,
-- not the miss policy, is what makes this key work.  One function, `stampOneModule`
-- (`resolve.mdk`), produces both layers.
--
-- A miss reports nothing (`implCompletenessMsgsOfMap`, `checkGradedImplTys`): resolve has
-- rejected an `impl` whose interface is not in scope, and a second report here would be a
-- worse worded duplicate.
export
ifaceTabKey : TyConOrigin -> String -> TabKey
ifaceTabKey o n = tabKeyOf NsIface o n

-- Whether the reader at ordinal [cur] is row [m]'s test sibling, which sees the row
-- as the row's own module does (`docs/design/TEST-SIBLING-ACCESS-DESIGN.md` §3.1).
-- The ordinal conjunct still holds: a sibling imports its subject, so it comes later.
export
declEnvSiblingSees : Int -> DeclEnvModule -> Bool
declEnvSiblingSees cur m =
  m.demSiblingOrd == Some cur && declEnvVisibleAt cur m.demOrd

-- The graph's declarations in ordinal order.
export
declEnvDeclsOf : List DeclEnvModule -> List Decl
declEnvDeclsOf modules = flatMap (m => m.demDecls) modules

-- The ordinal filter of the name tables: the alias table, the constructor overlays, the
-- field owners, the kinds of type parameters and `CE`'s lookups read it.  Which impls answer
-- a goal is another question: the import closure the env's scope carries (`ieScope`), not an
-- ordinal.  `docs/spec/DICT-SEMANTICS.md` keeps the two apart, "I5 does NOT extend that price
-- to NAMES", so a test on ordinals goes through this predicate and never an open-coded `<=`.
export
declEnvVisibleAt : Int -> Int -> Bool
declEnvVisibleAt cur entryOrd = entryOrd <= cur

-- The ordinal of [mid], or `0 - 1` when the envelope holds no row for it.
-- At `-1` `declEnvVisibleAt` rejects every entry.  A reader that builds something from
-- declarations then loses them, and the missing entry is reported.  A reader that checks
-- declarations has nothing to check and accepts silently (`ceRowsVisibleAt`,
-- `ceRowsOwnedBy`, `ceLookupAt`).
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

-- The second visibility predicate.  `DataEnv` holds the whole graph, and what a reader may
-- see is decided here, at the read.
--
-- It is one function of [entryIsPublic] and the ordinals, so that its two conditions can
-- be told apart: the ordinal one is `declEnvVisibleAt`'s, and publicity is the language's
-- export semantics.
--
-- Without it, a private record of an unrelated module would take part in
-- `resolveFieldByOwners`' ambiguity test and refuse a valid program with
-- T-AMBIGUOUS-FIELD.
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

declEnvReachFrom : OrdMap (List String) ->
  List String ->
  OrdMap Unit ->
  OrdMap Unit
declEnvReachFrom _ [] seen = seen
declEnvReachFrom edges (mid :: rest) seen =
  let fresh =
    filterList (d => not (omHasKey d seen)) (declEnvDirectImports edges mid)
  declEnvReachFrom edges (fresh ++ rest) (omFromNames fresh seen)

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

-- Named effect-tail variables in a signature (`<IO | e>` → ["e"]); the same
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

export
recordCandInfo : (Ident, String, RecordInfo) -> RecordInfo
recordCandInfo (_, _, ri) = ri

-- ── the bare compatibility leg, and its drain condition ─────────────────────────
-- An impl is indexed under its interface's IDENTITY key — that is T2 — and, when it
-- HAS an identity, ALSO under the bare-spelling key.  The second index is not a
-- hedge about the impl side: it is the only thing that keeps a goal whose identity
-- is UNRECOVERABLE from missing every impl in the program.
--
-- Such a goal exists: `methodEntryHere` can hold an `IfaceRef` whose origin is
-- `OriginUnresolved`, and `recordImplObligation` forwards it as it stands.  Without the
-- bare key it misses the impls the prelude files under `TkIdent core`, and the program
-- is rejected with `No impl of …`.  Before deleting the key, drop it here, rebuild, and
-- run `medaka check stdlib/core.mdk`, which checks the prelude as an ordinary file.
--
-- Order within a bucket is preserved per key (`ieIndexRows`), so
-- `findMatchingImplReqsU`'s declaration-order first-match is unchanged on either leg.
-- the interface keys an IMPL is indexed under: the identity key, plus the bare
-- spelling key when the two differ.  An origin `tabKeyOf` mints no identity for has the
-- bare key alone: a row filed under one key twice would be two candidates for its goal.
export
oblIfaceKeys : IfaceRef -> List TabKey
oblIfaceKeys ir =
  let bare = TkBare NsIface ir.irName
  match oblIfaceKey ir
    TkBare _ _ => [bare]
    ident => [ident, bare]

-- The obligation channel's interface key: an identity when the reference carries one,
-- minted through `tabKeyOf` on both sides.  `Predicate` carries an `IfaceRef`, so the
-- goal side has the `TyConOrigin` the writer reads off `DImpl.implOrigin`.
--
-- The table is a payload, not a gate: a missed lookup means "no impl exists", which is
-- a reject.  Keying the writer without the readers therefore rejects valid programs.
--
-- The head half stays keyed by spelling (`dispHeadTab`).  The `NsIface` tag keeps a bare
-- interface name apart from a bare type name of the same spelling.  A goal with no
-- identity still matches by spelling (`oblIfaceKeys`).
export
oblIfaceKey : IfaceRef -> TabKey
oblIfaceKey ir = tabKeyOf NsIface ir.irOrigin ir.irName

export
removeAllS : List String -> List String -> List String
removeAllS drop xs = filter (x => not (contains x drop)) xs

-- Declaration identity for numeric anchors, predicate slots, and obligation keys.
-- Resolved occurrences compare by (module, name); two unresolved occurrences in
-- the former unstamped driver compared by spelling. A resolved occurrence never matches an
-- unresolved one. Reuse the declaration-key comparison so these consumers agree
-- with the identity index used by implementation-body inference.
export
sameIfaceDecl : IfaceRef -> IfaceRef -> Bool
sameIfaceDecl a b = tabKeyEq (oblIfaceKey a) (oblIfaceKey b)

-- name-membership set, built ONCE, so `keepGroupNames` is O(log n)/ref instead of
-- O(names)/ref (the dep-graph build was O(names²·refs)). Output-order-preserving:
-- `keepGroupNames`'s `filterList` is unchanged, only its membership test is faster.
export
namesToSet : List String -> OrdMap Unit -> OrdMap Unit
namesToSet names m = omFromNames names m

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
-- Its readers mint kinds and per-parameter tables and nothing else, so no
-- constructor scheme, `RecordInfo` or `fieldOwnersRef` entry follows from it.
-- Private types are excluded: their names are not in scope for an importer and the
-- kind table is not import-scoped.
export
kindPublicDataDecl : Decl -> Bool
kindPublicDataDecl d = declExportsIn nsTypes d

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
importedBindings (UseName ns) =
  Some (map selfBinding (toList (last (drop 1 ns))))
-- A module alias enumerates the dependency's schemes, so it cannot be expressed as a
-- fixed member list — importFormSchemes handles it directly.
importedBindings (UseAlias _ _) = Some []

memberBinding : UseMember -> (String, String)
memberBinding m = (useMemberOrigin m, useMemberLocal m)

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
-- A table lookup and not a walk: re-exports share no result, so a walk per importer costs
-- the length of a re-export chain for each module, and more on a branching graph.
-- `declEnvDefinerIndex` derives the whole table once per graph, by module id, and the
-- envelope holds it as `deDefiners`.
--
-- The key is the loader's module id, as `deOrdIndex`'s is and as `useModId` gives every
-- reader.
--
-- Without a loader the envelope is empty, and a miss answers `[]`.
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

-- membership-only sets (built once) instead of O(N) contains scans per entry:
-- scopeNames (~all top-level fn names) was scanned per promotedC entry → O(N²).

export
declTopFnNames : List Decl -> List String
declTopFnNames decls = foldFunClauses (n _ _ rest => n :: rest) [] decls

export
useModuleId : Decl -> List String
useModuleId (DUse _ path _) = [useModId path]
useModuleId _ = []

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
-- `recordIfaceObligation`, `inferNumLitBare`, `numCallObls` and `numDictObls` pose a goal at
-- this reference, whose origin `builtinClassesGo` reads off a declaration.  That is sound
-- while no program can declare a second interface of one of these spellings: the duplicate
-- interface rule rejects it, and a module outside the import graph is not read.  A change to
-- that rule, or a `BuiltinClass` whose spelling it does not cover, breaks the four.
export
builtinIfaceRef : GraphCtx -> BuiltinClass -> IfaceRef
builtinIfaceRef gctx c =
  IfaceRef { irName = builtinClassName c, irOrigin = builtinClassOrigin gctx c }
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true) (mem "TcEnv" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateSlot" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "RecordInfo" true) (mem "AliasDecl" false) (mem "BuiltinClass" true) (mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvAcc" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodRow" true) (mem "CeMethod" true) (mem "MethodTy" true) (mem "MethodEntry" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "lookupTab" false) (mem "orElseLoc" false) (mem "tabKeyEq" false) (mem "tabKeyName" false) (mem "tabKeyOf" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false) (mem "declExportsIn" false) (mem "declExportsCtors" false) (mem "nsInterfaces" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "reverseL" false) (mem "selfBinding" false))))
(DTypeSig true "aliasUniverseAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasUniverseAt" ((PVar "cur") (PVar "entries")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") (PVar "ad"))) (EIf (EApp (EApp (EVar "aliasVisibleTo") (EVar "cur")) (EVar "ad")) (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs")))) (EVar "None")))) (EVar "entries")))
(DTypeSig false "aliasVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "AliasDecl") (TyCon "Bool"))))
(DFunDef false "aliasVisibleTo" ((PVar "cur") (PVar "ad")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "ad") "adOrd")) (EBinOp "/=" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur"))))
(DTypeSig true "aliasOwnAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasOwnAt" ((PVar "cur") (PVar "entries")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") (PVar "ad"))) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur")) (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs")))) (EVar "None")))) (EVar "entries")))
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
(DTypeSig true "declEnvSiblingSees" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyCon "Bool"))))
(DFunDef false "declEnvSiblingSees" ((PVar "cur") (PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "demSiblingOrd") (EApp (EVar "Some") (EVar "cur"))) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd"))))
(DTypeSig true "declEnvDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "declEnvDeclsOf" ((PVar "modules")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "demDecls"))) (EVar "modules")))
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
(DTypeSig true "declEnvImportClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvImportClosure" ((PVar "edges") (PVar "rows") (PVar "mid") (PVar "seed")) (EBlock (DoLet false true (PVar "largest") (ELam ((PVar "best")) (ELam ((PVar "dep")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "dep")) (EVar "seed")) (EVar "best") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "rows")) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) (PCon "Some" (PTuple PWild (PVar "previous")))) ((GBool (EBinOp "<=" (EApp (EVar "ScopeMap.size") (EVar "known")) (EApp (EVar "ScopeMap.size") (EVar "previous"))))) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) PWild) () (EApp (EVar "Some") (ETuple (EVar "dep") (EVar "known")))) (arm PWild () (EVar "best"))))))) (DoLet false false (PVar "initial") (EMatch (EApp (EApp (EApp (EVar "fold") (EVar "largest")) (EVar "None")) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid"))) (arm (PCon "Some" (PTuple (PVar "dep") (PVar "known"))) () (EApp (EApp (EVar "ScopeMap.union") (EVar "known")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dep")) (ELit LUnit)) (EVar "seed")))) (arm (PCon "None") () (EVar "seed")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EListLit (EVar "mid"))) (EVar "initial")))))
(DTypeSig false "declEnvReachFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "declEnvReachFrom" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvReachFrom" ((PVar "edges") (PCons (PVar "mid") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "seen"))))) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EBinOp "++" (EVar "fresh") (EVar "rest"))) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EVar "seen"))))))
(DTypeSig true "moduleReaches" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleReaches" ((PVar "reach") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "reach")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "omHasKey") (EVar "to")) (EVar "row"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declEnvDirectImports" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEnvDirectImports" ((PVar "edges") (PVar "mid")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "edges"))))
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
(DTypeSig true "funClausePair" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClausePair" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "foldFunClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "b")))))
(DFunDef false "foldFunClauses" ((PVar "step") (PVar "end") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "end")) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EApp (EApp (EApp (EVar "foldRight") (EApp (EVar "letClauses") (EVar "step"))) (EApp (EVar "go") (EVar "rest"))) (EVar "binds"))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "letClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyCon "LetBind") (TyFun (TyVar "b") (TyVar "b")))))
(DFunDef false "letClauses" ((PVar "step") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "end")) (ELetGroup ((lgb "clause" (clause ((PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest")) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EVar "rest"))))) (EApp (EApp (EApp (EVar "foldRight") (EVar "clause")) (EVar "end")) (EVar "clauses"))))
(DTypeSig true "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "funDefs" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "recordCandInfo" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "RecordInfo")))
(DFunDef false "recordCandInfo" ((PTuple PWild PWild (PVar "ri"))) (EVar "ri"))
(DTypeSig true "oblIfaceKeys" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "oblIfaceKeys" ((PVar "ir")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irName"))) (DoExpr (EMatch (EApp (EVar "oblIfaceKey") (EVar "ir")) (arm (PCon "TkBare" PWild PWild) () (EListLit (EVar "bare"))) (arm (PVar "ident") () (EListLit (EVar "ident") (EVar "bare")))))))
(DTypeSig true "oblIfaceKey" (TyFun (TyCon "IfaceRef") (TyCon "TabKey")))
(DFunDef false "oblIfaceKey" ((PVar "ir")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "removeAllS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeAllS" ((PVar "drop") (PVar "xs")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "drop"))))) (EVar "xs")))
(DTypeSig true "sameIfaceDecl" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sameIfaceDecl" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "oblIfaceKey") (EVar "a"))) (EApp (EVar "oblIfaceKey") (EVar "b"))))
(DTypeSig true "namesToSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "namesToSet" ((PVar "names") (PVar "m")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "m")))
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
(DTypeSig true "importedBindings" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importedBindings" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "memberBinding")) (EVar "ms"))))
(DFunDef false "importedBindings" ((PCon "UseWild" PWild)) (EVar "None"))
(DFunDef false "importedBindings" ((PCon "UseName" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "selfBinding")) (EApp (EVar "toList") (EApp (EVar "last") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "ns")))))))
(DFunDef false "importedBindings" ((PCon "UseAlias" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DTypeSig false "memberBinding" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBinding" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig true "variantNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool"))))
(DFunDef false "variantNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "variantNamed" ((PVar "n") (PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "cn") (EVar "n")) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "rest"))))
(DTypeSig true "graphPubDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "graphPubDefiners" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "definersIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deDefiners")) (EVar "mid")))
(DTypeSig true "definersIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "definersIn" ((PVar "tbl") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "declTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declTopFnNames" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") PWild PWild (PVar "rest")) (EBinOp "::" (EVar "n") (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "useModuleId" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleId" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "useModuleId" (PWild) (EListLit))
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
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true) (mem "TcEnv" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateSlot" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "AliasTable" true) (mem "DeclEnvModule" true) (mem "DeclEnvs" true) (mem "RecordInfo" true) (mem "AliasDecl" false) (mem "BuiltinClass" true) (mem "CeRow" true) (mem "ClassEnv" true) (mem "DeclEnvAcc" true) (mem "ImplAcc" true) (mem "ImplEnv" true) (mem "ImplRow" true) (mem "ImplScope" true) (mem "ImplUniverse" true) (mem "InstRef" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodRow" true) (mem "CeMethod" true) (mem "MethodTy" true) (mem "MethodEntry" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "Ident" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "lookupTab" false) (mem "orElseLoc" false) (mem "tabKeyEq" false) (mem "tabKeyName" false) (mem "tabKeyOf" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "domainTop" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false) (mem "declExportsIn" false) (mem "declExportsCtors" false) (mem "nsInterfaces" false) (mem "nsTypes" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseAlias ("map") "ScopeMap"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "last" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "filterList" false) (mem "reverseL" false) (mem "selfBinding" false))))
(DTypeSig true "aliasUniverseAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasUniverseAt" ((PVar "cur") (PVar "entries")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") (PVar "ad"))) (EIf (EApp (EApp (EVar "aliasVisibleTo") (EVar "cur")) (EVar "ad")) (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs")))) (EVar "None")))) (EVar "entries")))
(DTypeSig false "aliasVisibleTo" (TyFun (TyCon "Int") (TyFun (TyCon "AliasDecl") (TyCon "Bool"))))
(DFunDef false "aliasVisibleTo" ((PVar "cur") (PVar "ad")) (EBinOp "&&" (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "ad") "adOrd")) (EBinOp "/=" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur"))))
(DTypeSig true "aliasOwnAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))))
(DFunDef false "aliasOwnAt" ((PVar "cur") (PVar "entries")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") (PVar "ad"))) (EIf (EBinOp "==" (EFieldAccess (EVar "ad") "adOrd") (EVar "cur")) (EApp (EVar "Some") (ETuple (EVar "key") (ETuple (EFieldAccess (EVar "ad") "adParams") (EFieldAccess (EVar "ad") "adRhs")))) (EVar "None")))) (EVar "entries")))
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
(DTypeSig true "declEnvSiblingSees" (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvModule") (TyCon "Bool"))))
(DFunDef false "declEnvSiblingSees" ((PVar "cur") (PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "demSiblingOrd") (EApp (EVar "Some") (EVar "cur"))) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "m") "demOrd"))))
(DTypeSig true "declEnvDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "DeclEnvModule")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "declEnvDeclsOf" ((PVar "modules")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "demDecls"))) (EVar "modules")))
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
(DTypeSig true "declEnvImportClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "declEnvImportClosure" ((PVar "edges") (PVar "rows") (PVar "mid") (PVar "seed")) (EBlock (DoLet false true (PVar "largest") (ELam ((PVar "best")) (ELam ((PVar "dep")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "dep")) (EVar "seed")) (EVar "best") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "rows")) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) (PCon "Some" (PTuple PWild (PVar "previous")))) ((GBool (EBinOp "<=" (EApp (EVar "ScopeMap.size") (EVar "known")) (EApp (EVar "ScopeMap.size") (EVar "previous"))))) (EVar "best")) (arm (PTuple (PCon "Some" (PVar "known")) PWild) () (EApp (EVar "Some") (ETuple (EVar "dep") (EVar "known")))) (arm PWild () (EVar "best"))))))) (DoLet false false (PVar "initial") (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EVar "largest")) (EVar "None")) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid"))) (arm (PCon "Some" (PTuple (PVar "dep") (PVar "known"))) () (EApp (EApp (EVar "ScopeMap.union") (EVar "known")) (EApp (EApp (EApp (EVar "omInsert") (EVar "dep")) (ELit LUnit)) (EVar "seed")))) (arm (PCon "None") () (EVar "seed")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EListLit (EVar "mid"))) (EVar "initial")))))
(DTypeSig false "declEnvReachFrom" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "declEnvReachFrom" (PWild (PList) (PVar "seen")) (EVar "seen"))
(DFunDef false "declEnvReachFrom" ((PVar "edges") (PCons (PVar "mid") (PVar "rest")) (PVar "seen")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "seen"))))) (EApp (EApp (EVar "declEnvDirectImports") (EVar "edges")) (EVar "mid")))) (DoExpr (EApp (EApp (EApp (EVar "declEnvReachFrom") (EVar "edges")) (EBinOp "++" (EVar "fresh") (EVar "rest"))) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EVar "seen"))))))
(DTypeSig true "moduleReaches" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "moduleReaches" ((PVar "reach") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "reach")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "omHasKey") (EVar "to")) (EVar "row"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declEnvDirectImports" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEnvDirectImports" ((PVar "edges") (PVar "mid")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "edges"))))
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
(DTypeSig true "funClausePair" (TyFun (TyCon "FunClause") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))
(DFunDef false "funClausePair" ((PCon "FunClause" (PVar "pats") (PVar "body"))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "foldFunClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyVar "b")))))
(DFunDef false "foldFunClauses" ((PVar "step") (PVar "end") (PVar "decls")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "end")) (clause ((PCons (PCon "DFunDef" PWild (PVar "n") (PVar "pats") (PVar "body") PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DLetGroup" PWild (PVar "binds")) (PVar "rest"))) (EApp (EApp (EApp (EMethodRef "foldRight") (EApp (EVar "letClauses") (EVar "step"))) (EApp (EVar "go") (EVar "rest"))) (EVar "binds"))) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "go") (EBinOp "::" (EVar "d") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "decls"))))
(DTypeSig false "letClauses" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyVar "b") (TyVar "b"))))) (TyFun (TyCon "LetBind") (TyFun (TyVar "b") (TyVar "b")))))
(DFunDef false "letClauses" ((PVar "step") (PCon "LetBind" (PVar "n") (PVar "clauses") PWild PWild) (PVar "end")) (ELetGroup ((lgb "clause" (clause ((PCon "FunClause" (PVar "pats") (PVar "body")) (PVar "rest")) (EApp (EApp (EApp (EApp (EVar "step") (EVar "n")) (EVar "pats")) (EVar "body")) (EVar "rest"))))) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "clause")) (EVar "end")) (EVar "clauses"))))
(DTypeSig true "funDefs" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "funDefs" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") (PVar "pats") (PVar "body") (PVar "rest")) (EBinOp "::" (ETuple (EVar "n") (ETuple (EVar "pats") (EVar "body"))) (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "recordCandInfo" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "RecordInfo")))
(DFunDef false "recordCandInfo" ((PTuple PWild PWild (PVar "ri"))) (EVar "ri"))
(DTypeSig true "oblIfaceKeys" (TyFun (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "oblIfaceKeys" ((PVar "ir")) (EBlock (DoLet false false (PVar "bare") (EApp (EApp (EVar "TkBare") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irName"))) (DoExpr (EMatch (EApp (EVar "oblIfaceKey") (EVar "ir")) (arm (PCon "TkBare" PWild PWild) () (EListLit (EVar "bare"))) (arm (PVar "ident") () (EListLit (EVar "ident") (EVar "bare")))))))
(DTypeSig true "oblIfaceKey" (TyFun (TyCon "IfaceRef") (TyCon "TabKey")))
(DFunDef false "oblIfaceKey" ((PVar "ir")) (EApp (EApp (EApp (EVar "tabKeyOf") (EVar "NsIface")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))
(DTypeSig true "removeAllS" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeAllS" ((PVar "drop") (PVar "xs")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "x")) (EVar "drop"))))) (EVar "xs")))
(DTypeSig true "sameIfaceDecl" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))
(DFunDef false "sameIfaceDecl" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "tabKeyEq") (EApp (EVar "oblIfaceKey") (EVar "a"))) (EApp (EVar "oblIfaceKey") (EVar "b"))))
(DTypeSig true "namesToSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "namesToSet" ((PVar "names") (PVar "m")) (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "m")))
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
(DTypeSig true "importedBindings" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "importedBindings" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "memberBinding")) (EVar "ms"))))
(DFunDef false "importedBindings" ((PCon "UseWild" PWild)) (EVar "None"))
(DFunDef false "importedBindings" ((PCon "UseName" (PVar "ns"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "selfBinding")) (EApp (EMethodRef "toList") (EApp (EVar "last") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "ns")))))))
(DFunDef false "importedBindings" ((PCon "UseAlias" PWild PWild)) (EApp (EVar "Some") (EListLit)))
(DTypeSig false "memberBinding" (TyFun (TyCon "UseMember") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberBinding" ((PVar "m")) (ETuple (EApp (EVar "useMemberOrigin") (EVar "m")) (EApp (EVar "useMemberLocal") (EVar "m"))))
(DTypeSig true "variantNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Bool"))))
(DFunDef false "variantNamed" (PWild (PList)) (EVar "False"))
(DFunDef false "variantNamed" ((PVar "n") (PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest"))) (EBinOp "||" (EBinOp "==" (EVar "cn") (EVar "n")) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "rest"))))
(DTypeSig true "graphPubDefiners" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "graphPubDefiners" ((PVar "gctx") (PVar "mid")) (EApp (EApp (EVar "definersIn") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deDefiners")) (EVar "mid")))
(DTypeSig true "definersIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "definersIn" ((PVar "tbl") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "tbl")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "rows")) () (EVar "rows"))))
(DTypeSig true "declTopFnNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declTopFnNames" ((PVar "decls")) (EApp (EApp (EApp (EVar "foldFunClauses") (ELam ((PVar "n") PWild PWild (PVar "rest")) (EBinOp "::" (EVar "n") (EVar "rest")))) (EListLit)) (EVar "decls")))
(DTypeSig true "useModuleId" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleId" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "useModuleId" (PWild) (EListLit))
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
