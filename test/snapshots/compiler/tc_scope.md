# META
source_lines=2066
stages=DESUGAR,MARK
# SOURCE
-- tc_scope: name visibility across imports, read off the envelopes: the method-scope ladder (the
-- own, imported and undecided rungs, admission, the method scheme rows it selects
-- (`admittedRowFor`, `annotateImportedMethodRows`), the dispatch-index and impl-existence reads scoped by it), the
-- ctor and record scoped views (candidates, overrides, scoped entries), the interface rows an import
-- makes visible (`importedIfaceRows`) and the interface methods nameable in a module
-- (`nameableIfaceMethodSet`, `nameableIfaceRows`), the method-alias rewrite before
-- inference (`renameAliasedMethods`), and the alias-qualified
-- supply (`import m as A` rows, keys, spellings, ambiguity message, dictionary names and constraint
-- entries).
--
-- Spec: SHADOW section 1.0, S1-NS, S2-DECL; language-design Module System, Import Details; SYNTAX
-- Import aliasing.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_unify`,
-- `tc_decls_variance`, `tc_decls_types`, `tc_decls`, `tc_foreign`, `tc_solve_givens`,
-- `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`, `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  AbsorptionEvent(..),
  MethodScope(..),
  Predicate(..),
  UObligation(..),
  Windowed(..),
  DeclEnvs,
  GraphCtx,
  ImplEnv,
  Kind,
  MethodEntry,
  MethodEnv,
  MethodRow,
  MethodSchemeRow,
  ModuleCtx,
  RecordInfo,
  TcEnv,
  AliasKeyBinding(..),
}
import types.tc_env.{
  addCtor,
  addIfaceRows,
  ctorExportsIndex,
  declEnvVisibleAt,
  declTopFnNames,
  extendMethodRow,
  graphAmbigValues,
  ieImplExistsForHeadOf,
  ifaceMethodNames,
  ifaceMethodRows,
  importedBindings,
  lookupBinding,
  lookupCtor,
  lookupIdxById,
  lookupMethodRowById,
  lookupRecordByName,
  importerMethodRows,
  importerIfaceIndex,
  methodPreludeRow,
  methodRowById,
  methodRowCanCarry,
  methodRowCand,
  methodRowIface,
  namesToSet,
  originMethodName,
  qualKey,
  recordCandInfo,
  reexportedMethodNames,
  siblingCarriedMethodNames,
  variantNamed,
  selectIfaceRows,
}
import types.tc_diag.{pushTypeErrorHelpFixAt, pushTypeErrorOnceAt}
import types.tc_diag_text.{
  ambigReexportHelp,
  ambigReexportMsg,
  ambiguousAliasUseMsg,
  backticked,
}
import frontend.ast.{
  ConPayload(..),
  Decl(..),
  Ident(..),
  Loc(..),
  Ns(..),
  SiblingPair,
  Ty(..),
  TyConOrigin(..),
  UseMember(..),
  UsePath(..),
  Variant(..),
  ifaceIdentity,
  identModule,
  implMethodName,
  mkIdent,
  qualifiedLocal,
  useMemberAlias,
  useMemberLocal,
  useMemberOrigin,
}
import types.repr.{IfaceRef(..), Scheme(..), VecObl(..)}
import support.util.{
  anyList,
  contains,
  dedup,
  filterList,
  isEmptyL,
  joinDot,
  joinWith,
  listLen,
  lookupAssoc,
  reverseL,
  sortUniqS,
}
import string.{endsWith}
import types.registry.{
  HeadKey(..), Registry, spCollided, SpellingPop, spInsert, spRows
}
import support.ordmap.{
  omEmpty, omFromNames, omFromPairs, omHasKey, omInsert, omKeys, omLookup,
  OrdMap
}
import types.disposition.{MethodDisposition(..)}
import types.route_key.{ifaceWordOf}
import types.solver_contract.{Wanted(..)}
import frontend.visibility.{
  AliasSite(..),
  aliasImportSites,
  explicitOverWild,
  isSubjectIn,
  subjectOf,
  useModId,
  writtenImportsOf,
}

-- Canonical order for an admitted set: `(originModule, name)` — §8 I4's own identity
-- pair, rendered through `ifaceIdentity` so an unstamped declaration sorts by its bare
-- name rather than colliding with every other unstamped one.
export
ifaceSortKey : IfaceRef -> String
ifaceSortKey ir = "\{ifaceIdentity ir.irOrigin ir.irName}|\{ir.irName}"

sortIfaceRefs : List IfaceRef -> List IfaceRef
sortIfaceRefs xs = sortIfaceRefsGo xs []

sortIfaceRefsGo : List IfaceRef -> List IfaceRef -> List IfaceRef
sortIfaceRefsGo [] acc = acc
sortIfaceRefsGo (x :: xs) acc = sortIfaceRefsGo xs (sortInsertIfaceRef x acc)

sortInsertIfaceRef : IfaceRef -> List IfaceRef -> List IfaceRef
sortInsertIfaceRef x [] = [x]
-- no dedup arm.  Two declarations with an ABSENT origin render the same sort key
-- (`ifaceIdentity` maps absence to `""`), and dropping one would silently shrink the
-- admitted set — S2-DECL (d) decides BY CARDINALITY, so a merge here is a verdict
-- change.  Sorting is all this does.
sortInsertIfaceRef x (y :: ys)
  | ifaceSortKey x < ifaceSortKey y = x :: y :: ys
  | otherwise = y :: sortInsertIfaceRef x ys

-- This module's own interface declaring [n], as an identity.
ownMethodIdent : List Decl -> String -> Option Ident
ownMethodIdent [] _ = None
ownMethodIdent ((DAttrib _ d) :: rest) n = match ownMethodIdent [d] n
  Some i => Some i
  None => ownMethodIdent rest n
ownMethodIdent ((DInterface { methods, ifaceOrigin, ... }) :: rest) n =
  if contains n (ifaceMethodNames methods) then
    mkIdent NsMethod ifaceOrigin n
  else
    ownMethodIdent rest n
ownMethodIdent (_ :: rest) n = ownMethodIdent rest n

-- The MEMBER filter combined with the `depExportsMethodIdent` identity conjunct
-- prevents #1275 bystander cases: a same-named interface in another module is refused
-- because its spelling passes the member filter but its `Ident` does not appear in
-- `dep`'s export row. [reach] is `MethodNameOnly` at `methodScopeAt`'s rung 1
-- (method-name imports decide when they say anything) and `MethodOrIfaceName` only
-- at rung 2, where rung 1 admitted nothing. See the ladder argument at
-- `methodScopeAt`, and
-- docs/spec/DICT-SEMANTICS.md § "8. Identity, arity, and cross-module elaboration"
-- (I8) for why widening this filter is safe while deciding a declaration by spelling
-- is not.
usePathAdmitsDecl : UsePath -> NameReach -> String -> IfaceRef -> Bool
usePathAdmitsDecl path MethodNameOnly n _ = usePathBindsName path n
usePathAdmitsDecl path MethodOrIfaceName n iface =
  usePathBindsName path n || usePathBindsName path iface.irName

-- Which names of an import witness a method candidate: the method's own name
-- (rung 1 of `methodScopeAt`), or also its interface's (rung 2).
data NameReach = MethodNameOnly | MethodOrIfaceName

-- `None` from importedBindings is the WILDCARD form (`import m.*`), which binds every
-- name the dependency exports — and that is safe: the export test above still admits only
-- the declarations the dependency really provides.  `UseAlias` yields `Some []` and so witnesses
-- nothing — see the #1276 paragraph above for why that is a different defect rather than this
-- one's residue.
usePathBindsName : UsePath -> String -> Bool
usePathBindsName path n = match importedBindings path
  None => True
  Some bs => contains n (map snd bs)

-- Monomorphic and short-circuiting on purpose (`compiler/AGENTS.md`): this runs only for
-- a COLLIDED method name, but when it runs it walks one module's exported-method list.
exportsIdentFor : String -> Ident -> List (String, Ident) -> Bool
exportsIdentFor n ident xs0 = go xs0
  where
    go [] = False
    go ((en, ei) :: rest)
      | en == n && ei == ident = True
      | otherwise = go rest

-- resolve one imported bare member name to its actual key in a dependency's public
-- schemes.  The golden path keys schemes by the bare name; the EMIT path runs after
-- universal mangling (types.private_mangle), which rewrites a definition `member`
-- to `<dep>__member` but leaves the importer's `DUse` member name BARE — so the key
-- is the SUFFIX-matching scheme `…__member` (uniquely identified within THIS dep's
-- own schemes; distinct members never share an `__<name>` suffix).  Try the bare
-- key first (golden), then the `__<name>` suffix (mangled emit path).
memberSuffix : String -> String
memberSuffix n = "__" ++ n

-- Look the member up by its ORIGIN name, bind it under its LOCAL name.  Without an
-- alias the two coincide and this is the historical behaviour.
--
-- On the MANGLED emit path the bare origin is absent (the dep's keys are `<dep>__name`)
-- AND the reference in this module's body has itself been mangled to `<dep>__name` by
-- types/private_mangle — so the suffix-matched entries are passed through under their
-- MANGLED keys, which is exactly the key the mangled reference will look up.  (A member
-- alias is erased by the same mangling, so it needs no rebinding there.)
-- PAYLOAD-GENERIC on purpose (RUN-XMOD-062).  This is the member-resolution half of the
-- ONE admission predicate — "which of a dependency's exported rows does this import form
-- admit, and under which local key" — and it is shared by every consumer of that
-- question rather than re-derived per payload.  Its callers today carry `Scheme`
-- payloads (`importFormSchemes`) and `(definer module, origin name)` payloads
-- (`importDefinersOf`); nothing in the body inspects the payload.
export
resolveMemberRows : (String, String) -> List (String, a) -> List (String, a)
resolveMemberRows (origin, local) depRows = match lookupAssoc origin depRows
  Some s => [(local, s)]
  None => filter (kv => endsWith (memberSuffix origin) (fst kv)) depRows

-- ── THE admission predicate for VALUES, payload-generic (RUN-XMOD-062) ─────────
-- "What does this import form admit out of a dependency's exported rows?", answered
-- ONCE for every caller that asks it.  The forms live in `importedBindings` (wildcard /
-- member list / bare-or-dotted / module alias) and are resolved here; the ALIAS arm is
-- deliberately not special-cased here, because what `A.name` re-keying means is
-- payload-specific — each caller handles `UseAlias` before delegating (see
-- `importFormSchemes`, which routes it to `aliasSchemes`).
--
-- A caller must not re-enumerate the forms.  Three consecutive repairs to the
-- dict-arity identity seam (and its two relocations) each scoped their fix by
-- enumerating import forms by hand, and each enumeration missed a member the next
-- review found — wildcard, then selective re-export, then wildcard re-export.  Routing
-- through this function makes "did we cover every form" a property of ONE definition
-- instead of a hope: a form added to `importedBindings` reaches every caller by
-- construction.  `selectIfaceRows`/`narrowRowToNamed` are the same predicate for
-- interface ROWS (a row is a name plus a list of methods, so its narrowing is
-- per-method rather than per-key) — deliberate mirrors; move them in lockstep.
export
importFormRows : UsePath -> List (String, a) -> List (String, a)
importFormRows path depRows = match importedBindings path
  None => depRows
  Some bindings => flatMap (b => resolveMemberRows b depRows) bindings

-- The declarations of [n] visible at ordinal [cur], in ordinal order.
methodCandsAt : String -> Int -> MethodEnv -> List MethodRow
methodCandsAt n cur env =
  filterList
    (r => declEnvVisibleAt cur r.mrOrd)
    (optionOr [] (omLookup n env.meByName))

-- The nearest-scope-wins ladder `tyOriginScope` (`frontend/resolve.mdk`) argues for
-- the TYPE namespace, run once per (module, spelling) and only when two or more
-- declarations are visible:
--   own    this module's own interface declares [n];
--   rung 1 a use-path that binds the METHOD name and witnesses the declaration;
--   rung 2 only if rung 1 admits nothing: a use-path that names the declaration's
--          INTERFACE and witnesses it (F23, #1351).  Skipped in favour of the
--          prelude's row for a METHOD-BOUND spelling (below);
--   prelude the implicit prelude's declaration, reached only when no rung admitted
--          anything;
--   alias  only without a prelude row: a module alias whose module carries the
--          declaration (`methodAliasedScope`).
-- A rung that admits exactly one declaration decides.  A rung that admits two or more
-- is `MsMany`.  When no rung admits anything, the answer is the prelude's row if it
-- has one, else the alias rung's, else `MsAbsent`: no visible declaration is nameable
-- here.  The ladder never chooses a declaration by its ordinal, which would make the
-- answer a function of module-processing order (S2-DECL (e)); a reader handed `MsMany`
-- must reject the occurrence, not pick a member.  Rungs 1 and 2 read only the imports
-- the source wrote (`writtenImportsOf`): `import m as A` binds no bare method name.
--
-- Rung 1's precedence over rung 2 is grounded in RUN-METHID-116, not S2-DECL (c): a
-- pick is legitimate when the source carries a discriminator, and `import msa.{MA,
-- mth}` beside `import msb.{MB}` names the method on one path only.  A WILDCARD import
-- carries no discriminator yet reaches rung 1 (`usePathBindsName` is True for every
-- name under `UseWild`), so rung 1 reads its witnesses under `explicitOverWild`: an
-- explicit import that witnesses a declaration drops a wildcard's (L2, L3), and only
-- two wildcards or two explicit imports leave rung 1 admitting two.
--
-- [standalone] says whether a standalone function binds [n] in this module
-- (`standaloneValuesRef`).  When none does, the spelling is
-- METHOD-BOUND: resolve bound a bare occurrence of it through this module's own
-- interface, a use-path naming the method (rung 1), or the prelude, and through
-- nothing else, since `import m.{I}` and `import m as A` bind no bare method name.
-- That declaration answers the occurrence (docs/spec/SHADOW-SEMANTICS.md L2, L3),
-- so a prelude row outranks rung 2 there.  Rung 2 still
-- answers a method-bound spelling with no prelude row: resolve rejects every bare
-- occurrence of it, so only readers that answer no occurrence (an `impl` this module
-- writes, say) see that answer.  A standalone-bound spelling keeps the whole ladder,
-- which L2 and L3 leave to the ladder's rungs.
--
-- [me] is the reading module's id: a rung's witness reads each dependency's row as
-- [me] sees it (`depExportsMethodIdent`), so a test sibling's import of its subject
-- witnesses what the subject's plain imports carry.
methodScopeAt : GraphCtx ->
  String ->
  Bool ->
  List Decl ->
  String ->
  Int ->
  DeclEnvs ->
  MethodScope
methodScopeAt gctx me standalone prog n cur envs =
  match methodCandsAt n cur envs.deMethods
    [] => MsAbsent
    [only] => MsOne only
    cs => methodOwnScope gctx me standalone prog n cs

methodOwnScope : GraphCtx ->
  String ->
  Bool ->
  List Decl ->
  String ->
  List MethodRow ->
  MethodScope
methodOwnScope gctx me standalone prog n cs =
  match andThen (ownMethodIdent prog n) (i => methodRowById i cs)
    Some r => MsOne r
    None => methodImportedScope gctx me standalone prog n cs

methodImportedScope : GraphCtx ->
  String ->
  Bool ->
  List Decl ->
  String ->
  List MethodRow ->
  MethodScope
methodImportedScope gctx me standalone prog0 n cs =
  let prog = writtenImportsOf prog0
  match methodRungOne gctx me prog n cs
    [only] => MsOne only
    [] => match if standalone then None else methodPreludeRow n cs
      Some r => MsOne r
      None =>
        match (filterList
          (r => methodCandAdmitted gctx me prog n (methodRowCand r))
          cs)
          [only] => MsOne only
          rung2 => methodUndecided gctx me prog n cs rung2
    rung1 => methodUndecided gctx me prog n cs rung1

-- Rung 1's survivors among [cs], in [cs]' order: each import's witnessed
-- candidates under `explicitOverWild`, every row spelled [n].
methodRungOne : GraphCtx ->
  String ->
  List Decl ->
  String ->
  List MethodRow ->
  List MethodRow
methodRungOne gctx me prog n cs =
  let witnessed =
    explicitOverWild
      (_ => n)
      (_ => True)
      (d =>
        filterList (r => methodCandImported gctx me [d] n (methodRowCand r)) cs)
      prog
  filterList (r => anyList (w => w.mrIdent == r.mrIdent) witnessed) cs

-- The method names `import m as A` brings in beside the alias, from [names] (m's
-- method names, its re-exported ones included): every one m does not also declare
-- as a top-level value.  m's own standalone of that name is what `A.name` denotes,
-- and an alias binds no bare name (docs/spec/SHADOW-SEMANTICS.md L2).
aliasMethodNames : List Decl -> List String -> List String
aliasMethodNames decls names =
  let own = namesToSet (declTopFnNames decls) omEmpty
  filterList (n => not (omHasKey n own)) (dedup names)

-- ── import aliasing of an interface/impl METHOD ─────────────────────────────────
-- A method is GLOBAL-BY-NAME.  Impl coalescing, dispatch routing, the emitter's method
-- tables and the METHOD-side dict-arity tables are every one of them keyed by the
-- method's own name, and there is exactly ONE cell per name — a method is deliberately
-- NOT a per-module binding (eval.mdk's globalCells / coalesceImpls).  So an alias of a
-- method is not a new binding at all: it is a second SPELLING of the same method.
--
-- No alias spelling is resolved here, module or member.  The alias spelling is what
-- makes the occurrence decidable.  Erasing `A.area` makes it the same name as an
-- unrelated imported standalone `area`, and the standalone shadow wins; erasing a
-- member alias `import m.{area as computeArea}` makes the alias and a bare `area`
-- one name, so the import's method captures an `area` that resolve bound to
-- another declaration.  Inference gets the spelling supplied to it
-- (`aliasQualifiedMethodEntries`, `moduleMarkCtx`, `originMethodName`) and
-- `resolveAliasMethodSpellings` puts the occurrence back under its origin name once
-- inference is done, so every stage after elaboration still sees an ordinary method
-- reference and needs no alias awareness.
--
-- That is also precisely why the METHOD-side predicate carrier and its qualified
-- scoped projection need no alias re-keying the
-- way funConstraintsRef did: by the time they are built, no aliased method name survives.
-- The standalone `=>`-constrained functions are the opposite case — they ARE per-module
-- bindings that keep their local name, which is why they needed the re-keying.
--
-- What this pass does rewrite is a module alias's `DUse`: it keeps its own non-method
-- values and an `import m.{…m's methods…}` is appended beside it, so the origin name is
-- in scope for the occurrence `resolveAliasMethodSpellings` resolves it to.  A member
-- alias's `DUse` loses the member in that same restore, after inference.
-- Beside the rewritten modules it returns each module's admissions, which the drive's
-- mint installs (`GraphCtx.graphAdmittedMethodsRef`, read by `admittedIn`).
--
-- Each importer reads a module's method set under `frontend.visibility.viewFor`
-- [siblings]: a test sibling reads its subject's full set, every other importer the
-- exported one.
export
renameAliasedMethods : List SiblingPair ->
  List Decl ->
  List (String, List Decl) ->
  (OrdMap (List (String, String)), List (String, List Decl))
renameAliasedMethods siblings coreDecls modules =
  let coreEntry = ("core", declMethodNames coreDecls)
  let coreIfaces = addIfaceRows "core" coreDecls omEmpty
  let sets = methodsPerMidGo siblings [coreEntry] coreIfaces modules
  let exported = coreEntry :: map ((m, e, _) => (m, e)) sets
  let fulls = map ((m, _, f) => (m, f)) sets
  let seenBy importer = match subjectOf siblings importer
    None => exported
    Some s => match lookupAssoc s fulls
      Some full => (s, full) :: exported
      None => exported
  let admitted =
    omFromPairs
      (map
        ((mid, prog) => (mid, synthesizedAdmissions (seenBy mid) prog))
        modules)
      omEmpty
  (admitted, map (p => renameAliasedMethodsIn (seenBy (fst p)) p) modules)

-- Every method of an alias-imported module, the names `deAliasMethodImports` admits.
-- The seed never sees that synthetic import (`explicitOverWild`), so `importSeed` reads
-- this only to leave a written import of one of those methods without a supplier.
synthesizedAdmissions : List (String, List String) ->
  List Decl ->
  List (String, String)
synthesizedAdmissions _ [] = []
synthesizedAdmissions mm ((DAttrib _ d) :: rest) =
  synthesizedAdmissions mm (d :: rest)
synthesizedAdmissions mm ((DUse _ path _) :: rest) =
  let mid = useModId path
  let here = match lookupAssoc mid mm
    None => []
    Some methods => match path
      UseAlias _ _ => map (n => (mid, n)) methods
      _ => []
  here ++ synthesizedAdmissions mm rest
synthesizedAdmissions mm (_ :: rest) = synthesizedAdmissions mm rest

-- A module's method set is what it DECLARES *plus what it RE-EXPORTS*, folded in
-- dependency-first (loader) order so a re-export resolves against its source's
-- already-computed set (and a >1-hop chain still resolves).
--
-- The `++ reexportedMethodNames` half is needed for every re-exporter, core or not:
-- with a set limited to the module's own `declMethodNames`, a re-exported method is not
-- listed, so at an importer's `import reExporter.{method as alias}` neither half of the
-- rewrite fires — the alias is not dropped from the DUse (b) and references are not
-- renamed to the origin (a).  `run` would still work (eval's import frame binds the
-- alias to the origin's cell), but a method is global-by-name with no per-module symbol,
-- so EMIT would have nothing to bind `alias` to and `build` would die with
-- `unbound variable '<alias>'`.
-- [ifaces] folds each module's interface rows beside, for `export import m.{I}`.
-- Each row is (module, exported set, full set); the full set differs only for a test
-- subject, whose sibling also reads what its plain imports carry.
methodsPerMidGo : List SiblingPair ->
  List (String, List String) ->
  OrdMap (List (String, List String)) ->
  List (String, List Decl) ->
  List (String, List String, List String)
methodsPerMidGo _ _ _ [] = []
methodsPerMidGo siblings acc ifaces ((mid, decls) :: rest) =
  let names = declMethodNames decls ++ reexportedMethodNames acc ifaces decls
  let exported = aliasMethodNames decls names
  let full =
    if isSubjectIn siblings mid then
      aliasMethodNames
        decls
        (names ++ siblingCarriedMethodNames acc ifaces decls)
    else
      exported
  (mid, exported, full)
    :: methodsPerMidGo
      siblings
      ((mid, exported) :: acc)
      (addIfaceRows mid decls ifaces)
      rest

-- Only a MODULE alias is rewritten before inference (`deAliasMethodImports`).  A
-- member alias reaches inference as written, so `import m.{mth as loc}` binds `loc`
-- and not `mth`; `resolveAliasMethodSpellings` restores the origin name afterwards.
-- The pass is a no-op on a module whose imports name no method.
renameAliasedMethodsIn : List (String, List String) ->
  (String, List Decl) ->
  (String, List Decl)
renameAliasedMethodsIn methodsPerMid (mid, prog) =
  (mid, flatMap (deAliasMethodImports methodsPerMid) prog)

-- `import m as A` is kept (its non-method values are still `A.f`) and gains a sibling
-- `import m.{…m's methods…}`, the origin name `resolveAliasMethodSpellings` resolves
-- `A.area` to once inference is done.  The rewrite is recorded in
-- `graphAdmittedMethodsRef` (`synthesizedAdmissions`), because the resolver never saw
-- it.  The added import keeps the alias import's path and location, which is how the
-- method scope ladder tells it from a written one (`writtenImportsOf`).
deAliasMethodImports : List (String, List String) -> Decl -> List Decl
deAliasMethodImports mm (DAttrib attrs d) =
  map (DAttrib attrs) (deAliasMethodImports mm d)
deAliasMethodImports mm (d@(DUse pub path loc)) =
  match lookupAssoc (useModId path) mm
    None => [d]
    Some methods => match path
      UseAlias quals _ => match methodMembersOf methods loc
        [] => [d]
        mems => [d, DUse pub (UseGroup quals mems) loc]
      _ => [d]
deAliasMethodImports _ d = [d]

methodMembersOf : List String -> Loc -> List UseMember
methodMembersOf methods loc = map (n => UseMember n False loc None) methods

-- every interface/impl method name a decl list declares (interface methods with or
-- without a default, plus impl method names).
declMethodNames : List Decl -> List String
declMethodNames decls = dedup (flatMap declMethodNamesOf decls)

declMethodNamesOf : Decl -> List String
declMethodNamesOf (DAttrib _ d) = declMethodNamesOf d
declMethodNamesOf (DInterface { methods, ... }) = ifaceMethodNames methods
declMethodNamesOf (DImpl { methods, ... }) = map implMethodName methods
declMethodNamesOf _ = []

-- The import seed's rows for [prog], one import at a time, under
-- `explicitOverWild`.  A row with a supplier binds its name; one without (a
-- method admitted for dispatch) binds nothing.  An explicit `import core …`
-- binds every local it names, though the seed holds a row only for a rename:
-- the base seed already holds core's names under their own spellings.  Each
-- local enters the rule as a binding row that seeds nothing.
export
seedExplicitOverWild : (List Decl -> env -> List (String, (Option String, a))) ->
  List Decl ->
  env ->
  List (String, (Option String, a))
seedExplicitOverWild seedOf prog env =
  flatMap
    seededRow
    (explicitOverWild
      fst
      (row => fst (snd row))
      (d =>
        map (n => (n, (True, None))) (coreImportLocals d)
          ++ map
            (row => (fst row, (isSome (fst (snd row)), Some row)))
            (seedOf [d] env))
      prog)

seededRow : (String, (Bool, Option a)) -> List a
seededRow (_, (_, Some row)) = [row]
seededRow _ = []

-- The local names an import of `core` binds bare: none for a wildcard or an alias.
coreImportLocals : Decl -> List String
coreImportLocals (DAttrib _ d) = coreImportLocals d
coreImportLocals (DUse _ path _) =
  if useModId path == "core" then
    map snd (optionOr [] (importedBindings path))
  else
    []
coreImportLocals _ = []

-- No rung decided.  [admitted] is the deciding rung's survivors (zero or two-plus).
methodUndecided : GraphCtx ->
  String ->
  List Decl ->
  String ->
  List MethodRow ->
  List MethodRow ->
  MethodScope
methodUndecided gctx me prog n cs [] = match methodPreludeRow n cs
  Some r => MsOne r
  None => methodAliasedScope gctx me prog n cs
methodUndecided _gctx _ _ _ _ admitted =
  MsMany (sortIfaceRefs (map methodRowIface admitted))

-- The last rung: a declaration reached only through a module alias.  The alias binds
-- no bare name, so it never outranks a written import or the prelude, but S1-NS (a)(ii)
-- still admits its method into S1's operand.  A bare spelling something else binds (an
-- imported or own standalone) therefore reads the aliased declaration here, and S2-DECL
-- takes the receiver argument and the impl query from it.
methodAliasedScope : GraphCtx ->
  String ->
  List Decl ->
  String ->
  List MethodRow ->
  MethodScope
methodAliasedScope gctx me prog n cs =
  let sites = aliasImportSites prog
  match filterList (r => aliasWitnessesMethod gctx me sites n r.mrIdent) cs
    [] => MsAbsent
    [only] => MsOne only
    aliased => MsMany (sortIfaceRefs (map methodRowIface aliased))

aliasWitnessesMethod : GraphCtx ->
  String ->
  List AliasSite ->
  String ->
  Ident ->
  Bool
aliasWitnessesMethod gctx me sites n ident =
  anyList
    (s =>
      let dep = joinDot s.asQuals
      dep /= "core" && depExportsMethodIdent gctx me dep n ident)
    sites

-- THIS module's answer for [n]: the reading module's declarations and ordinal are
-- installed by `checkBodyImpl` (`methodScopeCtxRef`); before that point, and in a
-- `ModuleCtx` no module installed, every spelling is absent.
methodScopeHere : ModuleCtx -> String -> MethodScope
methodScopeHere mctx n = match mctx.mcCells.methodScopeCtxRef.value
  None => MsAbsent
  Some (prog, cur) => match omLookup n mctx.mcCells.methodScopeMemoRef.value
    Some s => s
    None =>
      let s =
        methodScopeAt
          mctx.mcGraph
          mctx.mcCells.currentModuleRef.value
          (omHasKey n mctx.mcCells.standaloneValuesRef.value)
          prog
          n
          cur
          mctx.mcGraph.declEnvsRef.value
      mctx.mcCells.methodScopeMemoRef :=
        omInsert n s mctx.mcCells.methodScopeMemoRef.value
      s

-- The declaration this module's scope decides for [n], as the payload every
-- single-winner reader consumes: `None` when no declaration is visible, none is
-- nameable, or two or more are admitted (`methodAdmittedHere` holds that set).
-- Alias spellings (`A.mth`, and a member alias's local name) are a separate supply
-- (`aliasQualifiedMethodEntries`), read first: an alias key is a name one of this
-- module's imports binds to that declaration, which is the binding resolve chose.
export
methodEntryHere : ModuleCtx -> String -> Option MethodEntry
methodEntryHere mctx n =
  match omLookup n mctx.mcCells.methodAliasEntriesRef.value
    Some e => Some e
    None => match methodScopeHere mctx n
      MsOne r => Some r.mrEntry
      _ => None

-- The interface of `methodEntryHere`'s declaration.
export
methodIfaceHere : ModuleCtx -> String -> Option IfaceRef
methodIfaceHere mctx n =
  map ((iface, _, _, _) => iface) (methodEntryHere mctx n)

-- The admitted SET for [n] — non-empty ONLY when two or more declarations are
-- admitted, so `[]` means "the single-winner projection is correct here", not
-- "nothing is admitted".
export
methodAdmittedHere : ModuleCtx -> String -> List IfaceRef
methodAdmittedHere mctx n = match methodScopeHere mctx n
  MsMany ifs => ifs
  _ => []

-- The interfaces an impl query about [n] may be answered by: the one declaration the
-- scope decides, or NONE when two or more are admitted.  An impl query is asked about
-- one goal, built from one declaration's receiver position, so no row of the admitted
-- set is answerable for it by the set alone: the union would admit an impl of the
-- other declaration's interface (S2-DECL (b)).  The per-declaration queries S2-DECL (d)
-- asks pass their declaration explicitly.  `None` only when this
-- module's scope admits nothing for [n], which `ieRowAdmittedBy` reads as the
-- bare-name answer.
export
methodAdmissionHere : ModuleCtx -> String -> Option (List IfaceRef)
methodAdmissionHere mctx n = match methodIfaceHere mctx n
  Some iface => Some [iface]
  None => if isEmptyL (methodAdmittedHere mctx n) then None else Some []

-- The visible declarations of [n] at the reading module's ordinal, for the
-- alias-qualified supply (`aliasMethodKeyEntry`) and the admitted-set readers.
export
methodVisibleHere : ModuleCtx -> String -> List MethodRow
methodVisibleHere mctx n = match mctx.mcCells.methodScopeCtxRef.value
  None => []
  Some (_, cur) => methodCandsAt n cur mctx.mcGraph.declEnvsRef.value.deMethods

-- C5: the dispatch-arg index of an interface method, from the graph-wide map
-- methodDispatchIdxByIdRef (built by checkModuleFullImpl from every interface decl).
-- Ungated, unlike argDispatchOf — standalone-shadow detection must run on the eval path too.
export
methodDispatchIdx : ModuleCtx -> String -> Option Int
methodDispatchIdx mctx name =
  dispatchIdxScoped mctx name mctx.mcCells.methodDispatchIdxByIdRef.value

-- the dispatch-arg index of an arg-position method, but only when stamping is
-- enabled (the emit path) — off, every EMethodAt is a return-position site.
export
argDispatchOf : ModuleCtx -> String -> Option Int
argDispatchOf mctx name =
  dispatchIdxScoped mctx name mctx.mcGraph.argDispatchIdxByIdRef.value

-- ── the IDENTITY-SCOPED dispatch-index read ─────────────────────────────────────
--
-- Both readers answer "which argument position is dispatch-relevant for the bare name
-- [name]" from the declaration `methodScopeAt` admits for [name] in THIS module, then that
-- declaration's own row out of the identity-keyed table.  It is a LOOKUP, not a second
-- resolver: the resolution happens in `methodScopeAt` (RUN-METHID-056).  A first-match
-- `lookupAssoc` over the decl-walk order of `argDispatchIndices` would not do: when two
-- interfaces declare the same method name at DIFFERENT dispatch indices that order is
-- module-processing order, so import-clause order would decide the RECEIVER ARGUMENT of an
-- occurrence (#1351; measured `idx=0` on three orderings and `idx=1` on the other three,
-- on all three arms).
--
-- Both readers go through ONE accessor on purpose.  `argDispatchOf` has THREE callers
-- (`inferMethodAt`'s return-route decision and the stamp-worthiness predicate).
-- They answer ONE question, so they move as a SET (RUN-METHID-004/093); one shared accessor
-- makes a partial move unrepresentable.
--
-- A miss is `None`, with no fall-back to a bare-name table: that table's first-match
-- answer IS #1351's order-dependence.  `None` never stands in for an index the scope could
-- have supplied:
--
--   * `methodEntryHere` answers from `methodScopeAt`: an entry when the scope decides
--     one declaration, `None` when none is visible or nameable, and `None` when two or
--     more are admitted.  The last case has no single declaration whose index could
--     be the answer, and a bare-name table would only pick one by decl-walk order;
--     the admitted-set occurrence check reads each admitted declaration's own index.
--   * `argNames`' consumer is already scoped: `moduleMarkCtx` keeps only
--     `filterList keep argNames` (keep = `nameableIfaceMethodSet` of the module's own
--     decls) for the group marker, so a name this module cannot name is never marked
--     `EMethodAt` and never reaches here.
--   * Measured with the fall-back arm panic-instrumented: across 327 programs
--     (the shadow, import-order and must-fail fixture corpora) on `check`,
--     `run` AND `build` — the last being the only path where `argDispatchOf`'s stamping
--     gate is open — plus the compiler's own self-compile, the fall-back arm decided
--     ZERO sites.  `methodIfaceHere` never missed at all; the id-table miss did occur
--     (`fromInt`) and the bare table missed there too, so both spellings answer `None`.
--
-- ── The two fields this reader consumes ──
-- `argDispatchIdxByIdRef` (`GraphCtx`) / `methodDispatchIdxByIdRef` (`ModuleCtx`), keyed
-- `(IfaceRef, method name)`.  The `IfaceRef` half carries `irOrigin`, the module-identity
-- component, so a bare method name shared by two interfaces in different modules gets
-- distinct rows instead of colliding.  They are the ONLY dispatch-index tables.
--
-- Their prose lives HERE, not on the fields, because `data GraphCtx` has the
-- two-line `data X =` / `  | X {` header shape that #829 ([T-PERRUN-COMMENTS])
-- corrupts: a trailing `--` comment on a field survives `fmt --write` only by moving
-- onto a DIFFERENT field, and `fmt --check` does not catch it — measured live at L1,
-- where one `fmt --write` silently relocated two field comments.
--
-- No bare-name dispatch-index table exists.  `argNames` — the one use of such a table that
-- was a NAME SET rather than an index lookup — is a pure local
-- `map fst (argDispatchIndices …)` at both of its sites (`markSetsOf`): the same
-- structural walk, so no third copy of the universe survives.
dispatchIdxScoped : ModuleCtx ->
  String ->
  List ((IfaceRef, String), Int) ->
  Option Int
dispatchIdxScoped mctx name byId = do
  iface <- methodIfaceHere mctx name
  lookupIdxById iface (originMethodName mctx name) byId

-- The impl-existence test ranges over the impls in the module's scope, the import
-- closure (`docs/spec/SHADOW-SEMANTICS.md`), never filtered by what the querying module
-- can name.
--
-- The admitted declaration is read here, inside the one query, from `name` alone, so every
-- caller names one population and asks one question.
--
-- The query is scoped to a declaration: the admitted declaration supplies both the
-- receiver argument and the impl
-- query, which asks *"does an `impl` of THAT interface exist at the receiver's head
-- tycon"* — never merely *"does some impl declaring a method spelled `name` exist at
-- that head"*, which would answer True about an impl of a declaration the module
-- cannot even name. This narrows what the query ASKS, never which
-- modules' instances may answer: the env's scope decides that (`DICT-SEMANTICS.md`
-- §8 I5), and `ieHeadRows … env` applies it.
export
ieImplExistsForHead : ModuleCtx -> ImplEnv -> String -> HeadKey -> Bool
ieImplExistsForHead mctx env name hk =
  -- goal-side key AND the admitted declaration both projected ONCE, here — see
  -- `headTabOf` for why the goal key is hoisted; the `omLookup` is hoisted for the
  -- same reason ([T-PERF-HUNT]: Medaka is strict, so an in-loop projection is rebuilt
  -- once per row).  The scan itself stays the same single linear walk of `ieHeadRows`
  -- with one more conjunct per row — no rescan, no new bucket.
  ieImplExistsForHeadOf mctx env name hk (methodAdmissionHere mctx name)

-- The admission `methodIfaceHere` reads, rendered as the word an impl's dispatch entry carries for its
-- interface (`route_key.ifaceWordOf`, the first field of its canonical route key),
-- so an engine can compare the two with `==`.  `""` for a name this module admits
-- no interface method for.
export
admittedIfaceWord : ModuleCtx -> String -> String
admittedIfaceWord mctx name = match methodIfaceHere mctx name
  Some iface => ifaceWordOf iface.irOrigin iface.irName
  None => ""

-- ── the alias-qualified method spellings: a SUPPLY ──────────────────────────────
-- `import m as A` … `A.mth` keeps its `A.mth` spelling all the way through inference,
-- on every driver, so every reader keyed by the OCCURRENCE name misses unless it is
-- supplied.  `recordImplObligation` is one of them: without the supply an
-- alias-qualified method call records no impl obligation, and `check` accepts a program
-- with no matching impl anywhere.
--
-- The supply adds `A.<method>` → the entry of the declaration the module's scope binds
-- the key to (`frontend/name_scope.mdk`, SHADOW-SEMANTICS L10, read through
-- `msAliasKey`).  Additive against the bare-name scope answer (`methodScopeAt`): a bare
-- method name can never be spelled with a dot, so no name that already had an answer
-- gets a different one.  A key the scope binds to a value is that value (L5) and gets
-- no entry; the value-side tables answer it.
--
-- Decided PER KEY, not per insertion: gather every (alias import × exported method)
-- candidate row first, group by key, and insert only where all the rows under the key
-- name ONE declaration identity.  Identity, not module id: a re-export hop reaches the
-- same declaration through two module ids and is not ambiguous.  Two modules aliased
-- under one name that both carry a method `mth` mint the same key `A.mth`; a plain
-- `omInsert` would let the later import win, so the verdict would depend on import
-- order.  Such a key gets `T-AMBIGUOUS-ALIAS-METHOD` and no entry, in either order,
-- at the import, so a program carrying the colliding pair but never spelling `A.mth`
-- is rejected too.  A key the scope binds to a method and a value gets no entry and
-- no diagnostic here: its occurrence is rejected (`R-AMBIGUOUS-OCCURRENCE`) by resolve,
-- or by `reportMixedAliasUse` where resolve does not run, and a program that never
-- spells it has nothing to reject (L10 locates the ambiguity at the occurrence).
--
-- Not a de-aliasing rewrite of the occurrence.  Rewriting `A.mth` to bare `mth` on
-- this path erases the distinction that makes the occurrence decidable:
-- `import fmod.{mth}` beside `import ifacea as A` then makes `A.mth` and `mth` the
-- same name, and the standalone shadow wins.
export
aliasQualifiedMethodEntries : ModuleCtx ->
  String ->
  List Decl ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind)) ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind))
aliasQualifiedMethodEntries mctx mid prog tab =
  let grouped =
    aliasMethodKeyGroup (aliasMethodKeyCands mctx.mcGraph mid prog) omEmpty
  aliasMethodKeyApply mctx mid grouped (omKeys grouped) tab

-- one CANDIDATE row per (alias import × method the aliased module exports):
-- (the local `A.<method>` key, the bare method name, the aliased module id, that
-- method's own declaration identity, the `import … as A` span the row came from),
-- less the rows module [mid]'s scope does not bind the key to (`aliasRowsInScope`).
-- Gathering before inserting is what makes the answer independent of import order.
-- A member alias (`import m.{mth as loc}`) contributes a row the same way, keyed `loc`.
aliasMethodKeyCands : GraphCtx ->
  String ->
  List Decl ->
  List (String, String, String, Ident, Loc)
aliasMethodKeyCands gctx mid prog =
  aliasRowsInScope
    gctx
    mid
    (useKeyCands (moduleAliasKeys gctx mid) prog
      ++ memberAliasCands gctx mid prog)

-- The candidate rows module [mid]'s scope keeps.  A key it binds to a value keeps
-- none; a key it binds to one method keeps the rows of that method's identity; a
-- key it binds to several declarations keeps the rows of the methods among them,
-- so a method a surface's own declaration settles is not counted; an unanswered
-- key keeps its rows.  The per-key decision (`aliasMethodKeyApply`) reads the
-- binding again for an ambiguous one.
aliasRowsInScope : GraphCtx ->
  String ->
  List (String, String, String, Ident, Loc) ->
  List (String, String, String, Ident, Loc)
aliasRowsInScope gctx mid rows =
  filterList (r => aliasRowKept (aliasKeyIn gctx mid (aliasRowKey r)) r) rows

aliasRowKept : AliasKeyBinding -> (String, String, String, Ident, Loc) -> Bool
aliasRowKept AliasKeyValue _ = False
aliasRowKept (AliasKeyMethod i) (_, _, _, ident, _) = ident == i
aliasRowKept (AliasKeyAmbiguous methods _) (_, _, _, ident, _) =
  anyList (== ident) methods
aliasRowKept AliasKeyUnknown _ = True

-- What module [mid]'s scope binds alias key [k] to, once the drive's mark sets
-- exist; a driver that installs none leaves every key to its candidate rows.
aliasKeyIn : GraphCtx -> String -> String -> AliasKeyBinding
aliasKeyIn gctx mid k = match gctx.markSetsRef.value
  Some ms => ms.msAliasKey mid k
  None => AliasKeyUnknown

-- A method occurrence of alias key [k] that the module's scope binds to a method
-- and a value is the located ambiguity of SHADOW-SEMANTICS L10(b), reported here
-- under resolve's code for the drives that run no resolve (the native `test`
-- and doctest builds); the supply gives such a key no entry.  Where resolve ran
-- it rejected this occurrence first.
export
reportMixedAliasUse : ModuleCtx -> String -> Unit
reportMixedAliasUse mctx k = match aliasUseBinding mctx k
  AliasKeyAmbiguous methods (values@(_ :: _)) =>
    pushTypeErrorOnceAt
      mctx
      RAmbiguousOccurrence
      None
      (ambiguousAliasUseMsg
        k
        (listLen methods + listLen values)
        (dedup (map identModule methods ++ values)))
  _ => ()

-- What the current module's scope binds [k] to, when [k] is one of the alias
-- spellings its imports bring.
aliasUseBinding : ModuleCtx -> String -> AliasKeyBinding
aliasUseBinding mctx k
  | omHasKey k mctx.mcCells.aliasMethodOriginsRef.value =
    aliasKeyIn mctx.mcGraph mctx.mcCells.currentModuleRef.value k
  | otherwise = AliasKeyUnknown

-- The member-alias rows of [prog], module [importer]'s declarations, less any whose
-- local name [prog] itself declares at top level: an own top-level value shadows an
-- import of the same local name, so that occurrence is the module's declaration and
-- the import supplies no spelling.
export
memberAliasCands : GraphCtx ->
  String ->
  List Decl ->
  List (String, String, String, Ident, Loc)
memberAliasCands gctx importer prog =
  let own = namesToSet (declTopFnNames prog) omEmpty
  filterList
    (r => not (omHasKey (aliasRowKey r) own))
    (useKeyCands (memberAliasKeys gctx importer) prog)

useKeyCands : (UsePath -> Loc -> List (String, String, String, Ident, Loc)) ->
  List Decl ->
  List (String, String, String, Ident, Loc)
useKeyCands _ [] = []
useKeyCands f ((DAttrib _ d) :: rest) = useKeyCands f [d] ++ useKeyCands f rest
useKeyCands f ((DUse _ path loc) :: rest) = f path loc ++ useKeyCands f rest
useKeyCands f (_ :: rest) = useKeyCands f rest

moduleAliasKeys : GraphCtx ->
  String ->
  UsePath ->
  Loc ->
  List (String, String, String, Ident, Loc)
moduleAliasKeys gctx importer (path@(UseAlias _ a)) loc =
  aliasMethodKeysFor gctx importer a (useModId path) loc
moduleAliasKeys _gctx _ _ _ = []

memberAliasKeys : GraphCtx ->
  String ->
  UsePath ->
  Loc ->
  List (String, String, String, Ident, Loc)
memberAliasKeys gctx importer (path@(UseGroup _ ms)) loc =
  flatMap (memberAliasMethodKeys gctx importer (useModId path) loc) ms
memberAliasKeys _gctx _ _ _ = []

-- `import m.{mth as loc}`: the local `loc` is a spelling of `m`'s method `mth`, keyed
-- under the local name.  It binds `loc` and nothing else, so a bare `mth` in the same
-- module is answered by whatever else binds it (the prelude, another import).
memberAliasMethodKeys : GraphCtx ->
  String ->
  String ->
  Loc ->
  UseMember ->
  List (String, String, String, Ident, Loc)
memberAliasMethodKeys gctx importer mid loc m = match useMemberAlias m
  None => []
  Some local =>
    let origin = useMemberOrigin m
    map
      (r => (local, origin, mid, snd r, loc))
      (filterList (r => fst r == origin) (importerMethodRows gctx importer mid))

-- every method the aliased module's row carries as [importer] reads it
-- (`importerMethodRows`: its test sibling reads the full view), under the local
-- `A.<method>` spelling and carrying that method's own declaration identity, never a
-- bare-name last-write-wins pick.
aliasMethodKeysFor : GraphCtx ->
  String ->
  String ->
  String ->
  Loc ->
  List (String, String, String, Ident, Loc)
aliasMethodKeysFor gctx importer a mid loc =
  aliasMethodKeyRows a mid loc (importerMethodRows gctx importer mid)

aliasMethodKeyRows : String ->
  String ->
  Loc ->
  List (String, Ident) ->
  List (String, String, String, Ident, Loc)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
aliasMethodKeyRows _ _ _ [] = []
aliasMethodKeyRows a mid loc ((mname, ident) :: rest) =
  (qualifiedLocal a mname, mname, mid, ident, loc)
    :: aliasMethodKeyRows a mid loc rest

-- Group the candidate rows BY KEY.  An OrdMap rather than a per-key `filterList` over
-- the whole row list: aliases × exported methods is small but the pairwise shape is the
-- quadratic compiler/AGENTS.md keeps finding, and there is no reason to mint another.
aliasMethodKeyGroup : List (String, String, String, Ident, Loc) ->
  OrdMap (List (String, String, String, Ident, Loc)) ->
  OrdMap (List (String, String, String, Ident, Loc))
aliasMethodKeyGroup [] g = g
aliasMethodKeyGroup (r :: rest) g =
  let k = aliasRowKey r
  aliasMethodKeyGroup rest (omInsert k (optionOr [] (omLookup k g) ++ [r]) g)

-- One decision per KEY.  Exactly one declaration identity behind it supplies the
-- entry, unless the scope binds the key to that method and a value as well.  Two or
-- more give no entry and a hard ambiguity diagnostic; suppressing the entry is what
-- keeps the follow-on `No impl of <the loser>` message, which names an interface the
-- occurrence never unambiguously picked, from being reported instead of the cause.
aliasMethodKeyApply : ModuleCtx ->
  String ->
  OrdMap (List (String, String, String, Ident, Loc)) ->
  List String ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind)) ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind))
aliasMethodKeyApply mctx mid g xs0 tab0 = go xs0 tab0
  where
    go [] tab = tab
    go (k :: rest) tab =
      let hits = optionOr [] (omLookup k g)
      let tab2 = match aliasRowIdents hits []
        [] => tab
        [_] => match aliasKeyIn mctx.mcGraph mid k
          AliasKeyAmbiguous _ _ => tab
          _ => aliasMethodKeyEntry mctx k hits tab
        _ =>
          pushTypeErrorOnceAt
            mctx
            TAmbiguousAliasMethod
            (aliasRowLastLoc hits)
            (aliasAmbiguityMsg k hits)
          tab
      go rest tab2

aliasMethodKeyEntry : ModuleCtx ->
  String ->
  List (String, String, String, Ident, Loc) ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind)) ->
  OrdMap (IfaceRef, List String, Ty, List (String, List Kind))
aliasMethodKeyEntry _mctx _ [] tab = tab
aliasMethodKeyEntry mctx k ((_, mname, _, ident, _) :: _) tab =
  match methodRowById ident (methodVisibleHere mctx mname)
    None => tab
    Some r => omInsert k r.mrEntry tab

aliasRowKey : (String, String, String, Ident, Loc) -> String
aliasRowKey (k, _, _, _, _) = k

-- ── the alias-qualified spellings, as a NAME MAP ────────────────────────────────
-- The candidate rows above answer "what does `A.mth` mean"; three readers downstream
-- ask the cheaper question "which occurrence spellings are a method of this module's
-- import scope, and what is the origin name behind each".  This projection is over
-- the candidate rows the scope keeps; the supply (`aliasMethodKeyApply`) additionally
-- drops a key whose candidates are ambiguous (`T-AMBIGUOUS-ALIAS-METHOD`, loud), a key
-- the scope binds to a method and a value (rejected at its occurrence), and
-- a key whose method lookup misses (silent).  So the three readers below see a
-- SUPERSET of the supply's spellings: on the ambiguous keys the program is rejected
-- wherever it spells one; on the miss the readers treat a spelling as a method the
-- supply has no entry for — no program reaching that arm has been constructed, and the
-- invariant is stated here rather than assumed:
--   * `moduleMarkCtx` — the mark sets are keyed by the OCCURRENCE, so the dotted
--     spelling has to join them or `rewriteArgScoped` never marks the occurrence.
--   * `originMethodName` — the by-identity dispatch-index rows are keyed by the
--     method's own declared name, which the dotted spelling is not.
--   * `resolveAliasMethodSpellings` — after inference, the dotted spelling goes back
--     to the origin so every bare-name method table downstream (eval's coalesced
--     cells and per-tag `requires` counts, the emitter's method tables) is unchanged.
export
aliasMethodSpellings : GraphCtx -> String -> List Decl -> List (String, String)
aliasMethodSpellings gctx mid prog =
  map aliasRowSpelling (aliasMethodKeyCands gctx mid prog)

-- The `A.mth` spellings of `aliasMethodSpellings`, with their origin names.
export
qualifiedAliasSpellings : GraphCtx ->
  String ->
  List Decl ->
  List (String, String)
qualifiedAliasSpellings gctx mid prog =
  map
    aliasRowSpelling
    (aliasRowsInScope gctx mid (useKeyCands (moduleAliasKeys gctx mid) prog))

-- The member-alias locals of `aliasMethodSpellings`, with their origin names.
export
memberAliasSpellings : GraphCtx -> String -> List Decl -> List (String, String)
memberAliasSpellings gctx mid prog =
  map
    aliasRowSpelling
    (aliasRowsInScope gctx mid (memberAliasCands gctx mid prog))

aliasRowSpelling : (String, String, String, Ident, Loc) -> (String, String)
aliasRowSpelling (k, mname, _, _, _) = (k, mname)

aliasRowModule : (String, String, String, Ident, Loc) -> String
aliasRowModule (_, _, m, _, _) = m

-- The DISTINCT declaration identities behind one key.  IDENTITY, not module id: the
-- same declaration reached through a re-export hop arrives twice under two module ids
-- and must NOT read as ambiguous.
aliasRowIdents : List (String, String, String, Ident, Loc) ->
  List Ident ->
  List Ident
aliasRowIdents [] acc = reverseL acc
aliasRowIdents ((_, _, _, i, _) :: rest) acc
  | anyList (== i) acc = aliasRowIdents rest acc
  | otherwise = aliasRowIdents rest (i :: acc)

-- The LAST colliding import's span — the one a plain insert would let silently overwrite.  Both
-- orderings of the same two imports land on the same line, so the diagnostic's span is
-- as order-independent as its verdict.
aliasRowLastLoc : List (String, String, String, Ident, Loc) -> Option Loc
aliasRowLastLoc [] = None
aliasRowLastLoc [(_, _, _, _, l)] = Some l
aliasRowLastLoc (_ :: rest) = aliasRowLastLoc rest

-- Phrased after `ppResError (DuplicateInterfaceMethod …)`: name the two things that
-- collide, say the occurrence cannot be attributed to either, then name both fixes.
-- The module list is `sortUniqS`-ordered so the message does not encode import order.
aliasAmbiguityMsg : String ->
  List (String, String, String, Ident, Loc) ->
  String
aliasAmbiguityMsg k hits =
  let mods =
    joinWith " and " (map backticked (sortUniqS (map aliasRowModule hits)))
  "`\{k}` is ambiguous: the alias names more than one module declaring a method `\{aliasRowMethodOf hits}` (\{mods}); give those imports different alias names"

aliasRowMethodOf : List (String, String, String, Ident, Loc) -> String
aliasRowMethodOf [] = ""
aliasRowMethodOf ((_, m, _, _, _) :: _) = m

-- Is candidate [c] the declaration of [n] that one of THIS module's imports brings in?
-- Rung 1 of `methodScopeAt`'s ladder: the METHOD name must come through the
-- path.  The reach is `MethodNameOnly`, so a path that names only the candidate's
-- interface does NOT witness it here.
methodCandImported : GraphCtx ->
  String ->
  List Decl ->
  String ->
  (Ident, (IfaceRef, List String, Ty, List (String, List Kind))) ->
  Bool
methodCandImported gctx me prog n c =
  anyUsePathBinds gctx me prog MethodNameOnly n c

-- RUNG 2 (F23): the same question with the INTERFACE-nameability reading also
-- admitted.  Reached only when rung 1 admitted nothing — see `methodScopeAt`,
-- where the precedence between the two rungs is argued and grounded (RUN-METHID-116;
-- NOT in S2-DECL (c), which does not govern a corpus with no standalone).
methodCandAdmitted : GraphCtx ->
  String ->
  List Decl ->
  String ->
  (Ident, (IfaceRef, List String, Ty, List (String, List Kind))) ->
  Bool
methodCandAdmitted gctx me prog n c =
  anyUsePathBinds gctx me prog MethodOrIfaceName n c

anyUsePathBinds : GraphCtx ->
  String ->
  List Decl ->
  NameReach ->
  String ->
  (Ident, (IfaceRef, List String, Ty, List (String, List Kind))) ->
  Bool
anyUsePathBinds gctx me xs0 reach n c = go xs0
  where
    go [] = False
    go ((DAttrib _ d) :: rest) = go [d] || go rest
    go ((DUse _ path _) :: rest) =
      usePathWitnesses gctx me path reach n c || go rest
    go (_ :: rest) = go rest

-- ── the witness reads IDENTITY, not spelling ──
-- An import witnesses a candidate when TWO things hold:
--   * the path lets the name through — `usePathBindsName`, the member filter;
--   * the dependency's row CARRIES *that declaration* of the name — asked of
--     `meExports`, the graph's (module id → name → declaring `Ident`)
--     index, so a re-export chain resolves transitively and by identity.
--     "carries", not "exports": the row has no `pub` filter (F3, `declMethodIdentsOf`).
--
-- The second conjunct is not a bare-INTERFACE-NAME comparison, because interface names
-- are NOT globally unique, and a spelling compare mis-witnesses in two ways:
--   #1275 — an unrelated BYSTANDER module declaring a same-named interface with the same
--           method name would be witnessed by an import that names neither it nor anything
--           of it, so the guard would see two matches and the scope would decide neither;
--   #1272 — a WILDCARD import of a re-exporter (`import mid.*`) names no member, so a name
--           test cannot fire for it; letting a wildcard satisfy a NAME test makes it "name"
--           every interface and witness every candidate.  Under an EXPORT test that dilemma
--           disappears — a wildcard admits every name, and the index still admits only the
--           declarations `mid` really re-exports.
-- L2 (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md`): identity is resolved, never re-derived
-- from spelling, so the candidate's `iface` string is not read here.
--
-- There is no module-id disjunct (`mkIdent NsMethod (OriginModule dep) n == Some ident`):
-- it is the case where `dep` declares the method itself, and `meExports` seeds every module
-- with its OWN declarations, so the export test subsumes it.  Keeping both would be a
-- parallel near-copy.
--
-- The ALIAS spelling (`import m as A` … `A.mth`, #1276) is NOT witnessed here, and a
-- `UseAlias` arm in `usePathWitnesses` does not help: with such an arm #1276's repro still
-- printed `2` at exit 0.  `A.mth` never becomes a bare-`mth` occurrence for this table on
-- any path: `renameAliasedMethods` has one caller (`elaborateModules`), which the `check`
-- drivers do not use, and it has no module-alias arm.  That does not mean no surface
-- reports anything: with `import ifacea as A`, `data Blob` and NO impl anywhere, `medaka
-- check` exits 0 with no diagnostic while `medaka run` panics `unbound identifier: mth`.
-- The fix is a driver / AST-carrier change.
--
-- `core` is the implicit prelude, never an explicit provenance in this table (the
-- `dep /= "core"` test in `usePathWitnesses`); an explicit `import core.{..}` makes definer
-- rows with definer `core`, like any other module, in `importDefinersOf`.  The ladder's
-- last rung (`methodUndecided`) reads it.
--
-- CONVERGENCE UNDER #1280 (identity SUPPLY), stated because the direction is not
-- obvious: a declaration with no module id mints no `Ident` and so contributes NO row
-- (`ifaceMethodIdentPair`).  Every such gap today makes `depExportsMethodIdent` answer
-- False, i.e. the index is an UNDER-approximation and the overlay declines more often
-- than it should.  When #1280 makes supply total, rows appear that are missing now, so
-- the overlay STRENGTHENS — strictly more candidates witnessed, never fewer.  A shape
-- that the scope leaves undecided today can therefore start being decided correctly then;
-- the change is monotone in the right direction, but it IS a behaviour change and this
-- unit's fixtures do not cover it.
usePathWitnesses : GraphCtx ->
  String ->
  UsePath ->
  NameReach ->
  String ->
  (Ident, (IfaceRef, List String, Ty, List (String, List Kind))) ->
  Bool
usePathWitnesses gctx me path reach n (ident, (iface, _, _, _)) =
  let dep = useModId path
  dep /= "core"
    && usePathAdmitsDecl path reach n iface
    && depExportsMethodIdent gctx me dep n ident

-- Does [dep]'s row, as module [me] reads it (`importerMethodRows`), carry a method
-- spelled [n] whose DECLARATION is [ident]?
--
-- "Row carries", not "dep exports": the row has no `pub` filter, so it also holds a
-- private interface's methods (F3, `declMethodIdentsOf`).
--
-- A per-`dep` miss is the honest answer to "this dependency's row does not carry that
-- declaration".  A miss does not always decline: the ladder decides on exactly one
-- witnessed declaration, so dropping one of two witnesses turns "2 → undecided" into
-- "1 → that one".  A wholesale miss — the index absent — is a programming error;
-- `meExports` lives on `DeclEnvs`, which the one Module-mode driver entry
-- (`graphPreamble`) overwrites whole and nothing resets in between.
-- Reads [dep]'s method row as [me] sees it: private methods included, despite the name.
depExportsMethodIdent : GraphCtx -> String -> String -> String -> Ident -> Bool
depExportsMethodIdent gctx me dep n ident =
  exportsIdentFor n ident (importerMethodRows gctx me dep)

-- Grow the constructor population by THIS module's PUBLIC data decls.
--
-- The scheme is read back out of [env] rather than re-derived, and that is the whole
-- reason this runs in `appendDataUniverse`: [env] is the universe env immediately after
-- `registerAllDataScoped … pubDecls`, so a row holds the very scheme object the floor
-- holds, and no extra `registerVariants` call is made (which would mint fresh tyvars,
-- re-run `recordParamKinds`, and re-write `recordByNameRef`).
--
-- Within ONE module a constructor name is unique (a duplicate is rejected upstream), so
-- `lookupCtor env cn` after that registration is unambiguously THIS module's `cn`.  A
-- constructor with no scheme in [env] (an abstract decl whose ctors were never
-- registered) is not inserted, so neither its floor nor its rows change.  An unstamped
-- declaration mints no identity and reaches the floor alone (`spInsert`).
export
insertCtorPop : TcEnv -> List Decl -> SpellingPop Scheme -> SpellingPop Scheme
insertCtorPop _env [] pop = pop
insertCtorPop env ((DAttrib _ d) :: rest) pop =
  insertCtorPop env rest (insertCtorPop env [d] pop)
insertCtorPop env ((DData { dataName, dataCtors, dataOrigin, ... }) :: rest) pop =
  insertCtorPop
    env
    rest
    (insertCtorVariants env dataName dataOrigin dataCtors pop)
insertCtorPop env ((DNewtype { newtypeName, newtypeCtor, newtypeOrigin, ... }) :: rest) pop =
  insertCtorPop
    env
    rest
    (insertCtorRow env newtypeName newtypeOrigin newtypeCtor pop)
insertCtorPop env (_ :: rest) pop = insertCtorPop env rest pop

insertCtorVariants : TcEnv ->
  String ->
  TyConOrigin ->
  List Variant ->
  SpellingPop Scheme ->
  SpellingPop Scheme
insertCtorVariants env tyName o xs0 pop0 = go xs0 pop0
  where
    go [] pop = pop
    go ((Variant cn _) :: rest) pop =
      go rest (insertCtorRow env tyName o cn pop)

insertCtorRow : TcEnv ->
  String ->
  TyConOrigin ->
  String ->
  SpellingPop Scheme ->
  SpellingPop Scheme
insertCtorRow env tyName o cn pop = match lookupCtor env cn
  None => pop
  Some s => spInsert (mkIdent NsCtor o cn) cn tyName s pop

-- ── THIS module's scoped view of the bare-name constructor env ─────────────
-- Overlay [env] (the fully-registered data env: universe < import overlay < prog0) with
-- the declaration each COLLIDED constructor name resolves to in this module'S SCOPE.
-- Iterates the collided list — not the table — so a program with no constructor-name
-- collision pays ONE `[]` match per module and returns [env] itself, unchanged and
-- unallocated.
--
-- An overlay, never a rebuild: anything this cannot resolve keeps [env]'s answer,
-- which is today's behaviour.  It can
-- only ever REPLACE an entry, never add or remove one — a collided name has ≥2 candidates
-- in the universe, so it is registered in [env] by construction.
export
applyCtorScopeOverrides : List Decl -> TcEnv -> TcEnv
applyCtorScopeOverrides prog env =
  let pop = env.teDyn.dcModule.mcGraph.crossRun.universeCtorPop.value
  overrideScopedCtors prog (spRows pop) (spCollided pop) env

overrideScopedCtors : List Decl ->
  OrdMap (List (Ident, String, Scheme)) ->
  List String ->
  TcEnv ->
  TcEnv
overrideScopedCtors prog cands xs0 env0 = go xs0 env0
  where
    go [] env = env
    go (n :: rest) env =
      let env2 = match omLookup n cands
        None => env
        Some cs => match scopedCtorEntry env.teDyn.dcModule.mcGraph prog n cs
          None => env
          Some s => addCtor env n s
      go rest env2

-- Which declaration of constructor [n] does THIS module mean?  Same nearest-scope-wins
-- ladder as `methodScopeAt` and `tyOriginScope`, with one rung fewer (see the
-- no-prelude-rung note above).  `None` at any rung means "this module's scope does not
-- decide it" and the caller keeps the floor — never a guess.
--
-- THE OWN-declaration rung is A DECLINE, NOT A LOOKUP, and the asymmetry with
-- `methodScopeAt` is deliberate: the companion is grown in `appendDataUniverse`,
-- which runs at the END of this module's own arm, so this module's declarations are not
-- in [cs] yet.  They do not need to be — `registerAllData base prog0` registered them
-- LAST at the call site, so the floor already holds the own-declaration answer and
-- overriding it could only make it worse.
scopedCtorEntry : GraphCtx ->
  List Decl ->
  String ->
  List (Ident, String, Scheme) ->
  Option Scheme
scopedCtorEntry gctx prog n cs =
  if declaresCtorNamed prog n then None else importedCtorEntry gctx prog n cs

-- Exactly one of this name's declarations is reachable through an import of THIS module:
-- that is what the occurrence names.  Two would be an ambiguous occurrence, which resolve
-- already rejects (`R-AMBIGUOUS-CTOR`), so declining there costs nothing an ACCEPTED
-- program can observe — and, per the ambiguity note above, it is what keeps this from
-- re-deciding a question resolve owns.
importedCtorEntry : GraphCtx ->
  List Decl ->
  String ->
  List (Ident, String, Scheme) ->
  Option Scheme
importedCtorEntry gctx prog n cs =
  match filterList (c => ctorCandImported gctx prog n c) cs
    [only] => Some (ctorCandScheme only)
    _ => None

ctorCandScheme : (Ident, String, Scheme) -> Scheme
ctorCandScheme (_, _, s) = s

-- Does THIS module declare a constructor spelled [n]?  Monomorphic and short-circuiting
-- on purpose (`compiler/AGENTS.md`); runs only for a COLLIDED name.
--
-- THE `DAttrib` arm recurses into itself (`declaresCtorNamed [d] n`), it does NOT
-- unwrap one layer with `declCtorNamed n d`.  `DAttrib` CAN wrap another `DAttrib`
-- (`parseAttrib` calls `parseDecl` recursively — `frontend/parser.mdk`'s own comment
-- names the case), and `declCtorNamed`'s `_ => False` arm swallows a nested one
-- silently.  Both siblings on this path already recurse (`insertCtorPop`,
-- `anyUsePathBindsCtor`); this one did not, and the divergence was caught in review
-- rather than by any gate.
--
-- It is latent today, which is why it is written down instead of shrugged off: an
-- attribute on a `data` declaration currently destroys that declaration's constructors
-- (a separate, pre-existing S1), so no doubly-attributed data decl reaches here with
-- constructors to find.  When THAT is fixed this goes live, and its failure mode is
-- precisely the counterfactual `ctor_scope_ident_local_ctor_bystander/bystand.mdk`
-- measures: the own-declaration rung fails to decline, the single import witness wins,
-- and the module's own constructor is clobbered by an imported same-named one.
declaresCtorNamed : List Decl -> String -> Bool
declaresCtorNamed [] _ = False
declaresCtorNamed ((DAttrib _ d) :: rest) n =
  declaresCtorNamed [d] n || declaresCtorNamed rest n
declaresCtorNamed (d :: rest) n = declCtorNamed n d || declaresCtorNamed rest n

ctorCandImported : GraphCtx ->
  List Decl ->
  String ->
  (Ident, String, Scheme) ->
  Bool
ctorCandImported gctx prog n (ident, owner, _) =
  anyUsePathBindsCtor gctx prog n owner ident

anyUsePathBindsCtor : GraphCtx -> List Decl -> String -> String -> Ident -> Bool
anyUsePathBindsCtor gctx xs0 n owner ident = go xs0
  where
    go [] = False
    go ((DAttrib _ d) :: rest) = go [d] || go rest
    go ((DUse _ path _) :: rest) =
      usePathWitnessesCtor gctx path n owner ident || go rest
    go (_ :: rest) = go rest

-- An import witnesses a candidate when TWO things hold — the identical conjunction
-- `usePathWitnesses` states for methods:
--   * the path lets the CONSTRUCTOR through — `usePathBindsCtor`;
--   * the dependency's row CARRIES *that declaration* of it — asked of
--     `deCtorExports`, so a re-export chain resolves transitively and BY IDENTITY.
--     That second conjunct is what drains #1283: the re-exporter's row carries the
--     DECLARING module's `Ident`, so naming the re-exporter and naming the definer are
--     the same question with the same answer.
usePathWitnessesCtor : GraphCtx -> UsePath -> String -> String -> Ident -> Bool
usePathWitnessesCtor gctx path n owner ident =
  let dep = useModId path
  dep /= "core"
    && usePathBindsCtor path n owner
    && depExportsCtorIdent gctx dep n ident

-- `usePathBindsName` — A-2.5's member filter — is not reusable here, and reusing it
-- is how this unit would have reproduced the #1272 / #1275 class one namespace over.
-- It tests whether a member SPELLS the name; `import m.{T(..)}` binds constructor `C`
-- without spelling it anywhere.  So the ctor filter is given the candidate's OWNING TYPE
-- NAME alongside the ctor name, and `memberBindsCtorName` is the ONE predicate that
-- answers "does this member bind this constructor" — shared with the re-export expansion
-- (`rowBoundByMember`) so the two cannot drift into two rules.
--
-- `UseWild` (`import m.*`) binds every constructor `m` exports, and that is safe for the
-- same reason it is safe for methods: the export test still admits only the declarations
-- `m` really provides.  `UseAlias` (`import m as A`) binds every constructor `m` exports
-- too, spelled `A.C`; resolve strips the prefix before typecheck, so the occurrence that
-- reaches the bare-keyed table is indistinguishable from a wildcard import's and
-- witnesses on the same terms.  `UseName` (bare `import m`) binds NO names — it exists
-- to bring impls into scope for dispatch (`AGENTS.md`) — so it alone witnesses nothing.
--
-- Nothing here reads the ALIAS: the caller's second conjunct
-- (`depExportsCtorIdent`) already restricts the witness to a declaration the aliased
-- module really carries, and an alias-qualified spelling whose base the module does not
-- export is never stripped in the first place (`unqualCtor`'s guard,
-- `frontend/resolve.mdk`).
usePathBindsCtor : UsePath -> String -> String -> Bool
usePathBindsCtor (UseGroup _ ms) n owner = anyMemberBindsCtor n owner ms
usePathBindsCtor (UseWild _) _ _ = True
usePathBindsCtor (UseAlias _ _) _ _ = True
usePathBindsCtor _ _ _ = False

anyMemberBindsCtor : String -> String -> List UseMember -> Bool
anyMemberBindsCtor n owner xs0 = go xs0
  where
    go [] = False
    go (m :: rest) = memberBindsCtorName n owner m || go rest

-- The two spellings that bind a constructor: naming it, or naming its type with `(..)`.
-- The member's ORIGIN spelling is what is compared — `UseMember`'s first field, the name
-- in the EXPORTING module (`useMemberOrigin`) — because the candidate table is keyed by
-- the constructor's DECLARED name and no constructor is ever registered under an alias.
--
-- An earlier version of this comment drew the opposite consequence from the same
-- (correct) premise, claiming that an aliased member `{C as D}` "therefore does not
-- witness".  It is the origin that is compared, so such a member WOULD witness.  The
-- point is moot either way — `import m.{C as D}` is REJECTED upstream ("is a type or
-- constructor and cannot be aliased"), so no aliased constructor member reaches here —
-- but a wrong consequence beside a right premise is exactly the sentence a later reader
-- builds on, so it is corrected rather than deleted.  A WHOLE-MODULE alias is a
-- different statement, decided by `usePathBindsCtor` above and not by this predicate.
export
memberBindsCtorName : String -> String -> UseMember -> Bool
memberBindsCtorName n owner (UseMember mn ctors _ _) =
  mn == n || ctors && mn == owner

-- Does [dep]'s row carry a constructor spelled [n] whose DECLARATION is [ident]?
--
-- A per-`dep` miss is the honest answer to "this dependency's row does not carry that
-- declaration"; a WHOLESALE miss — the index absent — is a programming error, and the
-- property that forbids it is the same two-part conjunction stated on
-- `meExports` (overwritten at every Module-mode driver entry AND no reset point
-- in between); `deCtorExports` rides the same `DeclEnvs` write.
depExportsCtorIdent : GraphCtx -> String -> String -> Ident -> Bool
depExportsCtorIdent gctx dep n ident =
  match omLookup dep (ctorExportsIndex gctx ())
    None => False
    Some es => exportsCtorIdentFor n ident es

exportsCtorIdentFor : String -> Ident -> List (String, String, Ident) -> Bool
exportsCtorIdentFor n ident xs0 = go xs0
  where
    go [] = False
    go ((cn, _, ci) :: rest)
      | cn == n && ci == ident = True
      | otherwise = go rest

-- Grow the record population by THIS module's PUBLIC record declarations.
--
-- The `RecordInfo` is read back out of `recordByNameRef` rather than re-derived, for the
-- same reason `insertCtorPop` reads its `Scheme` out of `env2`: this runs immediately
-- after `registerAllDataScoped … pubDecls` in `appendDataUniverse`, so
-- `lookupRecordByName key` is THIS module's just-registered entry.  Re-deriving would
-- call `registerRecordInfoKeyed` a second time, minting a second set of `freshVars` for
-- the same declaration — two RecordInfos for one record.
--
-- Only `ConNamed` variants are inserted, because only they are registered:
-- `registerNamedFieldVariants` skips a positional variant.  The short-form record
-- `data X = { … }` IS a `ConNamed` variant (its key and its type name coincide); a
-- `DNewtype` is `ConPos` and contributes nothing here.
export
insertRecordPop : ModuleCtx ->
  List Decl ->
  SpellingPop RecordInfo ->
  SpellingPop RecordInfo
insertRecordPop _mctx [] pop = pop
insertRecordPop mctx ((DAttrib _ d) :: rest) pop =
  insertRecordPop mctx rest (insertRecordPop mctx [d] pop)
insertRecordPop mctx ((DData { dataName, dataCtors, dataOrigin, ... }) :: rest) pop =
  insertRecordPop
    mctx
    rest
    (insertRecordVariants mctx dataName dataOrigin dataCtors pop)
insertRecordPop mctx (_ :: rest) pop = insertRecordPop mctx rest pop

insertRecordVariants : ModuleCtx ->
  String ->
  TyConOrigin ->
  List Variant ->
  SpellingPop RecordInfo ->
  SpellingPop RecordInfo
insertRecordVariants mctx tyName o xs0 pop0 = go xs0 pop0
  where
    go [] pop = pop
    go ((Variant cn (ConNamed _ _)) :: rest) pop =
      go rest (insertRecordRow mctx tyName o cn pop)
    go (_ :: rest) pop = go rest pop

insertRecordRow : ModuleCtx ->
  String ->
  TyConOrigin ->
  String ->
  SpellingPop RecordInfo ->
  SpellingPop RecordInfo
insertRecordRow mctx tyName o cn pop = match lookupRecordByName mctx cn
  None => pop
  Some ri => spInsert (mkIdent NsCtor o cn) cn tyName ri pop

-- ── THIS module's scoped view of `recordByNameRef` ─────────────────────────
-- Runs at the data-env binding, immediately after `registerAllData … prog0` has written
-- the floor (universe < import overlay < prog0) into the per-run ref, and iterates the
-- collided-KEY list — a program in which no two modules declare the same record /
-- named-field-variant name pays one `[]` match per module and mutates nothing.
--
-- "NORMALLY EMPTY" IS A claim about record keys, not about field names, and the
-- distinction is load-bearing rather than pedantic.  Keying the same machinery on
-- collided FIELD names (`fieldOwnersRef`) fails: that list is routinely non-empty (any two
-- records anywhere in the graph sharing `name`/`id`/`size` put a name on it), and the
-- per-module walk became 5.6x net allocation at 240 modules.  A collided record KEY means two modules declare a
-- record spelled the same, which is the collision this unit exists for and is genuinely
-- rare — but it is an empirical claim, so the module generator in
-- `test/diff_compiler_perf_scaling.sh` declares records per module; without that no
-- multi-module generator in the gate exercises this code path.  Derive the generator set rather than trusting this
-- sentence: `grep -n '^gen_[a-z_]*() {' test/diff_compiler_perf_scaling.sh`.
--
-- OVERLAY, never a rebuild: anything a module's scope does not decide keeps the floor's
-- answer.
--
-- The scoped view must not reach the universe, and it does not — but only because of
-- where `appendDataUniverse` reloads.  The overlay mutates the PER-RUN ref, and
-- `appendDataUniverse` (the end of this module's arm) opens with `loadDataUniverse`,
-- which overwrites that ref from the cross-run universe — and, for the alias table,
-- from stage K at this module's ordinal — BEFORE this module's public decls
-- are registered into it.  So one module's scope decision is invisible to the next.
-- Moving the reload, or growing the universe from the per-run refs as they stand at the
-- end of the arm, would make module A's import scope decide module B's records.
--
-- This breaks the `#415` lockstep.  `registerRecordInfoKeyed` is the sole registration
-- writer of `recordByNameRef` and `fieldOwnersRef`, and this overlay writes
-- `recordByNameRef` ALONE.  Re-pointing key `K` does not change WHICH keys own a field
-- name (the key is the same string), but it does change which FIELDS `K` declares: with
-- two same-named records having DISJOINT field sets, `fieldOwnersRef` can name `K` as the
-- owner of a field the newly-selected `K` does not have.  That has a consequence (#1377):
-- a module that names one `Cfg` and holds a value of the OTHER `Cfg` was refused, `Field
-- 'beta' does not belong to record 'Cfg'`, where `5` is correct.  `resolveFieldRecord`'s
-- arm (a) no longer reads this overlay's answer for a receiver whose type carries an
-- identity, which removes that question but not the write asymmetry; do not state the
-- asymmetry as harmless.
--
-- ── the rule this overlay now states, and its boundary ──────────────────────
-- **The declaration this module NAMES wins for every occurrence of that name written in this
-- MODULE'S SOURCE** — a record literal, a record pattern, a variant update, an annotation.
--
-- A projection of a value whose type this module never named is decided by the
-- RECEIVER's identity (`lookupRecordForReceiver`), not here.
--
-- What is left is the SPELLING question, and for that a per-module scope decision is the
-- right instrument rather than a stopgap — `docs/spec/DICT-SEMANTICS.md` §8 I4 qualification
-- 2 says record construction and record patterns *are* ambiguous exactly when the name is.
-- The overlay is still **scaffolding** for a different reason: it is a further implementation
-- of a fact `resolve.mdk` derives, and #1288 owns the consolidation.  Unit 4 owns retiring it.
export
applyRecordScopeOverrides : ModuleCtx -> List Decl -> Unit
applyRecordScopeOverrides mctx prog =
  let pop = mctx.mcGraph.crossRun.universeRecordPop.value
  overrideScopedRecords mctx prog (spRows pop) (spCollided pop)

overrideScopedRecords : ModuleCtx ->
  List Decl ->
  OrdMap (List (Ident, String, RecordInfo)) ->
  List String ->
  Unit
overrideScopedRecords mctx prog cands xs0 = go xs0
  where
    go [] = ()
    go (n :: rest) =
      match omLookup n cands
        None => ()
        Some cs => match scopedRecordEntry mctx.mcGraph prog n cs
          None => ()
          Some ri =>
            mctx.mcCells.recordByNameRef :=
              omInsert n ri mctx.mcCells.recordByNameRef.value
      go rest

-- Which declaration of registry key [n] does THIS module mean?  The same ladder as
-- `scopedCtorEntry`, using the SAME two predicates — see the mirror-discipline note above
-- for why they are shared rather than copied.  The own-declaration rung is a DECLINE for
-- the same reason it is there: `registerAllData base prog0` registered this module's own
-- records LAST, so the floor already holds the own-declaration answer.
scopedRecordEntry : GraphCtx ->
  List Decl ->
  String ->
  List (Ident, String, RecordInfo) ->
  Option RecordInfo
scopedRecordEntry gctx prog n cs =
  if declaresCtorNamed prog n then None else importedRecordEntry gctx prog n cs

importedRecordEntry : GraphCtx ->
  List Decl ->
  String ->
  List (Ident, String, RecordInfo) ->
  Option RecordInfo
importedRecordEntry gctx prog n cs =
  match filterList (c => recordCandImported gctx prog n c) cs
    [only] => Some (recordCandInfo only)
    _ => None

recordCandImported : GraphCtx ->
  List Decl ->
  String ->
  (Ident, String, RecordInfo) ->
  Bool
recordCandImported gctx prog n (ident, owner, _) =
  anyUsePathBindsCtor gctx prog n owner ident

export
importedMemberBindingNames : List Decl -> List String
importedMemberBindingNames [] = []
importedMemberBindingNames ((DAttrib _ decl) :: rest) =
  importedMemberBindingNames [decl] ++ importedMemberBindingNames rest
importedMemberBindingNames ((DUse _ path _) :: rest) =
  map snd (optionOr [] (importedBindings path))
    ++ importedMemberBindingNames rest
importedMemberBindingNames (_ :: rest) = importedMemberBindingNames rest

export
annotateImportedMethodRows : TcEnv ->
  List String ->
  OrdMap Unit ->
  Registry MethodSchemeRow ->
  TcEnv
annotateImportedMethodRows env0 xs0 nameable rows = go env0 xs0
  where
    go env [] = env
    go env (name :: rest) =
      let originName = originMethodName env.teDyn.dcModule name
      let env2 =
        if omHasKey originName nameable
          && isSome
            (lookupBinding
              env
              name) then match admittedRowFor env.teDyn.dcModule name rows
          Some row => extendMethodRow env name row
          None => env
        else
          env
      go env2 rest

admittedRowFor : ModuleCtx ->
  String ->
  Registry MethodSchemeRow ->
  Option MethodSchemeRow
admittedRowFor mctx n byId =
  if listLen (methodAdmittedHere mctx n) >= 2 then
    None
  else do
    (iface, _, _, _) <- methodEntryHere mctx n
    row <- lookupMethodRowById iface (originMethodName mctx n) byId
    if methodRowCanCarry row then Some row else None

export
schemeOblEntriesFor : String ->
  UsePath ->
  List ((String, String), List VecObl) ->
  List (String, List VecObl)
-- `import m as A` → every constrained binding m defines is written `A.<name>` here.
schemeOblEntriesFor mid (UseAlias _ a) qual =
  flatMap (moduleAliasEntry mid a) qual
-- `import m.*` → every constrained binding m defines is written under its OWN name here.
schemeOblEntriesFor mid (UseWild _) qual = flatMap (wildSchemeOblEntry mid) qual
-- `import m.{x}` / `import m.{x as y}` → `x` (resp. `y`) carries x's scheme context.
schemeOblEntriesFor mid (UseGroup _ ms) qual =
  flatMap (memberSchemeOblEntry mid qual) ms
-- `import m` binds NO names (it exists to bring m's impls into scope), so nothing here.
schemeOblEntriesFor _ _ _ = []

wildSchemeOblEntry : String ->
  ((String, String), List VecObl) ->
  List (String, List VecObl)
wildSchemeOblEntry mid ((defMid, n), obs)
  | qualKey mid n == (defMid, n) = [(n, obs)]
  | otherwise = []

memberSchemeOblEntry : String ->
  List ((String, String), List VecObl) ->
  UseMember ->
  List (String, List VecObl)
memberSchemeOblEntry mid qual m =
  let local = useMemberLocal m
  let key = qualKey mid (useMemberOrigin m)
  map (e => (local, snd e)) (filterList (e => fst e == key) qual)

-- B-2.2-f (#1113): the payload is `a`, not `List a`.  The declared-prefix sidecar's
-- qual table carries a per-entry SCALAR (`CDeclaredPrefix`), which does not fit a
-- list-shaped payload; every existing caller instantiates `a := List X` unchanged.
-- [defs] answers the importing module's view of a dependency's export table
-- (`tc_decls.importerDefiners`).
export
aliasConstraintEntries : (String -> List (String, (String, String))) ->
  List Decl ->
  List ((String, String), a) ->
  List (String, a)
aliasConstraintEntries defs xs0 qual = go xs0
  where
    go [] = []
    go ((DAttrib _ d) :: rest) = go [d] ++ go rest
    go ((DUse _ path _) :: rest) =
      aliasEntriesFor defs (useModId path) path qual ++ go rest
    go (_ :: rest) = go rest

aliasEntriesFor : (String -> List (String, (String, String))) ->
  String ->
  UsePath ->
  List ((String, String), a) ->
  List (String, a)
-- `import m as A` → every constrained fn `m` defines is callable as `A.<name>`.
-- #1427: resolve `m`'s exports via `graphPubDefiners` (chasing re-exports to their
-- actual definer) instead of matching `qual`'s definer key against the SPELLED
-- module.  Mirrors `memberDefinerRow`'s "resolve identity off the graph, not the
-- spelling" shape.  A re-exporting `m` never itself DEFINES the name, so matching the
-- row's definer key against the spelled module (`moduleAliasEntry`, which
-- `schemeOblEntriesFor` still uses) is always false for it and the alias entry would
-- silently drop — `R.f 1` on a constrained re-exported callee panicked at build.
-- No direct-match fallback: like the wildcard tier of `useDefinerRows`, this arm
-- can't enumerate without the graph — safe here because `aliasConstraintEntries`
-- runs only in `Module` mode, where the envelope always exists.
-- The prelude has no import-graph node, so `graphPubDefiners` cannot enumerate it; it
-- also re-exports nothing, so the definer key on its own rows is already final and the
-- `qualKey` match `schemeOblEntriesFor` uses is exact here for the same reason it is
-- inexact for a re-exporting module.
aliasEntriesFor defs mid (UseAlias _ a) qual
  | isPreludeMid mid = flatMap (moduleAliasEntry mid a) qual
  | otherwise = flatMap (graphAliasEntry a qual) (defs mid)
-- `import m.{x as y}` → `y` carries `x`'s dict arity.
aliasEntriesFor _defs mid (UseGroup _ ms) qual =
  flatMap (memberAliasEntry mid qual) ms
aliasEntriesFor _defs _ _ _ = []

-- IMPORT ALIASING: the LOCAL names, across every module, under which a CONSTRAINED
-- function is reachable through an alias.  These must join dictNames or the aliased
-- call site is never marked as a dict application (see the call site of this fn).
--
-- [bare] is the un-aliased dictNames; [unitDecls] is (mid, decls) for core + every
-- module, used to ask which fns a given module actually DEFINES — so `import m as A`
-- contributes `A.<n>` only for m's own constrained fns, never for a same-named
-- constrained fn belonging to some other module.
-- [bare] is a SET below this line: the walk asks `is this name constrained?` once per
-- name a dependency defines and once per name it re-exports, so a `contains` over the
-- graph's whole dict-name list was O(names x dictNames) per alias import.
-- [defsFor] answers an importing module's view of a dependency's export table
-- (`tc_decls.importerDefiners`), the importer's id first.
export
aliasDictNames : (String -> String -> List (String, (String, String))) ->
  List String ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  List String
aliasDictNames defsFor bare unitDecls modules =
  let bareSet = namesToSet bare omEmpty
  flatMap
    (u => aliasDictNamesOfUnit (defsFor (fst u)) bareSet unitDecls (snd u))
    modules

aliasDictNamesOfUnit : (String -> List (String, (String, String))) ->
  OrdMap Unit ->
  List (String, List Decl) ->
  List Decl ->
  List String
aliasDictNamesOfUnit defs bare unitDecls decls =
  flatMap (aliasDictNamesOfDecl defs bare unitDecls) decls

aliasDictNamesOfDecl : (String -> List (String, (String, String))) ->
  OrdMap Unit ->
  List (String, List Decl) ->
  Decl ->
  List String
aliasDictNamesOfDecl defs bare unitDecls x0 = go x0
  where
    go (DAttrib _ d) = go d
    go (DUse _ path _) =
      aliasDictNamesOfPath defs bare unitDecls (useModId path) path
    go _ = []

aliasDictNamesOfPath : (String -> List (String, (String, String))) ->
  OrdMap Unit ->
  List (String, List Decl) ->
  String ->
  UsePath ->
  List String
-- #2840: the alias arm answers off the GRAPH as well as off `mid`'s own decls.
-- `declTopFnNames` alone asks what the SPELLED module DEFINES, and a pure
-- re-exporter (`export import lib.decl.{f}`) defines nothing — so `R.f` never
-- joined the set, the call site was never marked, and the aliased constrained
-- callee ran with no dictionary (`run` read the dict where an `Int` belonged).
-- `graphPubDefiners` chases the re-export to its true definer, the same
-- identity-off-the-graph resolution `aliasEntriesFor` makes for the dict-ARITY
-- table; a row counts when the DEFINER's own name is in [bare].  The
-- decl-derived half stays because the graph is empty on the loader-less Flat
-- drivers, where a directly-imported definer must still contribute.
aliasDictNamesOfPath defs bare unitDecls mid (UseAlias _ a) =
  let own = match lookupAssoc mid unitDecls
    Some ds => filter (n => omHasKey n bare) (declTopFnNames ds)
    None => []
  let reexported =
    map fst (filterList (r => omHasKey (snd (snd r)) bare) (defs mid))
  map (qualifiedLocal a) (dedup (own ++ reexported))
aliasDictNamesOfPath _defs bare _ _ (UseGroup _ ms) =
  flatMap (memberDictName bare) ms
aliasDictNamesOfPath _defs _ _ _ _ = []

memberDictName : OrdMap Unit -> UseMember -> List String
memberDictName bare m = match useMemberAlias m
  Some local => if omHasKey (useMemberOrigin m) bare then [local] else []
  None => []

-- B-2.2-f (#1113): payload generalized `List a` -> `a` along with `aliasEntriesFor`
-- above (a bare `a` there cannot flow into a `List a` parameter here).  Every existing
-- caller — including `schemeOblEntriesFor`'s — instantiates `a := List X` unchanged.
moduleAliasEntry : String -> String -> ((String, String), a) -> List (String, a)
moduleAliasEntry mid a ((defMid, n), ids)
  | qualKey mid n == (defMid, n) = [(qualifiedLocal a n, ids)]
  | otherwise = []

memberAliasEntry : String ->
  List ((String, String), a) ->
  UseMember ->
  List (String, a)
memberAliasEntry mid qual m = match useMemberAlias m
  None => []
  Some local =>
    let key = qualKey mid (useMemberOrigin m)
    map (e => (local, snd e)) (filter (e => fst e == key) qual)

-- one row of `graphPubDefiners mid`: `(localName, (defMid, origin))` — a name `mid`
-- exports and who actually DEFINES it, re-exports already chased.  Alias-qualify
-- `localName` when `qual` carries an entry keyed by that SAME `(defMid, origin)`,
-- not by `mid` itself — see `aliasEntriesFor`'s `UseAlias` arm (#1427).
graphAliasEntry : String ->
  List ((String, String), a) ->
  (String, (String, String)) ->
  List (String, a)
graphAliasEntry a qual (localName, (defMid, origin)) =
  let key = qualKey defMid origin
  map
    (e => (qualifiedLocal a localName, snd e))
    (filterList (e => fst e == key) qual)

export
reportAmbiguousImportsIn : ModuleCtx -> OrdMap Unit -> List Decl -> Unit
reportAmbiguousImportsIn mctx occ xs0 = go xs0
  where
    go [] = ()
    go ((DAttrib _ d) :: rest) =
      go [d]
      go rest
    go ((DUse _ path loc) :: rest) =
      reportAmbiguousImport mctx occ (useModId path) path loc
      go rest
    go (_ :: rest) = go rest

reportAmbiguousImport : ModuleCtx ->
  OrdMap Unit ->
  String ->
  UsePath ->
  Loc ->
  Unit
reportAmbiguousImport mctx occ depId path loc =
  match graphAmbigValues mctx.mcGraph depId
    [] => ()
    amb => pushAmbiguousImports mctx depId loc (ambiguousAdmitted occ path amb)

-- which of the dependency's ambiguous names THIS import form makes this module actually
-- ambiguous ABOUT.  Two independent filters, and both must hold:
--
--   (1) the form BINDS the name.  A selective `{g}` / `{g as h}` binds a fixed member
--       list, which `importedBindings` enumerates; a wildcard (`None`) and a whole-module
--       alias (`Some []` — it cannot enumerate a member list, and must not be read as
--       "binds nothing") both bind every export.  Every form routes through
--       `importedBindings` exactly as `importFormRows` does, so a form added there
--       reaches this check by construction rather than by a case here.
--
--   (2) this module WRITES the name, in the spelling the form binds it under — `A.g` for
--       `import m as A`, bare `g` for everything else.  `occ` is `moduleRefNameSet`'s
--       set of every name occurring in the module's own decl bodies.
--
-- The selective arm needs no occurrence test: naming a member in the import list IS the
-- write, and demanding a second one would let `import m.{g}` pass while `g` sits unused,
-- which is not a narrowing anyone asked for.
ambiguousAdmitted : OrdMap Unit ->
  UsePath ->
  List (String, List String) ->
  List (String, List String)
ambiguousAdmitted occ (UseAlias _ a) amb =
  filterList (r => omHasKey (qualifiedLocal a (fst r)) occ) amb
ambiguousAdmitted occ path amb = match importedBindings path
  None => filterList (r => omHasKey (fst r) occ) amb
  Some bindings => filterList (r => anyList (b => fst b == fst r) bindings) amb

pushAmbiguousImports : ModuleCtx ->
  String ->
  Loc ->
  List (String, List String) ->
  Unit
pushAmbiguousImports mctx depId loc xs0 = go xs0
  where
    go [] = ()
    go ((n, mids) :: rest) =
      pushTypeErrorHelpFixAt
        mctx
        TAmbiguousReexport
        (Some loc)
        (ambigReexportMsg n depId mids)
        (ambigReexportHelp n depId mids)
        None
      go rest

export
declCtorNamed : String -> Decl -> Bool
declCtorNamed n (DData { dataCtors = vs }) = variantNamed n vs
declCtorNamed n (DNewtype { newtypeCtor = cn }) = cn == n
declCtorNamed _ _ = False

-- #1386: the alias-qualified spellings of the methods ALREADY in [set], added to it.
-- The dotted spelling is a second spelling of one of the module's own in-scope
-- methods, so it inherits whatever decided the origin's membership — including the
-- S1 filter above, which is why this wraps each set rather than joining the raw
-- name lists ahead of it.  A method the filter dropped contributes no spelling.
export
withAliasMethodNames : List (String, String) -> OrdMap Unit -> OrdMap Unit
withAliasMethodNames rows set =
  omFromNames (map fst (filterList (r => omHasKey (snd r) set) rows)) set

export
importedIfaceRows : OrdMap (List (String, List String)) ->
  List Decl ->
  List (String, List String)
importedIfaceRows _ [] = []
importedIfaceRows idx ((DAttrib _ d) :: rest) =
  importedIfaceRows idx [d] ++ importedIfaceRows idx rest
importedIfaceRows idx ((DUse _ path _) :: rest) =
  (match omLookup (useModId path) idx
      None => []
      Some src => selectIfaceRows path src)
    ++ importedIfaceRows idx rest
importedIfaceRows idx (_ :: rest) = importedIfaceRows idx rest

-- True for either spelling of the prelude's module id.  The export indexes
-- (`meExports`, `deCtorExports`) key the prelude under "core", but the `mid` the core
-- pass receives is "" on both output selections, so a test of one spelling alone never
-- fires on either.
export
isPreludeMid : String -> Bool
isPreludeMid mid = mid == "core" || mid == ""

-- The bare method names of every interface NAMEABLE in module [importer], whose
-- declarations are [prog]: the implicit prelude (`core`'s row), this module's own
-- interfaces, and, for each `DUse`, the interfaces THAT USE-PATH ADMITS out of the
-- dependency's row as [importer] reads it (`importerIfaceIndex`; the row already
-- carries what the dependency re-exports, at any chain depth).
--
-- The use-path filter is the point: taking a dependency's WHOLE row on any import would make
-- `import smod.{sf}` -- one unrelated function -- enough to make smod's interface nameable,
-- and `impl Sizeable Blob` in that module would then be rejected `Unknown interface`.
-- `selectIfaceRows` is shared with the re-export side so the import and chain answers
-- cannot drift apart.
--
-- Name-level rather than identity-level on purpose: which declaration an occurrence means
-- is `methodScopeAt`'s question about a different table (`MethodEnv`'s rows), and answering
-- it here would be a second resolver free to disagree with that one.
--
-- This is the only predicate in the compiler that answers "nameable in M"; the mark pass
-- filters every dispatch input by it, so the sets cannot split `run` from the built binary.
-- Do not introduce a second, wider set for marking.
export
nameableIfaceMethodSet : GraphCtx -> String -> List Decl -> OrdMap Unit
nameableIfaceMethodSet gctx importer prog =
  namesToSet
    (flatMap
      snd
      (ifaceMethodRows prog
        ++ importedIfaceRows (importerIfaceIndex gctx importer) prog))
    gctx.declEnvsRef.value.deMethods.meCoreIfaceSet

-- The same operand one level less flattened: the (interface name, its method names) rows.
-- `nameableIfaceMethodSet` flattens the same rows, taking the `"core"` row's names from
-- the prebuilt `meCoreIfaceSet` instead of re-inserting them per call.
export
nameableIfaceRows : GraphCtx ->
  String ->
  List Decl ->
  List (String, List String)
nameableIfaceRows gctx importer prog =
  nameableIfaceRowsIn (importerIfaceIndex gctx importer) prog

-- `nameableIfaceRows` over the interface-row index [idx].
nameableIfaceRowsIn : OrdMap (List (String, List String)) ->
  List Decl ->
  List (String, List String)
nameableIfaceRowsIn idx prog =
  optionOr [] (omLookup "core" idx)
    ++ ifaceMethodRows prog
    ++ importedIfaceRows idx prog
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AbsorptionEvent" true) (mem "MethodScope" true) (mem "Predicate" true) (mem "UObligation" true) (mem "Windowed" true) (mem "DeclEnvs" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "Kind" false) (mem "MethodEntry" false) (mem "MethodEnv" false) (mem "MethodRow" false) (mem "MethodSchemeRow" false) (mem "ModuleCtx" false) (mem "RecordInfo" false) (mem "TcEnv" false) (mem "AliasKeyBinding" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "addCtor" false) (mem "addIfaceRows" false) (mem "ctorExportsIndex" false) (mem "declEnvVisibleAt" false) (mem "declTopFnNames" false) (mem "extendMethodRow" false) (mem "graphAmbigValues" false) (mem "ieImplExistsForHeadOf" false) (mem "ifaceMethodNames" false) (mem "ifaceMethodRows" false) (mem "importedBindings" false) (mem "lookupBinding" false) (mem "lookupCtor" false) (mem "lookupIdxById" false) (mem "lookupMethodRowById" false) (mem "lookupRecordByName" false) (mem "importerMethodRows" false) (mem "importerIfaceIndex" false) (mem "methodPreludeRow" false) (mem "methodRowById" false) (mem "methodRowCanCarry" false) (mem "methodRowCand" false) (mem "methodRowIface" false) (mem "namesToSet" false) (mem "originMethodName" false) (mem "qualKey" false) (mem "recordCandInfo" false) (mem "reexportedMethodNames" false) (mem "siblingCarriedMethodNames" false) (mem "variantNamed" false) (mem "selectIfaceRows" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambigReexportHelp" false) (mem "ambigReexportMsg" false) (mem "ambiguousAliasUseMsg" false) (mem "backticked" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Ident" true) (mem "Loc" true) (mem "Ns" true) (mem "SiblingPair" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "ifaceIdentity" false) (mem "identModule" false) (mem "implMethodName" false) (mem "mkIdent" false) (mem "qualifiedLocal" false) (mem "useMemberAlias" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinDot" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "Registry" false) (mem "spCollided" false) (mem "SpellingPop" false) (mem "spInsert" false) (mem "spRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "MethodDisposition" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "Wanted" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "AliasSite" true) (mem "aliasImportSites" false) (mem "explicitOverWild" false) (mem "isSubjectIn" false) (mem "subjectOf" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DTypeSig true "ifaceSortKey" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "ifaceSortKey" ((PVar "ir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString ""))))
(DTypeSig false "sortIfaceRefs" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef"))))
(DFunDef false "sortIfaceRefs" ((PVar "xs")) (EApp (EApp (EVar "sortIfaceRefsGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortIfaceRefsGo" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "sortIfaceRefsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sortIfaceRefsGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "sortIfaceRefsGo") (EVar "xs")) (EApp (EApp (EVar "sortInsertIfaceRef") (EVar "x")) (EVar "acc"))))
(DTypeSig false "sortInsertIfaceRef" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "sortInsertIfaceRef" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "sortInsertIfaceRef" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EApp (EVar "ifaceSortKey") (EVar "x")) (EApp (EVar "ifaceSortKey") (EVar "y"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "sortInsertIfaceRef") (EVar "x")) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownMethodIdent" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ident")))))
(DFunDef false "ownMethodIdent" ((PList) PWild) (EVar "None"))
(DFunDef false "ownMethodIdent" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EMatch (EApp (EApp (EVar "ownMethodIdent") (EListLit (EVar "d"))) (EVar "n")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm (PCon "None") () (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n")))))
(DFunDef false "ownMethodIdent" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EVar "ifaceMethodNames") (EVar "methods"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EVar "ifaceOrigin")) (EVar "n")) (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n"))))
(DFunDef false "ownMethodIdent" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n")))
(DTypeSig false "usePathAdmitsDecl" (TyFun (TyCon "UsePath") (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))))
(DFunDef false "usePathAdmitsDecl" ((PVar "path") (PCon "MethodNameOnly") (PVar "n") PWild) (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EVar "n")))
(DFunDef false "usePathAdmitsDecl" ((PVar "path") (PCon "MethodOrIfaceName") (PVar "n") (PVar "iface")) (EBinOp "||" (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EVar "n")) (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EFieldAccess (EVar "iface") "irName"))))
(DData Private "NameReach" () ((variant "MethodNameOnly" (ConPos)) (variant "MethodOrIfaceName" (ConPos))) ())
(DTypeSig false "usePathBindsName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "usePathBindsName" ((PVar "path") (PVar "n")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "bs"))))))
(DTypeSig false "exportsIdentFor" (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyCon "Bool")))))
(DFunDef false "exportsIdentFor" ((PVar "n") (PVar "ident") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "en") (PVar "ei")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "en") (EVar "n")) (EBinOp "==" (EVar "ei") (EVar "ident"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberSuffix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "memberSuffix" ((PVar "n")) (EBinOp "++" (ELit (LString "__")) (EVar "n")))
(DTypeSig true "resolveMemberRows" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "resolveMemberRows" ((PTuple (PVar "origin") (PVar "local")) (PVar "depRows")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "depRows")) (arm (PCon "Some" (PVar "s")) () (EListLit (ETuple (EVar "local") (EVar "s")))) (arm (PCon "None") () (EApp (EApp (EVar "filter") (ELam ((PVar "kv")) (EApp (EApp (EVar "endsWith") (EApp (EVar "memberSuffix") (EVar "origin"))) (EApp (EVar "fst") (EVar "kv"))))) (EVar "depRows")))))
(DTypeSig true "importFormRows" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "importFormRows" ((PVar "path") (PVar "depRows")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "depRows")) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "resolveMemberRows") (EVar "b")) (EVar "depRows")))) (EVar "bindings")))))
(DTypeSig false "methodCandsAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "MethodEnv") (TyApp (TyCon "List") (TyCon "MethodRow"))))))
(DFunDef false "methodCandsAt" ((PVar "n") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "r") "mrOrd")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "meByName")))))
(DTypeSig false "methodScopeAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyCon "MethodScope")))))))))
(DFunDef false "methodScopeAt" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog") (PVar "n") (PVar "cur") (PVar "envs")) (EMatch (EApp (EApp (EApp (EVar "methodCandsAt") (EVar "n")) (EVar "cur")) (EFieldAccess (EVar "envs") "deMethods")) (arm (PList) () (EVar "MsAbsent")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "cs") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodOwnScope") (EVar "gctx")) (EVar "me")) (EVar "standalone")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DTypeSig false "methodOwnScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodOwnScope" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "ownMethodIdent") (EVar "prog")) (EVar "n"))) (ELam ((PVar "i")) (EApp (EApp (EVar "methodRowById") (EVar "i")) (EVar "cs")))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodImportedScope") (EVar "gctx")) (EVar "me")) (EVar "standalone")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DTypeSig false "methodImportedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodImportedScope" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog0") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "methodRungOne") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PList) () (EMatch (EIf (EVar "standalone") (EVar "None") (EApp (EApp (EVar "methodPreludeRow") (EVar "n")) (EVar "cs"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "methodCandAdmitted") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EApp (EVar "methodRowCand") (EVar "r"))))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "rung2") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodUndecided") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (EVar "rung2"))))))) (arm (PVar "rung1") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodUndecided") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (EVar "rung1")))))))
(DTypeSig false "methodRungOne" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRungOne" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "witnessed") (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (ELam (PWild) (EVar "n"))) (ELam (PWild) (EVar "True"))) (ELam ((PVar "d")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "methodCandImported") (EVar "gctx")) (EVar "me")) (EListLit (EVar "d"))) (EVar "n")) (EApp (EVar "methodRowCand") (EVar "r"))))) (EVar "cs")))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "w")) (EBinOp "==" (EFieldAccess (EVar "w") "mrIdent") (EFieldAccess (EVar "r") "mrIdent")))) (EVar "witnessed")))) (EVar "cs")))))
(DTypeSig false "aliasMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasMethodNames" ((PVar "decls") (PVar "names")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own"))))) (EApp (EVar "dedup") (EVar "names"))))))
(DTypeSig true "renameAliasedMethods" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "renameAliasedMethods" ((PVar "siblings") (PVar "coreDecls") (PVar "modules")) (EBlock (DoLet false false (PVar "coreEntry") (ETuple (ELit (LString "core")) (EApp (EVar "declMethodNames") (EVar "coreDecls")))) (DoLet false false (PVar "coreIfaces") (EApp (EApp (EApp (EVar "addIfaceRows") (ELit (LString "core"))) (EVar "coreDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "sets") (EApp (EApp (EApp (EApp (EVar "methodsPerMidGo") (EVar "siblings")) (EListLit (EVar "coreEntry"))) (EVar "coreIfaces")) (EVar "modules"))) (DoLet false false (PVar "exported") (EBinOp "::" (EVar "coreEntry") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") (PVar "e") PWild)) (ETuple (EVar "m") (EVar "e")))) (EVar "sets")))) (DoLet false false (PVar "fulls") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "m") PWild (PVar "f"))) (ETuple (EVar "m") (EVar "f")))) (EVar "sets"))) (DoLet false true (PVar "seenBy") (ELam ((PVar "importer")) (EMatch (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "importer")) (arm (PCon "None") () (EVar "exported")) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "s")) (EVar "fulls")) (arm (PCon "Some" (PVar "full")) () (EBinOp "::" (ETuple (EVar "s") (EVar "full")) (EVar "exported"))) (arm (PCon "None") () (EVar "exported"))))))) (DoLet false false (PVar "admitted") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EVar "synthesizedAdmissions") (EApp (EVar "seenBy") (EVar "mid"))) (EVar "prog"))))) (EVar "modules"))) (EVar "omEmpty"))) (DoExpr (ETuple (EVar "admitted") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "renameAliasedMethodsIn") (EApp (EVar "seenBy") (EApp (EVar "fst") (EVar "p")))) (EVar "p")))) (EVar "modules"))))))
(DTypeSig false "synthesizedAdmissions" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "synthesizedAdmissions" (PWild (PList)) (EListLit))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "mm")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "methods")) () (EMatch (EVar "path") (arm (PCon "UseAlias" PWild PWild) () (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "mid") (EVar "n")))) (EVar "methods"))) (arm PWild () (EListLit)))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EVar "rest"))))))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EVar "rest")))
(DTypeSig false "methodsPerMidGo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "methodsPerMidGo" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "methodsPerMidGo" ((PVar "siblings") (PVar "acc") (PVar "ifaces") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest"))) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EApp (EVar "declMethodNames") (EVar "decls")) (EApp (EApp (EApp (EVar "reexportedMethodNames") (EVar "acc")) (EVar "ifaces")) (EVar "decls")))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "aliasMethodNames") (EVar "decls")) (EVar "names"))) (DoLet false false (PVar "full") (EIf (EApp (EApp (EVar "isSubjectIn") (EVar "siblings")) (EVar "mid")) (EApp (EApp (EVar "aliasMethodNames") (EVar "decls")) (EBinOp "++" (EVar "names") (EApp (EApp (EApp (EVar "siblingCarriedMethodNames") (EVar "acc")) (EVar "ifaces")) (EVar "decls")))) (EVar "exported"))) (DoExpr (EBinOp "::" (ETuple (EVar "mid") (EVar "exported") (EVar "full")) (EApp (EApp (EApp (EApp (EVar "methodsPerMidGo") (EVar "siblings")) (EBinOp "::" (ETuple (EVar "mid") (EVar "exported")) (EVar "acc"))) (EApp (EApp (EApp (EVar "addIfaceRows") (EVar "mid")) (EVar "decls")) (EVar "ifaces"))) (EVar "rest"))))))
(DTypeSig false "renameAliasedMethodsIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "renameAliasedMethodsIn" ((PVar "methodsPerMid") (PTuple (PVar "mid") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EVar "flatMap") (EApp (EVar "deAliasMethodImports") (EVar "methodsPerMid"))) (EVar "prog"))))
(DTypeSig false "deAliasMethodImports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "deAliasMethodImports" ((PVar "mm") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "map") (EApp (EVar "DAttrib") (EVar "attrs"))) (EApp (EApp (EVar "deAliasMethodImports") (EVar "mm")) (EVar "d"))))
(DFunDef false "deAliasMethodImports" ((PVar "mm") (PAs "d" (PCon "DUse" (PVar "pub") (PVar "path") (PVar "loc")))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModId") (EVar "path"))) (EVar "mm")) (arm (PCon "None") () (EListLit (EVar "d"))) (arm (PCon "Some" (PVar "methods")) () (EMatch (EVar "path") (arm (PCon "UseAlias" (PVar "quals") PWild) () (EMatch (EApp (EApp (EVar "methodMembersOf") (EVar "methods")) (EVar "loc")) (arm (PList) () (EListLit (EVar "d"))) (arm (PVar "mems") () (EListLit (EVar "d") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "mems"))) (EVar "loc")))))) (arm PWild () (EListLit (EVar "d")))))))
(DFunDef false "deAliasMethodImports" (PWild (PVar "d")) (EListLit (EVar "d")))
(DTypeSig false "methodMembersOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "UseMember")))))
(DFunDef false "methodMembersOf" ((PVar "methods") (PVar "loc")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "n")) (EVar "False")) (EVar "loc")) (EVar "None")))) (EVar "methods")))
(DTypeSig false "declMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodNames" ((PVar "decls")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "declMethodNamesOf")) (EVar "decls"))))
(DTypeSig false "declMethodNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodNamesOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declMethodNamesOf") (EVar "d")))
(DFunDef false "declMethodNamesOf" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EVar "ifaceMethodNames") (EVar "methods")))
(DFunDef false "declMethodNamesOf" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "declMethodNamesOf" (PWild) (EListLit))
(DTypeSig true "seedExplicitOverWild" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "env") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyVar "a")))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "env") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyVar "a"))))))))
(DFunDef false "seedExplicitOverWild" ((PVar "seedOf") (PVar "prog") (PVar "env")) (EApp (EApp (EVar "flatMap") (EVar "seededRow")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam ((PVar "row")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row"))))) (ELam ((PVar "d")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "True") (EVar "None"))))) (EApp (EVar "coreImportLocals") (EVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (ETuple (EApp (EVar "isSome") (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row")))) (EApp (EVar "Some") (EVar "row")))))) (EApp (EApp (EVar "seedOf") (EListLit (EVar "d"))) (EVar "env")))))) (EVar "prog"))))
(DTypeSig false "seededRow" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "Bool") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "seededRow" ((PTuple PWild (PTuple PWild (PCon "Some" (PVar "row"))))) (EListLit (EVar "row")))
(DFunDef false "seededRow" (PWild) (EListLit))
(DTypeSig false "coreImportLocals" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "coreImportLocals" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "coreImportLocals") (EVar "d")))
(DFunDef false "coreImportLocals" ((PCon "DUse" PWild (PVar "path") PWild)) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EListLit)))
(DFunDef false "coreImportLocals" (PWild) (EListLit))
(DTypeSig false "methodUndecided" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodUndecided" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs") (PList)) (EMatch (EApp (EApp (EVar "methodPreludeRow") (EVar "n")) (EVar "cs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "methodAliasedScope") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DFunDef false "methodUndecided" ((PVar "_gctx") PWild PWild PWild PWild (PVar "admitted")) (EApp (EVar "MsMany") (EApp (EVar "sortIfaceRefs") (EApp (EApp (EVar "map") (EVar "methodRowIface")) (EVar "admitted")))))
(DTypeSig false "methodAliasedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope")))))))
(DFunDef false "methodAliasedScope" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "aliasImportSites") (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasWitnessesMethod") (EVar "gctx")) (EVar "me")) (EVar "sites")) (EVar "n")) (EFieldAccess (EVar "r") "mrIdent")))) (EVar "cs")) (arm (PList) () (EVar "MsAbsent")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "aliased") () (EApp (EVar "MsMany") (EApp (EVar "sortIfaceRefs") (EApp (EApp (EVar "map") (EVar "methodRowIface")) (EVar "aliased")))))))))
(DTypeSig false "aliasWitnessesMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "aliasWitnessesMethod" ((PVar "gctx") (PVar "me") (PVar "sites") (PVar "n") (PVar "ident")) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "joinDot") (EFieldAccess (EVar "s") "asQuals"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EApp (EApp (EVar "depExportsMethodIdent") (EVar "gctx")) (EVar "me")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))) (EVar "sites")))
(DTypeSig false "methodScopeHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "MethodScope"))))
(DFunDef false "methodScopeHere" ((PVar "mctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (EVar "MsAbsent")) (arm (PCon "Some" (PTuple (PVar "prog") (PVar "cur"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef") "value")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodScopeAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "standaloneValuesRef") "value"))) (EVar "prog")) (EVar "n")) (EVar "cur")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "s")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef") "value")))) (DoExpr (EVar "s"))))))))
(DTypeSig true "methodEntryHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodEntry")))))
(DFunDef false "methodEntryHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef") "value")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Some") (EVar "e"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "methodScopeHere") (EVar "mctx")) (EVar "n")) (arm (PCon "MsOne" (PVar "r")) () (EApp (EVar "Some") (EFieldAccess (EVar "r") "mrEntry"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "methodIfaceHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IfaceRef")))))
(DFunDef false "methodIfaceHere" ((PVar "mctx") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "iface") PWild PWild PWild)) (EVar "iface"))) (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "n"))))
(DTypeSig true "methodAdmittedHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "methodAdmittedHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "methodScopeHere") (EVar "mctx")) (EVar "n")) (arm (PCon "MsMany" (PVar "ifs")) () (EVar "ifs")) (arm PWild () (EListLit))))
(DTypeSig true "methodAdmissionHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))))))
(DFunDef false "methodAdmissionHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "n")) (arm (PCon "Some" (PVar "iface")) () (EApp (EVar "Some") (EListLit (EVar "iface")))) (arm (PCon "None") () (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "n"))) (EVar "None") (EApp (EVar "Some") (EListLit))))))
(DTypeSig true "methodVisibleHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodRow")))))
(DFunDef false "methodVisibleHere" ((PVar "mctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "cur"))) () (EApp (EApp (EApp (EVar "methodCandsAt") (EVar "n")) (EVar "cur")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deMethods")))))
(DTypeSig true "methodDispatchIdx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "methodDispatchIdx" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "dispatchIdxScoped") (EVar "mctx")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef") "value")))
(DTypeSig true "argDispatchOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "argDispatchOf" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "dispatchIdxScoped") (EVar "mctx")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "argDispatchIdxByIdRef") "value")))
(DTypeSig false "dispatchIdxScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "dispatchIdxScoped" ((PVar "mctx") (PVar "name") (PVar "byId")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "lookupIdxById") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name"))) (EVar "byId")))))
(DTypeSig true "ieImplExistsForHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "HeadKey") (TyCon "Bool"))))))
(DFunDef false "ieImplExistsForHead" ((PVar "mctx") (PVar "env") (PVar "name") (PVar "hk")) (EApp (EApp (EApp (EApp (EApp (EVar "ieImplExistsForHeadOf") (EVar "mctx")) (EVar "env")) (EVar "name")) (EVar "hk")) (EApp (EApp (EVar "methodAdmissionHere") (EVar "mctx")) (EVar "name"))))
(DTypeSig true "admittedIfaceWord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "admittedIfaceWord" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PVar "iface")) () (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "aliasQualifiedMethodEntries" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "aliasQualifiedMethodEntries" ((PVar "mctx") (PVar "mid") (PVar "prog") (PVar "tab")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EVar "aliasMethodKeyGroup") (EApp (EApp (EApp (EVar "aliasMethodKeyCands") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyApply") (EVar "mctx")) (EVar "mid")) (EVar "grouped")) (EApp (EVar "omKeys") (EVar "grouped"))) (EVar "tab")))))
(DTypeSig false "aliasMethodKeyCands" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasMethodKeyCands" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EBinOp "++" (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "moduleAliasKeys") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EApp (EApp (EApp (EVar "memberAliasCands") (EVar "gctx")) (EVar "mid")) (EVar "prog")))))
(DTypeSig false "aliasRowsInScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasRowsInScope" ((PVar "gctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "aliasRowKept") (EApp (EApp (EApp (EVar "aliasKeyIn") (EVar "gctx")) (EVar "mid")) (EApp (EVar "aliasRowKey") (EVar "r")))) (EVar "r")))) (EVar "rows")))
(DTypeSig false "aliasRowKept" (TyFun (TyCon "AliasKeyBinding") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyValue") PWild) (EVar "False"))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyMethod" (PVar "i")) (PTuple PWild PWild PWild (PVar "ident") PWild)) (EBinOp "==" (EVar "ident") (EVar "i")))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyAmbiguous" (PVar "methods") PWild) (PTuple PWild PWild PWild (PVar "ident") PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ident")))) (EVar "methods")))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyUnknown") PWild) (EVar "True"))
(DTypeSig false "aliasKeyIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))))
(DFunDef false "aliasKeyIn" ((PVar "gctx") (PVar "mid") (PVar "k")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EFieldAccess (EVar "ms") "msAliasKey") (EVar "mid")) (EVar "k"))) (arm (PCon "None") () (EVar "AliasKeyUnknown"))))
(DTypeSig true "reportMixedAliasUse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "reportMixedAliasUse" ((PVar "mctx") (PVar "k")) (EMatch (EApp (EApp (EVar "aliasUseBinding") (EVar "mctx")) (EVar "k")) (arm (PCon "AliasKeyAmbiguous" (PVar "methods") (PAs "values" (PCons PWild PWild))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "RAmbiguousOccurrence")) (EVar "None")) (EApp (EApp (EApp (EVar "ambiguousAliasUseMsg") (EVar "k")) (EBinOp "+" (EApp (EVar "listLen") (EVar "methods")) (EApp (EVar "listLen") (EVar "values")))) (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "identModule")) (EVar "methods")) (EVar "values")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "aliasUseBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "AliasKeyBinding"))))
(DFunDef false "aliasUseBinding" ((PVar "mctx") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value")) (EApp (EApp (EApp (EVar "aliasKeyIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "k")) (EIf (EVar "otherwise") (EVar "AliasKeyUnknown") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "memberAliasCands" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "memberAliasCands" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasRowKey") (EVar "r"))) (EVar "own"))))) (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "memberAliasKeys") (EVar "gctx")) (EVar "importer"))) (EVar "prog"))))))
(DTypeSig false "useKeyCands" (TyFun (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))
(DFunDef false "useKeyCands" (PWild (PList)) (EListLit))
(DFunDef false "useKeyCands" ((PVar "f") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EListLit (EVar "d"))) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest"))))
(DFunDef false "useKeyCands" ((PVar "f") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "f") (EVar "path")) (EVar "loc")) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest"))))
(DFunDef false "useKeyCands" ((PVar "f") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest")))
(DTypeSig false "moduleAliasKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "moduleAliasKeys" ((PVar "gctx") (PVar "importer") (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMethodKeysFor") (EVar "gctx")) (EVar "importer")) (EVar "a")) (EApp (EVar "useModId") (EVar "path"))) (EVar "loc")))
(DFunDef false "moduleAliasKeys" ((PVar "_gctx") PWild PWild PWild) (EListLit))
(DTypeSig false "memberAliasKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "memberAliasKeys" ((PVar "gctx") (PVar "importer") (PAs "path" (PCon "UseGroup" PWild (PVar "ms"))) (PVar "loc")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EApp (EVar "memberAliasMethodKeys") (EVar "gctx")) (EVar "importer")) (EApp (EVar "useModId") (EVar "path"))) (EVar "loc"))) (EVar "ms")))
(DFunDef false "memberAliasKeys" ((PVar "_gctx") PWild PWild PWild) (EListLit))
(DTypeSig false "memberAliasMethodKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))))
(DFunDef false "memberAliasMethodKeys" ((PVar "gctx") (PVar "importer") (PVar "mid") (PVar "loc") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "local")) () (EBlock (DoLet false false (PVar "origin") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "local") (EVar "origin") (EVar "mid") (EApp (EVar "snd") (EVar "r")) (EVar "loc")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "origin")))) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "importer")) (EVar "mid")))))))))
(DTypeSig false "aliasMethodKeysFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))))
(DFunDef false "aliasMethodKeysFor" ((PVar "gctx") (PVar "importer") (PVar "a") (PVar "mid") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyRows") (EVar "a")) (EVar "mid")) (EVar "loc")) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "importer")) (EVar "mid"))))
(DTypeSig false "aliasMethodKeyRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "aliasMethodKeyRows" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "aliasMethodKeyRows" ((PVar "a") (PVar "mid") (PVar "loc") (PCons (PTuple (PVar "mname") (PVar "ident")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "mname")) (EVar "mname") (EVar "mid") (EVar "ident") (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyRows") (EVar "a")) (EVar "mid")) (EVar "loc")) (EVar "rest"))))
(DTypeSig false "aliasMethodKeyGroup" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasMethodKeyGroup" ((PList) (PVar "g")) (EVar "g"))
(DFunDef false "aliasMethodKeyGroup" ((PCons (PVar "r") (PVar "rest")) (PVar "g")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "aliasRowKey") (EVar "r"))) (DoExpr (EApp (EApp (EVar "aliasMethodKeyGroup") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "g"))) (EListLit (EVar "r")))) (EVar "g"))))))
(DTypeSig false "aliasMethodKeyApply" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))))
(DFunDef false "aliasMethodKeyApply" ((PVar "mctx") (PVar "mid") (PVar "g") (PVar "xs0") (PVar "tab0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tab")) (EVar "tab")) (clause ((PCons (PVar "k") (PVar "rest")) (PVar "tab")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "g")))) (DoLet false false (PVar "tab2") (EMatch (EApp (EApp (EVar "aliasRowIdents") (EVar "hits")) (EListLit)) (arm (PList) () (EVar "tab")) (arm (PList PWild) () (EMatch (EApp (EApp (EApp (EVar "aliasKeyIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "k")) (arm (PCon "AliasKeyAmbiguous" PWild PWild) () (EVar "tab")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyEntry") (EVar "mctx")) (EVar "k")) (EVar "hits")) (EVar "tab"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAmbiguousAliasMethod")) (EApp (EVar "aliasRowLastLoc") (EVar "hits"))) (EApp (EApp (EVar "aliasAmbiguityMsg") (EVar "k")) (EVar "hits")))) (DoExpr (EVar "tab")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "tab2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tab0"))))
(DTypeSig false "aliasMethodKeyEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "aliasMethodKeyEntry" ((PVar "_mctx") PWild (PList) (PVar "tab")) (EVar "tab"))
(DFunDef false "aliasMethodKeyEntry" ((PVar "mctx") (PVar "k") (PCons (PTuple PWild (PVar "mname") PWild (PVar "ident") PWild) PWild) (PVar "tab")) (EMatch (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "mname"))) (arm (PCon "None") () (EVar "tab")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EFieldAccess (EVar "r") "mrEntry")) (EVar "tab")))))
(DTypeSig false "aliasRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "aliasRowKey" ((PTuple (PVar "k") PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "aliasMethodSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "aliasMethodSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EVar "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasMethodKeyCands") (EVar "gctx")) (EVar "mid")) (EVar "prog"))))
(DTypeSig true "qualifiedAliasSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "qualifiedAliasSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EVar "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "moduleAliasKeys") (EVar "gctx")) (EVar "mid"))) (EVar "prog")))))
(DTypeSig true "memberAliasSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "memberAliasSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EVar "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "memberAliasCands") (EVar "gctx")) (EVar "mid")) (EVar "prog")))))
(DTypeSig false "aliasRowSpelling" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasRowSpelling" ((PTuple (PVar "k") (PVar "mname") PWild PWild PWild)) (ETuple (EVar "k") (EVar "mname")))
(DTypeSig false "aliasRowModule" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "aliasRowModule" ((PTuple PWild PWild (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig false "aliasRowIdents" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Ident")))))
(DFunDef false "aliasRowIdents" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "aliasRowIdents" ((PCons (PTuple PWild PWild PWild (PVar "i") PWild) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "i")))) (EVar "acc")) (EApp (EApp (EVar "aliasRowIdents") (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasRowIdents") (EVar "rest")) (EBinOp "::" (EVar "i") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "aliasRowLastLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "aliasRowLastLoc" ((PList)) (EVar "None"))
(DFunDef false "aliasRowLastLoc" ((PList (PTuple PWild PWild PWild PWild (PVar "l")))) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "aliasRowLastLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasRowLastLoc") (EVar "rest")))
(DTypeSig false "aliasAmbiguityMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyCon "String"))))
(DFunDef false "aliasAmbiguityMsg" ((PVar "k") (PVar "hits")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EVar "map") (EVar "backticked")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "aliasRowModule")) (EVar "hits")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` is ambiguous: the alias names more than one module declaring a method `"))) (EApp (EVar "$core.display") (EApp (EVar "aliasRowMethodOf") (EVar "hits")))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "mods"))) (ELit (LString "); give those imports different alias names"))))))
(DTypeSig false "aliasRowMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyCon "String")))
(DFunDef false "aliasRowMethodOf" ((PList)) (ELit (LString "")))
(DFunDef false "aliasRowMethodOf" ((PCons (PTuple PWild (PVar "m") PWild PWild PWild) PWild)) (EVar "m"))
(DTypeSig false "methodCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool")))))))
(DFunDef false "methodCandImported" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBinds") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "MethodNameOnly")) (EVar "n")) (EVar "c")))
(DTypeSig false "methodCandAdmitted" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool")))))))
(DFunDef false "methodCandAdmitted" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBinds") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "MethodOrIfaceName")) (EVar "n")) (EVar "c")))
(DTypeSig false "anyUsePathBinds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool"))))))))
(DFunDef false "anyUsePathBinds" ((PVar "gctx") (PVar "me") (PVar "xs0") (PVar "reach") (PVar "n") (PVar "c")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "usePathWitnesses") (EVar "gctx")) (EVar "me")) (EVar "path")) (EVar "reach")) (EVar "n")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "usePathWitnesses" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool"))))))))
(DFunDef false "usePathWitnesses" ((PVar "gctx") (PVar "me") (PVar "path") (PVar "reach") (PVar "n") (PTuple (PVar "ident") (PTuple (PVar "iface") PWild PWild PWild))) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EApp (EVar "usePathAdmitsDecl") (EVar "path")) (EVar "reach")) (EVar "n")) (EVar "iface"))) (EApp (EApp (EApp (EApp (EApp (EVar "depExportsMethodIdent") (EVar "gctx")) (EVar "me")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))
(DTypeSig false "depExportsMethodIdent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "depExportsMethodIdent" ((PVar "gctx") (PVar "me") (PVar "dep") (PVar "n") (PVar "ident")) (EApp (EApp (EApp (EVar "exportsIdentFor") (EVar "n")) (EVar "ident")) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "me")) (EVar "dep"))))
(DTypeSig true "insertCtorPop" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))
(DFunDef false "insertCtorPop" ((PVar "_env") (PList) (PVar "pop")) (EVar "pop"))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EListLit (EVar "d"))) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorVariants") (EVar "env")) (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataCtors")) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeCtor" None) (rf "newtypeOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorRow") (EVar "env")) (EVar "newtypeName")) (EVar "newtypeOrigin")) (EVar "newtypeCtor")) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EVar "pop")))
(DTypeSig false "insertCtorVariants" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))))
(DFunDef false "insertCtorVariants" ((PVar "env") (PVar "tyName") (PVar "o") (PVar "xs0") (PVar "pop0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "pop")) (EVar "pop")) (clause ((PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorRow") (EVar "env")) (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "pop")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "pop0"))))
(DTypeSig false "insertCtorRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))))
(DFunDef false "insertCtorRow" ((PVar "env") (PVar "tyName") (PVar "o") (PVar "cn") (PVar "pop")) (EMatch (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "cn")) (arm (PCon "None") () (EVar "pop")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (EVar "cn")) (EVar "tyName")) (EVar "s")) (EVar "pop")))))
(DTypeSig true "applyCtorScopeOverrides" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "applyCtorScopeOverrides" ((PVar "prog") (PVar "env")) (EBlock (DoLet false false (PVar "pop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoExpr (EApp (EApp (EApp (EApp (EVar "overrideScopedCtors") (EVar "prog")) (EApp (EVar "spRows") (EVar "pop"))) (EApp (EVar "spCollided") (EVar "pop"))) (EVar "env")))))
(DTypeSig false "overrideScopedCtors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))))
(DFunDef false "overrideScopedCtors" ((PVar "prog") (PVar "cands") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "n") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "env2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "cands")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EApp (EApp (EVar "scopedCtorEntry") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "n")) (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "scopedCtorEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))))
(DFunDef false "scopedCtorEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EIf (EApp (EApp (EVar "declaresCtorNamed") (EVar "prog")) (EVar "n")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "importedCtorEntry") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "cs"))))
(DTypeSig false "importedCtorEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))))
(DFunDef false "importedCtorEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "ctorCandImported") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "c")))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "Some") (EApp (EVar "ctorCandScheme") (EVar "only")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ctorCandScheme" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")) (TyCon "Scheme")))
(DFunDef false "ctorCandScheme" ((PTuple PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig false "declaresCtorNamed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declaresCtorNamed" ((PList) PWild) (EVar "False"))
(DFunDef false "declaresCtorNamed" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "declaresCtorNamed") (EListLit (EVar "d"))) (EVar "n")) (EApp (EApp (EVar "declaresCtorNamed") (EVar "rest")) (EVar "n"))))
(DFunDef false "declaresCtorNamed" ((PCons (PVar "d") (PVar "rest")) (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d")) (EApp (EApp (EVar "declaresCtorNamed") (EVar "rest")) (EVar "n"))))
(DTypeSig false "ctorCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")) (TyCon "Bool"))))))
(DFunDef false "ctorCandImported" ((PVar "gctx") (PVar "prog") (PVar "n") (PTuple (PVar "ident") (PVar "owner") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBindsCtor") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "owner")) (EVar "ident")))
(DTypeSig false "anyUsePathBindsCtor" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "anyUsePathBindsCtor" ((PVar "gctx") (PVar "xs0") (PVar "n") (PVar "owner") (PVar "ident")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "usePathWitnessesCtor") (EVar "gctx")) (EVar "path")) (EVar "n")) (EVar "owner")) (EVar "ident")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "usePathWitnessesCtor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "usePathWitnessesCtor" ((PVar "gctx") (PVar "path") (PVar "n") (PVar "owner") (PVar "ident")) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "usePathBindsCtor") (EVar "path")) (EVar "n")) (EVar "owner"))) (EApp (EApp (EApp (EApp (EVar "depExportsCtorIdent") (EVar "gctx")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))
(DTypeSig false "usePathBindsCtor" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "usePathBindsCtor" ((PCon "UseGroup" PWild (PVar "ms")) (PVar "n") (PVar "owner")) (EApp (EApp (EApp (EVar "anyMemberBindsCtor") (EVar "n")) (EVar "owner")) (EVar "ms")))
(DFunDef false "usePathBindsCtor" ((PCon "UseWild" PWild) PWild PWild) (EVar "True"))
(DFunDef false "usePathBindsCtor" ((PCon "UseAlias" PWild PWild) PWild PWild) (EVar "True"))
(DFunDef false "usePathBindsCtor" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "anyMemberBindsCtor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyCon "Bool")))))
(DFunDef false "anyMemberBindsCtor" ((PVar "n") (PVar "owner") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "memberBindsCtorName") (EVar "n")) (EVar "owner")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "memberBindsCtorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberBindsCtorName" ((PVar "n") (PVar "owner") (PCon "UseMember" (PVar "mn") (PVar "ctors") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "mn") (EVar "n")) (EBinOp "&&" (EVar "ctors") (EBinOp "==" (EVar "mn") (EVar "owner")))))
(DTypeSig false "depExportsCtorIdent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool"))))))
(DFunDef false "depExportsCtorIdent" ((PVar "gctx") (PVar "dep") (PVar "n") (PVar "ident")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EApp (EApp (EVar "ctorExportsIndex") (EVar "gctx")) (ELit LUnit))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "es")) () (EApp (EApp (EApp (EVar "exportsCtorIdentFor") (EVar "n")) (EVar "ident")) (EVar "es")))))
(DTypeSig false "exportsCtorIdentFor" (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Ident"))) (TyCon "Bool")))))
(DFunDef false "exportsCtorIdentFor" ((PVar "n") (PVar "ident") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "cn") PWild (PVar "ci")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "cn") (EVar "n")) (EBinOp "==" (EVar "ci") (EVar "ident"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "insertRecordPop" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))
(DFunDef false "insertRecordPop" ((PVar "_mctx") (PList) (PVar "pop")) (EVar "pop"))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EListLit (EVar "d"))) (EVar "pop"))))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertRecordVariants") (EVar "mctx")) (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataCtors")) (EVar "pop"))))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EVar "pop")))
(DTypeSig false "insertRecordVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))))
(DFunDef false "insertRecordVariants" ((PVar "mctx") (PVar "tyName") (PVar "o") (PVar "xs0") (PVar "pop0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "pop")) (EVar "pop")) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" PWild PWild)) (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertRecordRow") (EVar "mctx")) (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "pop")))) (clause ((PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "pop"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "pop0"))))
(DTypeSig false "insertRecordRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))))
(DFunDef false "insertRecordRow" ((PVar "mctx") (PVar "tyName") (PVar "o") (PVar "cn") (PVar "pop")) (EMatch (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "cn")) (arm (PCon "None") () (EVar "pop")) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (EVar "cn")) (EVar "tyName")) (EVar "ri")) (EVar "pop")))))
(DTypeSig true "applyRecordScopeOverrides" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "applyRecordScopeOverrides" ((PVar "mctx") (PVar "prog")) (EBlock (DoLet false false (PVar "pop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoExpr (EApp (EApp (EApp (EApp (EVar "overrideScopedRecords") (EVar "mctx")) (EVar "prog")) (EApp (EVar "spRows") (EVar "pop"))) (EApp (EVar "spCollided") (EVar "pop"))))))
(DTypeSig false "overrideScopedRecords" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "overrideScopedRecords" ((PVar "mctx") (PVar "prog") (PVar "cands") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "cands")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EApp (EApp (EVar "scopedRecordEntry") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordByNameRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordByNameRef") "value")))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "scopedRecordEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))))
(DFunDef false "scopedRecordEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EIf (EApp (EApp (EVar "declaresCtorNamed") (EVar "prog")) (EVar "n")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "importedRecordEntry") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "cs"))))
(DTypeSig false "importedRecordEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))))
(DFunDef false "importedRecordEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordCandImported") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "c")))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "Some") (EApp (EVar "recordCandInfo") (EVar "only")))) (arm PWild () (EVar "None"))))
(DTypeSig false "recordCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))))
(DFunDef false "recordCandImported" ((PVar "gctx") (PVar "prog") (PVar "n") (PTuple (PVar "ident") (PVar "owner") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBindsCtor") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "owner")) (EVar "ident")))
(DTypeSig true "importedMemberBindingNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedMemberBindingNames" ((PList)) (EListLit))
(DFunDef false "importedMemberBindingNames" ((PCons (PCon "DAttrib" PWild (PVar "decl")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "importedMemberBindingNames") (EListLit (EVar "decl"))) (EApp (EVar "importedMemberBindingNames") (EVar "rest"))))
(DFunDef false "importedMemberBindingNames" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EVar "importedMemberBindingNames") (EVar "rest"))))
(DFunDef false "importedMemberBindingNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMemberBindingNames") (EVar "rest")))
(DTypeSig true "annotateImportedMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))))
(DFunDef false "annotateImportedMethodRows" ((PVar "env0") (PVar "xs0") (PVar "nameable") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (EVar "env")) (clause ((PVar "env") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "originName") (EApp (EApp (EVar "originMethodName") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (DoLet false false (PVar "env2") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "originName")) (EVar "nameable")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name")))) (EMatch (EApp (EApp (EApp (EVar "admittedRowFor") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EVar "name")) (EVar "row"))) (arm (PCon "None") () (EVar "env"))) (EVar "env"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "admittedRowFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "admittedRowFor" ((PVar "mctx") (PVar "n") (PVar "byId")) (EIf (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "n"))) (ELit (LInt 2))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "iface") PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "lookupMethodRowById") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "n"))) (EVar "byId"))) (ELam ((PVar "row")) (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EVar "Some") (EVar "row")) (EVar "None"))))))))))
(DTypeSig true "schemeOblEntriesFor" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseAlias" PWild (PVar "a")) (PVar "qual")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "moduleAliasEntry") (EVar "mid")) (EVar "a"))) (EVar "qual")))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseWild" PWild) (PVar "qual")) (EApp (EApp (EVar "flatMap") (EApp (EVar "wildSchemeOblEntry") (EVar "mid"))) (EVar "qual")))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseGroup" PWild (PVar "ms")) (PVar "qual")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "memberSchemeOblEntry") (EVar "mid")) (EVar "qual"))) (EVar "ms")))
(DFunDef false "schemeOblEntriesFor" (PWild PWild PWild) (EListLit))
(DTypeSig false "wildSchemeOblEntry" (TyFun (TyCon "String") (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "wildSchemeOblEntry" ((PVar "mid") (PTuple (PTuple (PVar "defMid") (PVar "n")) (PVar "obs"))) (EIf (EBinOp "==" (EApp (EApp (EVar "qualKey") (EVar "mid")) (EVar "n")) (ETuple (EVar "defMid") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "obs"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberSchemeOblEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "memberSchemeOblEntry" ((PVar "mid") (PVar "qual") (PVar "m")) (EBlock (DoLet false false (PVar "local") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "mid")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))
(DTypeSig true "aliasConstraintEntries" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "aliasConstraintEntries" ((PVar "defs") (PVar "xs0") (PVar "qual")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "aliasEntriesFor") (EVar "defs")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "aliasEntriesFor" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "aliasEntriesFor" ((PVar "defs") (PVar "mid") (PCon "UseAlias" PWild (PVar "a")) (PVar "qual")) (EIf (EApp (EVar "isPreludeMid") (EVar "mid")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "moduleAliasEntry") (EVar "mid")) (EVar "a"))) (EVar "qual")) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "graphAliasEntry") (EVar "a")) (EVar "qual"))) (EApp (EVar "defs") (EVar "mid"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "aliasEntriesFor" ((PVar "_defs") (PVar "mid") (PCon "UseGroup" PWild (PVar "ms")) (PVar "qual")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "memberAliasEntry") (EVar "mid")) (EVar "qual"))) (EVar "ms")))
(DFunDef false "aliasEntriesFor" ((PVar "_defs") PWild PWild PWild) (EListLit))
(DTypeSig true "aliasDictNames" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNames" ((PVar "defsFor") (PVar "bare") (PVar "unitDecls") (PVar "modules")) (EBlock (DoLet false false (PVar "bareSet") (EApp (EApp (EVar "namesToSet") (EVar "bare")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "aliasDictNamesOfUnit") (EApp (EVar "defsFor") (EApp (EVar "fst") (EVar "u")))) (EVar "bareSet")) (EVar "unitDecls")) (EApp (EVar "snd") (EVar "u"))))) (EVar "modules")))))
(DTypeSig false "aliasDictNamesOfUnit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNamesOfUnit" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "decls")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "aliasDictNamesOfDecl") (EVar "defs")) (EVar "bare")) (EVar "unitDecls"))) (EVar "decls")))
(DTypeSig false "aliasDictNamesOfDecl" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNamesOfDecl" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "aliasDictNamesOfPath") (EVar "defs")) (EVar "bare")) (EVar "unitDecls")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "aliasDictNamesOfPath" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "aliasDictNamesOfPath" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "mid") (PCon "UseAlias" PWild (PVar "a"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "unitDecls")) (arm (PCon "Some" (PVar "ds")) () (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bare")))) (EApp (EVar "declTopFnNames") (EVar "ds")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "reexported") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "r")))) (EVar "bare")))) (EApp (EVar "defs") (EVar "mid"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EApp (EVar "dedup") (EBinOp "++" (EVar "own") (EVar "reexported")))))))
(DFunDef false "aliasDictNamesOfPath" ((PVar "_defs") (PVar "bare") PWild PWild (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "memberDictName") (EVar "bare"))) (EVar "ms")))
(DFunDef false "aliasDictNamesOfPath" ((PVar "_defs") PWild PWild PWild PWild) (EListLit))
(DTypeSig false "memberDictName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberDictName" ((PVar "bare") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "local")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "useMemberOrigin") (EVar "m"))) (EVar "bare")) (EListLit (EVar "local")) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "moduleAliasEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "moduleAliasEntry" ((PVar "mid") (PVar "a") (PTuple (PTuple (PVar "defMid") (PVar "n")) (PVar "ids"))) (EIf (EBinOp "==" (EApp (EApp (EVar "qualKey") (EVar "mid")) (EVar "n")) (ETuple (EVar "defMid") (EVar "n"))) (EListLit (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")) (EVar "ids"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberAliasEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "memberAliasEntry" ((PVar "mid") (PVar "qual") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "local")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "mid")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))))
(DTypeSig false "graphAliasEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "graphAliasEntry" ((PVar "a") (PVar "qual") (PTuple (PVar "localName") (PTuple (PVar "defMid") (PVar "origin")))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "defMid")) (EVar "origin"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "localName")) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))
(DTypeSig true "reportAmbiguousImportsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "reportAmbiguousImportsIn" ((PVar "mctx") (PVar "occ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "go") (EListLit (EVar "d")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportAmbiguousImport") (EVar "mctx")) (EVar "occ")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "loc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "reportAmbiguousImport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "reportAmbiguousImport" ((PVar "mctx") (PVar "occ") (PVar "depId") (PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "graphAmbigValues") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "depId")) (arm (PList) () (ELit LUnit)) (arm (PVar "amb") () (EApp (EApp (EApp (EApp (EVar "pushAmbiguousImports") (EVar "mctx")) (EVar "depId")) (EVar "loc")) (EApp (EApp (EApp (EVar "ambiguousAdmitted") (EVar "occ")) (EVar "path")) (EVar "amb"))))))
(DTypeSig false "ambiguousAdmitted" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ambiguousAdmitted" ((PVar "occ") (PCon "UseAlias" PWild (PVar "a")) (PVar "amb")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EApp (EVar "fst") (EVar "r")))) (EVar "occ")))) (EVar "amb")))
(DFunDef false "ambiguousAdmitted" ((PVar "occ") (PVar "path") (PVar "amb")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "occ")))) (EVar "amb"))) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EApp (EVar "fst") (EVar "r"))))) (EVar "bindings")))) (EVar "amb")))))
(DTypeSig false "pushAmbiguousImports" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit"))))))
(DFunDef false "pushAmbiguousImports" ((PVar "mctx") (PVar "depId") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "mids")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousReexport")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EApp (EApp (EVar "ambigReexportMsg") (EVar "n")) (EVar "depId")) (EVar "mids"))) (EApp (EApp (EApp (EVar "ambigReexportHelp") (EVar "n")) (EVar "depId")) (EVar "mids"))) (EVar "None"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "declCtorNamed" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declCtorNamed" ((PVar "n") (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false)) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "vs")))
(DFunDef false "declCtorNamed" ((PVar "n") (PRec "DNewtype" ((rf "newtypeCtor" (PVar "cn"))) false)) (EBinOp "==" (EVar "cn") (EVar "n")))
(DFunDef false "declCtorNamed" (PWild PWild) (EVar "False"))
(DTypeSig true "withAliasMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "withAliasMethodNames" ((PVar "rows") (PVar "set")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EVar "r"))) (EVar "set")))) (EVar "rows")))) (EVar "set")))
(DTypeSig true "importedIfaceRows" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedIfaceRows" (PWild (PList)) (EListLit))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EListLit (EVar "d"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest"))))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "idx")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "src")))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest"))))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest")))
(DTypeSig true "isPreludeMid" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPreludeMid" ((PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EBinOp "==" (EVar "mid") (ELit (LString "")))))
(DTypeSig true "nameableIfaceMethodSet" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "nameableIfaceMethodSet" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EBinOp "++" (EApp (EVar "ifaceMethodRows") (EVar "prog")) (EApp (EApp (EVar "importedIfaceRows") (EApp (EApp (EVar "importerIfaceIndex") (EVar "gctx")) (EVar "importer"))) (EVar "prog"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meCoreIfaceSet")))
(DTypeSig true "nameableIfaceRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "nameableIfaceRows" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EApp (EApp (EVar "nameableIfaceRowsIn") (EApp (EApp (EVar "importerIfaceIndex") (EVar "gctx")) (EVar "importer"))) (EVar "prog")))
(DTypeSig false "nameableIfaceRowsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nameableIfaceRowsIn" ((PVar "idx") (PVar "prog")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "idx"))) (EApp (EVar "ifaceMethodRows") (EVar "prog"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "prog"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AbsorptionEvent" true) (mem "MethodScope" true) (mem "Predicate" true) (mem "UObligation" true) (mem "Windowed" true) (mem "DeclEnvs" false) (mem "GraphCtx" false) (mem "ImplEnv" false) (mem "Kind" false) (mem "MethodEntry" false) (mem "MethodEnv" false) (mem "MethodRow" false) (mem "MethodSchemeRow" false) (mem "ModuleCtx" false) (mem "RecordInfo" false) (mem "TcEnv" false) (mem "AliasKeyBinding" true))))
(DUse false (UseGroup ("types" "tc_env") ((mem "addCtor" false) (mem "addIfaceRows" false) (mem "ctorExportsIndex" false) (mem "declEnvVisibleAt" false) (mem "declTopFnNames" false) (mem "extendMethodRow" false) (mem "graphAmbigValues" false) (mem "ieImplExistsForHeadOf" false) (mem "ifaceMethodNames" false) (mem "ifaceMethodRows" false) (mem "importedBindings" false) (mem "lookupBinding" false) (mem "lookupCtor" false) (mem "lookupIdxById" false) (mem "lookupMethodRowById" false) (mem "lookupRecordByName" false) (mem "importerMethodRows" false) (mem "importerIfaceIndex" false) (mem "methodPreludeRow" false) (mem "methodRowById" false) (mem "methodRowCanCarry" false) (mem "methodRowCand" false) (mem "methodRowIface" false) (mem "namesToSet" false) (mem "originMethodName" false) (mem "qualKey" false) (mem "recordCandInfo" false) (mem "reexportedMethodNames" false) (mem "siblingCarriedMethodNames" false) (mem "variantNamed" false) (mem "selectIfaceRows" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorHelpFixAt" false) (mem "pushTypeErrorOnceAt" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "ambigReexportHelp" false) (mem "ambigReexportMsg" false) (mem "ambiguousAliasUseMsg" false) (mem "backticked" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Decl" true) (mem "Ident" true) (mem "Loc" true) (mem "Ns" true) (mem "SiblingPair" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "Variant" true) (mem "ifaceIdentity" false) (mem "identModule" false) (mem "implMethodName" false) (mem "mkIdent" false) (mem "qualifiedLocal" false) (mem "useMemberAlias" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Scheme" true) (mem "VecObl" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinDot" false) (mem "joinWith" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("types" "registry") ((mem "HeadKey" true) (mem "Registry" false) (mem "spCollided" false) (mem "SpellingPop" false) (mem "spInsert" false) (mem "spRows" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "disposition") ((mem "MethodDisposition" true))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "Wanted" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "AliasSite" true) (mem "aliasImportSites" false) (mem "explicitOverWild" false) (mem "isSubjectIn" false) (mem "subjectOf" false) (mem "useModId" false) (mem "writtenImportsOf" false))))
(DTypeSig true "ifaceSortKey" (TyFun (TyCon "IfaceRef") (TyCon "String")))
(DFunDef false "ifaceSortKey" ((PVar "ir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ifaceIdentity") (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "ir") "irName")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "ir") "irName"))) (ELit (LString ""))))
(DTypeSig false "sortIfaceRefs" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef"))))
(DFunDef false "sortIfaceRefs" ((PVar "xs")) (EApp (EApp (EVar "sortIfaceRefsGo") (EVar "xs")) (EListLit)))
(DTypeSig false "sortIfaceRefsGo" (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "sortIfaceRefsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "sortIfaceRefsGo" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "sortIfaceRefsGo") (EVar "xs")) (EApp (EApp (EVar "sortInsertIfaceRef") (EVar "x")) (EVar "acc"))))
(DTypeSig false "sortInsertIfaceRef" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "sortInsertIfaceRef" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "sortInsertIfaceRef" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EApp (EVar "ifaceSortKey") (EVar "x")) (EApp (EVar "ifaceSortKey") (EVar "y"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "sortInsertIfaceRef") (EVar "x")) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ownMethodIdent" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Ident")))))
(DFunDef false "ownMethodIdent" ((PList) PWild) (EVar "None"))
(DFunDef false "ownMethodIdent" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EMatch (EApp (EApp (EVar "ownMethodIdent") (EListLit (EVar "d"))) (EVar "n")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EVar "i"))) (arm (PCon "None") () (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n")))))
(DFunDef false "ownMethodIdent" ((PCons (PRec "DInterface" ((rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EVar "ifaceMethodNames") (EVar "methods"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EVar "ifaceOrigin")) (EVar "n")) (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n"))))
(DFunDef false "ownMethodIdent" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "ownMethodIdent") (EVar "rest")) (EVar "n")))
(DTypeSig false "usePathAdmitsDecl" (TyFun (TyCon "UsePath") (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyCon "Bool"))))))
(DFunDef false "usePathAdmitsDecl" ((PVar "path") (PCon "MethodNameOnly") (PVar "n") PWild) (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EVar "n")))
(DFunDef false "usePathAdmitsDecl" ((PVar "path") (PCon "MethodOrIfaceName") (PVar "n") (PVar "iface")) (EBinOp "||" (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EVar "n")) (EApp (EApp (EVar "usePathBindsName") (EVar "path")) (EFieldAccess (EVar "iface") "irName"))))
(DData Private "NameReach" () ((variant "MethodNameOnly" (ConPos)) (variant "MethodOrIfaceName" (ConPos))) ())
(DTypeSig false "usePathBindsName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "usePathBindsName" ((PVar "path") (PVar "n")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "bs")) () (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "bs"))))))
(DTypeSig false "exportsIdentFor" (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyCon "Bool")))))
(DFunDef false "exportsIdentFor" ((PVar "n") (PVar "ident") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "en") (PVar "ei")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "en") (EVar "n")) (EBinOp "==" (EVar "ei") (EVar "ident"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "memberSuffix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "memberSuffix" ((PVar "n")) (EBinOp "++" (ELit (LString "__")) (EVar "n")))
(DTypeSig true "resolveMemberRows" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "resolveMemberRows" ((PTuple (PVar "origin") (PVar "local")) (PVar "depRows")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "origin")) (EVar "depRows")) (arm (PCon "Some" (PVar "s")) () (EListLit (ETuple (EVar "local") (EVar "s")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "kv")) (EApp (EApp (EVar "endsWith") (EApp (EVar "memberSuffix") (EVar "origin"))) (EApp (EVar "fst") (EVar "kv"))))) (EVar "depRows")))))
(DTypeSig true "importFormRows" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "importFormRows" ((PVar "path") (PVar "depRows")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "depRows")) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "resolveMemberRows") (EVar "b")) (EVar "depRows")))) (EVar "bindings")))))
(DTypeSig false "methodCandsAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "MethodEnv") (TyApp (TyCon "List") (TyCon "MethodRow"))))))
(DFunDef false "methodCandsAt" ((PVar "n") (PVar "cur") (PVar "env")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "declEnvVisibleAt") (EVar "cur")) (EFieldAccess (EVar "r") "mrOrd")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "env") "meByName")))))
(DTypeSig false "methodScopeAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "DeclEnvs") (TyCon "MethodScope")))))))))
(DFunDef false "methodScopeAt" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog") (PVar "n") (PVar "cur") (PVar "envs")) (EMatch (EApp (EApp (EApp (EVar "methodCandsAt") (EVar "n")) (EVar "cur")) (EFieldAccess (EVar "envs") "deMethods")) (arm (PList) () (EVar "MsAbsent")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "cs") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodOwnScope") (EVar "gctx")) (EVar "me")) (EVar "standalone")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DTypeSig false "methodOwnScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodOwnScope" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "ownMethodIdent") (EVar "prog")) (EVar "n"))) (ELam ((PVar "i")) (EApp (EApp (EVar "methodRowById") (EVar "i")) (EVar "cs")))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodImportedScope") (EVar "gctx")) (EVar "me")) (EVar "standalone")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DTypeSig false "methodImportedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodImportedScope" ((PVar "gctx") (PVar "me") (PVar "standalone") (PVar "prog0") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "writtenImportsOf") (EVar "prog0"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "methodRungOne") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PList) () (EMatch (EIf (EVar "standalone") (EVar "None") (EApp (EApp (EVar "methodPreludeRow") (EVar "n")) (EVar "cs"))) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "methodCandAdmitted") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EApp (EVar "methodRowCand") (EVar "r"))))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "rung2") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodUndecided") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (EVar "rung2"))))))) (arm (PVar "rung1") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodUndecided") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")) (EVar "rung1")))))))
(DTypeSig false "methodRungOne" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRungOne" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "witnessed") (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (ELam (PWild) (EVar "n"))) (ELam (PWild) (EVar "True"))) (ELam ((PVar "d")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "methodCandImported") (EVar "gctx")) (EVar "me")) (EListLit (EVar "d"))) (EVar "n")) (EApp (EVar "methodRowCand") (EVar "r"))))) (EVar "cs")))) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "w")) (EBinOp "==" (EFieldAccess (EVar "w") "mrIdent") (EFieldAccess (EVar "r") "mrIdent")))) (EVar "witnessed")))) (EVar "cs")))))
(DTypeSig false "aliasMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasMethodNames" ((PVar "decls") (PVar "names")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "decls"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own"))))) (EApp (EVar "dedup") (EVar "names"))))))
(DTypeSig true "renameAliasedMethods" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "renameAliasedMethods" ((PVar "siblings") (PVar "coreDecls") (PVar "modules")) (EBlock (DoLet false false (PVar "coreEntry") (ETuple (ELit (LString "core")) (EApp (EVar "declMethodNames") (EVar "coreDecls")))) (DoLet false false (PVar "coreIfaces") (EApp (EApp (EApp (EVar "addIfaceRows") (ELit (LString "core"))) (EVar "coreDecls")) (EVar "omEmpty"))) (DoLet false false (PVar "sets") (EApp (EApp (EApp (EApp (EVar "methodsPerMidGo") (EVar "siblings")) (EListLit (EVar "coreEntry"))) (EVar "coreIfaces")) (EVar "modules"))) (DoLet false false (PVar "exported") (EBinOp "::" (EVar "coreEntry") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") (PVar "e") PWild)) (ETuple (EVar "m") (EVar "e")))) (EVar "sets")))) (DoLet false false (PVar "fulls") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "m") PWild (PVar "f"))) (ETuple (EVar "m") (EVar "f")))) (EVar "sets"))) (DoLet false true (PVar "seenBy") (ELam ((PVar "importer")) (EMatch (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "importer")) (arm (PCon "None") () (EVar "exported")) (arm (PCon "Some" (PVar "s")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "s")) (EVar "fulls")) (arm (PCon "Some" (PVar "full")) () (EBinOp "::" (ETuple (EVar "s") (EVar "full")) (EVar "exported"))) (arm (PCon "None") () (EVar "exported"))))))) (DoLet false false (PVar "admitted") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EVar "synthesizedAdmissions") (EApp (EVar "seenBy") (EVar "mid"))) (EVar "prog"))))) (EVar "modules"))) (EVar "omEmpty"))) (DoExpr (ETuple (EVar "admitted") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "renameAliasedMethodsIn") (EApp (EVar "seenBy") (EApp (EVar "fst") (EVar "p")))) (EVar "p")))) (EVar "modules"))))))
(DTypeSig false "synthesizedAdmissions" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "synthesizedAdmissions" (PWild (PList)) (EListLit))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "here") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "mm")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "methods")) () (EMatch (EVar "path") (arm (PCon "UseAlias" PWild PWild) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "mid") (EVar "n")))) (EVar "methods"))) (arm PWild () (EListLit)))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EVar "rest"))))))
(DFunDef false "synthesizedAdmissions" ((PVar "mm") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "synthesizedAdmissions") (EVar "mm")) (EVar "rest")))
(DTypeSig false "methodsPerMidGo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "methodsPerMidGo" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "methodsPerMidGo" ((PVar "siblings") (PVar "acc") (PVar "ifaces") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest"))) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EApp (EVar "declMethodNames") (EVar "decls")) (EApp (EApp (EApp (EVar "reexportedMethodNames") (EVar "acc")) (EVar "ifaces")) (EVar "decls")))) (DoLet false false (PVar "exported") (EApp (EApp (EVar "aliasMethodNames") (EVar "decls")) (EVar "names"))) (DoLet false false (PVar "full") (EIf (EApp (EApp (EVar "isSubjectIn") (EVar "siblings")) (EVar "mid")) (EApp (EApp (EVar "aliasMethodNames") (EVar "decls")) (EBinOp "++" (EVar "names") (EApp (EApp (EApp (EVar "siblingCarriedMethodNames") (EVar "acc")) (EVar "ifaces")) (EVar "decls")))) (EVar "exported"))) (DoExpr (EBinOp "::" (ETuple (EVar "mid") (EVar "exported") (EVar "full")) (EApp (EApp (EApp (EApp (EVar "methodsPerMidGo") (EVar "siblings")) (EBinOp "::" (ETuple (EVar "mid") (EVar "exported")) (EVar "acc"))) (EApp (EApp (EApp (EVar "addIfaceRows") (EVar "mid")) (EVar "decls")) (EVar "ifaces"))) (EVar "rest"))))))
(DTypeSig false "renameAliasedMethodsIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "renameAliasedMethodsIn" ((PVar "methodsPerMid") (PTuple (PVar "mid") (PVar "prog"))) (ETuple (EVar "mid") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "deAliasMethodImports") (EVar "methodsPerMid"))) (EVar "prog"))))
(DTypeSig false "deAliasMethodImports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "deAliasMethodImports" ((PVar "mm") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "DAttrib") (EVar "attrs"))) (EApp (EApp (EVar "deAliasMethodImports") (EVar "mm")) (EVar "d"))))
(DFunDef false "deAliasMethodImports" ((PVar "mm") (PAs "d" (PCon "DUse" (PVar "pub") (PVar "path") (PVar "loc")))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EApp (EVar "useModId") (EVar "path"))) (EVar "mm")) (arm (PCon "None") () (EListLit (EVar "d"))) (arm (PCon "Some" (PVar "methods")) () (EMatch (EVar "path") (arm (PCon "UseAlias" (PVar "quals") PWild) () (EMatch (EApp (EApp (EVar "methodMembersOf") (EVar "methods")) (EVar "loc")) (arm (PList) () (EListLit (EVar "d"))) (arm (PVar "mems") () (EListLit (EVar "d") (EApp (EApp (EApp (EVar "DUse") (EVar "pub")) (EApp (EApp (EVar "UseGroup") (EVar "quals")) (EVar "mems"))) (EVar "loc")))))) (arm PWild () (EListLit (EVar "d")))))))
(DFunDef false "deAliasMethodImports" (PWild (PVar "d")) (EListLit (EVar "d")))
(DTypeSig false "methodMembersOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "UseMember")))))
(DFunDef false "methodMembersOf" ((PVar "methods") (PVar "loc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "UseMember") (EVar "n")) (EVar "False")) (EVar "loc")) (EVar "None")))) (EVar "methods")))
(DTypeSig false "declMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodNames" ((PVar "decls")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "declMethodNamesOf")) (EVar "decls"))))
(DTypeSig false "declMethodNamesOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declMethodNamesOf" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declMethodNamesOf") (EVar "d")))
(DFunDef false "declMethodNamesOf" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EVar "ifaceMethodNames") (EVar "methods")))
(DFunDef false "declMethodNamesOf" ((PRec "DImpl" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (EVar "implMethodName")) (EVar "methods")))
(DFunDef false "declMethodNamesOf" (PWild) (EListLit))
(DTypeSig true "seedExplicitOverWild" (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "env") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyVar "a")))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyVar "env") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyApp (TyCon "Option") (TyCon "String")) (TyVar "a"))))))))
(DFunDef false "seedExplicitOverWild" ((PVar "seedOf") (PVar "prog") (PVar "env")) (EApp (EApp (EDictApp "flatMap") (EVar "seededRow")) (EApp (EApp (EApp (EApp (EVar "explicitOverWild") (EVar "fst")) (ELam ((PVar "row")) (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row"))))) (ELam ((PVar "d")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (ETuple (EVar "True") (EVar "None"))))) (EApp (EVar "coreImportLocals") (EVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EVar "row")) (ETuple (EApp (EVar "isSome") (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row")))) (EApp (EVar "Some") (EVar "row")))))) (EApp (EApp (EVar "seedOf") (EListLit (EVar "d"))) (EVar "env")))))) (EVar "prog"))))
(DTypeSig false "seededRow" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "Bool") (TyApp (TyCon "Option") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "seededRow" ((PTuple PWild (PTuple PWild (PCon "Some" (PVar "row"))))) (EListLit (EVar "row")))
(DFunDef false "seededRow" (PWild) (EListLit))
(DTypeSig false "coreImportLocals" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "coreImportLocals" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "coreImportLocals") (EVar "d")))
(DFunDef false "coreImportLocals" ((PCon "DUse" PWild (PVar "path") PWild)) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EListLit)))
(DFunDef false "coreImportLocals" (PWild) (EListLit))
(DTypeSig false "methodUndecided" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope"))))))))
(DFunDef false "methodUndecided" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs") (PList)) (EMatch (EApp (EApp (EVar "methodPreludeRow") (EVar "n")) (EVar "cs")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "MsOne") (EVar "r"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "methodAliasedScope") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "n")) (EVar "cs")))))
(DFunDef false "methodUndecided" ((PVar "_gctx") PWild PWild PWild PWild (PVar "admitted")) (EApp (EVar "MsMany") (EApp (EVar "sortIfaceRefs") (EApp (EApp (EMethodRef "map") (EVar "methodRowIface")) (EVar "admitted")))))
(DTypeSig false "methodAliasedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyCon "MethodScope")))))))
(DFunDef false "methodAliasedScope" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "cs")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "aliasImportSites") (EVar "prog"))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasWitnessesMethod") (EVar "gctx")) (EVar "me")) (EVar "sites")) (EVar "n")) (EFieldAccess (EVar "r") "mrIdent")))) (EVar "cs")) (arm (PList) () (EVar "MsAbsent")) (arm (PList (PVar "only")) () (EApp (EVar "MsOne") (EVar "only"))) (arm (PVar "aliased") () (EApp (EVar "MsMany") (EApp (EVar "sortIfaceRefs") (EApp (EApp (EMethodRef "map") (EVar "methodRowIface")) (EVar "aliased")))))))))
(DTypeSig false "aliasWitnessesMethod" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "aliasWitnessesMethod" ((PVar "gctx") (PVar "me") (PVar "sites") (PVar "n") (PVar "ident")) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "joinDot") (EFieldAccess (EVar "s") "asQuals"))) (DoExpr (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EApp (EApp (EVar "depExportsMethodIdent") (EVar "gctx")) (EVar "me")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))) (EVar "sites")))
(DTypeSig false "methodScopeHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "MethodScope"))))
(DFunDef false "methodScopeHere" ((PVar "mctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (EVar "MsAbsent")) (arm (PCon "Some" (PTuple (PVar "prog") (PVar "cur"))) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef") "value")) (arm (PCon "Some" (PVar "s")) () (EVar "s")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "s") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodScopeAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "standaloneValuesRef") "value"))) (EVar "prog")) (EVar "n")) (EVar "cur")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "s")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeMemoRef") "value")))) (DoExpr (EVar "s"))))))))
(DTypeSig true "methodEntryHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodEntry")))))
(DFunDef false "methodEntryHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodAliasEntriesRef") "value")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Some") (EVar "e"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "methodScopeHere") (EVar "mctx")) (EVar "n")) (arm (PCon "MsOne" (PVar "r")) () (EApp (EVar "Some") (EFieldAccess (EVar "r") "mrEntry"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "methodIfaceHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "IfaceRef")))))
(DFunDef false "methodIfaceHere" ((PVar "mctx") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "iface") PWild PWild PWild)) (EVar "iface"))) (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "n"))))
(DTypeSig true "methodAdmittedHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "IfaceRef")))))
(DFunDef false "methodAdmittedHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "methodScopeHere") (EVar "mctx")) (EVar "n")) (arm (PCon "MsMany" (PVar "ifs")) () (EVar "ifs")) (arm PWild () (EListLit))))
(DTypeSig true "methodAdmissionHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "IfaceRef"))))))
(DFunDef false "methodAdmissionHere" ((PVar "mctx") (PVar "n")) (EMatch (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "n")) (arm (PCon "Some" (PVar "iface")) () (EApp (EVar "Some") (EListLit (EVar "iface")))) (arm (PCon "None") () (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "n"))) (EVar "None") (EApp (EVar "Some") (EListLit))))))
(DTypeSig true "methodVisibleHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "MethodRow")))))
(DFunDef false "methodVisibleHere" ((PVar "mctx") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodScopeCtxRef") "value") (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "cur"))) () (EApp (EApp (EApp (EVar "methodCandsAt") (EVar "n")) (EVar "cur")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value") "deMethods")))))
(DTypeSig true "methodDispatchIdx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "methodDispatchIdx" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "dispatchIdxScoped") (EVar "mctx")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "methodDispatchIdxByIdRef") "value")))
(DTypeSig true "argDispatchOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "argDispatchOf" ((PVar "mctx") (PVar "name")) (EApp (EApp (EApp (EVar "dispatchIdxScoped") (EVar "mctx")) (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "argDispatchIdxByIdRef") "value")))
(DTypeSig false "dispatchIdxScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "dispatchIdxScoped" ((PVar "mctx") (PVar "name") (PVar "byId")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))) (ELam ((PVar "iface")) (EApp (EApp (EApp (EVar "lookupIdxById") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "name"))) (EVar "byId")))))
(DTypeSig true "ieImplExistsForHead" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "String") (TyFun (TyCon "HeadKey") (TyCon "Bool"))))))
(DFunDef false "ieImplExistsForHead" ((PVar "mctx") (PVar "env") (PVar "name") (PVar "hk")) (EApp (EApp (EApp (EApp (EApp (EVar "ieImplExistsForHeadOf") (EVar "mctx")) (EVar "env")) (EVar "name")) (EVar "hk")) (EApp (EApp (EVar "methodAdmissionHere") (EVar "mctx")) (EVar "name"))))
(DTypeSig true "admittedIfaceWord" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "admittedIfaceWord" ((PVar "mctx") (PVar "name")) (EMatch (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name")) (arm (PCon "Some" (PVar "iface")) () (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName"))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "aliasQualifiedMethodEntries" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "aliasQualifiedMethodEntries" ((PVar "mctx") (PVar "mid") (PVar "prog") (PVar "tab")) (EBlock (DoLet false false (PVar "grouped") (EApp (EApp (EVar "aliasMethodKeyGroup") (EApp (EApp (EApp (EVar "aliasMethodKeyCands") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyApply") (EVar "mctx")) (EVar "mid")) (EVar "grouped")) (EApp (EVar "omKeys") (EVar "grouped"))) (EVar "tab")))))
(DTypeSig false "aliasMethodKeyCands" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasMethodKeyCands" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EBinOp "++" (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "moduleAliasKeys") (EVar "gctx")) (EVar "mid"))) (EVar "prog")) (EApp (EApp (EApp (EVar "memberAliasCands") (EVar "gctx")) (EVar "mid")) (EVar "prog")))))
(DTypeSig false "aliasRowsInScope" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasRowsInScope" ((PVar "gctx") (PVar "mid") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "aliasRowKept") (EApp (EApp (EApp (EVar "aliasKeyIn") (EVar "gctx")) (EVar "mid")) (EApp (EVar "aliasRowKey") (EVar "r")))) (EVar "r")))) (EVar "rows")))
(DTypeSig false "aliasRowKept" (TyFun (TyCon "AliasKeyBinding") (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyValue") PWild) (EVar "False"))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyMethod" (PVar "i")) (PTuple PWild PWild PWild (PVar "ident") PWild)) (EBinOp "==" (EVar "ident") (EVar "i")))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyAmbiguous" (PVar "methods") PWild) (PTuple PWild PWild PWild (PVar "ident") PWild)) (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "ident")))) (EVar "methods")))
(DFunDef false "aliasRowKept" ((PCon "AliasKeyUnknown") PWild) (EVar "True"))
(DTypeSig false "aliasKeyIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))))
(DFunDef false "aliasKeyIn" ((PVar "gctx") (PVar "mid") (PVar "k")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EFieldAccess (EVar "ms") "msAliasKey") (EVar "mid")) (EVar "k"))) (arm (PCon "None") () (EVar "AliasKeyUnknown"))))
(DTypeSig true "reportMixedAliasUse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "reportMixedAliasUse" ((PVar "mctx") (PVar "k")) (EMatch (EApp (EApp (EVar "aliasUseBinding") (EVar "mctx")) (EVar "k")) (arm (PCon "AliasKeyAmbiguous" (PVar "methods") (PAs "values" (PCons PWild PWild))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "RAmbiguousOccurrence")) (EVar "None")) (EApp (EApp (EApp (EVar "ambiguousAliasUseMsg") (EVar "k")) (EBinOp "+" (EApp (EVar "listLen") (EVar "methods")) (EApp (EVar "listLen") (EVar "values")))) (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "identModule")) (EVar "methods")) (EVar "values")))))) (arm PWild () (ELit LUnit))))
(DTypeSig false "aliasUseBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "AliasKeyBinding"))))
(DFunDef false "aliasUseBinding" ((PVar "mctx") (PVar "k")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "k")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value")) (EApp (EApp (EApp (EVar "aliasKeyIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "k")) (EIf (EVar "otherwise") (EVar "AliasKeyUnknown") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "memberAliasCands" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "memberAliasCands" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "aliasRowKey") (EVar "r"))) (EVar "own"))))) (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "memberAliasKeys") (EVar "gctx")) (EVar "importer"))) (EVar "prog"))))))
(DTypeSig false "useKeyCands" (TyFun (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))
(DFunDef false "useKeyCands" (PWild (PList)) (EListLit))
(DFunDef false "useKeyCands" ((PVar "f") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EListLit (EVar "d"))) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest"))))
(DFunDef false "useKeyCands" ((PVar "f") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "f") (EVar "path")) (EVar "loc")) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest"))))
(DFunDef false "useKeyCands" ((PVar "f") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "useKeyCands") (EVar "f")) (EVar "rest")))
(DTypeSig false "moduleAliasKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "moduleAliasKeys" ((PVar "gctx") (PVar "importer") (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMethodKeysFor") (EVar "gctx")) (EVar "importer")) (EVar "a")) (EApp (EVar "useModId") (EVar "path"))) (EVar "loc")))
(DFunDef false "moduleAliasKeys" ((PVar "_gctx") PWild PWild PWild) (EListLit))
(DTypeSig false "memberAliasKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "memberAliasKeys" ((PVar "gctx") (PVar "importer") (PAs "path" (PCon "UseGroup" PWild (PVar "ms"))) (PVar "loc")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EApp (EVar "memberAliasMethodKeys") (EVar "gctx")) (EVar "importer")) (EApp (EVar "useModId") (EVar "path"))) (EVar "loc"))) (EVar "ms")))
(DFunDef false "memberAliasKeys" ((PVar "_gctx") PWild PWild PWild) (EListLit))
(DTypeSig false "memberAliasMethodKeys" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))))
(DFunDef false "memberAliasMethodKeys" ((PVar "gctx") (PVar "importer") (PVar "mid") (PVar "loc") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "local")) () (EBlock (DoLet false false (PVar "origin") (EApp (EVar "useMemberOrigin") (EVar "m"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "local") (EVar "origin") (EVar "mid") (EApp (EVar "snd") (EVar "r")) (EVar "loc")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "==" (EApp (EVar "fst") (EVar "r")) (EVar "origin")))) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "importer")) (EVar "mid")))))))))
(DTypeSig false "aliasMethodKeysFor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))))
(DFunDef false "aliasMethodKeysFor" ((PVar "gctx") (PVar "importer") (PVar "a") (PVar "mid") (PVar "loc")) (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyRows") (EVar "a")) (EVar "mid")) (EVar "loc")) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "importer")) (EVar "mid"))))
(DTypeSig false "aliasMethodKeyRows" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))))))))
(DFunDef false "aliasMethodKeyRows" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "aliasMethodKeyRows" ((PVar "a") (PVar "mid") (PVar "loc") (PCons (PTuple (PVar "mname") (PVar "ident")) (PVar "rest"))) (EBinOp "::" (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "mname")) (EVar "mname") (EVar "mid") (EVar "ident") (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyRows") (EVar "a")) (EVar "mid")) (EVar "loc")) (EVar "rest"))))
(DTypeSig false "aliasMethodKeyGroup" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))))))
(DFunDef false "aliasMethodKeyGroup" ((PList) (PVar "g")) (EVar "g"))
(DFunDef false "aliasMethodKeyGroup" ((PCons (PVar "r") (PVar "rest")) (PVar "g")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "aliasRowKey") (EVar "r"))) (DoExpr (EApp (EApp (EVar "aliasMethodKeyGroup") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "g"))) (EListLit (EVar "r")))) (EVar "g"))))))
(DTypeSig false "aliasMethodKeyApply" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))))
(DFunDef false "aliasMethodKeyApply" ((PVar "mctx") (PVar "mid") (PVar "g") (PVar "xs0") (PVar "tab0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "tab")) (EVar "tab")) (clause ((PCons (PVar "k") (PVar "rest")) (PVar "tab")) (EBlock (DoLet false false (PVar "hits") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "g")))) (DoLet false false (PVar "tab2") (EMatch (EApp (EApp (EVar "aliasRowIdents") (EVar "hits")) (EListLit)) (arm (PList) () (EVar "tab")) (arm (PList PWild) () (EMatch (EApp (EApp (EApp (EVar "aliasKeyIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")) (EVar "k")) (arm (PCon "AliasKeyAmbiguous" PWild PWild) () (EVar "tab")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "aliasMethodKeyEntry") (EVar "mctx")) (EVar "k")) (EVar "hits")) (EVar "tab"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAmbiguousAliasMethod")) (EApp (EVar "aliasRowLastLoc") (EVar "hits"))) (EApp (EApp (EVar "aliasAmbiguityMsg") (EVar "k")) (EVar "hits")))) (DoExpr (EVar "tab")))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "tab2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "tab0"))))
(DTypeSig false "aliasMethodKeyEntry" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "aliasMethodKeyEntry" ((PVar "_mctx") PWild (PList) (PVar "tab")) (EVar "tab"))
(DFunDef false "aliasMethodKeyEntry" ((PVar "mctx") (PVar "k") (PCons (PTuple PWild (PVar "mname") PWild (PVar "ident") PWild) PWild) (PVar "tab")) (EMatch (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "mname"))) (arm (PCon "None") () (EVar "tab")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EFieldAccess (EVar "r") "mrEntry")) (EVar "tab")))))
(DTypeSig false "aliasRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "aliasRowKey" ((PTuple (PVar "k") PWild PWild PWild PWild)) (EVar "k"))
(DTypeSig true "aliasMethodSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "aliasMethodSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasMethodKeyCands") (EVar "gctx")) (EVar "mid")) (EVar "prog"))))
(DTypeSig true "qualifiedAliasSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "qualifiedAliasSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EApp (EApp (EVar "useKeyCands") (EApp (EApp (EVar "moduleAliasKeys") (EVar "gctx")) (EVar "mid"))) (EVar "prog")))))
(DTypeSig true "memberAliasSpellings" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "memberAliasSpellings" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EApp (EApp (EMethodRef "map") (EVar "aliasRowSpelling")) (EApp (EApp (EApp (EVar "aliasRowsInScope") (EVar "gctx")) (EVar "mid")) (EApp (EApp (EApp (EVar "memberAliasCands") (EVar "gctx")) (EVar "mid")) (EVar "prog")))))
(DTypeSig false "aliasRowSpelling" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasRowSpelling" ((PTuple (PVar "k") (PVar "mname") PWild PWild PWild)) (ETuple (EVar "k") (EVar "mname")))
(DTypeSig false "aliasRowModule" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "aliasRowModule" ((PTuple PWild PWild (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig false "aliasRowIdents" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Ident")))))
(DFunDef false "aliasRowIdents" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "aliasRowIdents" ((PCons (PTuple PWild PWild PWild (PVar "i") PWild) (PVar "rest")) (PVar "acc")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "i")))) (EVar "acc")) (EApp (EApp (EVar "aliasRowIdents") (EVar "rest")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "aliasRowIdents") (EVar "rest")) (EBinOp "::" (EVar "i") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "aliasRowLastLoc" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "aliasRowLastLoc" ((PList)) (EVar "None"))
(DFunDef false "aliasRowLastLoc" ((PList (PTuple PWild PWild PWild PWild (PVar "l")))) (EApp (EVar "Some") (EVar "l")))
(DFunDef false "aliasRowLastLoc" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasRowLastLoc") (EVar "rest")))
(DTypeSig false "aliasAmbiguityMsg" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyCon "String"))))
(DFunDef false "aliasAmbiguityMsg" ((PVar "k") (PVar "hits")) (EBlock (DoLet false false (PVar "mods") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EApp (EApp (EMethodRef "map") (EVar "backticked")) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "aliasRowModule")) (EVar "hits")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "` is ambiguous: the alias names more than one module declaring a method `"))) (EApp (EVar "$core.display") (EApp (EVar "aliasRowMethodOf") (EVar "hits")))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EVar "mods"))) (ELit (LString "); give those imports different alias names"))))))
(DTypeSig false "aliasRowMethodOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "Ident") (TyCon "Loc"))) (TyCon "String")))
(DFunDef false "aliasRowMethodOf" ((PList)) (ELit (LString "")))
(DFunDef false "aliasRowMethodOf" ((PCons (PTuple PWild (PVar "m") PWild PWild PWild) PWild)) (EVar "m"))
(DTypeSig false "methodCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool")))))))
(DFunDef false "methodCandImported" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBinds") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "MethodNameOnly")) (EVar "n")) (EVar "c")))
(DTypeSig false "methodCandAdmitted" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool")))))))
(DFunDef false "methodCandAdmitted" ((PVar "gctx") (PVar "me") (PVar "prog") (PVar "n") (PVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBinds") (EVar "gctx")) (EVar "me")) (EVar "prog")) (EVar "MethodOrIfaceName")) (EVar "n")) (EVar "c")))
(DTypeSig false "anyUsePathBinds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool"))))))))
(DFunDef false "anyUsePathBinds" ((PVar "gctx") (PVar "me") (PVar "xs0") (PVar "reach") (PVar "n") (PVar "c")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "usePathWitnesses") (EVar "gctx")) (EVar "me")) (EVar "path")) (EVar "reach")) (EVar "n")) (EVar "c")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "usePathWitnesses" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "NameReach") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))) (TyCon "Bool"))))))))
(DFunDef false "usePathWitnesses" ((PVar "gctx") (PVar "me") (PVar "path") (PVar "reach") (PVar "n") (PTuple (PVar "ident") (PTuple (PVar "iface") PWild PWild PWild))) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EApp (EVar "usePathAdmitsDecl") (EVar "path")) (EVar "reach")) (EVar "n")) (EVar "iface"))) (EApp (EApp (EApp (EApp (EApp (EVar "depExportsMethodIdent") (EVar "gctx")) (EVar "me")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))
(DTypeSig false "depExportsMethodIdent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "depExportsMethodIdent" ((PVar "gctx") (PVar "me") (PVar "dep") (PVar "n") (PVar "ident")) (EApp (EApp (EApp (EVar "exportsIdentFor") (EVar "n")) (EVar "ident")) (EApp (EApp (EApp (EVar "importerMethodRows") (EVar "gctx")) (EVar "me")) (EVar "dep"))))
(DTypeSig true "insertCtorPop" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))
(DFunDef false "insertCtorPop" ((PVar "_env") (PList) (PVar "pop")) (EVar "pop"))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EListLit (EVar "d"))) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorVariants") (EVar "env")) (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataCtors")) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons (PRec "DNewtype" ((rf "newtypeName" None) (rf "newtypeCtor" None) (rf "newtypeOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorRow") (EVar "env")) (EVar "newtypeName")) (EVar "newtypeOrigin")) (EVar "newtypeCtor")) (EVar "pop"))))
(DFunDef false "insertCtorPop" ((PVar "env") (PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertCtorPop") (EVar "env")) (EVar "rest")) (EVar "pop")))
(DTypeSig false "insertCtorVariants" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))))
(DFunDef false "insertCtorVariants" ((PVar "env") (PVar "tyName") (PVar "o") (PVar "xs0") (PVar "pop0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "pop")) (EVar "pop")) (clause ((PCons (PCon "Variant" (PVar "cn") PWild) (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertCtorRow") (EVar "env")) (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "pop")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "pop0"))))
(DTypeSig false "insertCtorRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "SpellingPop") (TyCon "Scheme"))))))))
(DFunDef false "insertCtorRow" ((PVar "env") (PVar "tyName") (PVar "o") (PVar "cn") (PVar "pop")) (EMatch (EApp (EApp (EVar "lookupCtor") (EVar "env")) (EVar "cn")) (arm (PCon "None") () (EVar "pop")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (EVar "cn")) (EVar "tyName")) (EVar "s")) (EVar "pop")))))
(DTypeSig true "applyCtorScopeOverrides" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))
(DFunDef false "applyCtorScopeOverrides" ((PVar "prog") (PVar "env")) (EBlock (DoLet false false (PVar "pop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "crossRun") "universeCtorPop") "value")) (DoExpr (EApp (EApp (EApp (EApp (EVar "overrideScopedCtors") (EVar "prog")) (EApp (EVar "spRows") (EVar "pop"))) (EApp (EVar "spCollided") (EVar "pop"))) (EVar "env")))))
(DTypeSig false "overrideScopedCtors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "TcEnv") (TyCon "TcEnv"))))))
(DFunDef false "overrideScopedCtors" ((PVar "prog") (PVar "cands") (PVar "xs0") (PVar "env0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "env")) (EVar "env")) (clause ((PCons (PVar "n") (PVar "rest")) (PVar "env")) (EBlock (DoLet false false (PVar "env2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "cands")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EApp (EApp (EVar "scopedCtorEntry") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PCon "None") () (EVar "env")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EVar "addCtor") (EVar "env")) (EVar "n")) (EVar "s"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "env2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "env0"))))
(DTypeSig false "scopedCtorEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))))
(DFunDef false "scopedCtorEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EIf (EApp (EApp (EVar "declaresCtorNamed") (EVar "prog")) (EVar "n")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "importedCtorEntry") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "cs"))))
(DTypeSig false "importedCtorEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "Option") (TyCon "Scheme")))))))
(DFunDef false "importedCtorEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "ctorCandImported") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "c")))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "Some") (EApp (EVar "ctorCandScheme") (EVar "only")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ctorCandScheme" (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")) (TyCon "Scheme")))
(DFunDef false "ctorCandScheme" ((PTuple PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig false "declaresCtorNamed" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declaresCtorNamed" ((PList) PWild) (EVar "False"))
(DFunDef false "declaresCtorNamed" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "declaresCtorNamed") (EListLit (EVar "d"))) (EVar "n")) (EApp (EApp (EVar "declaresCtorNamed") (EVar "rest")) (EVar "n"))))
(DFunDef false "declaresCtorNamed" ((PCons (PVar "d") (PVar "rest")) (PVar "n")) (EBinOp "||" (EApp (EApp (EVar "declCtorNamed") (EVar "n")) (EVar "d")) (EApp (EApp (EVar "declaresCtorNamed") (EVar "rest")) (EVar "n"))))
(DTypeSig false "ctorCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Scheme")) (TyCon "Bool"))))))
(DFunDef false "ctorCandImported" ((PVar "gctx") (PVar "prog") (PVar "n") (PTuple (PVar "ident") (PVar "owner") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBindsCtor") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "owner")) (EVar "ident")))
(DTypeSig false "anyUsePathBindsCtor" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "anyUsePathBindsCtor" ((PVar "gctx") (PVar "xs0") (PVar "n") (PVar "owner") (PVar "ident")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "||" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EApp (EVar "usePathWitnessesCtor") (EVar "gctx")) (EVar "path")) (EVar "n")) (EVar "owner")) (EVar "ident")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "usePathWitnessesCtor" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool")))))))
(DFunDef false "usePathWitnessesCtor" ((PVar "gctx") (PVar "path") (PVar "n") (PVar "owner") (PVar "ident")) (EBlock (DoLet false false (PVar "dep") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dep") (ELit (LString "core"))) (EApp (EApp (EApp (EVar "usePathBindsCtor") (EVar "path")) (EVar "n")) (EVar "owner"))) (EApp (EApp (EApp (EApp (EVar "depExportsCtorIdent") (EVar "gctx")) (EVar "dep")) (EVar "n")) (EVar "ident"))))))
(DTypeSig false "usePathBindsCtor" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "usePathBindsCtor" ((PCon "UseGroup" PWild (PVar "ms")) (PVar "n") (PVar "owner")) (EApp (EApp (EApp (EVar "anyMemberBindsCtor") (EVar "n")) (EVar "owner")) (EVar "ms")))
(DFunDef false "usePathBindsCtor" ((PCon "UseWild" PWild) PWild PWild) (EVar "True"))
(DFunDef false "usePathBindsCtor" ((PCon "UseAlias" PWild PWild) PWild PWild) (EVar "True"))
(DFunDef false "usePathBindsCtor" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "anyMemberBindsCtor" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "UseMember")) (TyCon "Bool")))))
(DFunDef false "anyMemberBindsCtor" ((PVar "n") (PVar "owner") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "m") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "memberBindsCtorName") (EVar "n")) (EVar "owner")) (EVar "m")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "memberBindsCtorName" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "UseMember") (TyCon "Bool")))))
(DFunDef false "memberBindsCtorName" ((PVar "n") (PVar "owner") (PCon "UseMember" (PVar "mn") (PVar "ctors") PWild PWild)) (EBinOp "||" (EBinOp "==" (EVar "mn") (EVar "n")) (EBinOp "&&" (EVar "ctors") (EBinOp "==" (EVar "mn") (EVar "owner")))))
(DTypeSig false "depExportsCtorIdent" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyCon "Bool"))))))
(DFunDef false "depExportsCtorIdent" ((PVar "gctx") (PVar "dep") (PVar "n") (PVar "ident")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EApp (EApp (EVar "ctorExportsIndex") (EVar "gctx")) (ELit LUnit))) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "es")) () (EApp (EApp (EApp (EVar "exportsCtorIdentFor") (EVar "n")) (EVar "ident")) (EVar "es")))))
(DTypeSig false "exportsCtorIdentFor" (TyFun (TyCon "String") (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Ident"))) (TyCon "Bool")))))
(DFunDef false "exportsCtorIdentFor" ((PVar "n") (PVar "ident") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PTuple (PVar "cn") PWild (PVar "ci")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "cn") (EVar "n")) (EBinOp "==" (EVar "ci") (EVar "ident"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "insertRecordPop" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))
(DFunDef false "insertRecordPop" ((PVar "_mctx") (PList) (PVar "pop")) (EVar "pop"))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EListLit (EVar "d"))) (EVar "pop"))))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataOrigin" None)) true) (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertRecordVariants") (EVar "mctx")) (EVar "dataName")) (EVar "dataOrigin")) (EVar "dataCtors")) (EVar "pop"))))
(DFunDef false "insertRecordPop" ((PVar "mctx") (PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EApp (EVar "insertRecordPop") (EVar "mctx")) (EVar "rest")) (EVar "pop")))
(DTypeSig false "insertRecordVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))))
(DFunDef false "insertRecordVariants" ((PVar "mctx") (PVar "tyName") (PVar "o") (PVar "xs0") (PVar "pop0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "pop")) (EVar "pop")) (clause ((PCons (PCon "Variant" (PVar "cn") (PCon "ConNamed" PWild PWild)) (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "insertRecordRow") (EVar "mctx")) (EVar "tyName")) (EVar "o")) (EVar "cn")) (EVar "pop")))) (clause ((PCons PWild (PVar "rest")) (PVar "pop")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "pop"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "pop0"))))
(DTypeSig false "insertRecordRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo")) (TyApp (TyCon "SpellingPop") (TyCon "RecordInfo"))))))))
(DFunDef false "insertRecordRow" ((PVar "mctx") (PVar "tyName") (PVar "o") (PVar "cn") (PVar "pop")) (EMatch (EApp (EApp (EVar "lookupRecordByName") (EVar "mctx")) (EVar "cn")) (arm (PCon "None") () (EVar "pop")) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EApp (EApp (EApp (EVar "spInsert") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsCtor")) (EVar "o")) (EVar "cn"))) (EVar "cn")) (EVar "tyName")) (EVar "ri")) (EVar "pop")))))
(DTypeSig true "applyRecordScopeOverrides" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "applyRecordScopeOverrides" ((PVar "mctx") (PVar "prog")) (EBlock (DoLet false false (PVar "pop") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeRecordPop") "value")) (DoExpr (EApp (EApp (EApp (EApp (EVar "overrideScopedRecords") (EVar "mctx")) (EVar "prog")) (EApp (EVar "spRows") (EVar "pop"))) (EApp (EVar "spCollided") (EVar "pop"))))))
(DTypeSig false "overrideScopedRecords" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "overrideScopedRecords" ((PVar "mctx") (PVar "prog") (PVar "cands") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "n") (PVar "rest"))) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "cands")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "cs")) () (EMatch (EApp (EApp (EApp (EApp (EVar "scopedRecordEntry") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "prog")) (EVar "n")) (EVar "cs")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "ri")) () (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordByNameRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "ri")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "recordByNameRef") "value")))))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "scopedRecordEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))))
(DFunDef false "scopedRecordEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EIf (EApp (EApp (EVar "declaresCtorNamed") (EVar "prog")) (EVar "n")) (EVar "None") (EApp (EApp (EApp (EApp (EVar "importedRecordEntry") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "cs"))))
(DTypeSig false "importedRecordEntry" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo"))) (TyApp (TyCon "Option") (TyCon "RecordInfo")))))))
(DFunDef false "importedRecordEntry" ((PVar "gctx") (PVar "prog") (PVar "n") (PVar "cs")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "recordCandImported") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "c")))) (EVar "cs")) (arm (PList (PVar "only")) () (EApp (EVar "Some") (EApp (EVar "recordCandInfo") (EVar "only")))) (arm PWild () (EVar "None"))))
(DTypeSig false "recordCandImported" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "RecordInfo")) (TyCon "Bool"))))))
(DFunDef false "recordCandImported" ((PVar "gctx") (PVar "prog") (PVar "n") (PTuple (PVar "ident") (PVar "owner") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "anyUsePathBindsCtor") (EVar "gctx")) (EVar "prog")) (EVar "n")) (EVar "owner")) (EVar "ident")))
(DTypeSig true "importedMemberBindingNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedMemberBindingNames" ((PList)) (EListLit))
(DFunDef false "importedMemberBindingNames" ((PCons (PCon "DAttrib" PWild (PVar "decl")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "importedMemberBindingNames") (EListLit (EVar "decl"))) (EApp (EVar "importedMemberBindingNames") (EVar "rest"))))
(DFunDef false "importedMemberBindingNames" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "importedBindings") (EVar "path")))) (EApp (EVar "importedMemberBindingNames") (EVar "rest"))))
(DFunDef false "importedMemberBindingNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedMemberBindingNames") (EVar "rest")))
(DTypeSig true "annotateImportedMethodRows" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyCon "TcEnv"))))))
(DFunDef false "annotateImportedMethodRows" ((PVar "env0") (PVar "xs0") (PVar "nameable") (PVar "rows")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (EVar "env")) (clause ((PVar "env") (PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "originName") (EApp (EApp (EVar "originMethodName") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (DoLet false false (PVar "env2") (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "originName")) (EVar "nameable")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "name")))) (EMatch (EApp (EApp (EApp (EVar "admittedRowFor") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "rows")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "extendMethodRow") (EVar "env")) (EVar "name")) (EVar "row"))) (arm (PCon "None") () (EVar "env"))) (EVar "env"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "admittedRowFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "admittedRowFor" ((PVar "mctx") (PVar "n") (PVar "byId")) (EIf (EBinOp ">=" (EApp (EVar "listLen") (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "n"))) (ELit (LInt 2))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "methodEntryHere") (EVar "mctx")) (EVar "n"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "iface") PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "lookupMethodRowById") (EVar "iface")) (EApp (EApp (EVar "originMethodName") (EVar "mctx")) (EVar "n"))) (EVar "byId"))) (ELam ((PVar "row")) (EIf (EApp (EVar "methodRowCanCarry") (EVar "row")) (EApp (EVar "Some") (EVar "row")) (EVar "None"))))))))))
(DTypeSig true "schemeOblEntriesFor" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseAlias" PWild (PVar "a")) (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "moduleAliasEntry") (EVar "mid")) (EVar "a"))) (EVar "qual")))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseWild" PWild) (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "wildSchemeOblEntry") (EVar "mid"))) (EVar "qual")))
(DFunDef false "schemeOblEntriesFor" ((PVar "mid") (PCon "UseGroup" PWild (PVar "ms")) (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "memberSchemeOblEntry") (EVar "mid")) (EVar "qual"))) (EVar "ms")))
(DFunDef false "schemeOblEntriesFor" (PWild PWild PWild) (EListLit))
(DTypeSig false "wildSchemeOblEntry" (TyFun (TyCon "String") (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "wildSchemeOblEntry" ((PVar "mid") (PTuple (PTuple (PVar "defMid") (PVar "n")) (PVar "obs"))) (EIf (EBinOp "==" (EApp (EApp (EVar "qualKey") (EVar "mid")) (EVar "n")) (ETuple (EVar "defMid") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "obs"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberSchemeOblEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "VecObl")))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "VecObl"))))))))
(DFunDef false "memberSchemeOblEntry" ((PVar "mid") (PVar "qual") (PVar "m")) (EBlock (DoLet false false (PVar "local") (EApp (EVar "useMemberLocal") (EVar "m"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "mid")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))
(DTypeSig true "aliasConstraintEntries" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "aliasConstraintEntries" ((PVar "defs") (PVar "xs0") (PVar "qual")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "go") (EListLit (EVar "d"))) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "aliasEntriesFor") (EVar "defs")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "qual")) (EApp (EVar "go") (EVar "rest")))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "aliasEntriesFor" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "aliasEntriesFor" ((PVar "defs") (PVar "mid") (PCon "UseAlias" PWild (PVar "a")) (PVar "qual")) (EIf (EApp (EVar "isPreludeMid") (EVar "mid")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "moduleAliasEntry") (EVar "mid")) (EVar "a"))) (EVar "qual")) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "graphAliasEntry") (EVar "a")) (EVar "qual"))) (EApp (EVar "defs") (EVar "mid"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "aliasEntriesFor" ((PVar "_defs") (PVar "mid") (PCon "UseGroup" PWild (PVar "ms")) (PVar "qual")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "memberAliasEntry") (EVar "mid")) (EVar "qual"))) (EVar "ms")))
(DFunDef false "aliasEntriesFor" ((PVar "_defs") PWild PWild PWild) (EListLit))
(DTypeSig true "aliasDictNames" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNames" ((PVar "defsFor") (PVar "bare") (PVar "unitDecls") (PVar "modules")) (EBlock (DoLet false false (PVar "bareSet") (EApp (EApp (EVar "namesToSet") (EVar "bare")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EApp (EApp (EApp (EApp (EVar "aliasDictNamesOfUnit") (EApp (EVar "defsFor") (EApp (EVar "fst") (EVar "u")))) (EVar "bareSet")) (EVar "unitDecls")) (EApp (EVar "snd") (EVar "u"))))) (EVar "modules")))))
(DTypeSig false "aliasDictNamesOfUnit" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNamesOfUnit" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "decls")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "aliasDictNamesOfDecl") (EVar "defs")) (EVar "bare")) (EVar "unitDecls"))) (EVar "decls")))
(DTypeSig false "aliasDictNamesOfDecl" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasDictNamesOfDecl" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DUse" PWild (PVar "path") PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "aliasDictNamesOfPath") (EVar "defs")) (EVar "bare")) (EVar "unitDecls")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path"))) (clause (PWild) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "aliasDictNamesOfPath" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "aliasDictNamesOfPath" ((PVar "defs") (PVar "bare") (PVar "unitDecls") (PVar "mid") (PCon "UseAlias" PWild (PVar "a"))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "unitDecls")) (arm (PCon "Some" (PVar "ds")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bare")))) (EApp (EVar "declTopFnNames") (EVar "ds")))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "reexported") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "r")))) (EVar "bare")))) (EApp (EVar "defs") (EVar "mid"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EApp (EVar "dedup") (EBinOp "++" (EVar "own") (EVar "reexported")))))))
(DFunDef false "aliasDictNamesOfPath" ((PVar "_defs") (PVar "bare") PWild PWild (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "memberDictName") (EVar "bare"))) (EVar "ms")))
(DFunDef false "aliasDictNamesOfPath" ((PVar "_defs") PWild PWild PWild PWild) (EListLit))
(DTypeSig false "memberDictName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberDictName" ((PVar "bare") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "Some" (PVar "local")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "useMemberOrigin") (EVar "m"))) (EVar "bare")) (EListLit (EVar "local")) (EListLit))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "moduleAliasEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "moduleAliasEntry" ((PVar "mid") (PVar "a") (PTuple (PTuple (PVar "defMid") (PVar "n")) (PVar "ids"))) (EIf (EBinOp "==" (EApp (EApp (EVar "qualKey") (EVar "mid")) (EVar "n")) (ETuple (EVar "defMid") (EVar "n"))) (EListLit (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")) (EVar "ids"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberAliasEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "memberAliasEntry" ((PVar "mid") (PVar "qual") (PVar "m")) (EMatch (EApp (EVar "useMemberAlias") (EVar "m")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "local")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "mid")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EVar "local") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))))
(DTypeSig false "graphAliasEntry" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyVar "a"))) (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "graphAliasEntry" ((PVar "a") (PVar "qual") (PTuple (PVar "localName") (PTuple (PVar "defMid") (PVar "origin")))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "qualKey") (EVar "defMid")) (EVar "origin"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "localName")) (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EVar "key")))) (EVar "qual"))))))
(DTypeSig true "reportAmbiguousImportsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "reportAmbiguousImportsIn" ((PVar "mctx") (PVar "occ") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBlock (DoExpr (EApp (EVar "go") (EListLit (EVar "d")))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportAmbiguousImport") (EVar "mctx")) (EVar "occ")) (EApp (EVar "useModId") (EVar "path"))) (EVar "path")) (EVar "loc"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))) (clause ((PCons PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "reportAmbiguousImport" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "Unit")))))))
(DFunDef false "reportAmbiguousImport" ((PVar "mctx") (PVar "occ") (PVar "depId") (PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "graphAmbigValues") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "depId")) (arm (PList) () (ELit LUnit)) (arm (PVar "amb") () (EApp (EApp (EApp (EApp (EVar "pushAmbiguousImports") (EVar "mctx")) (EVar "depId")) (EVar "loc")) (EApp (EApp (EApp (EVar "ambiguousAdmitted") (EVar "occ")) (EVar "path")) (EVar "amb"))))))
(DTypeSig false "ambiguousAdmitted" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ambiguousAdmitted" ((PVar "occ") (PCon "UseAlias" PWild (PVar "a")) (PVar "amb")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EApp (EVar "fst") (EVar "r")))) (EVar "occ")))) (EVar "amb")))
(DFunDef false "ambiguousAdmitted" ((PVar "occ") (PVar "path") (PVar "amb")) (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "occ")))) (EVar "amb"))) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "anyList") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "fst") (EVar "b")) (EApp (EVar "fst") (EVar "r"))))) (EVar "bindings")))) (EVar "amb")))))
(DTypeSig false "pushAmbiguousImports" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Unit"))))))
(DFunDef false "pushAmbiguousImports" ((PVar "mctx") (PVar "depId") (PVar "loc") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "n") (PVar "mids")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TAmbiguousReexport")) (EApp (EVar "Some") (EVar "loc"))) (EApp (EApp (EApp (EVar "ambigReexportMsg") (EVar "n")) (EVar "depId")) (EVar "mids"))) (EApp (EApp (EApp (EVar "ambigReexportHelp") (EVar "n")) (EVar "depId")) (EVar "mids"))) (EVar "None"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "declCtorNamed" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declCtorNamed" ((PVar "n") (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false)) (EApp (EApp (EVar "variantNamed") (EVar "n")) (EVar "vs")))
(DFunDef false "declCtorNamed" ((PVar "n") (PRec "DNewtype" ((rf "newtypeCtor" (PVar "cn"))) false)) (EBinOp "==" (EVar "cn") (EVar "n")))
(DFunDef false "declCtorNamed" (PWild PWild) (EVar "False"))
(DTypeSig true "withAliasMethodNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "withAliasMethodNames" ((PVar "rows") (PVar "set")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EVar "r"))) (EVar "set")))) (EVar "rows")))) (EVar "set")))
(DTypeSig true "importedIfaceRows" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedIfaceRows" (PWild (PList)) (EListLit))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EListLit (EVar "d"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest"))))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "idx")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EVar "selectIfaceRows") (EVar "path")) (EVar "src")))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest"))))
(DFunDef false "importedIfaceRows" ((PVar "idx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "rest")))
(DTypeSig true "isPreludeMid" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isPreludeMid" ((PVar "mid")) (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EBinOp "==" (EVar "mid") (ELit (LString "")))))
(DTypeSig true "nameableIfaceMethodSet" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "nameableIfaceMethodSet" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EApp (EApp (EVar "namesToSet") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EBinOp "++" (EApp (EVar "ifaceMethodRows") (EVar "prog")) (EApp (EApp (EVar "importedIfaceRows") (EApp (EApp (EVar "importerIfaceIndex") (EVar "gctx")) (EVar "importer"))) (EVar "prog"))))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meCoreIfaceSet")))
(DTypeSig true "nameableIfaceRows" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "nameableIfaceRows" ((PVar "gctx") (PVar "importer") (PVar "prog")) (EApp (EApp (EVar "nameableIfaceRowsIn") (EApp (EApp (EVar "importerIfaceIndex") (EVar "gctx")) (EVar "importer"))) (EVar "prog")))
(DTypeSig false "nameableIfaceRowsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nameableIfaceRowsIn" ((PVar "idx") (PVar "prog")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "idx"))) (EApp (EVar "ifaceMethodRows") (EVar "prog"))) (EApp (EApp (EVar "importedIfaceRows") (EVar "idx")) (EVar "prog"))))
