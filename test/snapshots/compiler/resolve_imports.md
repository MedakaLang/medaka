# META
source_lines=612
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_imports.mdk - what a module's import lines bind and
-- which of them are wrong, judged against the export surfaces of the modules
-- they name.

import frontend.ast.{
  Ns(..), Loc(..), TyConOrigin(..), UseMember(..), UsePath(..), useMemberLocal,
  qualifiedLocal, Variant(..), Decl(..), SiblingPair
}
import support.name_index.{nsHas}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames, omFromPairs,
  omKeys, omSize
}
import support.util.{
  contains, lookupAssoc, filterList, anyList, dedup, isNonEmptyL
}
import frontend.visibility.{
  ModuleExports(..), ctorNames, useModId, findExports, isPubExp, typeCtorsOf,
  TypeDeclKind(..), typeDeclOf, typeOfCtor, ctorHomesOn, hiddenCtors,
  newtypeTypeOfCtor, isLabelOnly, isNewtypeExport, bindsNonCtorExport,
  expandMemberNames, coreExports, nsValues, directUnder, ExportView(..),
  nsIfaceMethods, buildExportsWith, withSubjectView, subjectOf, pathBoundNames,
  singleImportName, useBaseName, filterNsInSetFor, boundIn, Spelling(..),
  spBindsCtor
}
import frontend.resolve_error.{ResError(..), withResErrorLoc}
import frontend.resolve_refs.{matchesExport}
import frontend.resolve_suggest.{suggestExportName}

export
useStubNames : UsePath -> List String
useStubNames (UseName ns) = [lastOf ns]
useStubNames (UseGroup _ ms) = map useMemberLocal ms
useStubNames (UseWild _) = []
-- A module alias binds `A.name` per EXPORT, which this single-file stub path cannot
-- enumerate (it has no ModuleExports).  Binding bare `A` here would be a lie — `A`
-- alone is never a value.  A non-core import in a single file is already reported by
-- `singleFileImportErrors`, so contributing nothing is right.
useStubNames (UseAlias _ _) = []

lastOf : List String -> String
lastOf [] = ""
lastOf [x] = x
lastOf (_ :: rest) = lastOf rest

-- ══════════════════════════════════════════════════════════════════════════
-- Multi-module path.
--
-- Resolves one module against the EXPORTS of previously-resolved modules
-- (dependency-first), so imports are validated against what a module actually
-- makes public — the privacy / abstract-ctor / unknown-module checks the
-- single-file path stubs out (PrivateNameAccess / NoExportedConstructors /
-- UnknownModule).  `buildExports` then computes this module's own public
-- interface, threaded into the next module's `known` set by the driver.
-- ══════════════════════════════════════════════════════════════════════════

-- The spelling THIS FILE knows an exported name by, `useBaseName`'s inverse.
useLocalName : UsePath -> String -> String
useLocalName (UseAlias _ a) n = qualifiedLocal a n
useLocalName _ n = n

-- ── usePaths / pubUsePaths ─────────────────────────────────────────────────
export
usePathsOf : List Decl -> List UsePath
usePathsOf [] = []
usePathsOf ((DUse _ path _) :: rest) = path :: usePathsOf rest
usePathsOf (_ :: rest) = usePathsOf rest

-- Like usePathsOf but keeps each import's own source Loc alongside its path —
-- used only by the collectImports chain, which attaches the loc to any
-- privacy/abstract-ctor error it raises (F3 Chunk B: real range instead of the
-- dummy {0,0}/`<unknown location>`).
usePathLocsOf : List Decl -> List (UsePath, Loc)
usePathLocsOf [] = []
usePathLocsOf ((DUse _ path loc) :: rest) = (path, loc) :: usePathLocsOf rest
usePathLocsOf (_ :: rest) = usePathLocsOf rest

-- ── imported_names + expand_member ─────────────────────────────────────────
-- Names a use-path brings into scope (`pathBoundNames`), plus the privacy and
-- abstract-constructor errors.  The namespaces of an alias-qualified name are
-- told apart downstream by its spelling, which the grammar separates: a
-- qualified value is a field access, whose field is lowercase; a qualified
-- type, constructor or interface is `Upper.Upper`.  Every consumer that narrows
-- the names to one export namespace (`realImport`'s `ia*` fields,
-- `importNamesIn`) does it through `filterNsInSetFor`, so an alias-qualified
-- name takes part in the use-time ambiguity checks under the spelling the
-- author wrote.
export
importedNamesMM : (String -> Option ModuleExports) ->
  UsePath ->
  ModuleExports ->
  (List Spelling, List ResError)
importedNamesMM declarer path exp =
  (pathBoundNames path exp, importNameErrors declarer path exp)

-- A wildcard or an alias names no member, so only a dotted name and a member
-- list can name a private or withheld export.  Privacy is checked against each
-- member's ORIGIN name, at the member's own Loc.
importNameErrors : (String -> Option ModuleExports) ->
  UsePath ->
  ModuleExports ->
  List ResError
importNameErrors _ (UseName ns) exp = match singleImportName ns
  Some n => pubErr exp n
  None => []
importNameErrors declarer (UseGroup _ members) exp =
  flatMap (expandMemberErrs declarer exp) members
    ++ flatMap
      (em => pubErrLoc exp (em.emOrigin, em.emLoc))
      (flatMap (expandMemberNames exp) members)
importNameErrors _ _ _ = []

pubErr : ModuleExports -> String -> List ResError
pubErr exp n = if isPubExp exp n then [] else [notExported exp n None]

-- The refusal of [n], a name `exp` does not export: that the module declares
-- it, when it does, and otherwise the nearest name it exports.
notExported : ModuleExports -> String -> Option Loc -> ResError
notExported exp n loc =
  if contains n (exp.unexportedNames ()) then
    UnexportedName n exp.modId loc
  else
    PrivateNameAccess n exp.modId loc (suggestExportName exp n)

-- Like pubErr but carries the offending member's own source Loc (from a
-- UseGroup member) so the diagnostic squiggles just that name, not the whole
-- import statement (RESOLVER-DIAG-LOCATION-DESIGN.md F3 follow-up).
pubErrLoc : ModuleExports -> (String, Loc) -> List ResError
pubErrLoc exp (n, loc) =
  if isPubExp exp n then [] else [notExported exp n (Some loc)]

expandMemberErrs : (String -> Option ModuleExports) ->
  ModuleExports ->
  UseMember ->
  List ResError
expandMemberErrs declarer exp (UseMember name False loc _)
  -- a type / interface / effect-label import; see expandMemberNames
  | bindsNonCtorExport exp name = []
  | nsHas name exp.ctorSet = [bareCtorImport declarer exp name (Some loc)]
  | otherwise = match newtypeTypeOfCtor name exp
    Some tyName => [NewtypeCtorNotExported tyName exp.modId (Some loc)]
    None => match lookupAssoc name exp.expAbstractCtors
      Some tyName => [AbstractCtorImport name tyName exp.modId (Some loc)]
      None => []
expandMemberErrs declarer exp (UseMember name True loc _)
  | isNewtypeExport name exp =
    [NewtypeCtorNotExported name exp.modId (Some loc)]
  | isLabelOnly name exp = [EffectLabelNoMembers name exp.modId (Some loc)]
  | otherwise = match typeCtorsOf name exp
    None if contains name exp.expTypes => match typeDeclOf declarer exp name
      Some (d, DeclNewtype) => [NewtypeCtorNotExported name d (Some loc)]
      Some (d, DeclData) if isNonEmptyL (hiddenCtors declarer exp name) =>
        [SettledConstructors name exp.modId d (Some loc)]
      via => [NoExportedConstructors name exp.modId (Some loc) via]
    _ => []

-- The refusal of a member that names constructor [name] of [exp]: `T(..)` on the
-- same module brings it, or, where the module gives the type's name to a
-- declaration of its own, `T(..)` on the module that declares the type.
bareCtorImport : (String -> Option ModuleExports) ->
  ModuleExports ->
  String ->
  Option Loc ->
  ResError
bareCtorImport declarer exp name loc = match typeOfCtor name exp
  Some t => BareCtorImport name t None loc
  None => match ctorHomesOn declarer exp name
    (d, t) :: _ => BareCtorImport name t (Some (exp.modId, d)) loc
    [] => PrivateNameAccess name exp.modId loc None

-- ── import contributions to the env ────────────────────────────────────────
public export data ImportAdds = ImportAdds {
  iaImported : List String,
  iaValues : List String,
  iaTypes : List String,
  iaCtors : List String,
  iaIfaces : List String,
  iaFieldOwners : List (String, (String, String)),
  iaErrors : List ResError,
}

emptyAdds : ImportAdds
emptyAdds = ImportAdds {
  iaImported = [],
  iaValues = [],
  iaTypes = [],
  iaCtors = [],
  iaIfaces = [],
  iaFieldOwners = [],
  iaErrors = [],
}

mergeAdds : ImportAdds -> ImportAdds -> ImportAdds
mergeAdds a b = ImportAdds {
  iaImported = a.iaImported ++ b.iaImported,
  iaValues = a.iaValues ++ b.iaValues,
  iaTypes = a.iaTypes ++ b.iaTypes,
  iaCtors = a.iaCtors ++ b.iaCtors,
  iaIfaces = a.iaIfaces ++ b.iaIfaces,
  iaFieldOwners = a.iaFieldOwners ++ b.iaFieldOwners,
  iaErrors = a.iaErrors ++ b.iaErrors,
}

export
collectImports : OrdMap ModuleExports -> List Decl -> ImportAdds
collectImports known prog = foldImports known (usePathLocsOf prog)

-- ── the constructor declarations a module can name (#1185) ─────────────────
-- For a module of a dependency-first graph, the `data` and `newtype` decls
-- declaring a constructor that module's imports bind, keyed by declaration
-- through `expCtorOrigins` exactly as the module's scope keys them, so a
-- re-exported constructor is found in the module that declares it.  `pool`
-- holds the decls each module id contributes.  The clause-coverage oracle reads
-- a pattern before resolve, by the spelling written, so it is built from these
-- beside the module's own decls: over every module in the graph, an unrelated
-- module's same-spelled constructor answers whenever its module comes first.
--
-- An alias import's decls spell their constructors as this module writes them,
-- `A.C`, so a constructor two aliased modules declare has one row for each.  Every
-- decl carries its declaring module, so two spellings of one constructor (`C` and
-- `A.C`, from two imports of one module) are known for one.
--
-- `importedCtorDeclsLast` answers for the LAST of [mods]; the modules before it
-- only contribute their exports.
export
importedCtorDeclsLast : List Decl ->
  List SiblingPair ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  List Decl
importedCtorDeclsLast preludeDecls sibling mods pool = go omEmpty mods
  where
    coreExp = coreExports preludeDecls
    poolM = omFromPairs pool omEmpty
    subjectOf = importerSubject sibling mods
    go _ [] = []
    go known [(mid, prog)] =
      importedCtorDecls coreExp poolM (subjectOf mid) known prog
    go known ((mid, prog) :: rest) =
      go (omInsert mid (importedCtorExports coreExp known mid prog) known) rest

-- One module of the walk: the decls declaring a constructor its imports
-- bind, and its exports, which the modules after it read through [known].  A test
-- sibling's imports bind through its [subject]'s full view (`resolveModuleG`).
export
importedCtorDeclsStep : Option ModuleExports ->
  ModuleExports ->
  OrdMap (List Decl) ->
  Option (String, List Decl) ->
  OrdMap ModuleExports ->
  (String, List Decl) ->
  (List Decl, ModuleExports)
importedCtorDeclsStep surface coreExp pool subject known (mid, prog) =
  let exp = match surface
    Some resolved => resolved
    None => importedCtorExports coreExp known mid prog
  (importedCtorDecls coreExp pool subject known prog, exp)

-- A guard oracle reads the constructors bound here against the exports of
-- earlier modules. A sibling sees its subject's private constructors too.
importedCtorDecls : ModuleExports ->
  OrdMap (List Decl) ->
  Option (String, List Decl) ->
  OrdMap ModuleExports ->
  List Decl ->
  List Decl
importedCtorDecls coreExp pool subject known prog =
  let seen = withSubjectView coreExp known subject
  flatMap (ctorDeclsBoundBy pool seen) (usePathsOf prog)

-- A module's exports as `importedCtorDeclsStep` hands them on: values are left
-- without interface methods because constructor lookup only reads the constructor surface.
importedCtorExports : ModuleExports ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ModuleExports
importedCtorExports coreExp known mid prog =
  buildExportsWith coreExp known mid prog []

ctorDeclsBoundBy : OrdMap (List Decl) ->
  OrdMap ModuleExports ->
  UsePath ->
  List Decl
ctorDeclsBoundBy pool known path =
  let byDeclarer = ctorNamesByDeclarer (importNameOrigins known path) omEmpty
  let decls = flatMap (declsDeclaringCtorIn byDeclarer pool) (omKeys byDeclarer)
  match path
    UseAlias _ a => map (respelledCtors (qualifiedLocal a)) decls
    _ => decls

-- [d] with its constructors spelled by [spell].
respelledCtors : (String -> String) -> Decl -> Decl
respelledCtors spell (d@(DData { dataCtors = vs })) =
  DData { d | dataCtors = map ((Variant n p) => Variant (spell n) p) vs }
respelledCtors spell (d@(DNewtype { newtypeCtor = c })) =
  DNewtype { d | newtypeCtor = spell c }
respelledCtors spell (DAttrib attrs d) = DAttrib attrs (respelledCtors spell d)
-- No other declaration declares a constructor.
-- lint-disable-next-line rule-walker-wildcard
respelledCtors _ d = d

-- declaring module → the names it declares them under, for the constructors
-- bound here
ctorNamesByDeclarer : List (String, String, List String) ->
  OrdMap (OrdMap Unit) ->
  OrdMap (OrdMap Unit)
ctorNamesByDeclarer [] acc = acc
ctorNamesByDeclarer ((_, base, mids) :: rest) acc =
  ctorNamesByDeclarer rest (addCtorDeclarers base mids acc)

addCtorDeclarers : String ->
  List String ->
  OrdMap (OrdMap Unit) ->
  OrdMap (OrdMap Unit)
addCtorDeclarers _ [] acc = acc
addCtorDeclarers n (m :: ms) acc =
  let names = optionOr omEmpty (omLookup m acc)
  addCtorDeclarers n ms (omInsert m (omInsert n () names) acc)

declsDeclaringCtorIn : OrdMap (OrdMap Unit) ->
  OrdMap (List Decl) ->
  String ->
  List Decl
declsDeclaringCtorIn byDeclarer pool m = match (
  omLookup m byDeclarer,
  omLookup m pool,
)
  (Some names, Some decls) =>
    map (declaredIn m) (filterList (declDeclaresCtorIn names) decls)
  _ => []

-- [d], which declares a constructor, under the identity of its module [m].
declaredIn : String -> Decl -> Decl
declaredIn m (d@(DData { ... })) = DData { d | dataOrigin = OriginModule m }
declaredIn m (d@(DNewtype { ... })) =
  DNewtype { d | newtypeOrigin = OriginModule m }
declaredIn m (DAttrib attrs d) = DAttrib attrs (declaredIn m d)
-- No other declaration declares a constructor.
-- lint-disable-next-line rule-walker-wildcard
declaredIn _ d = d

declDeclaresCtorIn : OrdMap Unit -> Decl -> Bool
declDeclaresCtorIn names d = anyList (n => omHasKey n names) (ctorNames [d])

-- The alias-qualified spelling's ABSTRACT-EXPORT peer (#3313): for every
-- alias import in the program, the dotted spellings `Alias.T` that name a
-- type the aliased module exports WITHOUT its constructors (`export data`,
-- no `public`).  `unboundVarErrors` consults this before falling back to a
-- bare "Unbound variable" — the alias and the type both resolve; only the
-- constructor is hidden, and the generic fallback said neither.
export
aliasAbstractCtors : OrdMap ModuleExports -> List Decl -> List (String, String)
aliasAbstractCtors known prog =
  flatMap (aliasAbstractCtorsFrom known) (usePathsOf prog)

aliasAbstractCtorsFrom : OrdMap ModuleExports ->
  UsePath ->
  List (String, String)
aliasAbstractCtorsFrom known (path@(UseAlias _ a)) =
  match findExports (useModId path) known
    None => []
    Some exp =>
      map (t => (qualifiedLocal a t, exp.modId)) (abstractlyExportedTypes exp)
aliasAbstractCtorsFrom _ _ = []

-- Types this module exports whose constructors it withholds — `export data`
-- without `public`.  Not "every exported type with no `expTypeCtors` entry":
-- that also catches a `type` alias, which has no constructor family to
-- withhold and for which the abstract-export remedy names nothing real.
abstractlyExportedTypes : ModuleExports -> List String
abstractlyExportedTypes exp = exp.expAbstractData

-- ── the names an import binds, by declaration ──────────────────────────────
-- What an import's interface methods and the clause-coverage oracle's
-- declarations read: the names each non-`core` import binds in one export
-- namespace, with the declarations they denote.  The bare and alias-qualified ambiguity of every
-- namespace is the module's scope's (`frontend/name_scope.mdk`).

-- The names one non-core import contributes to ONE export namespace (re-export
-- safe), read through the namespace's member set.
--
-- Every form that binds a name contributes here, wildcard included, because
-- this reads the same `importedNamesMM` names `realImport`'s `ia*` fields
-- filter.  Reading the same source keeps the ambiguity set a subset of what is
-- actually in scope, which is the property that matters: this must never flag
-- a name resolve did not bind.
--
-- `filterInSet` (not a list scan) inside `filterNsInSetFor` — an `export
-- import m.*` chain grows both lists with depth, and an O(n) membership test
-- there is the #925 cubic.
importNamesIn : Ns -> OrdMap ModuleExports -> UsePath -> List String
importNamesIn ns known path =
  if useModId path == "core" then
    []
  else match findExports (useModId path) known
    None => []
    Some exp => boundIn ns path exp (pathBoundNames path exp)

-- (the constructor an import binds, the name its module declares it under, the
-- modules that declare the constructors it denotes).
importNameOrigins : OrdMap ModuleExports ->
  UsePath ->
  List (String, String, List String)
importNameOrigins known path = match findExports (useModId path) known
  Some exp if useModId path /= "core" =>
    pathBoundNames path exp
      |> filterList spBindsCtor
      |> map (sp => (sp.spName, useBaseName path sp.spName, sp.spCtorHomes))
  _ => []

foldImports : OrdMap ModuleExports -> List (UsePath, Loc) -> ImportAdds
foldImports _ [] = emptyAdds
foldImports known ((p, loc) :: rest) =
  mergeAdds (oneImport known p loc) (foldImports known rest)

oneImport : OrdMap ModuleExports -> UsePath -> Loc -> ImportAdds
oneImport known path loc =
  let mid = useModId path
  -- `core` binds NOTHING here: it is the implicit prelude, so every one of its names
  -- is already in scope in every module (buildEnvMM seeds them from preludeDecls).  A
  -- core use-path is a no-op for SCOPE — it documents intent, and (with `export`) widens
  -- this module's export surface.  Its members are still VALIDATED, but in `buildErrors`
  -- (see coreUseErrors), which is the one pass BOTH resolve paths run — validating here
  -- would leave the single-file path, and therefore a lone `medaka check <exporter>.mdk`,
  -- silent.
  if mid == "core" then
    emptyAdds
  else match findExports mid known
    None => stubOrUnknown known path mid loc
    Some exp => realImport known exp path loc

-- module not in `known`: in multi-module mode (known non-empty) this is an
-- UnknownModule; the first module (known empty) keeps the single-file stub.
stubOrUnknown : OrdMap ModuleExports -> UsePath -> String -> Loc -> ImportAdds
stubOrUnknown known path mid loc =
  -- #926: `known` is a Map, and "any prior module known" is `omSize known > 0`.
  -- The first module resolves with an empty index (single-file stub), and
  -- every later one has a non-empty index.
  if omSize known > 0 then
    ImportAdds {
      iaImported = [],
      iaValues = [],
      iaTypes = [],
      iaCtors = [],
      iaIfaces = [],
      iaFieldOwners = [],
      iaErrors = [UnknownModule mid (Some loc)],
    }
  else
    let names = useStubNames path
    ImportAdds {
      iaImported = names,
      iaValues = names,
      iaTypes = names,
      iaCtors = [],
      iaIfaces = [],
      iaFieldOwners = [],
      iaErrors = [],
    }

realImport : OrdMap ModuleExports ->
  ModuleExports ->
  UsePath ->
  Loc ->
  ImportAdds
realImport known exp path loc =
  let (bound, errs) = importedNamesMM (mid => findExports mid known) path exp
  ImportAdds {
    iaImported = map (sp => sp.spName) bound,
    -- Over a wildcard `export import m.*` chain, `names` and every export set
    -- grow with depth, so each set is indexed once and tested by `omHasKey`,
    -- never scanned per name.
    iaValues = filterNsInSetFor path exp.valueSet (map (sp => sp.spName) bound),
    iaTypes = boundIn NsType path exp bound,
    iaCtors = boundIn NsCtor path exp bound,
    iaIfaces = boundIn NsIface path exp bound,
    iaFieldOwners = ownedFieldOwners exp,
    iaErrors = map (withResErrorLoc loc) errs,
  }

-- The field owners whose owner is an exported type or constructor of [exp], each
-- with the module that declares the constructor, the identity a record head
-- binds it by.
ownedFieldOwners : ModuleExports -> List (String, (String, String))
ownedFieldOwners exp =
  filterList ((_, (owner, _)) => nsHas owner exp.ownerSet) exp.expFieldOwners

-- The methods of each imported interface, against which an `impl` of it is checked.
--
-- An import path contributes only the interface names that path binds
-- (`importNamesIn`), so another module's interface of the same name never supplies
-- the method set (`test/analyze_project_fixtures/1269_ifacemethods_genuine_rejects/`).
-- When two import paths bind one interface name, the first one's methods are read;
-- `ambiguousIfaceErrors` reports that program whatever the import order.
export
importedIfaceMethods : OrdMap ModuleExports ->
  List Decl ->
  List (String, List String)
importedIfaceMethods known prog =
  flatMap (oneImportIfaceMethods known) (usePathsOf prog)

oneImportIfaceMethods : OrdMap ModuleExports ->
  UsePath ->
  List (String, List String)
oneImportIfaceMethods known path =
  let mid = useModId path
  if mid == "core" then
    []
  else match findExports mid known
    None => []
    Some exp =>
      filterIfaceMethods
        (omFromNames (importNamesIn NsIface known path) omEmpty)
        (aliasIfaceMethods path exp.expIfaceMethods)

-- Re-key an aliased module's method memberships under the spelling this file
-- binds (`Speak` → `A.Speak`), so `checkImplIface` validates `impl A.Speak`
-- against A's real method set instead of finding no membership row at all and
-- rejecting every method the impl defines (#1287).
aliasIfaceMethods : UsePath ->
  List (String, List String) ->
  List (String, List String)
aliasIfaceMethods (path@(UseAlias _ _)) ms =
  map (p => (useLocalName path (fst p), snd p)) ms
aliasIfaceMethods _ ms = ms

filterIfaceMethods : OrdMap Unit ->
  List (String, List String) ->
  List (String, List String)
filterIfaceMethods _ [] = []
filterIfaceMethods pathIfaces ((iface, ms) :: rest)
  | omHasKey iface pathIfaces =
    (iface, ms) :: filterIfaceMethods pathIfaces rest
  | otherwise = filterIfaceMethods pathIfaces rest

-- Install exported effect labels from all imported modules (Phase 146).
export
importedEffects : OrdMap ModuleExports -> List Decl -> List String
importedEffects known prog = flatMap (oneImportEffects known) (usePathsOf prog)

oneImportEffects : OrdMap ModuleExports -> UsePath -> List String
oneImportEffects known path =
  let mid = useModId path
  if mid == "core" then
    []
  else match findExports mid known
    None => []
    Some exp => exp.expEffects

-- (modId, expValues) pairs for every non-`core` import in the program,
-- regardless of import form (bare `UseName`, selective `UseGroup`, wildcard) —
-- used only to answer "is this unbound name exported by a module I already
-- import?" (audit #5), not to bind any names into scope.
export
importedModuleValueSets : OrdMap ModuleExports ->
  List Decl ->
  List (String, List String)
importedModuleValueSets known prog =
  flatMap (oneImportedModuleValues known) (usePathsOf prog)

oneImportedModuleValues : OrdMap ModuleExports ->
  UsePath ->
  List (String, List String)
oneImportedModuleValues known path =
  let mid = useModId path
  if mid == "core" then
    []
  else match findExports mid known
    None => []
    Some exp => [(mid, exp.expValues)]

-- The test subject of importer [mid] among [siblings]: the subject's id and its
-- decls among [mods].
export
importerSubject : List SiblingPair ->
  List (String, List Decl) ->
  String ->
  Option (String, List Decl)
importerSubject siblings mods mid =
  flatMap
    (subj => map (prog => (subj, prog)) (lookupAssoc subj mods))
    (subjectOf siblings mid)

-- A sibling sees the names its subject imports, so the import hint for one of
-- them would name the subject.  It names instead the modules the subject
-- imports that export the name: one of them is where the subject has it from.
export
hintPastSubject : OrdMap ModuleExports ->
  Option (String, List Decl) ->
  ResError ->
  ResError
hintPastSubject known (Some (subj, prog)) (e@(UnboundVariableExported n mods loc))
  | contains subj mods && not (contains n (ownValueNames prog)) =
    let behind m = if m == subj then modulesBehind known prog n else [m]
    match dedup (flatMap behind mods)
      [] => UnboundVariable n loc None
      sources => UnboundVariableExported n sources loc
  | otherwise = e
hintPastSubject _ _ e = e

-- The modules [prog] imports that export the value [n].
modulesBehind : OrdMap ModuleExports -> List Decl -> String -> List String
modulesBehind known prog n =
  flatMap (matchesExport n) (importedModuleValueSets known prog)

-- Every value a module's own declarations bind, exported or not, interface
-- methods included.
ownValueNames : List Decl -> List String
ownValueNames prog =
  directUnder FullView nsValues prog
    ++ flatMap snd (directUnder FullView nsIfaceMethods prog)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "qualifiedLocal" false) (mem "Variant" true) (mem "Decl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "ctorNames" false) (mem "useModId" false) (mem "findExports" false) (mem "isPubExp" false) (mem "typeCtorsOf" false) (mem "TypeDeclKind" true) (mem "typeDeclOf" false) (mem "typeOfCtor" false) (mem "ctorHomesOn" false) (mem "hiddenCtors" false) (mem "newtypeTypeOfCtor" false) (mem "isLabelOnly" false) (mem "isNewtypeExport" false) (mem "bindsNonCtorExport" false) (mem "expandMemberNames" false) (mem "coreExports" false) (mem "nsValues" false) (mem "directUnder" false) (mem "ExportView" true) (mem "nsIfaceMethods" false) (mem "buildExportsWith" false) (mem "withSubjectView" false) (mem "subjectOf" false) (mem "pathBoundNames" false) (mem "singleImportName" false) (mem "useBaseName" false) (mem "filterNsInSetFor" false) (mem "boundIn" false) (mem "Spelling" true) (mem "spBindsCtor" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "withResErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "matchesExport" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestExportName" false))))
(DTypeSig true "useStubNames" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useStubNames" ((PCon "UseName" (PVar "ns"))) (EListLit (EApp (EVar "lastOf") (EVar "ns"))))
(DFunDef false "useStubNames" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "map") (EVar "useMemberLocal")) (EVar "ms")))
(DFunDef false "useStubNames" ((PCon "UseWild" PWild)) (EListLit))
(DFunDef false "useStubNames" ((PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "lastOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastOf" ((PList)) (ELit (LString "")))
(DFunDef false "lastOf" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastOf") (EVar "rest")))
(DTypeSig false "useLocalName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "useLocalName" ((PCon "UseAlias" PWild (PVar "a")) (PVar "n")) (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")))
(DFunDef false "useLocalName" (PWild (PVar "n")) (EVar "n"))
(DTypeSig true "usePathsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "usePathsOf" ((PList)) (EListLit))
(DFunDef false "usePathsOf" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "::" (EVar "path") (EApp (EVar "usePathsOf") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathsOf") (EVar "rest")))
(DTypeSig false "usePathLocsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc")))))
(DFunDef false "usePathLocsOf" ((PList)) (EListLit))
(DFunDef false "usePathLocsOf" ((PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "path") (EVar "loc")) (EApp (EVar "usePathLocsOf") (EVar "rest"))))
(DFunDef false "usePathLocsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathLocsOf") (EVar "rest")))
(DTypeSig true "importedNamesMM" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyTuple (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "importedNamesMM" ((PVar "declarer") (PVar "path") (PVar "exp")) (ETuple (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")) (EApp (EApp (EApp (EVar "importNameErrors") (EVar "declarer")) (EVar "path")) (EVar "exp"))))
(DTypeSig false "importNameErrors" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "importNameErrors" (PWild (PCon "UseName" (PVar "ns")) (PVar "exp")) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "pubErr") (EVar "exp")) (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importNameErrors" ((PVar "declarer") (PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "expandMemberErrs") (EVar "declarer")) (EVar "exp"))) (EVar "members")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "em")) (EApp (EApp (EVar "pubErrLoc") (EVar "exp")) (ETuple (EFieldAccess (EVar "em") "emOrigin") (EFieldAccess (EVar "em") "emLoc"))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members")))))
(DFunDef false "importNameErrors" (PWild PWild PWild) (EListLit))
(DTypeSig false "pubErr" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "pubErr" ((PVar "exp") (PVar "n")) (EIf (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "notExported") (EVar "exp")) (EVar "n")) (EVar "None")))))
(DTypeSig false "notExported" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))
(DFunDef false "notExported" ((PVar "exp") (PVar "n") (PVar "loc")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EFieldAccess (EVar "exp") "unexportedNames") (ELit LUnit))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EApp (EApp (EVar "suggestExportName") (EVar "exp")) (EVar "n")))))
(DTypeSig false "pubErrLoc" (TyFun (TyCon "ModuleExports") (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "pubErrLoc" ((PVar "exp") (PTuple (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "notExported") (EVar "exp")) (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))))
(DTypeSig false "expandMemberErrs" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "expandMemberErrs" ((PVar "declarer") (PVar "exp") (PCon "UseMember" (PVar "name") (PCon "False") (PVar "loc") PWild)) (EIf (EApp (EApp (EVar "bindsNonCtorExport") (EVar "exp")) (EVar "name")) (EListLit) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EListLit (EApp (EApp (EApp (EApp (EVar "bareCtorImport") (EVar "declarer")) (EVar "exp")) (EVar "name")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" (PVar "tyName")) () (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "tyName")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expAbstractCtors")) (arm (PCon "Some" (PVar "tyName")) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "name")) (EVar "tyName")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "expandMemberErrs" ((PVar "declarer") (PVar "exp") (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") PWild)) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EApp (EApp (EVar "isLabelOnly") (EVar "name")) (EVar "exp")) (EListLit (EApp (EApp (EApp (EVar "EffectLabelNoMembers") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "exp")) (arm (PCon "None") ((GBool (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "exp") "expTypes")))) (EMatch (EApp (EApp (EApp (EVar "typeDeclOf") (EVar "declarer")) (EVar "exp")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclNewtype"))) () (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "name")) (EVar "d")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))) ((GBool (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "hiddenCtors") (EVar "declarer")) (EVar "exp")) (EVar "name"))))) (EListLit (EApp (EApp (EApp (EApp (EVar "SettledConstructors") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EVar "d")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PVar "via") () (EListLit (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))) (EVar "via")))))) (arm PWild () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "bareCtorImport" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError"))))))
(DFunDef false "bareCtorImport" ((PVar "declarer") (PVar "exp") (PVar "name") (PVar "loc")) (EMatch (EApp (EApp (EVar "typeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "name")) (EVar "t")) (EVar "None")) (EVar "loc"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "ctorHomesOn") (EVar "declarer")) (EVar "exp")) (EVar "name")) (arm (PCons (PTuple (PVar "d") (PVar "t")) PWild) () (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "name")) (EVar "t")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "exp") "modId") (EVar "d")))) (EVar "loc"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EVar "None")))))))
(DData Public "ImportAdds" () ((variant "ImportAdds" (ConNamed (field "iaImported" (TyApp (TyCon "List") (TyCon "String"))) (field "iaValues" (TyApp (TyCon "List") (TyCon "String"))) (field "iaTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "iaCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "iaIfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "iaFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "iaErrors" (TyApp (TyCon "List") (TyCon "ResError")))))) ())
(DTypeSig false "emptyAdds" (TyCon "ImportAdds"))
(DFunDef false "emptyAdds" () (ERecordCreate "ImportAdds" ((fa "iaImported" (EListLit)) (fa "iaValues" (EListLit)) (fa "iaTypes" (EListLit)) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit)))))
(DTypeSig false "mergeAdds" (TyFun (TyCon "ImportAdds") (TyFun (TyCon "ImportAdds") (TyCon "ImportAdds"))))
(DFunDef false "mergeAdds" ((PVar "a") (PVar "b")) (ERecordCreate "ImportAdds" ((fa "iaImported" (EBinOp "++" (EFieldAccess (EVar "a") "iaImported") (EFieldAccess (EVar "b") "iaImported"))) (fa "iaValues" (EBinOp "++" (EFieldAccess (EVar "a") "iaValues") (EFieldAccess (EVar "b") "iaValues"))) (fa "iaTypes" (EBinOp "++" (EFieldAccess (EVar "a") "iaTypes") (EFieldAccess (EVar "b") "iaTypes"))) (fa "iaCtors" (EBinOp "++" (EFieldAccess (EVar "a") "iaCtors") (EFieldAccess (EVar "b") "iaCtors"))) (fa "iaIfaces" (EBinOp "++" (EFieldAccess (EVar "a") "iaIfaces") (EFieldAccess (EVar "b") "iaIfaces"))) (fa "iaFieldOwners" (EBinOp "++" (EFieldAccess (EVar "a") "iaFieldOwners") (EFieldAccess (EVar "b") "iaFieldOwners"))) (fa "iaErrors" (EBinOp "++" (EFieldAccess (EVar "a") "iaErrors") (EFieldAccess (EVar "b") "iaErrors"))))))
(DTypeSig true "collectImports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImportAdds"))))
(DFunDef false "collectImports" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "foldImports") (EVar "known")) (EApp (EVar "usePathLocsOf") (EVar "prog"))))
(DTypeSig true "importedCtorDeclsLast" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "importedCtorDeclsLast" ((PVar "preludeDecls") (PVar "sibling") (PVar "mods") (PVar "pool")) (ELetGroup ((lgb "coreExp" (clause () (EApp (EVar "coreExports") (EVar "preludeDecls")))) (lgb "poolM" (clause () (EApp (EApp (EVar "omFromPairs") (EVar "pool")) (EVar "omEmpty")))) (lgb "subjectOf" (clause () (EApp (EApp (EVar "importerSubject") (EVar "sibling")) (EVar "mods")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "known") (PList (PTuple (PVar "mid") (PVar "prog")))) (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDecls") (EVar "coreExp")) (EVar "poolM")) (EApp (EVar "subjectOf") (EVar "mid"))) (EVar "known")) (EVar "prog"))) (clause ((PVar "known") (PCons (PTuple (PVar "mid") (PVar "prog")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EApp (EApp (EVar "importedCtorExports") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (EVar "known"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig true "importedCtorDeclsStep" (TyFun (TyApp (TyCon "Option") (TyCon "ModuleExports")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports")))))))))
(DFunDef false "importedCtorDeclsStep" ((PVar "surface") (PVar "coreExp") (PVar "pool") (PVar "subject") (PVar "known") (PTuple (PVar "mid") (PVar "prog"))) (EBlock (DoLet false false (PVar "exp") (EMatch (EVar "surface") (arm (PCon "Some" (PVar "resolved")) () (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "importedCtorExports") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDecls") (EVar "coreExp")) (EVar "pool")) (EVar "subject")) (EVar "known")) (EVar "prog")) (EVar "exp")))))
(DTypeSig false "importedCtorDecls" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "importedCtorDecls" ((PVar "coreExp") (PVar "pool") (PVar "subject") (PVar "known") (PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "withSubjectView") (EVar "coreExp")) (EVar "known")) (EVar "subject"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "ctorDeclsBoundBy") (EVar "pool")) (EVar "seen"))) (EApp (EVar "usePathsOf") (EVar "prog"))))))
(DTypeSig false "importedCtorExports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "importedCtorExports" ((PVar "coreExp") (PVar "known") (PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "buildExportsWith") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog")) (EListLit)))
(DTypeSig false "ctorDeclsBoundBy" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "ctorDeclsBoundBy" ((PVar "pool") (PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "byDeclarer") (EApp (EApp (EVar "ctorNamesByDeclarer") (EApp (EApp (EVar "importNameOrigins") (EVar "known")) (EVar "path"))) (EVar "omEmpty"))) (DoLet false false (PVar "decls") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "declsDeclaringCtorIn") (EVar "byDeclarer")) (EVar "pool"))) (EApp (EVar "omKeys") (EVar "byDeclarer")))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseAlias" PWild (PVar "a")) () (EApp (EApp (EVar "map") (EApp (EVar "respelledCtors") (EApp (EVar "qualifiedLocal") (EVar "a")))) (EVar "decls"))) (arm PWild () (EVar "decls"))))))
(DTypeSig false "respelledCtors" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "respelledCtors" ((PVar "spell") (PAs "d" (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EApp (EApp (EVar "map") (ELam ((PCon "Variant" (PVar "n") (PVar "p"))) (EApp (EApp (EVar "Variant") (EApp (EVar "spell") (EVar "n"))) (EVar "p")))) (EVar "vs"))))))
(DFunDef false "respelledCtors" ((PVar "spell") (PAs "d" (PRec "DNewtype" ((rf "newtypeCtor" (PVar "c"))) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (EApp (EVar "spell") (EVar "c"))))))
(DFunDef false "respelledCtors" ((PVar "spell") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "respelledCtors") (EVar "spell")) (EVar "d"))))
(DFunDef false "respelledCtors" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "ctorNamesByDeclarer" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "ctorNamesByDeclarer" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorNamesByDeclarer" ((PCons (PTuple PWild (PVar "base") (PVar "mids")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorNamesByDeclarer") (EVar "rest")) (EApp (EApp (EApp (EVar "addCtorDeclarers") (EVar "base")) (EVar "mids")) (EVar "acc"))))
(DTypeSig false "addCtorDeclarers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "addCtorDeclarers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addCtorDeclarers" ((PVar "n") (PCons (PVar "m") (PVar "ms")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "addCtorDeclarers") (EVar "n")) (EVar "ms")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "names"))) (EVar "acc"))))))
(DTypeSig false "declsDeclaringCtorIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "declsDeclaringCtorIn" ((PVar "byDeclarer") (PVar "pool") (PVar "m")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "byDeclarer")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "pool"))) (arm (PTuple (PCon "Some" (PVar "names")) (PCon "Some" (PVar "decls"))) () (EApp (EApp (EVar "map") (EApp (EVar "declaredIn") (EVar "m"))) (EApp (EApp (EVar "filterList") (EApp (EVar "declDeclaresCtorIn") (EVar "names"))) (EVar "decls")))) (arm PWild () (EListLit))))
(DTypeSig false "declaredIn" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "declaredIn" ((PVar "m") (PAs "d" (PRec "DData" () true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataOrigin" (EApp (EVar "OriginModule") (EVar "m"))))))
(DFunDef false "declaredIn" ((PVar "m") (PAs "d" (PRec "DNewtype" () true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeOrigin" (EApp (EVar "OriginModule") (EVar "m"))))))
(DFunDef false "declaredIn" ((PVar "m") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "declaredIn") (EVar "m")) (EVar "d"))))
(DFunDef false "declaredIn" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "declDeclaresCtorIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declDeclaresCtorIn" ((PVar "names") (PVar "d")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))) (EApp (EVar "ctorNames") (EListLit (EVar "d")))))
(DTypeSig true "aliasAbstractCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "aliasAbstractCtors" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasAbstractCtorsFrom") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "aliasAbstractCtorsFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "aliasAbstractCtorsFrom" ((PVar "known") (PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "t")) (EFieldAccess (EVar "exp") "modId")))) (EApp (EVar "abstractlyExportedTypes") (EVar "exp"))))))
(DFunDef false "aliasAbstractCtorsFrom" (PWild PWild) (EListLit))
(DTypeSig false "abstractlyExportedTypes" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "abstractlyExportedTypes" ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractData"))
(DTypeSig false "importNamesIn" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importNamesIn" ((PVar "ns") (PVar "known") (PVar "path")) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "ns")) (EVar "path")) (EVar "exp")) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")))))))
(DTypeSig false "importNameOrigins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importNameOrigins" ((PVar "known") (PVar "path")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")) (EApp (EVar "filterList") (EVar "spBindsCtor"))) (EApp (EVar "map") (ELam ((PVar "sp")) (ETuple (EFieldAccess (EVar "sp") "spName") (EApp (EApp (EVar "useBaseName") (EVar "path")) (EFieldAccess (EVar "sp") "spName")) (EFieldAccess (EVar "sp") "spCtorHomes")))))) (arm PWild () (EListLit))))
(DTypeSig false "foldImports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc"))) (TyCon "ImportAdds"))))
(DFunDef false "foldImports" (PWild (PList)) (EVar "emptyAdds"))
(DFunDef false "foldImports" ((PVar "known") (PCons (PTuple (PVar "p") (PVar "loc")) (PVar "rest"))) (EApp (EApp (EVar "mergeAdds") (EApp (EApp (EApp (EVar "oneImport") (EVar "known")) (EVar "p")) (EVar "loc"))) (EApp (EApp (EVar "foldImports") (EVar "known")) (EVar "rest"))))
(DTypeSig false "oneImport" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "ImportAdds")))))
(DFunDef false "oneImport" ((PVar "known") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EVar "emptyAdds") (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "stubOrUnknown") (EVar "known")) (EVar "path")) (EVar "mid")) (EVar "loc"))) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EApp (EVar "realImport") (EVar "known")) (EVar "exp")) (EVar "path")) (EVar "loc"))))))))
(DTypeSig false "stubOrUnknown" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "ImportAdds"))))))
(DFunDef false "stubOrUnknown" ((PVar "known") (PVar "path") (PVar "mid") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "omSize") (EVar "known")) (ELit (LInt 0))) (ERecordCreate "ImportAdds" ((fa "iaImported" (EListLit)) (fa "iaValues" (EListLit)) (fa "iaTypes" (EListLit)) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit (EApp (EApp (EVar "UnknownModule") (EVar "mid")) (EApp (EVar "Some") (EVar "loc"))))))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "useStubNames") (EVar "path"))) (DoExpr (ERecordCreate "ImportAdds" ((fa "iaImported" (EVar "names")) (fa "iaValues" (EVar "names")) (fa "iaTypes" (EVar "names")) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit))))))))
(DTypeSig false "realImport" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "ImportAdds"))))))
(DFunDef false "realImport" ((PVar "known") (PVar "exp") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "errs")) (EApp (EApp (EApp (EVar "importedNamesMM") (ELam ((PVar "mid")) (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")))) (EVar "path")) (EVar "exp"))) (DoExpr (ERecordCreate "ImportAdds" ((fa "iaImported" (EApp (EApp (EVar "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EVar "bound"))) (fa "iaValues" (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "valueSet")) (EApp (EApp (EVar "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EVar "bound")))) (fa "iaTypes" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsType")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaCtors" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsCtor")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaIfaces" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsIface")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaFieldOwners" (EApp (EVar "ownedFieldOwners") (EVar "exp"))) (fa "iaErrors" (EApp (EApp (EVar "map") (EApp (EVar "withResErrorLoc") (EVar "loc"))) (EVar "errs"))))))))
(DTypeSig false "ownedFieldOwners" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownedFieldOwners" ((PVar "exp")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple (PVar "owner") PWild))) (EApp (EApp (EVar "nsHas") (EVar "owner")) (EFieldAccess (EVar "exp") "ownerSet")))) (EFieldAccess (EVar "exp") "expFieldOwners")))
(DTypeSig true "importedIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedIfaceMethods" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "oneImportIfaceMethods") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oneImportIfaceMethods" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "filterIfaceMethods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "importNamesIn") (EVar "NsIface")) (EVar "known")) (EVar "path"))) (EVar "omEmpty"))) (EApp (EApp (EVar "aliasIfaceMethods") (EVar "path")) (EFieldAccess (EVar "exp") "expIfaceMethods")))))))))
(DTypeSig false "aliasIfaceMethods" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasIfaceMethods" ((PAs "path" (PCon "UseAlias" PWild PWild)) (PVar "ms")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EApp (EVar "useLocalName") (EVar "path")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EVar "ms")))
(DFunDef false "aliasIfaceMethods" (PWild (PVar "ms")) (EVar "ms"))
(DTypeSig false "filterIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "filterIfaceMethods" (PWild (PList)) (EListLit))
(DFunDef false "filterIfaceMethods" ((PVar "pathIfaces") (PCons (PTuple (PVar "iface") (PVar "ms")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EVar "pathIfaces")) (EBinOp "::" (ETuple (EVar "iface") (EVar "ms")) (EApp (EApp (EVar "filterIfaceMethods") (EVar "pathIfaces")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterIfaceMethods") (EVar "pathIfaces")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "importedEffects" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedEffects" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "oneImportEffects") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportEffects" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oneImportEffects" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EFieldAccess (EVar "exp") "expEffects")))))))
(DTypeSig true "importedModuleValueSets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedModuleValueSets" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "oneImportedModuleValues") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportedModuleValues" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oneImportedModuleValues" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EListLit (ETuple (EVar "mid") (EFieldAccess (EVar "exp") "expValues")))))))))
(DTypeSig true "importerSubject" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "importerSubject" ((PVar "siblings") (PVar "mods") (PVar "mid")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "subj")) (EApp (EApp (EVar "map") (ELam ((PVar "prog")) (ETuple (EVar "subj") (EVar "prog")))) (EApp (EApp (EVar "lookupAssoc") (EVar "subj")) (EVar "mods"))))) (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "mid"))))
(DTypeSig true "hintPastSubject" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "hintPastSubject" ((PVar "known") (PCon "Some" (PTuple (PVar "subj") (PVar "prog"))) (PAs "e" (PCon "UnboundVariableExported" (PVar "n") (PVar "mods") (PVar "loc")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "subj")) (EVar "mods")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EVar "ownValueNames") (EVar "prog"))))) (EBlock (DoLet false true (PVar "behind") (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "subj")) (EApp (EApp (EApp (EVar "modulesBehind") (EVar "known")) (EVar "prog")) (EVar "n")) (EListLit (EVar "m"))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "behind")) (EVar "mods"))) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "loc")) (EVar "None"))) (arm (PVar "sources") () (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "sources")) (EVar "loc")))))) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "hintPastSubject" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "modulesBehind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "modulesBehind" ((PVar "known") (PVar "prog") (PVar "n")) (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EApp (EApp (EVar "importedModuleValueSets") (EVar "known")) (EVar "prog"))))
(DTypeSig false "ownValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownValueNames" ((PVar "prog")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsValues")) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "prog")))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Ns" true) (mem "Loc" true) (mem "TyConOrigin" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "qualifiedLocal" false) (mem "Variant" true) (mem "Decl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "ctorNames" false) (mem "useModId" false) (mem "findExports" false) (mem "isPubExp" false) (mem "typeCtorsOf" false) (mem "TypeDeclKind" true) (mem "typeDeclOf" false) (mem "typeOfCtor" false) (mem "ctorHomesOn" false) (mem "hiddenCtors" false) (mem "newtypeTypeOfCtor" false) (mem "isLabelOnly" false) (mem "isNewtypeExport" false) (mem "bindsNonCtorExport" false) (mem "expandMemberNames" false) (mem "coreExports" false) (mem "nsValues" false) (mem "directUnder" false) (mem "ExportView" true) (mem "nsIfaceMethods" false) (mem "buildExportsWith" false) (mem "withSubjectView" false) (mem "subjectOf" false) (mem "pathBoundNames" false) (mem "singleImportName" false) (mem "useBaseName" false) (mem "filterNsInSetFor" false) (mem "boundIn" false) (mem "Spelling" true) (mem "spBindsCtor" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "withResErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_refs") ((mem "matchesExport" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestExportName" false))))
(DTypeSig true "useStubNames" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useStubNames" ((PCon "UseName" (PVar "ns"))) (EListLit (EApp (EVar "lastOf") (EVar "ns"))))
(DFunDef false "useStubNames" ((PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EMethodRef "map") (EVar "useMemberLocal")) (EVar "ms")))
(DFunDef false "useStubNames" ((PCon "UseWild" PWild)) (EListLit))
(DFunDef false "useStubNames" ((PCon "UseAlias" PWild PWild)) (EListLit))
(DTypeSig false "lastOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "lastOf" ((PList)) (ELit (LString "")))
(DFunDef false "lastOf" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "lastOf") (EVar "rest")))
(DTypeSig false "useLocalName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "useLocalName" ((PCon "UseAlias" PWild (PVar "a")) (PVar "n")) (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "n")))
(DFunDef false "useLocalName" (PWild (PVar "n")) (EVar "n"))
(DTypeSig true "usePathsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "usePathsOf" ((PList)) (EListLit))
(DFunDef false "usePathsOf" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "::" (EVar "path") (EApp (EVar "usePathsOf") (EVar "rest"))))
(DFunDef false "usePathsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathsOf") (EVar "rest")))
(DTypeSig false "usePathLocsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc")))))
(DFunDef false "usePathLocsOf" ((PList)) (EListLit))
(DFunDef false "usePathLocsOf" ((PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "path") (EVar "loc")) (EApp (EVar "usePathLocsOf") (EVar "rest"))))
(DFunDef false "usePathLocsOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "usePathLocsOf") (EVar "rest")))
(DTypeSig true "importedNamesMM" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyTuple (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "importedNamesMM" ((PVar "declarer") (PVar "path") (PVar "exp")) (ETuple (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")) (EApp (EApp (EApp (EVar "importNameErrors") (EVar "declarer")) (EVar "path")) (EVar "exp"))))
(DTypeSig false "importNameErrors" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "importNameErrors" (PWild (PCon "UseName" (PVar "ns")) (PVar "exp")) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "pubErr") (EVar "exp")) (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "importNameErrors" ((PVar "declarer") (PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "expandMemberErrs") (EVar "declarer")) (EVar "exp"))) (EVar "members")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "em")) (EApp (EApp (EVar "pubErrLoc") (EVar "exp")) (ETuple (EFieldAccess (EVar "em") "emOrigin") (EFieldAccess (EVar "em") "emLoc"))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members")))))
(DFunDef false "importNameErrors" (PWild PWild PWild) (EListLit))
(DTypeSig false "pubErr" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "pubErr" ((PVar "exp") (PVar "n")) (EIf (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "notExported") (EVar "exp")) (EVar "n")) (EVar "None")))))
(DTypeSig false "notExported" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))
(DFunDef false "notExported" ((PVar "exp") (PVar "n") (PVar "loc")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EFieldAccess (EVar "exp") "unexportedNames") (ELit LUnit))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EApp (EApp (EVar "suggestExportName") (EVar "exp")) (EVar "n")))))
(DTypeSig false "pubErrLoc" (TyFun (TyCon "ModuleExports") (TyFun (TyTuple (TyCon "String") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "pubErrLoc" ((PVar "exp") (PTuple (PVar "n") (PVar "loc"))) (EIf (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "notExported") (EVar "exp")) (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))))
(DTypeSig false "expandMemberErrs" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "expandMemberErrs" ((PVar "declarer") (PVar "exp") (PCon "UseMember" (PVar "name") (PCon "False") (PVar "loc") PWild)) (EIf (EApp (EApp (EVar "bindsNonCtorExport") (EVar "exp")) (EVar "name")) (EListLit) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EListLit (EApp (EApp (EApp (EApp (EVar "bareCtorImport") (EVar "declarer")) (EVar "exp")) (EVar "name")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" (PVar "tyName")) () (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "tyName")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expAbstractCtors")) (arm (PCon "Some" (PVar "tyName")) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "name")) (EVar "tyName")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "None") () (EListLit))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "expandMemberErrs" ((PVar "declarer") (PVar "exp") (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") PWild)) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EApp (EApp (EVar "isLabelOnly") (EVar "name")) (EVar "exp")) (EListLit (EApp (EApp (EApp (EVar "EffectLabelNoMembers") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "exp")) (arm (PCon "None") ((GBool (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "exp") "expTypes")))) (EMatch (EApp (EApp (EApp (EVar "typeDeclOf") (EVar "declarer")) (EVar "exp")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclNewtype"))) () (EListLit (EApp (EApp (EApp (EVar "NewtypeCtorNotExported") (EVar "name")) (EVar "d")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PCon "Some" (PTuple (PVar "d") (PCon "DeclData"))) ((GBool (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EVar "hiddenCtors") (EVar "declarer")) (EVar "exp")) (EVar "name"))))) (EListLit (EApp (EApp (EApp (EApp (EVar "SettledConstructors") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EVar "d")) (EApp (EVar "Some") (EVar "loc"))))) (arm (PVar "via") () (EListLit (EApp (EApp (EApp (EApp (EVar "NoExportedConstructors") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "loc"))) (EVar "via")))))) (arm PWild () (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "bareCtorImport" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError"))))))
(DFunDef false "bareCtorImport" ((PVar "declarer") (PVar "exp") (PVar "name") (PVar "loc")) (EMatch (EApp (EApp (EVar "typeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "name")) (EVar "t")) (EVar "None")) (EVar "loc"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "ctorHomesOn") (EVar "declarer")) (EVar "exp")) (EVar "name")) (arm (PCons (PTuple (PVar "d") (PVar "t")) PWild) () (EApp (EApp (EApp (EApp (EVar "BareCtorImport") (EVar "name")) (EVar "t")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "exp") "modId") (EVar "d")))) (EVar "loc"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "name")) (EFieldAccess (EVar "exp") "modId")) (EVar "loc")) (EVar "None")))))))
(DData Public "ImportAdds" () ((variant "ImportAdds" (ConNamed (field "iaImported" (TyApp (TyCon "List") (TyCon "String"))) (field "iaValues" (TyApp (TyCon "List") (TyCon "String"))) (field "iaTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "iaCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "iaIfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "iaFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "iaErrors" (TyApp (TyCon "List") (TyCon "ResError")))))) ())
(DTypeSig false "emptyAdds" (TyCon "ImportAdds"))
(DFunDef false "emptyAdds" () (ERecordCreate "ImportAdds" ((fa "iaImported" (EListLit)) (fa "iaValues" (EListLit)) (fa "iaTypes" (EListLit)) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit)))))
(DTypeSig false "mergeAdds" (TyFun (TyCon "ImportAdds") (TyFun (TyCon "ImportAdds") (TyCon "ImportAdds"))))
(DFunDef false "mergeAdds" ((PVar "a") (PVar "b")) (ERecordCreate "ImportAdds" ((fa "iaImported" (EBinOp "++" (EFieldAccess (EVar "a") "iaImported") (EFieldAccess (EVar "b") "iaImported"))) (fa "iaValues" (EBinOp "++" (EFieldAccess (EVar "a") "iaValues") (EFieldAccess (EVar "b") "iaValues"))) (fa "iaTypes" (EBinOp "++" (EFieldAccess (EVar "a") "iaTypes") (EFieldAccess (EVar "b") "iaTypes"))) (fa "iaCtors" (EBinOp "++" (EFieldAccess (EVar "a") "iaCtors") (EFieldAccess (EVar "b") "iaCtors"))) (fa "iaIfaces" (EBinOp "++" (EFieldAccess (EVar "a") "iaIfaces") (EFieldAccess (EVar "b") "iaIfaces"))) (fa "iaFieldOwners" (EBinOp "++" (EFieldAccess (EVar "a") "iaFieldOwners") (EFieldAccess (EVar "b") "iaFieldOwners"))) (fa "iaErrors" (EBinOp "++" (EFieldAccess (EVar "a") "iaErrors") (EFieldAccess (EVar "b") "iaErrors"))))))
(DTypeSig true "collectImports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ImportAdds"))))
(DFunDef false "collectImports" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "foldImports") (EVar "known")) (EApp (EVar "usePathLocsOf") (EVar "prog"))))
(DTypeSig true "importedCtorDeclsLast" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "importedCtorDeclsLast" ((PVar "preludeDecls") (PVar "sibling") (PVar "mods") (PVar "pool")) (ELetGroup ((lgb "coreExp" (clause () (EApp (EVar "coreExports") (EVar "preludeDecls")))) (lgb "poolM" (clause () (EApp (EApp (EVar "omFromPairs") (EVar "pool")) (EVar "omEmpty")))) (lgb "subjectOf" (clause () (EApp (EApp (EVar "importerSubject") (EVar "sibling")) (EVar "mods")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "known") (PList (PTuple (PVar "mid") (PVar "prog")))) (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDecls") (EVar "coreExp")) (EVar "poolM")) (EApp (EVar "subjectOf") (EVar "mid"))) (EVar "known")) (EVar "prog"))) (clause ((PVar "known") (PCons (PTuple (PVar "mid") (PVar "prog")) (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EApp (EApp (EVar "importedCtorExports") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (EVar "known"))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig true "importedCtorDeclsStep" (TyFun (TyApp (TyCon "Option") (TyCon "ModuleExports")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports")))))))))
(DFunDef false "importedCtorDeclsStep" ((PVar "surface") (PVar "coreExp") (PVar "pool") (PVar "subject") (PVar "known") (PTuple (PVar "mid") (PVar "prog"))) (EBlock (DoLet false false (PVar "exp") (EMatch (EVar "surface") (arm (PCon "Some" (PVar "resolved")) () (EVar "resolved")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "importedCtorExports") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "importedCtorDecls") (EVar "coreExp")) (EVar "pool")) (EVar "subject")) (EVar "known")) (EVar "prog")) (EVar "exp")))))
(DTypeSig false "importedCtorDecls" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "importedCtorDecls" ((PVar "coreExp") (PVar "pool") (PVar "subject") (PVar "known") (PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "withSubjectView") (EVar "coreExp")) (EVar "known")) (EVar "subject"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "ctorDeclsBoundBy") (EVar "pool")) (EVar "seen"))) (EApp (EVar "usePathsOf") (EVar "prog"))))))
(DTypeSig false "importedCtorExports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "importedCtorExports" ((PVar "coreExp") (PVar "known") (PVar "mid") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "buildExportsWith") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog")) (EListLit)))
(DTypeSig false "ctorDeclsBoundBy" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "ctorDeclsBoundBy" ((PVar "pool") (PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "byDeclarer") (EApp (EApp (EVar "ctorNamesByDeclarer") (EApp (EApp (EVar "importNameOrigins") (EVar "known")) (EVar "path"))) (EVar "omEmpty"))) (DoLet false false (PVar "decls") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "declsDeclaringCtorIn") (EVar "byDeclarer")) (EVar "pool"))) (EApp (EVar "omKeys") (EVar "byDeclarer")))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseAlias" PWild (PVar "a")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "respelledCtors") (EApp (EVar "qualifiedLocal") (EVar "a")))) (EVar "decls"))) (arm PWild () (EVar "decls"))))))
(DTypeSig false "respelledCtors" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "respelledCtors" ((PVar "spell") (PAs "d" (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false))) (EVariantUpdate "DData" (EVar "d") ((fa "dataCtors" (EApp (EApp (EMethodRef "map") (ELam ((PCon "Variant" (PVar "n") (PVar "p"))) (EApp (EApp (EVar "Variant") (EApp (EVar "spell") (EVar "n"))) (EVar "p")))) (EVar "vs"))))))
(DFunDef false "respelledCtors" ((PVar "spell") (PAs "d" (PRec "DNewtype" ((rf "newtypeCtor" (PVar "c"))) false))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeCtor" (EApp (EVar "spell") (EVar "c"))))))
(DFunDef false "respelledCtors" ((PVar "spell") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "respelledCtors") (EVar "spell")) (EVar "d"))))
(DFunDef false "respelledCtors" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "ctorNamesByDeclarer" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "ctorNamesByDeclarer" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "ctorNamesByDeclarer" ((PCons (PTuple PWild (PVar "base") (PVar "mids")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "ctorNamesByDeclarer") (EVar "rest")) (EApp (EApp (EApp (EVar "addCtorDeclarers") (EVar "base")) (EVar "mids")) (EVar "acc"))))
(DTypeSig false "addCtorDeclarers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))
(DFunDef false "addCtorDeclarers" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "addCtorDeclarers" ((PVar "n") (PCons (PVar "m") (PVar "ms")) (PVar "acc")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "addCtorDeclarers") (EVar "n")) (EVar "ms")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "names"))) (EVar "acc"))))))
(DTypeSig false "declsDeclaringCtorIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "declsDeclaringCtorIn" ((PVar "byDeclarer") (PVar "pool") (PVar "m")) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "byDeclarer")) (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "pool"))) (arm (PTuple (PCon "Some" (PVar "names")) (PCon "Some" (PVar "decls"))) () (EApp (EApp (EMethodRef "map") (EApp (EVar "declaredIn") (EVar "m"))) (EApp (EApp (EVar "filterList") (EApp (EVar "declDeclaresCtorIn") (EVar "names"))) (EVar "decls")))) (arm PWild () (EListLit))))
(DTypeSig false "declaredIn" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyCon "Decl"))))
(DFunDef false "declaredIn" ((PVar "m") (PAs "d" (PRec "DData" () true))) (EVariantUpdate "DData" (EVar "d") ((fa "dataOrigin" (EApp (EVar "OriginModule") (EVar "m"))))))
(DFunDef false "declaredIn" ((PVar "m") (PAs "d" (PRec "DNewtype" () true))) (EVariantUpdate "DNewtype" (EVar "d") ((fa "newtypeOrigin" (EApp (EVar "OriginModule") (EVar "m"))))))
(DFunDef false "declaredIn" ((PVar "m") (PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EApp (EVar "declaredIn") (EVar "m")) (EVar "d"))))
(DFunDef false "declaredIn" (PWild (PVar "d")) (EVar "d"))
(DTypeSig false "declDeclaresCtorIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declDeclaresCtorIn" ((PVar "names") (PVar "d")) (EApp (EApp (EVar "anyList") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))) (EApp (EVar "ctorNames") (EListLit (EVar "d")))))
(DTypeSig true "aliasAbstractCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "aliasAbstractCtors" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasAbstractCtorsFrom") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "aliasAbstractCtorsFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "aliasAbstractCtorsFrom" ((PVar "known") (PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EVar "t")) (EFieldAccess (EVar "exp") "modId")))) (EApp (EVar "abstractlyExportedTypes") (EVar "exp"))))))
(DFunDef false "aliasAbstractCtorsFrom" (PWild PWild) (EListLit))
(DTypeSig false "abstractlyExportedTypes" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "abstractlyExportedTypes" ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractData"))
(DTypeSig false "importNamesIn" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importNamesIn" ((PVar "ns") (PVar "known") (PVar "path")) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "ns")) (EVar "path")) (EVar "exp")) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")))))))
(DTypeSig false "importNameOrigins" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importNameOrigins" ((PVar "known") (PVar "path")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "path"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) ((GBool (EBinOp "/=" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))))) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp")) (EApp (EVar "filterList") (EVar "spBindsCtor"))) (EApp (EMethodRef "map") (ELam ((PVar "sp")) (ETuple (EFieldAccess (EVar "sp") "spName") (EApp (EApp (EVar "useBaseName") (EVar "path")) (EFieldAccess (EVar "sp") "spName")) (EFieldAccess (EVar "sp") "spCtorHomes")))))) (arm PWild () (EListLit))))
(DTypeSig false "foldImports" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc"))) (TyCon "ImportAdds"))))
(DFunDef false "foldImports" (PWild (PList)) (EVar "emptyAdds"))
(DFunDef false "foldImports" ((PVar "known") (PCons (PTuple (PVar "p") (PVar "loc")) (PVar "rest"))) (EApp (EApp (EVar "mergeAdds") (EApp (EApp (EApp (EVar "oneImport") (EVar "known")) (EVar "p")) (EVar "loc"))) (EApp (EApp (EVar "foldImports") (EVar "known")) (EVar "rest"))))
(DTypeSig false "oneImport" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "ImportAdds")))))
(DFunDef false "oneImport" ((PVar "known") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EVar "emptyAdds") (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "stubOrUnknown") (EVar "known")) (EVar "path")) (EVar "mid")) (EVar "loc"))) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EApp (EVar "realImport") (EVar "known")) (EVar "exp")) (EVar "path")) (EVar "loc"))))))))
(DTypeSig false "stubOrUnknown" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "ImportAdds"))))))
(DFunDef false "stubOrUnknown" ((PVar "known") (PVar "path") (PVar "mid") (PVar "loc")) (EIf (EBinOp ">" (EApp (EVar "omSize") (EVar "known")) (ELit (LInt 0))) (ERecordCreate "ImportAdds" ((fa "iaImported" (EListLit)) (fa "iaValues" (EListLit)) (fa "iaTypes" (EListLit)) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit (EApp (EApp (EVar "UnknownModule") (EVar "mid")) (EApp (EVar "Some") (EVar "loc"))))))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "useStubNames") (EVar "path"))) (DoExpr (ERecordCreate "ImportAdds" ((fa "iaImported" (EVar "names")) (fa "iaValues" (EVar "names")) (fa "iaTypes" (EVar "names")) (fa "iaCtors" (EListLit)) (fa "iaIfaces" (EListLit)) (fa "iaFieldOwners" (EListLit)) (fa "iaErrors" (EListLit))))))))
(DTypeSig false "realImport" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyCon "ImportAdds"))))))
(DFunDef false "realImport" ((PVar "known") (PVar "exp") (PVar "path") (PVar "loc")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "errs")) (EApp (EApp (EApp (EVar "importedNamesMM") (ELam ((PVar "mid")) (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")))) (EVar "path")) (EVar "exp"))) (DoExpr (ERecordCreate "ImportAdds" ((fa "iaImported" (EApp (EApp (EMethodRef "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EVar "bound"))) (fa "iaValues" (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "valueSet")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EVar "bound")))) (fa "iaTypes" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsType")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaCtors" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsCtor")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaIfaces" (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsIface")) (EVar "path")) (EVar "exp")) (EVar "bound"))) (fa "iaFieldOwners" (EApp (EVar "ownedFieldOwners") (EVar "exp"))) (fa "iaErrors" (EApp (EApp (EMethodRef "map") (EApp (EVar "withResErrorLoc") (EVar "loc"))) (EVar "errs"))))))))
(DTypeSig false "ownedFieldOwners" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ownedFieldOwners" ((PVar "exp")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple (PVar "owner") PWild))) (EApp (EApp (EVar "nsHas") (EVar "owner")) (EFieldAccess (EVar "exp") "ownerSet")))) (EFieldAccess (EVar "exp") "expFieldOwners")))
(DTypeSig true "importedIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedIfaceMethods" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oneImportIfaceMethods") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oneImportIfaceMethods" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "filterIfaceMethods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EApp (EVar "importNamesIn") (EVar "NsIface")) (EVar "known")) (EVar "path"))) (EVar "omEmpty"))) (EApp (EApp (EVar "aliasIfaceMethods") (EVar "path")) (EFieldAccess (EVar "exp") "expIfaceMethods")))))))))
(DTypeSig false "aliasIfaceMethods" (TyFun (TyCon "UsePath") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "aliasIfaceMethods" ((PAs "path" (PCon "UseAlias" PWild PWild)) (PVar "ms")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EApp (EVar "useLocalName") (EVar "path")) (EApp (EVar "fst") (EVar "p"))) (EApp (EVar "snd") (EVar "p"))))) (EVar "ms")))
(DFunDef false "aliasIfaceMethods" (PWild (PVar "ms")) (EVar "ms"))
(DTypeSig false "filterIfaceMethods" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "filterIfaceMethods" (PWild (PList)) (EListLit))
(DFunDef false "filterIfaceMethods" ((PVar "pathIfaces") (PCons (PTuple (PVar "iface") (PVar "ms")) (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "iface")) (EVar "pathIfaces")) (EBinOp "::" (ETuple (EVar "iface") (EVar "ms")) (EApp (EApp (EVar "filterIfaceMethods") (EVar "pathIfaces")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterIfaceMethods") (EVar "pathIfaces")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "importedEffects" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "importedEffects" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oneImportEffects") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportEffects" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "oneImportEffects" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EFieldAccess (EVar "exp") "expEffects")))))))
(DTypeSig true "importedModuleValueSets" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importedModuleValueSets" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oneImportedModuleValues") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig false "oneImportedModuleValues" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "oneImportedModuleValues" ((PVar "known") (PVar "path")) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EListLit) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EListLit (ETuple (EVar "mid") (EFieldAccess (EVar "exp") "expValues")))))))))
(DTypeSig true "importerSubject" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "importerSubject" ((PVar "siblings") (PVar "mods") (PVar "mid")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "subj")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "prog")) (ETuple (EVar "subj") (EVar "prog")))) (EApp (EApp (EVar "lookupAssoc") (EVar "subj")) (EVar "mods"))))) (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "mid"))))
(DTypeSig true "hintPastSubject" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "hintPastSubject" ((PVar "known") (PCon "Some" (PTuple (PVar "subj") (PVar "prog"))) (PAs "e" (PCon "UnboundVariableExported" (PVar "n") (PVar "mods") (PVar "loc")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "subj")) (EVar "mods")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EApp (EVar "ownValueNames") (EVar "prog"))))) (EBlock (DoLet false true (PVar "behind") (ELam ((PVar "m")) (EIf (EBinOp "==" (EVar "m") (EVar "subj")) (EApp (EApp (EApp (EVar "modulesBehind") (EVar "known")) (EVar "prog")) (EVar "n")) (EListLit (EVar "m"))))) (DoExpr (EMatch (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "behind")) (EVar "mods"))) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "loc")) (EVar "None"))) (arm (PVar "sources") () (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "sources")) (EVar "loc")))))) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "hintPastSubject" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "modulesBehind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "modulesBehind" ((PVar "known") (PVar "prog") (PVar "n")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EApp (EApp (EVar "importedModuleValueSets") (EVar "known")) (EVar "prog"))))
(DTypeSig false "ownValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ownValueNames" ((PVar "prog")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsValues")) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "prog")))))
