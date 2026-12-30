# META
source_lines=2062
stages=DESUGAR,MARK
# SOURCE
-- A module's export surface, built from its declarations and the surfaces of
-- the modules it re-exports.
--
-- `ModuleExports` is what an importer sees of a module.  `buildExportsWith`
-- computes it from the module's own decls plus the surfaces of the modules its
-- `export import`s name; `coreExports` builds the prelude's.  A module's test sibling sees its full view instead
-- (`ExportView`, `fullExportsOf`), the same type built by the full-view rule of
-- every namespace.  This module imports no resolver state: `frontend.resolve`
-- imports it, never the reverse.
--
-- The typechecker and both interpreters (`evalModulesWith`, `cevalModules`) read
-- the same facets through `directIn` (decl lists), `declExportsIn`/
-- `declExportsCtors` (one decl) and `exportedValueNames`.  The one-decl
-- predicates do not unwrap `DAttrib`; the list readers do.  A desugared tree
-- wraps no declaration that exports a type, constructor or interface.

import frontend.ast.{
  bareDecl,
  SiblingPair(..),
  variantName,
  letBindName,
  Loc(..),
  UseMember(..),
  UsePath(..),
  useMemberLocal,
  IfaceMethod(..),
  DataVis(..),
  Field(..),
  ConPayload(..),
  Variant(..),
  Decl(..),
  ExternDecl(..),
  Ns(..),
  qualifiedLocal,
  Expr(..),
  Lit(..),
  declHeadSite,
}
import list.{head, last}
import support.name_index.{
  NameIndex,
  NameSet,
  niEmpty,
  niFromPairs,
  niLookup,
  nsEmpty,
  nsFromNames,
  nsHas,
}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omHasKey,
  omInsert,
  omLookup,
  omFromNames,
  omSize,
  omFromPairs,
}
import support.util.{
  anyList,
  contains,
  generatedExternSpelling,
  listLen,
  lookupAssoc,
  reverseL,
  initList,
  joinDot,
  filterList,
  dedup,
  dedupBy,
  isNonEmptyL,
  lenKey,
  selfBinding,
  splitOnChar,
}

export
ifaceMethodsOf : String -> List (String, List String) -> List String
ifaceMethodsOf _ [] = []
ifaceMethodsOf iface ((i, ms) :: rest)
  | i == iface = ms
  | otherwise = ifaceMethodsOf iface rest

export
dataRecordNames : List Decl -> List String
dataRecordNames [] = []
dataRecordNames ((DData { dataName = n }) :: rest) = n :: dataRecordNames rest
dataRecordNames ((DTypeAlias { tyAliasName = n }) :: rest) =
  n :: dataRecordNames rest
dataRecordNames ((DNewtype { newtypeName = n }) :: rest) =
  n :: dataRecordNames rest
dataRecordNames ((DAttrib _ d) :: rest) = dataRecordNames (d :: rest)
dataRecordNames (_ :: rest) = dataRecordNames rest

-- user/platform effect labels declared with `effect Foo` (Phase 146 gap 2)
export
effectNames : List Decl -> List String
effectNames [] = []
effectNames ((DEffect _ n _ _ _ _) :: rest) = n :: effectNames rest
effectNames ((DAttrib _ d) :: rest) = effectNames (d :: rest)
effectNames (_ :: rest) = effectNames rest

export
ctorNames : List Decl -> List String
ctorNames [] = []
ctorNames ((DData { dataCtors = vs }) :: rest) =
  map variantName vs ++ ctorNames rest
ctorNames ((DNewtype { newtypeCtor = con }) :: rest) = con :: ctorNames rest
ctorNames ((DAttrib _ d) :: rest) = ctorNames (d :: rest)
ctorNames (_ :: rest) = ctorNames rest

export
ifaceMethodNm : IfaceMethod -> String
ifaceMethodNm (IfaceMethod n _ _ _) = n

export
interfaceList : List Decl -> List (String, List String)
interfaceList [] = []
interfaceList ((DInterface { name = n, methods, ... }) :: rest) =
  (n, map ifaceMethodNm methods) :: interfaceList rest
interfaceList (_ :: rest) = interfaceList rest

export
fieldOwnersOf : List Decl -> List (String, String)
fieldOwnersOf [] = []
fieldOwnersOf ((DData { dataCtors = vs }) :: rest) =
  flatMap variantFieldOwners vs ++ fieldOwnersOf rest
fieldOwnersOf (_ :: rest) = fieldOwnersOf rest

recordFieldOwner : String -> Field -> (String, String)
recordFieldOwner owner (Field fname _) = (fname, owner)

variantFieldOwners : Variant -> List (String, String)
variantFieldOwners (Variant cname (ConNamed fs _)) =
  map (recordFieldOwner cname) fs
variantFieldOwners (Variant _ (ConPos _)) = []

export
useModId : UsePath -> String
useModId (UseName ns) =
  if listLen ns > 1 then joinDot (initList ns) else optionOr "" (head ns)
useModId (UseGroup ns _) = joinDot ns
useModId (UseWild ns) = joinDot ns
useModId (UseAlias ns _) = joinDot ns

-- The path [d] imports, when it is an import.
export
importPathOf : Decl -> Option UsePath
importPathOf d = match bareDecl d
  DUse _ path _ => Some path
  _ => None

-- The module ids [prog] imports, `DAttrib`-wrapped imports included.
export
useModuleIds : List Decl -> List String
useModuleIds prog = flatMap declUseIds prog

export
declUseIds : Decl -> List String
declUseIds (DUse _ path _) = [useModId path]
declUseIds (DAttrib _ d) = declUseIds d
declUseIds _ = []

-- The rows [decls]' imports give, one import at a time from [rowsOf], without
-- the rows a wildcard import gives a bare name an explicit import binds: an
-- explicit import answers over a wildcard (docs/spec/SHADOW-SEMANTICS.md L2,
-- L3), whichever is written first.  [nameOf] is a row's bare name and [binds]
-- says whether the row binds it.  Two declarations on one rung keep both rows,
-- and an alias's method import gives no row at all (`writtenImportsOf`): `import
-- m as A` binds no bare name (L2), whichever import is written first.
-- The checker's import seed, the interpreters' import frame and the emit
-- path's rename entries all bind imports through this rule.
export
explicitOverWild : (r -> String) ->
  (r -> Bool) ->
  (Decl -> List r) ->
  List Decl ->
  List r
explicitOverWild nameOf binds rowsOf prog =
  let decls = writtenImportsOf prog
  let forms = importFormsOf decls
  let perUse = map (d => (forms d, rowsOf d)) decls
  let explicit =
    fold
      (acc (form, rows) =>
        if form == ExplicitImport then
          omFromNames (map nameOf (filterList binds rows)) acc
        else
          acc)
      omEmpty
      perUse
  flatMap (dropShadowedWild explicit nameOf) perUse

-- The bare names [decls]' explicit imports bind, by [namesOf] each import.
export
explicitImportNames : (Decl -> List String) -> List Decl -> OrdMap Unit
explicitImportNames namesOf decls =
  let forms = importFormsOf decls
  fold
    (acc d =>
      if forms d == ExplicitImport then omFromNames (namesOf d) acc else acc)
    omEmpty
    decls

-- `explicitOverWild` against a name set built once for several row kinds
-- (`explicitImportNames`), over the imports the source wrote like it.
export
withoutShadowedWild : OrdMap Unit ->
  (r -> String) ->
  (Decl -> List r) ->
  List Decl ->
  List r
withoutShadowedWild explicit nameOf rowsOf decls =
  let forms = importFormsOf decls
  flatMap
    (d => dropShadowedWild explicit nameOf (forms d, rowsOf d))
    (writtenImportsOf decls)

dropShadowedWild : OrdMap Unit ->
  (r -> String) ->
  (ImportForm, List r) ->
  List r
dropShadowedWild explicit nameOf (form, rows) =
  if form == WildImport then
    filterList (r => not (omHasKey (nameOf r) explicit)) rows
  else
    rows

-- How a declaration of a module binds bare names: an import that names them,
-- a wildcard, or anything else (an alias's method import binds none).
data ImportForm = ExplicitImport | WildImport | NoBareImport deriving (Eq)

importFormsOf : List Decl -> Decl -> ImportForm
importFormsOf decls =
  let sites = aliasImportSites decls
  d => importFormIn sites d

importFormIn : List AliasSite -> Decl -> ImportForm
importFormIn sites (DAttrib _ d) = importFormIn sites d
importFormIn _ (DUse _ (UseWild _) _) = WildImport
importFormIn _ (DUse _ (UseAlias _ _) _) = NoBareImport
importFormIn sites (d@(DUse _ _ _)) =
  if isAliasMethodImport sites d then NoBareImport else ExplicitImport
importFormIn _ _ = NoBareImport

-- [prog] without the method imports `deAliasMethodImports` appends beside each
-- `import m as A`.  That import exists so the elaborated tree has the origin name the
-- alias-qualified spelling resolves to after inference; the source never wrote it, and
-- an alias binds no bare method name (docs/spec/SYNTAX.md § "Import aliasing"), so it
-- must not witness a declaration on rung 1 or 2. Its module path and
-- `aliasMethodLoc` identify the synthesized group.
export
writtenImportsOf : List Decl -> List Decl
writtenImportsOf prog = match aliasImportSites prog
  [] => prog
  sites => filterList (d => not (isAliasMethodImport sites d)) prog

-- The module path and location of one `import m as A`.  Built with record
-- syntax and read with `.field`: eval represents positional and record
-- construction differently, so one form per type (#4923).
public export data AliasSite = AliasSite {
  asQuals : List String,
  asAlias : String,
  asLoc : Loc,
}

-- The module path, alias and location of each `import m as A` in [prog].
export
aliasImportSites : List Decl -> List AliasSite
aliasImportSites [] = []
aliasImportSites ((DAttrib _ d) :: rest) =
  aliasImportSites [d] ++ aliasImportSites rest
aliasImportSites ((DUse _ (UseAlias quals alias) loc) :: rest) =
  AliasSite { asQuals = quals, asAlias = alias, asLoc = loc }
    :: aliasImportSites rest
aliasImportSites (_ :: rest) = aliasImportSites rest

-- Only a `UseGroup` import is ever synthesized, so the final catch-all answering False
-- for every other declaration is exhaustive by construction.
isAliasMethodImport : List AliasSite -> Decl -> Bool
isAliasMethodImport sites (DAttrib _ d) = isAliasMethodImport sites d
isAliasMethodImport sites (DUse _ (UseGroup quals _) loc) =
  anyList (s => s.asQuals == quals && aliasMethodLoc s.asLoc == loc) sites
isAliasMethodImport _ _ = False

-- An unlocated tree gives every written import the same placeholder span.
-- Its synthesized group needs a distinct site. The members retain the alias site.
export
aliasMethodLoc : Loc -> Loc
aliasMethodLoc (Loc _ 1 0 1 0) = Loc "<typecheck:alias-method>" 1 0 1 0
aliasMethodLoc loc = loc

-- The constructors one type's `T(..)` brings from a surface, with the module that
-- declares the type and them: two types of one name on a surface have a row each.
public export data TypeCtors = TypeCtors {
  tcType : String,
  tcModule : String,
  tcCtors : List String,
} deriving (Eq, Debug)

-- The public interface of a resolved module
-- (exp_fields is dropped — consumers only read field OWNERS).
public export data ModuleExports = ModuleExports {
  modId : String,
  expValues : List String,
  expTypes : List String,
  -- the `expTypes` members that are `export data` without `public`.  A type
  -- with no entry in `expTypeCtors` is not the same set: a `type` alias has no
  -- constructor family at all, so "exported abstractly" is not a thing that can
  -- be said about it, and no `public export` would give it constructors.
  expAbstractData : List String,
  expCtors : List String,
  expTypeCtors : List TypeCtors,
  -- (field, (constructor, DECLARING module)): two constructors of one name on a
  -- surface own their fields apart.
  expFieldOwners : List (String, (String, String)),
  expInterfaces : List String,
  expIfaceMethods : List (String, List String),
  -- (interface name, DECLARING module) for every exported interface.  A name
  -- with two distinct declaring modules is two interfaces merged by a
  -- re-export; the importer's ambiguity check reads that here.
  expIfaceOrigins : List (String, String),
  -- (type name, DECLARING module) for every exported type, and the same for
  -- every exported constructor: the identities the importer's type and
  -- constructor ambiguity checks key on, as the interface check keys on
  -- `expIfaceOrigins`.  A re-export cannot rename a type or a constructor, so
  -- the exported name is the declared name.
  expTypeOrigins : List (String, String),
  expCtorOrigins : List (String, String),
  -- (value name, declaration) for every exported value, interface methods
  -- included, and for a name that denotes several declarations, one row each.
  -- A name the module declares itself has only its own rows (`ownSettled`).
  expValueOrigins : ValueOrigins,
  expEffects : List String,  -- exported effect labels (Phase 146)
  -- (label, DECLARING module) for every exported label, the identity an
  -- importer's rows are stamped with and the provenance its ambiguity check
  -- keys on.  Carried whole across a wildcard re-export, as `expEffects` is.
  expEffectOrigins : List (String, String),
  -- (ctorName, typeName) pairs for `export newtype` decls (#1311) — a
  -- newtype's ctor is unconditionally module-private (typecheck's
  -- `publicDataDecls` never publishes it), so unlike `expCtors`/
  -- `expTypeCtors` this table exists ONLY to let the import path refuse it
  -- with a located, explanatory diagnostic instead of silently admitting it
  -- and leaving typecheck to fail with a bare `Unbound variable`.
  expNewtypeCtors : List (String, String),
  -- (ctorName, typeName) for the constructors of `export data` without
  -- `public`.  Like `expNewtypeCtors` it exists only so the import path can
  -- refuse a bare `import m.{Ctor}` with a diagnostic that says the ctor is
  -- withheld; it crosses no `export import` hop.
  expAbstractCtors : List (String, String),
  -- The top-level names the module declares and does not export, in the value,
  -- type, constructor, interface and effect-label namespaces.  Read only to tell an import
  -- that names one of them that the name exists (`UnexportedName`), so it is
  -- computed on demand.  A full view withholds nothing, and a constructor of
  -- `expAbstractCtors` or `expNewtypeCtors` has its own refusal.  Not an
  -- export namespace, so no `ns*` descriptor carries it across a re-export.
  unexportedNames : Unit -> List String,
  -- (field, constructor) for the fields of the constructors of `expAbstractCtors`,
  -- computed on demand and read only to say why a field is unknown.
  abstractFields : Unit -> List (String, String),
  -- Derived indexes, not export namespaces: `nameSet` is every name the five
  -- membership lists above hold (what `isPubExp` asks), `ctorTypes` maps each
  -- exported constructor to its type (first type wins, as `expTypeCtors` is
  -- scanned).  Only `indexExports` fills them, and both constructors go through it.
  nameSet : NameSet,
  ctorTypes : NameIndex String,
  -- The member sets of the three namespaces an import's bound names are narrowed
  -- against (`expCtors` but a `newtype`'s, `expTypes`, `expInterfaces`), so that
  -- narrowing builds no set per import path.  Filled by `indexExports` only.
  ctorSet : NameSet,
  typeSet : NameSet,
  ifaceSet : NameSet,
  -- `originsByName` of the three origin lists: each exported constructor, type
  -- and interface name to its distinct declaring modules.  Every import of the
  -- module reads them, so they are built once here.  Filled by `indexExports` only.
  ctorDeclarers : OrdMap (List String),
  typeDeclarers : OrdMap (List String),
  ifaceDeclarers : OrdMap (List String),
  -- What each member of an import list asks: `labelDeclarers` is the same for the
  -- effect labels, `ctorsByType` is `expTypeCtors` by type (`typeCtorHomesOf`).  Filled
  -- by `indexExports` only.
  labelDeclarers : OrdMap (List String),
  ctorsByType : OrdMap (List (String, List String)),
  -- What every import of the module asks while it collects the names it binds:
  -- `valueSet` is `expValues` as a set, `ownerSet` is `expTypes` and `expCtors`
  -- (the owners a field owner row may name).  Filled by `indexExports` only.
  valueSet : NameSet,
  ownerSet : NameSet,
}
-- public type → its exported ctors
-- (field, owner type/ctor)

-- iface → method names

-- ── small generic helpers ──────────────────────────────────────────────────
-- keep the elements of `names` that are members of `domain`, an OrdMap-backed
-- set: an export list grows with re-export depth, so a list scan per element
-- would be quadratic per module on an `export import m.*` chain.
export
filterInSet : OrdMap Unit -> List String -> List String
filterInSet _ [] = []
filterInSet domain (n :: rest)
  | omHasKey n domain = n :: filterInSet domain rest
  | otherwise = filterInSet domain rest

-- #926: `known` is now a Map keyed by module id (was a `List ModuleExports`
-- scanned linearly, O(N) per import → O(N^2) on a star import that resolves N
-- imports against an N-long list).  `omLookup` is O(log N).  Byte-identical: module
-- ids are unique across a module list, so the single keyed entry is exactly what the
-- old first-match scan returned; and even under a (spurious) duplicate id the driver's
-- `omInsert exp.modId exp known` is last-write-wins, matching the old `exp :: known`
-- prepend + front-to-back scan (both return the most-recently-added module).
export
findExports : String -> OrdMap ModuleExports -> Option ModuleExports
findExports mid known = omLookup mid known

-- exported under any value/type/ctor/interface/effect category (lib's
-- imported_names is_pub); `nameSet` is that union.
export
isPubExp : ModuleExports -> String -> Bool
isPubExp exp n = nsHas n exp.nameSet

-- Fill the derived indexes from the export lists.  Every ModuleExports is built
-- through here (`coreExports`, `buildExportsWith`), so a consumer never sees an
-- empty index.  `expEffects` belongs in `nameSet` because `importedEffects`
-- installs every label `m` exports on ANY import of `m`: drop it and a
-- selective member list naming a label refuses a name the very same import
-- statement puts in scope, with a message that denies the export (#3293).
-- `ctorTypes` is built from the reversed pairs so the FIRST (type, ctor) pair
-- wins a duplicate constructor name, as a front-to-back scan of `expTypeCtors`
-- would.
indexExports : ModuleExports -> ModuleExports
indexExports exp = { exp |
  nameSet =
    nsFromNames
      (exp.expValues
        ++ exp.expTypes
        ++ exp.expCtors
        ++ exp.expInterfaces
        ++ exp.expEffects),
  ctorTypes =
    niFromPairs
      (reverseL
        (flatMap
          (r => map (c => (c, r.tcType)) r.tcCtors)
          (newtypesLast exp exp.expTypeCtors))),
  ctorSet = nsFromNames (importableCtors exp),
  typeSet = nsFromNames exp.expTypes,
  ifaceSet = nsFromNames exp.expInterfaces,
  ctorDeclarers = originsByName exp.expCtorOrigins,
  typeDeclarers = originsByName exp.expTypeOrigins,
  ifaceDeclarers = originsByName exp.expIfaceOrigins,
  labelDeclarers = originsByName exp.expEffectOrigins,
  ctorsByType = groupedCtors exp.expTypeCtors,
  valueSet = nsFromNames exp.expValues,
  ownerSet = nsFromNames (exp.expTypes ++ exp.expCtors),
}

-- The rows of [exp]'s `newtype`s after every other: a constructor an import can
-- bind answers over a `newtype`'s of its spelling.
newtypesLast : ModuleExports -> List TypeCtors -> List TypeCtors
newtypesLast exp rows = match exp.expNewtypeCtors
  [] => rows
  _ =>
    filterList (r => not (isNewtypeExport r.tcType exp)) rows
      ++ filterList (r => isNewtypeExport r.tcType exp) rows

-- The constructors `name(..)` brings from [exp]: those of every type the name
-- denotes there, so the order of two re-exports that carry a type each decides
-- nothing.  `None` when no such type has one.
export
typeCtorsOf : String -> ModuleExports -> Option (List String)
typeCtorsOf name exp = map (map fst) (typeCtorHomesOf name exp)

-- `typeCtorsOf`, each constructor with the modules that declare it as a constructor
-- of a type `name` denotes: another type's constructor of its spelling is none of
-- them, whatever else [exp] carries (docs/spec/SHADOW-SEMANTICS.md, L10(a)).
typeCtorHomesOf : String -> ModuleExports -> Option (List (String, List String))
typeCtorHomesOf name exp = omLookup name exp.ctorsByType

groupedCtors : List TypeCtors -> OrdMap (List (String, List String))
groupedCtors rows =
  fold
    (m r => match omLookup r.tcType m
      Some held => omInsert r.tcType (withHomes r held) m
      None => omInsert r.tcType (map (c => (c, [r.tcModule])) r.tcCtors) m)
    omEmpty
    rows

-- [held] with the constructors of [r] added, a constructor both hold keeping its place.
withHomes : TypeCtors ->
  List (String, List String) ->
  List (String, List String)
withHomes r held =
  let brought = omFromNames r.tcCtors omEmpty
  let known = omFromNames (map fst held) omEmpty
  let home = r.tcModule
  let added (c, homes) =
    if omHasKey c brought && not (contains home homes) then
      (c, homes ++ [home])
    else
      (c, homes)
  map added held ++ map (c => (c, [home])) (filterNotIn known r.tcCtors)

-- What a type's declaration makes of its constructors: a `public export data`
-- exports them, an `export data` withholds them, a `newtype`'s are never
-- exported, and a `type` alias has none.
public export data TypeDeclKind =
  | DeclData
  | DeclAbstractData
  | DeclNewtype
  | DeclAlias
  deriving (Eq, Debug)

-- The module that declares exported type [name] of [exp] and the kind of
-- declaration it has there, read from that module's own surface (the surface
-- of [exp] itself when [exp] declares it, else what [declarer] answers for
-- the declaring module): a hub's surface says only that it carries the type.
-- A type in none of the constructor tables of its declaring module is an alias.
-- `None` when [name] is no type of [exp] or the declaring module has no surface.
export
typeDeclOf : (String -> Option ModuleExports) ->
  ModuleExports ->
  String ->
  Option (String, TypeDeclKind)
typeDeclOf declarer exp name = do
  d <- lookupAssoc name exp.expTypeOrigins
  dexp <- if d == exp.modId then Some exp else declarer d
  Some (d, declKindIn name dexp)

declKindIn : String -> ModuleExports -> TypeDeclKind
declKindIn name dexp
  | isNewtypeExport name dexp = DeclNewtype
  | contains name dexp.expAbstractData = DeclAbstractData
  | isSome (typeCtorsOf name dexp) = DeclData
  | otherwise = DeclAlias

-- Reverse of typeCtorsOf: the type whose `T(..)` brings constructor `name` from
-- this module.  A constructor carried beside an own declaration of its type's
-- name has none here (`buildSurface`); `ctorHomesOn` finds its type where it is
-- declared.
export
typeOfCtor : String -> ModuleExports -> Option String
typeOfCtor name exp = niLookup name exp.ctorTypes

-- (declaring module, type) for each constructor [name] an import of [exp] can
-- bind, read from the declaring module's own surface, which [declarer] answers:
-- the homes `import <module>.{<type>(..)}` brings it from.
export
ctorHomesOn : (String -> Option ModuleExports) ->
  ModuleExports ->
  String ->
  List (String, String)
ctorHomesOn declarer exp name
  | nsHas name exp.ctorSet =
    filterMap
      (d => do
        dexp <- if d == exp.modId then Some exp else declarer d
        t <- typeOfCtor name dexp
        if isNewtypeExport t dexp then None else Some (d, t))
      (optionOr [] (omLookup name exp.ctorDeclarers))
  | otherwise = []

-- newtype's type name, if `name` is that newtype's exported ctor (#1311).
export
newtypeTypeOfCtor : String -> ModuleExports -> Option String
newtypeTypeOfCtor name exp = lookupAssoc name exp.expNewtypeCtors

-- is `name` a `newtype` this module exports (checked by TYPE name, for `T(..)`)?
export
isNewtypeExport : String -> ModuleExports -> Bool
isNewtypeExport name exp = contains name (map snd exp.expNewtypeCtors)

-- Does a plain selective member's spelling name an export of this module in a
-- namespace OTHER than the constructor one — the type itself, an interface, or
-- an effect label?  A constructor spelling is not privileged over those, so
-- both ctor refusals below must stand down when one of them applies:
-- `import m.{Eq}` against a module exporting `interface Eq` and, in an
-- unrelated type, a ctor spelled `Eq` asks for the interface.  `expValues` is
-- absent by grammar, not by omission — a top-level binding cannot be
-- capitalized, so no value name can collide with a constructor spelling.
export
bindsNonCtorExport : ModuleExports -> String -> Bool
bindsNonCtorExport exp name =
  nsHas name exp.typeSet
    || nsHas name exp.ifaceSet
    || omHasKey name exp.labelDeclarers

export
pubUsePaths : List Decl -> List UsePath
pubUsePaths decls = map fst (pubUsesLocated decls)

-- The `export import` decls of a module with their locs.
export
pubUsesLocated : List Decl -> List (UsePath, Loc)
pubUsesLocated = filterMap (d => match d
  DUse True path loc => Some (path, loc)
  _ => None)

-- The paths of a module's plain imports, the complement of `pubUsePaths`: what
-- its full view carries beyond its exported one.  The full view carries a plain
-- import as an `export import` of the same path would, and an `export import`
-- cannot rename, so neither a renamed member (`import m.{a as b}`) nor an alias
-- (`import m as A`) is carried: the sibling may bind `A` to another module.  Nor is
-- the method import the typechecker writes beside an alias (`writtenImportsOf`): it
-- binds no name in the module, so it can give none to the sibling.
export
plainUsePaths : List Decl -> List UsePath
plainUsePaths decls =
  filterMap
    (d => match d
      DUse False (UseAlias _ _) _ => None
      DUse False path _ => Some (unrenamedPath path)
      _ => None)
    (writtenImportsOf decls)

unrenamedPath : UsePath -> UsePath
unrenamedPath (UseGroup ns members) =
  UseGroup ns (filterList (m => useMemberLocal m == useMemberName m) members)
unrenamedPath path = path

export
useMemberName : UseMember -> String
useMemberName (UseMember n _ _ _) = n

public export data ExpandedMember = ExpandedMember {
  emOrigin : String,
  emLocal : String,
  emLoc : Loc,
  emCtorHomes : List String,
}

-- A spelling an import binds, and the modules declaring the constructor it binds,
-- none when it binds something else.
public export data Spelling = Spelling {
  spName : String,
  spCtorHomes : List String,
} deriving (Eq, Debug)

export
emBindsCtor : ExpandedMember -> Bool
emBindsCtor em = isNonEmptyL em.emCtorHomes

export
spBindsCtor : Spelling -> Bool
spBindsCtor sp = isNonEmptyL sp.spCtorHomes

-- The entry for the member [m] itself: its own spelling, which binds no
-- constructor.
memberEntry : UseMember -> ExpandedMember
memberEntry (m@(UseMember name _ loc _)) = ExpandedMember {
  emOrigin = name,
  emLocal = useMemberLocal m,
  emLoc = loc,
  emCtorHomes = [],
}

-- The entry for the constructor [c] of the modules [homes] a `T(..)` member at [loc]
-- brings.
ctorEntry : Loc -> (String, List String) -> ExpandedMember
ctorEntry loc (c, homes) = ExpandedMember {
  emOrigin = c,
  emLocal = c,
  emLoc = loc,
  emCtorHomes = homes,
}

-- expand_member: `T(..)` → the type plus its exported ctors; a plain member is
-- itself.  `T(..)` on an abstractly-exported type is a NoExportedConstructors.
-- Each expanded name carries the source member's own Loc (ctors expanded from
-- `T(..)` inherit T's member loc).
--
-- Each entry names an ORIGIN, a LOCAL and a loc.  They differ only under a member alias
-- (`import m.{a as b}` → origin `a`, local `b`): the privacy check must ask about the
-- ORIGIN (that is the name m exports), while scope binds the LOCAL.  Conflating the
-- two would make `import m.{privateThing as x}` silently legal.  Ctors expanded from
-- `T(..) as U` keep their OWN names — one alias cannot rename N constructors.
-- #1311: a `newtype`'s ctor is unconditionally module-private (typecheck's
-- `publicDataDecls` never publishes it, and `public newtype` is a parse
-- error — there is no spelling that exports it).  `expNewtypeCtors` still
-- lets resolve's OTHER tables (`expCtors`/`expTypeCtors`) see it, so both
-- arms below refuse it explicitly rather than let it fall through to the
-- generic paths, which would silently admit it exactly as #1311 found.
-- A plain member that names an exported TYPE binds that type, even when the
-- same spelling is also a `newtype`'s constructor (`newtype Bytes = Bytes
-- ByteBlock`): `import bytes.{Bytes}` asks for the type, exactly as `T(..)`
-- on a newtype keeps `T` bound below, and only a name that is a constructor
-- and NOTHING else this module exports is a ctor request to refuse (#3205,
-- #3314) — `bindsNonCtorExport` is that test.
--
-- `emCtorHomes` is empty for an entry that binds no constructor: a plain member's
-- spelling, a self-named type's included, and the entry a `(..)` member's own spelling
-- has for the type (docs/spec/SYNTAX.md, "Modules — import / export").  Each
-- constructor a `T(..)` member expands to is the one that type declares, and a `(..)`
-- member's own spelling binds, beside those, the constructors the module exports under
-- it when the type has none so spelled (`C(..)`, or a type spelled like another type's
-- constructor).
export
expandMemberNames : ModuleExports -> UseMember -> List ExpandedMember
expandMemberNames exp (m@(UseMember name False _ _))
  | bindsNonCtorExport exp name = [memberEntry m]
  -- the empty arms are the refusals; see expandMemberErrs
  | nsHas name exp.ctorSet = []
  | otherwise = match newtypeTypeOfCtor name exp
    Some _ => []
    None => match lookupAssoc name exp.expAbstractCtors
      Some _ => []
      None => [memberEntry m]
expandMemberNames exp (m@(UseMember name True loc _))
  | isNewtypeExport name exp =
    -- keep the TYPE name bound (mirrors abstract `data`: `NT` itself is
    -- still importable, only its ctor is refused) but do NOT expand to the ctor.
    [memberEntry m]
  | isLabelOnly name exp =
    -- `Label(..)` on an effect label: a label has no members to bring, unlike
    -- a type — the empty arm is the refusal; see expandMemberErrs.
    []
  | otherwise =
    let ctors = optionOr [] (typeCtorHomesOf name exp)
    let spelled =
      if nsHas name exp.ctorSet && not (anyList (c => fst c == name) ctors) then
        [(name, ctorHomes exp name)]
      else
        []
    memberEntry m :: map (ctorEntry loc) (spelled ++ ctors)

-- The modules that declare exported constructor [name] of [exp]; one with no recorded
-- origin is [exp]'s own.
ctorHomes : ModuleExports -> String -> List String
ctorHomes exp name = optionOr [exp.modId] (omLookup name exp.ctorDeclarers)

-- Is [name] an effect label of [exp] and no type of it, so that `name(..)` has nothing
-- to bring?
export
isLabelOnly : String -> ModuleExports -> Bool
isLabelOnly name exp =
  omHasKey name exp.labelDeclarers && not (nsHas name exp.typeSet)

-- ── what an import binds ───────────────────────────────────────────────────
-- The one definition of the spellings an import binds, read by resolve's
-- import fold and by the module's scope (`frontend.name_scope`).  The scope's
-- value ladder (`surfaceBinds`) reads `expValues` and the member lists
-- itself, and a few readers of the dotted-name rule keep their own copy.

-- The name a single dotted import `import m.n` binds; a path of one component
-- names a module and binds no name.
export
singleImportName : List String -> Option String
singleImportName ns = if listLen ns > 1 then last ns else None

-- Every local spelling one import binds, in every namespace but the effect
-- labels, which every import of a module installs whatever its form, each with
-- whether it binds a constructor: a member list its locals and the
-- constructors of each `T(..)`, a dotted name its last component, a wildcard
-- every exported name, and `import m as A` every exported name as `A.name` and
-- nothing bare.  A constructor is bound only by an entry that says so, never by
-- a spelling another namespace shares with it: a member or a dotted name binds
-- a type alone.  `boundIn` narrows the list to one namespace.
export
pathBoundNames : UsePath -> ModuleExports -> List Spelling
pathBoundNames (UseName ns) _ = match singleImportName ns
  Some n => [Spelling n []]
  None => []
pathBoundNames (UseGroup _ members) exp =
  map
    (em => Spelling em.emLocal em.emCtorHomes)
    (flatMap (expandMemberNames exp) members)
pathBoundNames (UseWild _) exp = wildBoundNames exp
pathBoundNames (UseAlias _ a) exp =
  map
    (sp => Spelling (qualifiedLocal a sp.spName) sp.spCtorHomes)
    (wildBoundNames exp)

-- What a wildcard or an alias binds.  The form never decides what a name
-- means, so it is every namespace a member list can name: each
-- exported value, type and interface, and each exported constructor but a
-- `newtype`'s.  `expInterfaces` is load-bearing in all four interface
-- occurrence positions, and its names also scope each import's interface
-- METHOD list (`importedIfaceMethods` in `frontend/resolve_imports.mdk`), so dropping
-- it empties the interface methods a wildcard import brings.  A `newtype`'s constructor never leaves its module, and a
-- wildcard names no member to refuse it at, so it is left out silently, as an
-- abstract type's constructors are by never being exported.
wildBoundNames : ModuleExports -> List Spelling
wildBoundNames exp =
  map (n => Spelling n []) (exp.expValues ++ exp.expTypes ++ exp.expInterfaces)
    ++ map (c => Spelling c (ctorHomes exp c)) (importableCtors exp)

-- The constructors [exp] exports that an import can bind: every one but a
-- `newtype`'s, whose spelling another module's constructor it carries may share.
importableCtors : ModuleExports -> List String
importableCtors exp = match exp.expNewtypeCtors
  [] => exp.expCtors
  newtypes =>
    let carried =
      omFromNames
        (map fst (filterList ((_, d) => d /= exp.modId) exp.expCtorOrigins))
        omEmpty
    let own = omFromNames (map fst newtypes) omEmpty
    dedup
      (filterList
        (c => not (omHasKey c own) || omHasKey c carried)
        exp.expCtors)

-- The spellings of [bound], what [path] binds from [exp], in namespace [ns]: a
-- constructor is a spelling bound as one, a type or an interface any other
-- spelling that [exp] exports in that namespace.  No other namespace has a set here.
export
boundIn : Ns -> UsePath -> ModuleExports -> List Spelling -> List String
boundIn NsCtor _ _ bound = map (sp => sp.spName) (filterList spBindsCtor bound)
boundIn NsType path exp bound =
  filterNsInSetFor path exp.typeSet (plainSpellings bound)
boundIn NsIface path exp bound =
  filterNsInSetFor path exp.ifaceSet (plainSpellings bound)
boundIn _ _ _ _ = []

-- The spellings bound as something other than a constructor.
export
plainSpellings : List Spelling -> List String
plainSpellings =
  filterMap (sp => if spBindsCtor sp then None else Some sp.spName)

-- The constructors of every type an import of [prog] names without `(..)`,
-- each as (constructor, (the import's module, the type)): a plain member or a
-- dotted name binds the type alone, so these are the constructors whose remedy
-- is the `(..)` form.  A `newtype`'s constructor has no import form, so it has
-- no row.  Resolve reads it for a constructor occurrence no import binds.
export
typeOnlyCtorRows : OrdMap ModuleExports ->
  List Decl ->
  List (String, (String, String))
typeOnlyCtorRows known prog =
  flatMap
    (p => match findExports (useModId p) known
      Some exp => map ((c, t) => (c, (useModId p, t))) (typeOnlyCtors p exp)
      None => [])
    (carriedPaths FullView prog)

-- One import's rows of `typeOnlyCtorRows`, as (constructor, type).
export
typeOnlyCtors : UsePath -> ModuleExports -> List (String, String)
typeOnlyCtors (UseGroup _ members) exp =
  flatMap
    (m => match m
      UseMember name False _ _ => ctorsOfNamedType exp name
      _ => [])
    members
typeOnlyCtors (UseName ns) exp = match singleImportName ns
  Some name => ctorsOfNamedType exp name
  None => []
typeOnlyCtors _ _ = []

-- The constructors an import of [prog] asks for with `T(..)` on a type its
-- module exports abstractly, on a `newtype`, whose constructor no module
-- exports, or on a type whose constructors its module hides (`hiddenCtors`).  The import is refused (`NoExportedConstructors`), and each later
-- occurrence of one of these names is the same fault, so resolve reports it
-- once, at the import.
export
refusedAbstractCtors : OrdMap ModuleExports -> List Decl -> List String
refusedAbstractCtors known prog =
  flatMap
    (p => match findExports (useModId p) known
      Some exp => refusedInPath (m => findExports m known) p exp
      None => [])
    (carriedPaths FullView prog)

refusedInPath : (String -> Option ModuleExports) ->
  UsePath ->
  ModuleExports ->
  List String
refusedInPath declarer (UseGroup _ members) exp =
  flatMap
    (m => match m
      UseMember t True _ _ =>
        filterMap
            (row => if snd row == t then Some (fst row) else None)
            (exp.expAbstractCtors ++ exp.expNewtypeCtors)
          ++ hiddenCtors declarer exp t
      _ => [])
    members
refusedInPath _ _ _ = []

-- The constructors of a type [t] that [exp] carries from the module that
-- declares it, when an own constructor of [exp] has the spelling of one and
-- `t(..)` on [exp] brings none.
export
hiddenCtors : (String -> Option ModuleExports) ->
  ModuleExports ->
  String ->
  List String
hiddenCtors declarer exp t
  | isSome (typeCtorsOf t exp) = []
  | otherwise = optionOr [] (do
    (d, _) <- typeDeclOf declarer exp t
    dexp <- if d == exp.modId then None else declarer d
    cs <- typeCtorsOf t dexp
    if anyList (c => omLookup c exp.ctorDeclarers == Some [exp.modId]) cs then
      Some cs
    else
      None)

ctorsOfNamedType : ModuleExports -> String -> List (String, String)
ctorsOfNamedType exp name
  | isNewtypeExport name exp = []
  | otherwise = map (c => (c, name)) (optionOr [] (typeCtorsOf name exp))

-- The spelling the aliased module knows a name by: `A.Leaf` is `Leaf` under
-- `import m as A`, and every other form binds a name under its own spelling.
-- A prefix that is not this path's alias is left alone, so a neighbouring
-- import's alias never shortens a name this path binds.
export
useBaseName : UsePath -> String -> String
useBaseName (UseAlias _ a) n = match splitOnChar '.' n
  [p, base] if p == a => base
  _ => n
useBaseName _ n = n

-- The [names] one import binds whose unaliased spelling is a member of
-- [domain], one export namespace's set, each kept under its local spelling.
-- An `export import m.*` chain grows both with depth, so membership is a set
-- lookup.
export
filterNsInSetFor : UsePath -> NameSet -> List String -> List String
filterNsInSetFor path domain names =
  filterList (n => nsHas (useBaseName path n) domain) names

-- Each name's distinct declaring modules, in first-row order, from (name,
-- declaring module) rows.
export
originsByName : List (String, String) -> OrdMap (List String)
originsByName rows = fold (m (n, d) => addProvenance m n d) omEmpty rows

-- An `export import m.*` chain grows a module's rows with its depth, so the
-- rows are folded into a map keyed by name: a list rescanned per name is cubic
-- over the chain.
addProvenance : OrdMap (List String) -> String -> String -> OrdMap (List String)
addProvenance prov n mid = match omLookup n prov
  None => omInsert n [mid] prov
  Some mids =>
    if contains mid mids then prov else omInsert n (mids ++ [mid]) prov

-- A value declaration as an export surface carries it: the declaring module,
-- the name it is declared under there, and whether it is a plain value
-- (`NsValue`) or an interface method (`NsMethod`), no other `Ns`.  The module
-- and name are its identity: an importer that reaches one declaration through
-- two paths sees one value, not two.  The declared name is part of it because
-- the local name a row is keyed under can differ from it: an importer's alias
-- (`import hub.{pick as pk}`) binds `pk` to the declaration `pick`.  A
-- re-export never renames.  The namespace is set by the declaring module's own
-- surface and no hop changes it, so a method re-exported without its
-- interface is still a method.
public export data ValueDecl = ValueDecl {
  vdModule : String,
  vdName : String,
  vdNs : Ns,
} deriving (Eq, Debug)

-- ── core's export surface ──────────────────────────────────────────────────
-- core is never in the driver's `known` list, because it is prepended to every
-- module rather than imported, so every `mid == "core"` site reads the surface here.
--
-- `coreExports` is both what the prelude puts in every module's scope without an
-- import and what a `core` use-path (`import core.{…}`, `import core as C`,
-- `export import core.{…}`) may name: core's exports, by the rule every module's are
-- built.  Code desugar generates reaches core through the same surface, under the
-- reserved alias (`ast.preludeQualified`).
export
coreExports : List Decl -> ModuleExports
coreExports preludeDecls = buildExports coreImports omEmpty "core" preludeDecls

-- The surface core itself resolves a `core` use-path against: core imports nothing.
coreImports : ModuleExports
coreImports = indexExports ModuleExports {
  modId = "core",
  expValues = [],
  expTypes = [],
  expAbstractData = [],
  expCtors = [],
  expTypeCtors = [],
  expFieldOwners = [],
  expInterfaces = [],
  expIfaceMethods = [],
  expIfaceOrigins = [],
  expTypeOrigins = [],
  expCtorOrigins = [],
  expValueOrigins = valueOrigins [],
  expEffects = [],
  expEffectOrigins = [],
  expAbstractCtors = [],
  unexportedNames = _ => [],
  abstractFields = _ => [],
  expNewtypeCtors = [],
  nameSet = nsEmpty,
  ctorTypes = niEmpty,
  ctorSet = nsEmpty,
  typeSet = nsEmpty,
  ifaceSet = nsEmpty,
  ctorDeclarers = omEmpty,
  typeDeclarers = omEmpty,
  ifaceDeclarers = omEmpty,
  labelDeclarers = omEmpty,
  ctorsByType = omEmpty,
  valueSet = nsEmpty,
  ownerSet = nsEmpty,
}

-- The names core declares and does not export.  The typechecker's schemes hold
-- them beside core's exports, so a tool that offers names to write leaves them out.
export
corePrivateNames : List Decl -> OrdMap Unit
corePrivateNames preludeDecls =
  omFromNames ((coreExports preludeDecls).unexportedNames ()) omEmpty

-- ── the export-namespace table ─────────────────────────────────────────────
-- One descriptor per `ModuleExports` export-namespace field, stating in ONE
-- place the four rules that namespace has: how to PROJECT it out of a
-- `ModuleExports`, how to build it DIRECTLY from one of this module's own
-- decls (`nsDirectOf` for the exported view, `nsFullOf` for the full view a
-- test sibling gets), and what an `export import` hop CARRIES from a source
-- module.  A tenth namespace is a tenth descriptor, not a tenth member of
-- four separate per-namespace function families.
--
-- The descriptors cannot share one `List`: `ModuleExports`' fields carry
-- three different element types (`List String`, `List (String, List String)`,
-- `List (String, String)`), so each descriptor is parameterized by its own
-- element type and the table is one contiguous BLOCK rather than one list.
--
-- `ExpNs`, not `Ns`: `frontend/ast.mdk` publishes an unrelated `Ns` (the
-- `Ident` namespace tag).
public export data ExpNs a = ExpNs {
  nsGet : ModuleExports -> List a,
  nsDirectOf : Decl -> List a,
  nsFullOf : Decl -> List a,
  nsCarry : UsePath -> ModuleExports -> List a,
}

-- An extern a module exports, by name.  The declaration of a generated name
-- (`generatedExternSpelling`) is no export: only desugar writes a reference to one,
-- and it means the runtime's own.
exportedExtern : String -> List String
exportedExtern n = if isSome (generatedExternSpelling n) then [] else [n]

-- pub DTypeSig/DExtern/DFunDef, and the binders of a pub `let rec` group.  The
-- carriage rule is the only one that adds a SECOND source beside the re-exported
-- bindings themselves: a re-exported interface carries its value-bound methods
-- too (`carriedIfaceVals`).
export
nsValues : ExpNs String
nsValues = ExpNs {
  nsGet = exp => exp.expValues,
  nsDirectOf =
    d => match d
      DTypeSig True n _ _ => [n]
      DExtern (ExternDecl { edPub = True, edName = n, ... }) => exportedExtern n
      DFunDef True n _ _ _ _ => [n]
      DLetGroup True binds => map letBindName binds
      _ => [],
  nsFullOf =
    d => match d
      DTypeSig _ n _ _ => [n]
      DExtern (ExternDecl { edName = n, ... }) => exportedExtern n
      DFunDef _ n _ _ _ _ => [n]
      DLetGroup _ binds => map letBindName binds
      _ => [],
  nsCarry = path src => carriedValuesFrom src (reexportBindings path src),
}

-- pub newtype + VisPublic/VisAbstract data & record (the type name only)
export
nsTypes : ExpNs String
nsTypes = ExpNs {
  nsGet = exp => exp.expTypes,
  nsDirectOf =
    d => match d
      DNewtype { newtypePub = True, newtypeName = n } => [n]
      DData { dataVis = VisPublic, dataName = n } => [n]
      DData { dataVis = VisAbstract, dataName = n } => [n]
      DTypeAlias { tyAliasPub = True, tyAliasName = n } => [n]
      _ => [],
  nsFullOf =
    d => match d
      DNewtype { newtypeName = n } => [n]
      DData { dataName = n } => [n]
      DTypeAlias { tyAliasName = n } => [n]
      _ => [],
  nsCarry =
    path src => localsExportedFrom src.expTypes (reexportBindings path src),
}

-- VisAbstract data & record (the type name only) — the subset of `nsTypes`
-- whose constructors exist but are withheld.  Carriage mirrors `nsTypes`:
-- abstractness travels with the type name through an `export import` facade,
-- so a facade's consumer gets the same answer the defining module would give.
-- The full view withholds no constructor, so it has no abstract type.
export
nsAbstractData : ExpNs String
nsAbstractData = ExpNs {
  nsGet = exp => exp.expAbstractData,
  nsDirectOf =
    d => match d
      DData { dataVis = VisAbstract, dataName = n } => [n]
      _ => [],
  nsFullOf = _ => [],
  nsCarry =
    path src =>
      localsExportedFrom src.expAbstractData (reexportBindings path src),
}

-- pub newtype ctor + VisPublic data ctors (VisAbstract exports NO ctors)
export
nsCtors : ExpNs String
nsCtors = ExpNs {
  nsGet = exp => exp.expCtors,
  nsDirectOf =
    d => match d
      DNewtype { newtypePub = True, newtypeCtor = con } => [con]
      DData { dataVis = VisPublic, dataCtors = vs } => map variantName vs
      _ => [],
  nsFullOf =
    d => match d
      DNewtype { newtypeCtor = con } => [con]
      DData { dataCtors = vs } => map variantName vs
      _ => [],
  nsCarry = reexportedCtors,
}

-- `expTypeCtors` is what `T(..)` expands through (`typeCtorsOf`), so a hop
-- whose carriage rule omitted this namespace would hand its consumer a type it
-- exports and no ctors to go with it — the consumer's `import facade.{T(..)}`
-- is then refused as abstract even though the facade wrote `export import
-- i.{T(..)}` (#2309).
export
nsTypeCtors : ExpNs (String, List String)
nsTypeCtors = ExpNs {
  nsGet = exp => map (r => (r.tcType, r.tcCtors)) exp.expTypeCtors,
  nsDirectOf =
    d => match d
      DNewtype { newtypePub = True, newtypeName = n, newtypeCtor = con } =>
        [(n, [con])]
      DData { dataVis = VisPublic, dataName = n, dataCtors = vs } =>
        [(n, map variantName vs)]
      _ => [],
  nsFullOf =
    d => match d
      DNewtype { newtypeName = n, newtypeCtor = con } => [(n, [con])]
      DData { dataName = n, dataCtors = vs } => [(n, map variantName vs)]
      _ => [],
  -- A hop keeps each row's declaring module (`carriedTypeCtors`).
  nsCarry = noCarry,
}

-- field owners for PUBLIC data (named-field variants) + record.
--
-- `expFieldOwners` keys each field by its owning CONSTRUCTOR
-- (`variantFieldOwners`), which equals the type name only for a self-named
-- record — so a named-field VARIANT (`data RA = Dup { dx : Int } | ACount
-- Int`) owns its fields under `Dup`.  Testing the re-exported names against
-- `expTypes` alone therefore dropped every such field at the hop, and the
-- consumer saw `Unknown field: dx` on a field that is declared (#1373).
-- `expTypes ++ expCtors` is the same domain the consumer side already accepts
-- in `ownedFieldOwners`.
export
nsFieldOwners : ExpNs (String, String)
nsFieldOwners = ExpNs {
  nsGet = exp => map ((f, (owner, _)) => (f, owner)) exp.expFieldOwners,
  nsDirectOf =
    d => match d
      DData { dataVis = VisPublic, dataCtors = vs } =>
        flatMap variantFieldOwners vs
      _ => [],
  nsFullOf =
    d => match d
      DData { dataCtors = vs } => flatMap variantFieldOwners vs
      _ => [],
  -- A hop keeps each owner's declaring module (`carriedFieldOwners`).
  nsCarry = noCarry,
}

-- Two hops that reach one record carry one row a field.
fieldOwnerKey : (String, (String, String)) -> String
fieldOwnerKey (field, owner) = "\{field} \{originKey owner}"

-- The `expFieldOwners` rows hop [path] carries from [src]: those of each constructor it
-- carries, and of a constructor spelled like its type where it carries the type.
carriedFieldOwners : UsePath -> ModuleExports -> List (String, (String, String))
carriedFieldOwners path src =
  let types =
    omFromNames (map originKey (nsTypeOrigins.nsCarry path src)) omEmpty
  let ctors = reexportedCtorKeys path src
  filterList
    ((_, owner) =>
      omHasKey (originKey owner) ctors || omHasKey (originKey owner) types)
    src.expFieldOwners

export
nsInterfaces : ExpNs String
nsInterfaces = ExpNs {
  nsGet = exp => exp.expInterfaces,
  nsDirectOf =
    d => match d
      DInterface { pub = True, name = n, ... } => [n]
      _ => [],
  nsFullOf =
    d => match d
      DInterface { name = n, ... } => [n]
      _ => [],
  nsCarry = carriedInterfaceNames,
}

-- The interface names a re-export of [src] under [path] carries.
carriedInterfaceNames : UsePath -> ModuleExports -> List String
carriedInterfaceNames path src =
  filterInSet (omFromNames src.expInterfaces omEmpty) (reexportOrigins path src)

export
nsIfaceMethods : ExpNs (String, List String)
nsIfaceMethods = ExpNs {
  nsGet = exp => exp.expIfaceMethods,
  nsDirectOf =
    d => match d
      DInterface { pub = True, name = n, methods, ... } =>
        [(n, map ifaceMethodNm methods)]
      _ => [],
  nsFullOf =
    d => match d
      DInterface { name = n, methods, ... } => [(n, map ifaceMethodNm methods)]
      _ => [],
  nsCarry = path src => ifaceMethodPairs src (carriedInterfaceNames path src),
}

-- The identity-carrying twin of `nsInterfaces`: each carried interface name
-- keeps its declaring module.  No direct rule (`buildExports` has the id).
export
nsIfaceOrigins : ExpNs (String, String)
nsIfaceOrigins = ExpNs {
  nsGet = exp => exp.expIfaceOrigins,
  nsDirectOf = _ => [],
  nsFullOf = _ => [],
  nsCarry =
    path src =>
      carriedOriginsFrom (reexportOrigins path src) src.expIfaceOrigins,
}

-- The identity-carrying twins of `nsTypes` and `nsCtors`, with the same shape
-- as `nsIfaceOrigins`.
export
nsTypeOrigins : ExpNs (String, String)
nsTypeOrigins = ExpNs {
  nsGet = exp => exp.expTypeOrigins,
  nsDirectOf = _ => [],
  nsFullOf = _ => [],
  nsCarry =
    path src => carriedOriginsFrom (reexportOrigins path src) src.expTypeOrigins,
}

export
nsCtorOrigins : ExpNs (String, String)
nsCtorOrigins = ExpNs {
  nsGet = exp => exp.expCtorOrigins,
  nsDirectOf = _ => [],
  nsFullOf = _ => [],
  nsCarry =
    path src =>
      let carried = reexportedCtorKeys path src
      filterList (o => omHasKey (originKey o) carried) src.expCtorOrigins,
}

-- The (name, declaring module) rows of `origins` whose name is among the
-- [names] a hop re-exports.
carriedOriginsFrom : List String ->
  List (String, String) ->
  List (String, String)
carriedOriginsFrom names origins =
  let carried = omFromNames names omEmpty
  filterList (o => omHasKey (fst o) carried) origins

-- The identity-carrying twin of `nsValues`: each carried value keeps every
-- declaration it names in the source module, under the local name this hop
-- re-exports it as.  Same carriage as `carriedValuesFrom`, rows for name.
nsValueOrigins : ExpNs (String, ValueDecl)
nsValueOrigins = ExpNs {
  nsGet = valueOriginRows,
  nsDirectOf = _ => [],
  nsFullOf = _ => [],
  nsCarry = path src => carriedValueOriginsFrom src (reexportBindings path src),
}

carriedValueOriginsFrom : ModuleExports ->
  List (String, String) ->
  List (String, ValueDecl)
carriedValueOriginsFrom src bindings =
  let decls = valueDeclsByName src
  let values = omFromNames src.expValues omEmpty
  let rowsOf origin local =
    map (d => (local, d)) (optionOr [] (omLookup origin decls))
  -- An interface carries its own method, not a value that shares its spelling.
  let methodRowsOf owner m =
    filterList
      ((_, d) => d.vdNs == NsMethod && d.vdModule == owner)
      (rowsOf m m)
  -- A name a wildcard source exports once per path would otherwise multiply
  -- its rows at every hop of a chain.
  dedupBy
    valueRowKey
    (flatMap
        ((o, l) => rowsOf o l)
        (filterList (b => omHasKey (fst b) values) bindings)
      ++ flatMap
        ((owner, m) => methodRowsOf owner m)
        (carriedIfaceMethods src (map fst bindings)))

valueRowKey : (String, ValueDecl) -> String
valueRowKey (local, d) = lenKey local ++ lenKey d.vdModule ++ lenKey d.vdName

-- Ordered rows and their shared lookup belong to the same module surface.
export data ValueOrigins =
  ValueOrigins (List (String, ValueDecl)) (Ref (Option (OrdMap (List ValueDecl))))

export
valueOrigins : List (String, ValueDecl) -> ValueOrigins
valueOrigins rows = ValueOrigins rows (Ref None)

export
valueOriginRows : ModuleExports -> List (String, ValueDecl)
valueOriginRows exp = match exp.expValueOrigins
  ValueOrigins rows _ => rows

-- Every distinct declaration each exported value name denotes, in surface
-- order: a hub that re-exports two declarations under one name keeps both.
export
valueDeclsByName : ModuleExports -> OrdMap (List ValueDecl)
valueDeclsByName exp = match exp.expValueOrigins
  ValueOrigins rows index => match !index
    Some found => found
    None =>
      let found =
        fold
          (m (n, d) => match omLookup n m
            Some ds => if any (== d) ds then m else omInsert n (ds ++ [d]) m
            None => omInsert n [d] m)
          omEmpty
          rows
      index := Some found
      found

-- exported effect labels (Phase 146).  A hop carries a label by the same
-- binding rule as every other namespace: a wildcard carries every exported
-- label, a member list or a single name carries the labels it names, and an
-- alias carries nothing.
export
nsEffects : ExpNs String
nsEffects = ExpNs {
  nsGet = exp => exp.expEffects,
  nsDirectOf =
    d => match d
      DEffect True n _ _ _ _ => [n]
      _ => [],
  nsFullOf =
    d => match d
      DEffect _ n _ _ _ _ => [n]
      _ => [],
  nsCarry =
    path src => match path
      UseWild _ => src.expEffects
      _ => localsExportedFrom src.expEffects (reexportBindings path src),
}

-- The identity-carrying twin of `nsEffects`: no direct rule (the declaring
-- module is supplied by `buildExports`, which has the id), and the same
-- carriage, each carried label keeping its declaring module.
nsEffectOrigins : ExpNs (String, String)
nsEffectOrigins = ExpNs {
  nsGet = exp => exp.expEffectOrigins,
  nsDirectOf = _ => [],
  nsFullOf = _ => [],
  nsCarry =
    path src => match path
      UseWild _ => src.expEffectOrigins
      _ => carriedLabels src.labelDeclarers (reexportBindings path src),
}

-- The (local, declaring module) pairs of each re-exported label a hop's
-- (origin, local) bindings name: one per module the source's surface binds the
-- label to.
carriedLabels : OrdMap (List String) ->
  List (String, String) ->
  List (String, String)
carriedLabels declarers =
  flatMap ((o, l) => map (m => (l, m)) (optionOr [] (omLookup o declarers)))

-- pub `newtype` (ctorName, typeName) pairs — the deliberately module-private
-- constructors NoExportedConstructors' import path must refuse rather than
-- silently accept (#1311).  Gated on `newtypePub` exactly like `nsCtors` /
-- `nsTypeCtors` (an unexported newtype's ctor is simply not visible to import
-- at all, same as today).
--
-- `noCarry` is the table's statement that this namespace does not cross an
-- `export import` hop: a newtype's ctor is unconditionally module-private, so
-- there is nothing for a hop to re-export.  `buildExports` therefore builds
-- this row from `directIn` alone.  The full view refuses no constructor.
export
nsNewtypeCtors : ExpNs (String, String)
nsNewtypeCtors = ExpNs {
  nsGet = exp => exp.expNewtypeCtors,
  nsDirectOf =
    d => match d
      DNewtype { newtypePub = True, newtypeName = n, newtypeCtor = con } =>
        [(con, n)]
      _ => [],
  nsFullOf = _ => [],
  nsCarry = noCarry,
}

-- (ctorName, typeName) of every `export data` (no `public`) constructor; see
-- `expAbstractCtors`.  No carriage, as for `nsNewtypeCtors`.
nsAbstractCtors : ExpNs (String, String)
nsAbstractCtors = ExpNs {
  nsGet = exp => exp.expAbstractCtors,
  nsDirectOf =
    d => match d
      DData { dataVis = VisAbstract, dataName = n, dataCtors = vs } =>
        map (v => (variantName v, n)) vs
      _ => [],
  nsFullOf = _ => [],
  nsCarry = noCarry,
}

noCarry : UsePath -> ModuleExports -> List a
noCarry _ _ = []

-- ── the table's three generic readers ──────────────────────────────────────
export
exportsIn : ExpNs a -> ModuleExports -> List a
exportsIn ns exp = ns.nsGet exp

-- One namespace's contribution from this module's OWN decls.  `scanDecls`
-- owns the `DAttrib` unwrap, so no `nsDirectOf` needs an arm for it: an
-- `@attr`-wrapped decl still declares whatever it declares.
export
directIn : ExpNs a -> List Decl -> List a
directIn ns prog = scanDecls ns.nsDirectOf prog

-- Does this ONE decl declare something in namespace `ns`?  The decl is read
-- raw: `DAttrib` is not unwrapped, so an `@attr`-wrapped decl answers False.
-- Use `directIn` on a decl list when the wrapper must be looked through.
export
declExportsIn : ExpNs a -> Decl -> Bool
declExportsIn ns d = isNonEmptyL (ns.nsDirectOf d)

-- Does this decl export constructors that `T(..)` binds?  A `newtype`'s
-- constructor is always module-private, so `DNewtype` is False.  Raw decl,
-- as for `declExportsIn`.
export
declExportsCtors : Decl -> Bool
declExportsCtors d =
  declExportsIn nsTypeCtors d && not (declExportsIn nsNewtypeCtors d)

-- The exported value names of a module's own decls: direct values plus the
-- methods of every exported interface, in decl order, `DAttrib` looked through.
export
exportedValueNames : List Decl -> List String
exportedValueNames prog = valueNamesUnder ExportedView prog

-- `exportedValueNames` under either view: the full view lists every top-level
-- value and every method of every interface the module declares.
export
valueNamesUnder : ExportView -> List Decl -> List String
valueNamesUnder view prog =
  scanDecls
    (d => ruleOf view nsValues d ++ flatMap snd (ruleOf view nsIfaceMethods d))
    prog

scanDecls : (Decl -> List a) -> List Decl -> List a
scanDecls f prog = flatMap (scanDecl f) prog

scanDecl : (Decl -> List a) -> Decl -> List a
scanDecl f (DAttrib _ d) = scanDecl f d
scanDecl f d = f d

-- ── the two views ──────────────────────────────────────────────────────────
-- What an importer sees of a module: the module's exports, or, for the
-- module's test sibling only, its whole top-level scope, the names it imports
-- included (`docs/design/TEST-SIBLING-ACCESS-DESIGN.md` §3.1).  The importer is
-- classified by the loader; this module never sees a path.
public export data ExportView = ExportedView | FullView

-- The view an importer whose test subject is [subject] gets of module [mid].
export
viewOf : Option String -> String -> ExportView
viewOf subject mid = if subject == Some mid then FullView else ExportedView

-- The test subject of importer [mid], if [mid] is a sibling.
export
subjectOf : List SiblingPair -> String -> Option String
subjectOf siblings mid =
  map (p => p.spSubject) (find (p => p.spSibling == mid) siblings)

-- The view importer [importer] gets of module [mid] under [siblings].
export
viewFor : List SiblingPair -> String -> String -> ExportView
viewFor siblings importer mid = viewOf (subjectOf siblings importer) mid

-- Whether some sibling in [siblings] sees [mid]'s full view.
export
isSubjectIn : List SiblingPair -> String -> Bool
isSubjectIn siblings mid = anyList (p => p.spSubject == mid) siblings

-- One namespace's own-decl rule under [view], for one decl and for a decl list.
ruleOf : ExportView -> ExpNs a -> Decl -> List a
ruleOf ExportedView ns d = ns.nsDirectOf d
ruleOf FullView ns d = ns.nsFullOf d

export
directUnder : ExportView -> ExpNs a -> List Decl -> List a
directUnder view ns prog = scanDecls (ruleOf view ns) prog

-- The use paths whose names a module carries under [view]: its `export
-- import`s, or every import for the full view.
export
carriedPaths : ExportView -> List Decl -> List UsePath
carriedPaths ExportedView prog = pubUsePaths prog
carriedPaths FullView prog = pubUsePaths prog ++ plainUsePaths prog

-- The rows [paths] carry, one path at a time from [rowsOf], in path order: a
-- wildcard's row whose name, by [nameOf], an explicit path settles is left out
-- (docs/spec/SHADOW-SEMANTICS.md, L10(a)).  [settles] gives the names one explicit
-- path settles in the table's namespace.  Every table that says what an `export
-- import` carries is built through this rule or through `carriedUnder`.
export
carriedRows : (r -> String) ->
  (UsePath -> List String) ->
  (UsePath -> List r) ->
  List UsePath ->
  List r
carriedRows nameOf settles rowsOf paths =
  carriedUnder (settledNames settles paths) nameOf rowsOf paths

-- The names the explicit paths among [paths] settle, for the wildcards among them.
export
settledNames : (UsePath -> List String) -> List UsePath -> OrdMap Unit
settledNames settles paths = match filterList (p => not (isWildPath p)) paths
  [] => omEmpty
  explicit =>
    if listLen explicit == listLen paths then
      omEmpty
    else
      omFromNames (flatMap settles explicit) omEmpty

-- `carriedRows` against names settled once for several tables.
export
carriedUnder : OrdMap Unit ->
  (r -> String) ->
  (UsePath -> List r) ->
  List UsePath ->
  List r
carriedUnder settled nameOf rowsOf paths
  | omSize settled == 0 = flatMap rowsOf paths
  | otherwise =
    flatMap
      (p =>
        if isWildPath p then
          filterList (r => not (omHasKey (nameOf r) settled)) (rowsOf p)
        else
          rowsOf p)
      paths

export
isWildPath : UsePath -> Bool
isWildPath (UseWild _) = True
isWildPath _ = False

-- The names an explicit path writes, whatever they denote: what it settles in a table
-- of values.  The methods an interface member brings are not written, so they settle
-- nothing.
export
namesWritten : UsePath -> List String
namesWritten (UseName ns) = match singleImportName ns
  Some n => [n]
  None => []
namesWritten (UseGroup _ members) = map useMemberLocal members
namesWritten (UseWild _ | UseAlias _ _) = []

-- A module's exported view with the supplied public interface methods bound as values.
export
buildExportsWith : ModuleExports ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  List String ->
  ModuleExports
buildExportsWith coreExp known modId prog ifaceVals =
  buildSurface ExportedView coreExp known modId prog ifaceVals

export
buildExports : ModuleExports ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ModuleExports
buildExports coreExp known modId prog =
  buildExportsWith
    coreExp
    known
    modId
    prog
    (flatMap identity (pubIfaceMethodSets prog))

-- Module [modId]'s full view.  Every method of every interface it declares is
-- bound as a value in its own scope, so the full view needs no `Env`.
export
fullExportsOf : ModuleExports ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ModuleExports
fullExportsOf coreExp known modId prog =
  buildSurface
    FullView
    coreExp
    known
    modId
    prog
    (flatMap snd (directUnder FullView nsIfaceMethods prog))

-- [known] with [subject]'s exported view replaced by its full view, for the
-- imports of its test sibling.  [subject] is the subject's id and its decls;
-- `None` leaves [known] as it is.
export
withSubjectView : ModuleExports ->
  OrdMap ModuleExports ->
  Option (String, List Decl) ->
  OrdMap ModuleExports
withSubjectView _ known None = known
withSubjectView coreExp known (Some (mid, prog)) =
  omInsert mid (fullExportsOf coreExp known mid prog) known

-- The surface of module [modId] under [view]: in every namespace each name it
-- declares there, then the names its re-exports carry.  Its own declaration
-- settles a name in the namespace it declares it in, so what it carries under
-- that spelling is no part of the surface (docs/spec/SHADOW-SEMANTICS.md, L10(a));
-- `ownSettled` states the same rule for the value ladder.  Among what it carries, an
-- explicit re-export settles a name over a wildcard one (`carriedUnder`).
buildSurface : ExportView ->
  ModuleExports ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  List String ->
  ModuleExports
buildSurface view coreExp known modId prog ifaceVals =
  let paths = carriedPaths view prog
  let sourceOf = reexportSource coreExp known
  let carriage ns path = option [] (ns.nsCarry path) (sourceOf path)
  let namedTypes = settledNames (carriage nsTypes) paths
  let namedCtors = settledNames (carriage nsCtors) paths
  let namedIfaces = settledNames (carriage nsInterfaces) paths
  let namedEffects = settledNames (carriage nsEffects) paths
  let namedValues = settledNames namesWritten paths
  let carried settled ns = carriedUnder settled identity (carriage ns) paths
  let carriedRowsOf settled ns = carriedUnder settled fst (carriage ns) paths
  let ownedHere = map (n => (n, modId))
  let values = directUnder view nsValues prog
  let types = directUnder view nsTypes prog
  let ctors = directUnder view nsCtors prog
  let ifaces = directUnder view nsInterfaces prog
  let effects = directUnder view nsEffects prog
  let ownRows =
    map (ownValueRow modId NsValue) values
      ++ map (ownValueRow modId NsMethod) ifaceVals
  let valueRows = carriedUnder namedValues fst (carriage nsValueOrigins)
  let imported = match view
    ExportedView => []
    FullView => valueRows (plainUsePaths prog)
  let newtypeCtors = directUnder view nsNewtypeCtors prog
  let ownTypes = omFromNames types omEmpty
  let ownIfaces = omFromNames ifaces omEmpty
  let ownEffects = omFromNames effects omEmpty
  -- A `newtype`'s constructor leaves its module by no import, so it settles
  -- nothing.
  let ownCtors =
    omFromNames
      (filterNotIn (omFromNames (map fst newtypeCtors) omEmpty) ctors)
      omEmpty
  indexExports ModuleExports {
    modId = modId,
    expValues = values ++ ifaceVals ++ carried namedValues nsValues,
    expTypes = types ++ filterNotIn ownTypes (carried namedTypes nsTypes),
    expAbstractData =
      directUnder view nsAbstractData prog
        ++ filterNotIn ownTypes (carried namedTypes nsAbstractData),
    expCtors = ctors ++ filterNotIn ownCtors (carried namedCtors nsCtors),
    expTypeCtors =
      map
          ((t, cs) => TypeCtors { tcType = t, tcModule = modId, tcCtors = cs })
          (directUnder view nsTypeCtors prog)
        ++ withoutCtors
          ownCtors
          (filterList
            (r => not (omHasKey r.tcType ownTypes))
            (carriedCtorRows sourceOf paths)),
    expFieldOwners =
      map ((f, c) => (f, (c, modId))) (directUnder view nsFieldOwners prog)
        ++ filterList
          ((_, (owner, _)) => not (omHasKey owner ownCtors))
          (dedupBy
            fieldOwnerKey
            (carriedUnder
              namedCtors
              (fst << snd)
              (path => option [] (carriedFieldOwners path) (sourceOf path))
              paths)),
    expInterfaces =
      ifaces ++ filterNotIn ownIfaces (carried namedIfaces nsInterfaces),
    expIfaceMethods =
      directUnder view nsIfaceMethods prog
        ++ rowsNotIn ownIfaces (carriedRowsOf namedIfaces nsIfaceMethods),
    expIfaceOrigins =
      ownedHere ifaces
        ++ rowsNotIn ownIfaces (carriedRowsOf namedIfaces nsIfaceOrigins),
    expTypeOrigins =
      ownedHere types
        ++ rowsNotIn ownTypes (carriedRowsOf namedTypes nsTypeOrigins),
    expCtorOrigins =
      ctorOriginRows
        (ownedHere ctors)
        ownCtors
        (rowsNotIn ownCtors (carriedRowsOf namedCtors nsCtorOrigins)),
    expValueOrigins =
      valueOrigins (ownSettled ownRows (valueRows (pubUsePaths prog)) imported),
    expEffects =
      effects ++ filterNotIn ownEffects (carried namedEffects nsEffects),
    expEffectOrigins =
      ownedHere effects
        ++ rowsNotIn ownEffects (carriedRowsOf namedEffects nsEffectOrigins),
    expNewtypeCtors = newtypeCtors,
    expAbstractCtors = directUnder view nsAbstractCtors prog,
    unexportedNames = _ => unexportedUnder view prog,
    abstractFields = _ => abstractFieldsUnder view prog,
    nameSet = nsEmpty,
    ctorTypes = niEmpty,
    ctorSet = nsEmpty,
    typeSet = nsEmpty,
    ifaceSet = nsEmpty,
    ctorDeclarers = omEmpty,
    typeDeclarers = omEmpty,
    ifaceDeclarers = omEmpty,
    labelDeclarers = omEmpty,
    ctorsByType = omEmpty,
    valueSet = nsEmpty,
    ownerSet = nsEmpty,
  }

-- The `T(..)` rows [paths] carry.  A wildcard's row loses the constructors an explicit
-- path settles for another declaration, and those of a type whose name an explicit path
-- settles for another; the same declaration by both paths is one (L3), so a plain
-- member beside the wildcard that carries its constructors takes none away.
carriedCtorRows : (UsePath -> Option ModuleExports) ->
  List UsePath ->
  List TypeCtors
carriedCtorRows sourceOf paths =
  let carriageOf ns path = option [] (ns.nsCarry path) (sourceOf path)
  let types = settledNames (map fst << carriageOf nsTypeOrigins) paths
  let ctors = settledNames (map fst << carriageOf nsCtorOrigins) paths
  let typeKeys = settledNames (map originKey << carriageOf nsTypeOrigins) paths
  let ctorKeys = settledNames (map originKey << carriageOf nsCtorOrigins) paths
  let unsettled names keys n declarer =
    not (omHasKey n names) || omHasKey (originKey (n, declarer)) keys
  let keptIn r =
    if unsettled types typeKeys r.tcType r.tcModule then
      withCtors (c => unsettled ctors ctorKeys c r.tcModule) r
    else
      None
  let rowsOf path =
    let rows = option [] (carriedTypeCtors path) (sourceOf path)
    if isWildPath path then filterMap keptIn rows else rows
  flatMap rowsOf paths

-- [r] with the constructors [keep] picks, or nothing when it picks none: a type with a
-- row of none would expand `T(..)` to the type alone and raise no
-- NoExportedConstructors, where the abstract-export refusal is the right answer.
withCtors : (String -> Bool) -> TypeCtors -> Option TypeCtors
withCtors keep r = match filterList keep r.tcCtors
  [] => None
  kept => Some TypeCtors { r | tcCtors = kept }

-- One key for a name declared by a module.
originKey : (String, String) -> String
originKey (n, d) = methodKey d n

filterNotIn : OrdMap Unit -> List String -> List String
filterNotIn settled names = filterList (n => not (omHasKey n settled)) names

rowsNotIn : OrdMap Unit -> List (String, a) -> List (String, a)
rowsNotIn settled rows = filterList ((n, _) => not (omHasKey n settled)) rows

-- The own constructor rows [own], then the [carried] ones.  An own `newtype`'s
-- constructor, which is not in [settled], yields to a carried constructor of its
-- spelling: no import of the module binds it.
ctorOriginRows : List (String, String) ->
  OrdMap Unit ->
  List (String, String) ->
  List (String, String)
ctorOriginRows own _ [] = own
ctorOriginRows own settled carried =
  let brought = omFromNames (map fst carried) omEmpty
  filterList ((c, _) => omHasKey c settled || not (omHasKey c brought)) own
    ++ carried

-- Carried `expTypeCtors` rows less the constructors [settled] holds: a carried
-- type's `T(..)` brings none of them.
withoutCtors : OrdMap Unit -> List TypeCtors -> List TypeCtors
withoutCtors settled = filterMap (withCtors (c => not (omHasKey c settled)))

-- The fields that [view] withholds with their constructors; see `abstractFields`.
abstractFieldsUnder : ExportView -> List Decl -> List (String, String)
abstractFieldsUnder view prog =
  let withheld =
    omFromNames (map fst (directUnder view nsAbstractCtors prog)) omEmpty
  filter
    (row => omHasKey (snd row) withheld)
    (directUnder FullView nsFieldOwners prog)

-- The names [prog] declares that [view] leaves out; see `unexportedNames`.
unexportedUnder : ExportView -> List Decl -> List String
unexportedUnder FullView _ = []
unexportedUnder ExportedView prog =
  let spaces = [nsValues, nsTypes, nsCtors, nsInterfaces, nsEffects]
  let under view = flatMap (ns => directUnder view ns prog) spaces
  let withheld =
    map fst (directUnder ExportedView nsAbstractCtors prog)
      ++ map fst (directUnder ExportedView nsNewtypeCtors prog)
  let shown = omFromNames (under ExportedView ++ withheld) omEmpty
  filter (n => not (omHasKey n shown)) (under FullView) ++ leftOutNames prog

-- The private functions the heads [prog] left out, which the one private
-- function they keep names in its body (`frontend.decl_heads.moduleHeads`):
-- none when [prog] is a module's whole declarations.  An import of one is told
-- it is declared without `export`, as when the module is read whole.
export
leftOutNames : List Decl -> List String
leftOutNames prog = flatMap namesIn prog
  where
    namesIn (DFunDef _ _ [] (ELoc site (EListLit items)) _ _)
      | site == declHeadSite = flatMap nameOf items
    namesIn _ = []
    nameOf (ELit (LString n)) = [n]
    nameOf _ = []

ownValueRow : String -> Ns -> String -> (String, ValueDecl)
ownValueRow modId ns n =
  (n, ValueDecl { vdModule = modId, vdName = n, vdNs = ns })

-- A module's own value rows, then the carried rows of every name it does not
-- declare itself.  Its own declaration settles a name: what the module carries
-- under that spelling is not part of its surface, so the next hop cannot see
-- an ambiguity the module itself does not have (`T-AMBIGUOUS-REEXPORT` in
-- `compiler/DIAGNOSTIC-CODES-DESIGN.md`).  A carried interface method survives
-- an own interface method of the same spelling: the typechecker's method
-- tables keep both and pick by type, so dropping the carried one here would
-- let an importer's bare occurrence resolve and then dispatch to it.
-- [imported] holds the rows of the plain imports a test sibling reads.  Nothing
-- re-exports those, so the subject's own declaration hides them in the sibling as
-- it does in the subject, an interface method included.
ownSettled : List (String, ValueDecl) ->
  List (String, ValueDecl) ->
  List (String, ValueDecl) ->
  List (String, ValueDecl)
ownSettled own carried imported =
  let declared = omFromNames (map fst own) omEmpty
  let ownMethods =
    omFromNames
      (map fst (filterList ((_, d) => d.vdNs == NsMethod) own))
      omEmpty
  let settled (n, d) =
    omHasKey n declared && not (d.vdNs == NsMethod && omHasKey n ownMethods)
  own
    ++ filterList (r => not (settled r)) carried
    ++ filterList ((n, _) => not (omHasKey n declared)) imported

export
pubIfaceMethodSets : List Decl -> List (List String)
pubIfaceMethodSets [] = []
pubIfaceMethodSets ((DInterface { pub = True, methods, ... }) :: rest) =
  map ifaceMethodNm methods :: pubIfaceMethodSets rest
pubIfaceMethodSets ((DAttrib _ d) :: rest) = pubIfaceMethodSets (d :: rest)
pubIfaceMethodSets (_ :: rest) = pubIfaceMethodSets rest

-- ── pub-import re-export (export import …) — mirror lib's reexport_name ──────
-- The names a pub use-path re-exports from its source module (errors suppressed
-- here — they were already reported when the module imported them), the constructors
-- a `T(..)` brings aside: those name nothing but constructors (`reexportedCtors`).
-- (ORIGIN, LOCAL) per re-exported name.  The origin is what the SOURCE module exports
-- (so it is what the membership guards below must test); the local is
-- the name THIS module re-exports it under.  A re-export cannot rename
-- (`export import m.{a as b}` is a parse error), so the two are equal here.
--
-- A whole-module alias is absent on purpose: `export import m as A` is rejected in the
-- parser.  Re-exporting `A.f` would export a name no importer could write without
-- knowing our private alias.
export
reexportBindings : UsePath -> ModuleExports -> List (String, String)
reexportBindings (UseName ns) _ =
  if listLen ns > 1 then
    let n = optionOr "" (last ns)
    [(n, n)]
  else
    []
reexportBindings (UseGroup _ members) src =
  filterMap
    (em => if emBindsCtor em then None else Some (em.emOrigin, em.emLocal))
    (flatMap (expandMemberNames src) members)
-- Deduplicated: a type and an interface may share a name in two export lists, and
-- every namespace's carriage rule tests each binding against its own list, so a
-- repeated binding is a repeated export.  A wildcard chain would then double that
-- name's copies at every hop.  Values are left out of the dedup because a value
-- name is never capitalized, so it cannot repeat a type or interface name.
reexportBindings (UseWild _) src =
  map selfBinding (src.expValues ++ dedup (src.expTypes ++ src.expInterfaces))
reexportBindings (UseAlias _ _) _ = []

-- The constructors hop [path] re-exports: the ones an import of [src] by the
-- same path binds as constructors, so a plain member and a dotted name carry
-- none and no hop carries a `newtype`'s (docs/spec/SYNTAX.md's import table).
-- An alias is no re-export form.
reexportedCtors : UsePath -> ModuleExports -> List String
reexportedCtors (UseAlias _ _) _ = []
reexportedCtors path src = boundIn NsCtor path src (pathBoundNames path src)

-- `reexportedCtors` by declaration, one `originKey` for each.
reexportedCtorKeys : UsePath -> ModuleExports -> OrdMap Unit
reexportedCtorKeys (UseAlias _ _) _ = omEmpty
reexportedCtorKeys path src =
  omFromNames
    (flatMap
      (sp => map (d => originKey (sp.spName, d)) sp.spCtorHomes)
      (pathBoundNames path src))
    omEmpty

-- The names hop [path] carries from its source's full view [full] and not from
-- the source's exported view [exported]: what a test sibling's `export import`
-- of its subject would hand on through its privilege.  A constructor the
-- subject withholds is caught in `nsCtors`, where `T(..)` on an abstract type
-- carries it only from the full view.
export
privilegedCarry : ModuleExports -> ModuleExports -> UsePath -> List String
privilegedCarry exported full path =
  dedup
    (flatMap
      (ns => carriedOnlyBy ns exported full path)
      [nsValues, nsTypes, nsCtors, nsInterfaces, nsEffects])

carriedOnlyBy : ExpNs String ->
  ModuleExports ->
  ModuleExports ->
  UsePath ->
  List String
carriedOnlyBy ns exported full path =
  let viaExports = omFromNames (ns.nsCarry path exported) omEmpty
  filterList (n => not (omHasKey n viaExports)) (ns.nsCarry path full)

-- the LOCAL names whose ORIGIN is one of `origins` (the source module's export list of
-- the relevant kind).  This is the aliased form of `filterInSet`.
localsExportedFrom : List String -> List (String, String) -> List String
localsExportedFrom origins bindings =
  -- #925: `origins` is the source module's export list, which GROWS with re-export
  -- depth; the old per-binding `contains` was O(len) each → O(depth^2) per module,
  -- cubic over an `export import m.*` chain.  Build the membership set once and test
  -- with `omHasKey` (uncounted, O(log len)) — same kept locals, same order.
  let dom = omFromNames origins omEmpty
  map snd (filterList (b => omHasKey (fst b) dom) bindings)

-- `nsValues`' carriage rule, given the hop's own (origin, local) bindings: the
-- re-exported locals the source module exports as values, plus the
-- value-bound methods of every interface the hop carries.
carriedValuesFrom : ModuleExports -> List (String, String) -> List String
carriedValuesFrom src bindings =
  localsExportedFrom src.expValues bindings
    ++ carriedIfaceVals src (map fst bindings)

-- The value-bound methods of every interface among `origins`, in order.  The
-- membership sets are built once per hop, because the source's export lists
-- grow with re-export depth, and the value set only when an interface is
-- carried at all.
carriedIfaceVals : ModuleExports -> List String -> List String
carriedIfaceVals src origins = map snd (carriedIfaceMethods src origins)

-- `carriedIfaceVals` with the module that declares each method's interface.
-- An interface the source lists without an origin is the source's own.  A method
-- whose spelling the source's surface gives to another declaration is not carried:
-- the source's own value settles it there.
carriedIfaceMethods : ModuleExports -> List String -> List (String, String)
carriedIfaceMethods src origins =
  match filterInSet (omFromNames src.expInterfaces omEmpty) origins
    [] => []
    carried =>
      let methods =
        omFromNames
          (filterMap
            ((n, d) =>
              if d.vdNs == NsMethod then
                Some (methodKey d.vdModule n)
              else
                None)
            (valueOriginRows src))
          omEmpty
      let owners = omFromPairs (reverseL src.expIfaceOrigins) omEmpty
      flatMap
        (i =>
          let owner = optionOr src.modId (omLookup i owners)
          filterMap
            (m =>
              if omHasKey (methodKey owner m) methods then
                Some (owner, m)
              else
                None)
            (ifaceMethodsOf i src.expIfaceMethods))
        carried

-- One key for a method of module [owner]; no module id or name holds a space.
methodKey : String -> String -> String
methodKey owner m = "\{owner} \{m}"

-- The `expTypeCtors` rows hop [path] carries from [src]: per re-exported type, the
-- constructors of it the hop carries.  A type whose constructors it does not carry
-- (a plain `T` member) has no row.
carriedTypeCtors : UsePath -> ModuleExports -> List TypeCtors
carriedTypeCtors path src =
  let types = omFromNames (reexportOrigins path src) omEmpty
  let carried = reexportedCtorKeys path src
  src.expTypeCtors
    |> filterList (r => omHasKey r.tcType types)
    |> filterMap (r =>
      withCtors (c => omHasKey (originKey (c, r.tcModule)) carried) r)

-- Interfaces / types / ctors / field owners key off the ORIGIN name: only a VALUE
-- member can carry an alias (parser-enforced), so for these kinds origin == local and
-- the origin list is exactly the old behaviour.  Keying an interface by an alias would
-- be unsound anyway — impl coherence is resolved on the real interface name globally.
reexportOrigins : UsePath -> ModuleExports -> List String
reexportOrigins path src = map fst (reexportBindings path src)

ifaceMethodPairs : ModuleExports -> List String -> List (String, List String)
ifaceMethodPairs _ [] = []
ifaceMethodPairs src (i :: rest) =
  (i, ifaceMethodsOf i src.expIfaceMethods) :: ifaceMethodPairs src rest

-- The surface a carried use-path reads, `None` for an unknown module.
--
-- `core` resolves against `coreExp`, NOT against `known`: core is the IMPLICIT
-- prelude, so it is prepended to every module rather than imported, and it never
-- appears in the driver's `known` list.  An answer of `None` for it would silently
-- drop every name an `export import core.{…}` names —
-- so `stdlib/list.mdk`'s `export import core.{Filterable, filter, filterMap}`
-- re-exports NOTHING and `import list.{filter}` fails with "Module 'list' has no
-- exported name 'filter'", while `medaka check stdlib/list.mdk` stays clean.
reexportSource : ModuleExports ->
  OrdMap ModuleExports ->
  UsePath ->
  Option ModuleExports
reexportSource coreExp known path = match useModId path
  "core" => Some coreExp
  mid => findExports mid known
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "bareDecl" false) (mem "SiblingPair" true) (mem "variantName" false) (mem "letBindName" false) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "IfaceMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ns" true) (mem "qualifiedLocal" false) (mem "Expr" true) (mem "Lit" true) (mem "declHeadSite" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "niLookup" false) (mem "nsEmpty" false) (mem "nsFromNames" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omSize" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "generatedExternSpelling" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "initList" false) (mem "joinDot" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "selfBinding" false) (mem "splitOnChar" false))))
(DTypeSig true "ifaceMethodsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceMethodsOf" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodsOf" ((PVar "iface") (PCons (PTuple (PVar "i") (PVar "ms")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "iface")) (EVar "ms") (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "iface")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dataRecordNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dataRecordNames" ((PList)) (EListLit))
(DFunDef false "dataRecordNames" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "dataRecordNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "dataRecordNames") (EVar "rest")))
(DTypeSig true "effectNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effectNames" ((PList)) (EListLit))
(DFunDef false "effectNames" ((PCons (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "effectNames") (EVar "rest"))))
(DFunDef false "effectNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "effectNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "effectNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "effectNames") (EVar "rest")))
(DTypeSig true "ctorNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ctorNames" ((PList)) (EListLit))
(DFunDef false "ctorNames" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs")) (EApp (EVar "ctorNames") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) (PVar "rest"))) (EBinOp "::" (EVar "con") (EApp (EVar "ctorNames") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "ctorNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "ctorNames") (EVar "rest")))
(DTypeSig true "ifaceMethodNm" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodNm" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "interfaceList" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "interfaceList" ((PList)) (EListLit))
(DFunDef false "interfaceList" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "ifaceMethodNm")) (EVar "methods"))) (EApp (EVar "interfaceList") (EVar "rest"))))
(DFunDef false "interfaceList" ((PCons PWild (PVar "rest"))) (EApp (EVar "interfaceList") (EVar "rest")))
(DTypeSig true "fieldOwnersOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "fieldOwnersOf" ((PList)) (EListLit))
(DFunDef false "fieldOwnersOf" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "variantFieldOwners")) (EVar "vs")) (EApp (EVar "fieldOwnersOf") (EVar "rest"))))
(DFunDef false "fieldOwnersOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "fieldOwnersOf") (EVar "rest")))
(DTypeSig false "recordFieldOwner" (TyFun (TyCon "String") (TyFun (TyCon "Field") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "recordFieldOwner" ((PVar "owner") (PCon "Field" (PVar "fname") PWild)) (ETuple (EVar "fname") (EVar "owner")))
(DTypeSig false "variantFieldOwners" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "variantFieldOwners" ((PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EVar "map") (EApp (EVar "recordFieldOwner") (EVar "cname"))) (EVar "fs")))
(DFunDef false "variantFieldOwners" ((PCon "Variant" PWild (PCon "ConPos" PWild))) (EListLit))
(DTypeSig true "useModId" (TyFun (TyCon "UsePath") (TyCon "String")))
(DFunDef false "useModId" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "joinDot") (EApp (EVar "initList") (EVar "ns"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EVar "ns")))))
(DFunDef false "useModId" ((PCon "UseGroup" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModId" ((PCon "UseWild" (PVar "ns"))) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModId" ((PCon "UseAlias" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DTypeSig true "importPathOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "UsePath"))))
(DFunDef false "importPathOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig true "useModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleIds" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "declUseIds")) (EVar "prog")))
(DTypeSig true "declUseIds" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declUseIds" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "declUseIds" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declUseIds") (EVar "d")))
(DFunDef false "declUseIds" (PWild) (EListLit))
(DTypeSig true "explicitOverWild" (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyVar "r") (TyCon "Bool")) (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "explicitOverWild" ((PVar "nameOf") (PVar "binds") (PVar "rowsOf") (PVar "prog")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "writtenImportsOf") (EVar "prog"))) (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoLet false false (PVar "perUse") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EApp (EVar "forms") (EVar "d")) (EApp (EVar "rowsOf") (EVar "d"))))) (EVar "decls"))) (DoLet false false (PVar "explicit") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "form") (PVar "rows"))) (EIf (EBinOp "==" (EVar "form") (EVar "ExplicitImport")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "binds")) (EVar "rows")))) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "perUse"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "dropShadowedWild") (EVar "explicit")) (EVar "nameOf"))) (EVar "perUse")))))
(DTypeSig true "explicitImportNames" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "explicitImportNames" ((PVar "namesOf") (PVar "decls")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EIf (EBinOp "==" (EApp (EVar "forms") (EVar "d")) (EVar "ExplicitImport")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EVar "d"))) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "decls")))))
(DTypeSig true "withoutShadowedWild" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "withoutShadowedWild" ((PVar "explicit") (PVar "nameOf") (PVar "rowsOf") (PVar "decls")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "dropShadowedWild") (EVar "explicit")) (EVar "nameOf")) (ETuple (EApp (EVar "forms") (EVar "d")) (EApp (EVar "rowsOf") (EVar "d")))))) (EApp (EVar "writtenImportsOf") (EVar "decls"))))))
(DTypeSig false "dropShadowedWild" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyTuple (TyCon "ImportForm") (TyApp (TyCon "List") (TyVar "r"))) (TyApp (TyCon "List") (TyVar "r"))))))
(DFunDef false "dropShadowedWild" ((PVar "explicit") (PVar "nameOf") (PTuple (PVar "form") (PVar "rows"))) (EIf (EBinOp "==" (EVar "form") (EVar "WildImport")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "r"))) (EVar "explicit"))))) (EVar "rows")) (EVar "rows")))
(DData Private "ImportForm" () ((variant "ExplicitImport" (ConPos)) (variant "WildImport" (ConPos)) (variant "NoBareImport" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ExplicitImport") (PCon "ExplicitImport")) () (EVar "True")) (arm (PTuple (PCon "WildImport") (PCon "WildImport")) () (EVar "True")) (arm (PTuple (PCon "NoBareImport") (PCon "NoBareImport")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "importFormsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "ImportForm"))))
(DFunDef false "importFormsOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "aliasImportSites") (EVar "decls"))) (DoExpr (ELam ((PVar "d")) (EApp (EApp (EVar "importFormIn") (EVar "sites")) (EVar "d"))))))
(DTypeSig false "importFormIn" (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "Decl") (TyCon "ImportForm"))))
(DFunDef false "importFormIn" ((PVar "sites") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importFormIn") (EVar "sites")) (EVar "d")))
(DFunDef false "importFormIn" (PWild (PCon "DUse" PWild (PCon "UseWild" PWild) PWild)) (EVar "WildImport"))
(DFunDef false "importFormIn" (PWild (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild)) (EVar "NoBareImport"))
(DFunDef false "importFormIn" ((PVar "sites") (PAs "d" (PCon "DUse" PWild PWild PWild))) (EIf (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d")) (EVar "NoBareImport") (EVar "ExplicitImport")))
(DFunDef false "importFormIn" (PWild PWild) (EVar "NoBareImport"))
(DTypeSig true "writtenImportsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "writtenImportsOf" ((PVar "prog")) (EMatch (EApp (EVar "aliasImportSites") (EVar "prog")) (arm (PList) () (EVar "prog")) (arm (PVar "sites") () (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d"))))) (EVar "prog")))))
(DData Public "AliasSite" () ((variant "AliasSite" (ConNamed (field "asQuals" (TyApp (TyCon "List") (TyCon "String"))) (field "asAlias" (TyCon "String")) (field "asLoc" (TyCon "Loc"))))) ())
(DTypeSig true "aliasImportSites" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "AliasSite"))))
(DFunDef false "aliasImportSites" ((PList)) (EListLit))
(DFunDef false "aliasImportSites" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "aliasImportSites") (EListLit (EVar "d"))) (EApp (EVar "aliasImportSites") (EVar "rest"))))
(DFunDef false "aliasImportSites" ((PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "quals") (PVar "alias")) (PVar "loc")) (PVar "rest"))) (EBinOp "::" (ERecordCreate "AliasSite" ((fa "asQuals" (EVar "quals")) (fa "asAlias" (EVar "alias")) (fa "asLoc" (EVar "loc")))) (EApp (EVar "aliasImportSites") (EVar "rest"))))
(DFunDef false "aliasImportSites" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasImportSites") (EVar "rest")))
(DTypeSig false "isAliasMethodImport" (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "isAliasMethodImport" ((PVar "sites") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d")))
(DFunDef false "isAliasMethodImport" ((PVar "sites") (PCon "DUse" PWild (PCon "UseGroup" (PVar "quals") PWild) (PVar "loc"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "asQuals") (EVar "quals")) (EBinOp "==" (EApp (EVar "aliasMethodLoc") (EFieldAccess (EVar "s") "asLoc")) (EVar "loc"))))) (EVar "sites")))
(DFunDef false "isAliasMethodImport" (PWild PWild) (EVar "False"))
(DTypeSig true "aliasMethodLoc" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "aliasMethodLoc" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<typecheck:alias-method>"))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DFunDef false "aliasMethodLoc" ((PVar "loc")) (EVar "loc"))
(DData Public "TypeCtors" () ((variant "TypeCtors" (ConNamed (field "tcType" (TyCon "String")) (field "tcModule" (TyCon "String")) (field "tcCtors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "TypeCtors")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TypeCtors" ((rf "tcType" (PVar "$der$a0")) (rf "tcModule" (PVar "$der$a1")) (rf "tcCtors" (PVar "$der$a2"))) false) (PRec "TypeCtors" ((rf "tcType" (PVar "$der$b0")) (rf "tcModule" (PVar "$der$b1")) (rf "tcCtors" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "TypeCtors")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TypeCtors" ((rf "tcType" (PVar "$der$a0")) (rf "tcModule" (PVar "$der$a1")) (rf "tcCtors" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeCtors {")) (ELit (LString " tcType = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tcModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tcCtors = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "ModuleExports" () ((variant "ModuleExports" (ConNamed (field "modId" (TyCon "String")) (field "expValues" (TyApp (TyCon "List") (TyCon "String"))) (field "expTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "expAbstractData" (TyApp (TyCon "List") (TyCon "String"))) (field "expCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "expTypeCtors" (TyApp (TyCon "List") (TyCon "TypeCtors"))) (field "expFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "expInterfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "expIfaceMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "expIfaceOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expTypeOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expCtorOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expValueOrigins" (TyCon "ValueOrigins")) (field "expEffects" (TyApp (TyCon "List") (TyCon "String"))) (field "expEffectOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expNewtypeCtors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expAbstractCtors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "unexportedNames" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))) (field "abstractFields" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "nameSet" (TyCon "NameSet")) (field "ctorTypes" (TyApp (TyCon "NameIndex") (TyCon "String"))) (field "ctorSet" (TyCon "NameSet")) (field "typeSet" (TyCon "NameSet")) (field "ifaceSet" (TyCon "NameSet")) (field "ctorDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "typeDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "labelDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ctorsByType" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "valueSet" (TyCon "NameSet")) (field "ownerSet" (TyCon "NameSet"))))) ())
(DTypeSig true "filterInSet" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterInSet" (PWild (PList)) (EListLit))
(DFunDef false "filterInSet" ((PVar "domain") (PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "domain")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "filterInSet") (EVar "domain")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterInSet") (EVar "domain")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "findExports" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyApp (TyCon "Option") (TyCon "ModuleExports")))))
(DFunDef false "findExports" ((PVar "mid") (PVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "known")))
(DTypeSig true "isPubExp" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPubExp" ((PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "nameSet")))
(DTypeSig false "indexExports" (TyFun (TyCon "ModuleExports") (TyCon "ModuleExports")))
(DFunDef false "indexExports" ((PVar "exp")) (ERecordUpdate (EVar "exp") ((fa "nameSet" (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expCtors")) (EFieldAccess (EVar "exp") "expInterfaces")) (EFieldAccess (EVar "exp") "expEffects")))) (fa "ctorTypes" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EFieldAccess (EVar "r") "tcType")))) (EFieldAccess (EVar "r") "tcCtors")))) (EApp (EApp (EVar "newtypesLast") (EVar "exp")) (EFieldAccess (EVar "exp") "expTypeCtors")))))) (fa "ctorSet" (EApp (EVar "nsFromNames") (EApp (EVar "importableCtors") (EVar "exp")))) (fa "typeSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expTypes"))) (fa "ifaceSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expInterfaces"))) (fa "ctorDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expCtorOrigins"))) (fa "typeDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expTypeOrigins"))) (fa "ifaceDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expIfaceOrigins"))) (fa "labelDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expEffectOrigins"))) (fa "ctorsByType" (EApp (EVar "groupedCtors") (EFieldAccess (EVar "exp") "expTypeCtors"))) (fa "valueSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expValues"))) (fa "ownerSet" (EApp (EVar "nsFromNames") (EBinOp "++" (EFieldAccess (EVar "exp") "expTypes") (EFieldAccess (EVar "exp") "expCtors")))))))
(DTypeSig false "newtypesLast" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "newtypesLast" ((PVar "exp") (PVar "rows")) (EMatch (EFieldAccess (EVar "exp") "expNewtypeCtors") (arm (PList) () (EVar "rows")) (arm PWild () (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "isNewtypeExport") (EFieldAccess (EVar "r") "tcType")) (EVar "exp"))))) (EVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "isNewtypeExport") (EFieldAccess (EVar "r") "tcType")) (EVar "exp")))) (EVar "rows"))))))
(DTypeSig true "typeCtorsOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typeCtorsOf" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "fst"))) (EApp (EApp (EVar "typeCtorHomesOf") (EVar "name")) (EVar "exp"))))
(DTypeSig false "typeCtorHomesOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "typeCtorHomesOf" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorsByType")))
(DTypeSig false "groupedCtors" (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "groupedCtors" ((PVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "r")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "tcType")) (EVar "m")) (arm (PCon "Some" (PVar "held")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "tcType")) (EApp (EApp (EVar "withHomes") (EVar "r")) (EVar "held"))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "tcType")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EListLit (EFieldAccess (EVar "r") "tcModule"))))) (EFieldAccess (EVar "r") "tcCtors"))) (EVar "m")))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "withHomes" (TyFun (TyCon "TypeCtors") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withHomes" ((PVar "r") (PVar "held")) (EBlock (DoLet false false (PVar "brought") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "r") "tcCtors")) (EVar "omEmpty"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "held"))) (EVar "omEmpty"))) (DoLet false false (PVar "home") (EFieldAccess (EVar "r") "tcModule")) (DoLet false true (PVar "added") (ELam ((PTuple (PVar "c") (PVar "homes"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "brought")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "home")) (EVar "homes")))) (ETuple (EVar "c") (EBinOp "++" (EVar "homes") (EListLit (EVar "home")))) (ETuple (EVar "c") (EVar "homes"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "added")) (EVar "held")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EListLit (EVar "home"))))) (EApp (EApp (EVar "filterNotIn") (EVar "known")) (EFieldAccess (EVar "r") "tcCtors")))))))
(DData Public "TypeDeclKind" () ((variant "DeclData" (ConPos)) (variant "DeclAbstractData" (ConPos)) (variant "DeclNewtype" (ConPos)) (variant "DeclAlias" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TypeDeclKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclData") (PCon "DeclData")) () (EVar "True")) (arm (PTuple (PCon "DeclAbstractData") (PCon "DeclAbstractData")) () (EVar "True")) (arm (PTuple (PCon "DeclNewtype") (PCon "DeclNewtype")) () (EVar "True")) (arm (PTuple (PCon "DeclAlias") (PCon "DeclAlias")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "TypeDeclKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclData") () (ELit (LString "DeclData"))) (arm (PCon "DeclAbstractData") () (ELit (LString "DeclAbstractData"))) (arm (PCon "DeclNewtype") () (ELit (LString "DeclNewtype"))) (arm (PCon "DeclAlias") () (ELit (LString "DeclAlias")))))))
(DTypeSig true "typeDeclOf" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TypeDeclKind")))))))
(DFunDef false "typeDeclOf" ((PVar "declarer") (PVar "exp") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expTypeOrigins"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "exp")) (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EVar "Some") (ETuple (EVar "d") (EApp (EApp (EVar "declKindIn") (EVar "name")) (EVar "dexp")))))))))
(DTypeSig false "declKindIn" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "TypeDeclKind"))))
(DFunDef false "declKindIn" ((PVar "name") (PVar "dexp")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "dexp")) (EVar "DeclNewtype") (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "dexp") "expAbstractData")) (EVar "DeclAbstractData") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "dexp"))) (EVar "DeclData") (EIf (EVar "otherwise") (EVar "DeclAlias") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "typeOfCtor" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "typeOfCtor" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorTypes")))
(DTypeSig true "ctorHomesOn" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorHomesOn" ((PVar "declarer") (PVar "exp") (PVar "name")) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "exp")) (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeOfCtor") (EVar "name")) (EVar "dexp"))) (ELam ((PVar "t")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "t")) (EVar "dexp")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "d") (EVar "t")))))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorDeclarers")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "newtypeTypeOfCtor" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "newtypeTypeOfCtor" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expNewtypeCtors")))
(DTypeSig true "isNewtypeExport" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "Bool"))))
(DFunDef false "isNewtypeExport" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "exp") "expNewtypeCtors"))))
(DTypeSig true "bindsNonCtorExport" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bindsNonCtorExport" ((PVar "exp") (PVar "name")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "typeSet")) (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ifaceSet"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "exp") "labelDeclarers"))))
(DTypeSig true "pubUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "pubUsePaths" ((PVar "decls")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pubUsesLocated") (EVar "decls"))))
(DTypeSig true "pubUsesLocated" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc")))))
(DFunDef false "pubUsesLocated" () (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "True") (PVar "path") (PVar "loc")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "loc")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "plainUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "plainUsePaths" ((PVar "decls")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseAlias" PWild PWild) PWild) () (EVar "None")) (arm (PCon "DUse" (PCon "False") (PVar "path") PWild) () (EApp (EVar "Some") (EApp (EVar "unrenamedPath") (EVar "path")))) (arm PWild () (EVar "None"))))) (EApp (EVar "writtenImportsOf") (EVar "decls"))))
(DTypeSig false "unrenamedPath" (TyFun (TyCon "UsePath") (TyCon "UsePath")))
(DFunDef false "unrenamedPath" ((PCon "UseGroup" (PVar "ns") (PVar "members"))) (EApp (EApp (EVar "UseGroup") (EVar "ns")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EApp (EVar "useMemberName") (EVar "m"))))) (EVar "members"))))
(DFunDef false "unrenamedPath" ((PVar "path")) (EVar "path"))
(DTypeSig true "useMemberName" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberName" ((PCon "UseMember" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Public "ExpandedMember" () ((variant "ExpandedMember" (ConNamed (field "emOrigin" (TyCon "String")) (field "emLocal" (TyCon "String")) (field "emLoc" (TyCon "Loc")) (field "emCtorHomes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Spelling" () ((variant "Spelling" (ConNamed (field "spName" (TyCon "String")) (field "spCtorHomes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Spelling")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Spelling" ((rf "spName" (PVar "$der$a0")) (rf "spCtorHomes" (PVar "$der$a1"))) false) (PRec "Spelling" ((rf "spName" (PVar "$der$b0")) (rf "spCtorHomes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Spelling")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Spelling" ((rf "spName" (PVar "$der$a0")) (rf "spCtorHomes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Spelling {")) (ELit (LString " spName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", spCtorHomes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emBindsCtor" (TyFun (TyCon "ExpandedMember") (TyCon "Bool")))
(DFunDef false "emBindsCtor" ((PVar "em")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "em") "emCtorHomes")))
(DTypeSig true "spBindsCtor" (TyFun (TyCon "Spelling") (TyCon "Bool")))
(DFunDef false "spBindsCtor" ((PVar "sp")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "sp") "spCtorHomes")))
(DTypeSig false "memberEntry" (TyFun (TyCon "UseMember") (TyCon "ExpandedMember")))
(DFunDef false "memberEntry" ((PAs "m" (PCon "UseMember" (PVar "name") PWild (PVar "loc") PWild))) (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "name")) (fa "emLocal" (EApp (EVar "useMemberLocal") (EVar "m"))) (fa "emLoc" (EVar "loc")) (fa "emCtorHomes" (EListLit)))))
(DTypeSig false "ctorEntry" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ExpandedMember"))))
(DFunDef false "ctorEntry" ((PVar "loc") (PTuple (PVar "c") (PVar "homes"))) (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "c")) (fa "emLocal" (EVar "c")) (fa "emLoc" (EVar "loc")) (fa "emCtorHomes" (EVar "homes")))))
(DTypeSig true "expandMemberNames" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "ExpandedMember")))))
(DFunDef false "expandMemberNames" ((PVar "exp") (PAs "m" (PCon "UseMember" (PVar "name") (PCon "False") PWild PWild))) (EIf (EApp (EApp (EVar "bindsNonCtorExport") (EVar "exp")) (EVar "name")) (EListLit (EApp (EVar "memberEntry") (EVar "m"))) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expAbstractCtors")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (EApp (EVar "memberEntry") (EVar "m"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "expandMemberNames" ((PVar "exp") (PAs "m" (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") PWild))) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit (EApp (EVar "memberEntry") (EVar "m"))) (EIf (EApp (EApp (EVar "isLabelOnly") (EVar "name")) (EVar "exp")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorHomesOf") (EVar "name")) (EVar "exp")))) (DoLet false false (PVar "spelled") (EIf (EBinOp "&&" (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "fst") (EVar "c")) (EVar "name")))) (EVar "ctors")))) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "ctorHomes") (EVar "exp")) (EVar "name")))) (EListLit))) (DoExpr (EBinOp "::" (EApp (EVar "memberEntry") (EVar "m")) (EApp (EApp (EVar "map") (EApp (EVar "ctorEntry") (EVar "loc"))) (EBinOp "++" (EVar "spelled") (EVar "ctors")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ctorHomes" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorHomes" ((PVar "exp") (PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit (EFieldAccess (EVar "exp") "modId"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorDeclarers"))))
(DTypeSig true "isLabelOnly" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "Bool"))))
(DFunDef false "isLabelOnly" ((PVar "name") (PVar "exp")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "exp") "labelDeclarers")) (EApp (EVar "not") (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "typeSet")))))
(DTypeSig true "singleImportName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "singleImportName" ((PVar "ns")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "last") (EVar "ns")) (EVar "None")))
(DTypeSig true "pathBoundNames" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "Spelling")))))
(DFunDef false "pathBoundNames" ((PCon "UseName" (PVar "ns")) PWild) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (EApp (EApp (EVar "Spelling") (EVar "n")) (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "pathBoundNames" ((PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EVar "map") (ELam ((PVar "em")) (EApp (EApp (EVar "Spelling") (EFieldAccess (EVar "em") "emLocal")) (EFieldAccess (EVar "em") "emCtorHomes")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members"))))
(DFunDef false "pathBoundNames" ((PCon "UseWild" PWild) (PVar "exp")) (EApp (EVar "wildBoundNames") (EVar "exp")))
(DFunDef false "pathBoundNames" ((PCon "UseAlias" PWild (PVar "a")) (PVar "exp")) (EApp (EApp (EVar "map") (ELam ((PVar "sp")) (EApp (EApp (EVar "Spelling") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EFieldAccess (EVar "sp") "spName"))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EApp (EVar "wildBoundNames") (EVar "exp"))))
(DTypeSig false "wildBoundNames" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "Spelling"))))
(DFunDef false "wildBoundNames" ((PVar "exp")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Spelling") (EVar "n")) (EListLit)))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expInterfaces"))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Spelling") (EVar "c")) (EApp (EApp (EVar "ctorHomes") (EVar "exp")) (EVar "c"))))) (EApp (EVar "importableCtors") (EVar "exp")))))
(DTypeSig false "importableCtors" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importableCtors" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expNewtypeCtors") (arm (PList) () (EFieldAccess (EVar "exp") "expCtors")) (arm (PVar "newtypes") () (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "/=" (EVar "d") (EFieldAccess (EVar "exp") "modId")))) (EFieldAccess (EVar "exp") "expCtorOrigins")))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "newtypes"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "own"))) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "carried"))))) (EFieldAccess (EVar "exp") "expCtors"))))))))
(DTypeSig true "boundIn" (TyFun (TyCon "Ns") (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "boundIn" ((PCon "NsCtor") PWild PWild (PVar "bound")) (EApp (EApp (EVar "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EApp (EApp (EVar "filterList") (EVar "spBindsCtor")) (EVar "bound"))))
(DFunDef false "boundIn" ((PCon "NsType") (PVar "path") (PVar "exp") (PVar "bound")) (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "typeSet")) (EApp (EVar "plainSpellings") (EVar "bound"))))
(DFunDef false "boundIn" ((PCon "NsIface") (PVar "path") (PVar "exp") (PVar "bound")) (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "ifaceSet")) (EApp (EVar "plainSpellings") (EVar "bound"))))
(DFunDef false "boundIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig true "plainSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plainSpellings" () (EApp (EVar "filterMap") (ELam ((PVar "sp")) (EIf (EApp (EVar "spBindsCtor") (EVar "sp")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "sp") "spName"))))))
(DTypeSig true "typeOnlyCtorRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "typeOnlyCtorRows" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "p"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "c") (PVar "t"))) (ETuple (EVar "c") (ETuple (EApp (EVar "useModId") (EVar "p")) (EVar "t"))))) (EApp (EApp (EVar "typeOnlyCtors") (EVar "p")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "carriedPaths") (EVar "FullView")) (EVar "prog"))))
(DTypeSig true "typeOnlyCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "typeOnlyCtors" ((PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "UseMember" (PVar "name") (PCon "False") PWild PWild) () (EApp (EApp (EVar "ctorsOfNamedType") (EVar "exp")) (EVar "name"))) (arm PWild () (EListLit))))) (EVar "members")))
(DFunDef false "typeOnlyCtors" ((PCon "UseName" (PVar "ns")) (PVar "exp")) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "ctorsOfNamedType") (EVar "exp")) (EVar "name"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "typeOnlyCtors" (PWild PWild) (EListLit))
(DTypeSig true "refusedAbstractCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refusedAbstractCtors" ((PVar "known") (PVar "prog")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "p"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "refusedInPath") (ELam ((PVar "m")) (EApp (EApp (EVar "findExports") (EVar "m")) (EVar "known")))) (EVar "p")) (EVar "exp"))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "carriedPaths") (EVar "FullView")) (EVar "prog"))))
(DTypeSig false "refusedInPath" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "refusedInPath" ((PVar "declarer") (PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "UseMember" (PVar "t") (PCon "True") PWild PWild) () (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "snd") (EVar "row")) (EVar "t")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "row"))) (EVar "None")))) (EBinOp "++" (EFieldAccess (EVar "exp") "expAbstractCtors") (EFieldAccess (EVar "exp") "expNewtypeCtors"))) (EApp (EApp (EApp (EVar "hiddenCtors") (EVar "declarer")) (EVar "exp")) (EVar "t")))) (arm PWild () (EListLit))))) (EVar "members")))
(DFunDef false "refusedInPath" (PWild PWild PWild) (EListLit))
(DTypeSig true "hiddenCtors" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "hiddenCtors" ((PVar "declarer") (PVar "exp") (PVar "t")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "exp"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "typeDeclOf") (EVar "declarer")) (EVar "exp")) (EVar "t"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "d") PWild) () (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EVar "None") (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "dexp"))) (ELam ((PVar "cs")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "exp") "ctorDeclarers")) (EApp (EVar "Some") (EListLit (EFieldAccess (EVar "exp") "modId")))))) (EVar "cs")) (EApp (EVar "Some") (EVar "cs")) (EVar "None"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ctorsOfNamedType" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorsOfNamedType" ((PVar "exp") (PVar "name")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EVar "name")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "exp")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "useBaseName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "useBaseName" ((PCon "UseAlias" PWild (PVar "a")) (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "p") (PVar "base")) ((GBool (EBinOp "==" (EVar "p") (EVar "a")))) (EVar "base")) (arm PWild () (EVar "n"))))
(DFunDef false "useBaseName" (PWild (PVar "n")) (EVar "n"))
(DTypeSig true "filterNsInSetFor" (TyFun (TyCon "UsePath") (TyFun (TyCon "NameSet") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filterNsInSetFor" ((PVar "path") (PVar "domain") (PVar "names")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "nsHas") (EApp (EApp (EVar "useBaseName") (EVar "path")) (EVar "n"))) (EVar "domain")))) (EVar "names")))
(DTypeSig true "originsByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "originsByName" ((PVar "rows")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EApp (EApp (EApp (EVar "addProvenance") (EVar "m")) (EVar "n")) (EVar "d")))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "addProvenance" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addProvenance" ((PVar "prov") (PVar "n") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "prov")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "mid"))) (EVar "prov"))) (arm (PCon "Some" (PVar "mids")) () (EIf (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "mids")) (EVar "prov") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "mids") (EListLit (EVar "mid")))) (EVar "prov"))))))
(DData Public "ValueDecl" () ((variant "ValueDecl" (ConNamed (field "vdModule" (TyCon "String")) (field "vdName" (TyCon "String")) (field "vdNs" (TyCon "Ns"))))) ())
(DImpl true "Eq" ((TyCon "ValueDecl")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$a0")) (rf "vdName" (PVar "$der$a1")) (rf "vdNs" (PVar "$der$a2"))) false) (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$b0")) (rf "vdName" (PVar "$der$b1")) (rf "vdNs" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ValueDecl")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$a0")) (rf "vdName" (PVar "$der$a1")) (rf "vdNs" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValueDecl {")) (ELit (LString " vdModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", vdName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", vdNs = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "coreExports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports")))
(DFunDef false "coreExports" ((PVar "preludeDecls")) (EApp (EApp (EApp (EApp (EVar "buildExports") (EVar "coreImports")) (EVar "omEmpty")) (ELit (LString "core"))) (EVar "preludeDecls")))
(DTypeSig false "coreImports" (TyCon "ModuleExports"))
(DFunDef false "coreImports" () (EApp (EVar "indexExports") (ERecordCreate "ModuleExports" ((fa "modId" (ELit (LString "core"))) (fa "expValues" (EListLit)) (fa "expTypes" (EListLit)) (fa "expAbstractData" (EListLit)) (fa "expCtors" (EListLit)) (fa "expTypeCtors" (EListLit)) (fa "expFieldOwners" (EListLit)) (fa "expInterfaces" (EListLit)) (fa "expIfaceMethods" (EListLit)) (fa "expIfaceOrigins" (EListLit)) (fa "expTypeOrigins" (EListLit)) (fa "expCtorOrigins" (EListLit)) (fa "expValueOrigins" (EApp (EVar "valueOrigins") (EListLit))) (fa "expEffects" (EListLit)) (fa "expEffectOrigins" (EListLit)) (fa "expAbstractCtors" (EListLit)) (fa "unexportedNames" (ELam (PWild) (EListLit))) (fa "abstractFields" (ELam (PWild) (EListLit))) (fa "expNewtypeCtors" (EListLit)) (fa "nameSet" (EVar "nsEmpty")) (fa "ctorTypes" (EVar "niEmpty")) (fa "ctorSet" (EVar "nsEmpty")) (fa "typeSet" (EVar "nsEmpty")) (fa "ifaceSet" (EVar "nsEmpty")) (fa "ctorDeclarers" (EVar "omEmpty")) (fa "typeDeclarers" (EVar "omEmpty")) (fa "ifaceDeclarers" (EVar "omEmpty")) (fa "labelDeclarers" (EVar "omEmpty")) (fa "ctorsByType" (EVar "omEmpty")) (fa "valueSet" (EVar "nsEmpty")) (fa "ownerSet" (EVar "nsEmpty"))))))
(DTypeSig true "corePrivateNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "corePrivateNames" ((PVar "preludeDecls")) (EApp (EApp (EVar "omFromNames") (EApp (EFieldAccess (EApp (EVar "coreExports") (EVar "preludeDecls")) "unexportedNames") (ELit LUnit))) (EVar "omEmpty")))
(DData Public "ExpNs" ("a") ((variant "ExpNs" (ConNamed (field "nsGet" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))) (field "nsDirectOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))) (field "nsFullOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))) (field "nsCarry" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))))) ())
(DTypeSig false "exportedExtern" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedExtern" ((PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EListLit) (EListLit (EVar "n"))))
(DTypeSig true "nsValues" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsValues" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expValues"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) () (EApp (EVar "exportedExtern") (EVar "n"))) (arm (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DLetGroup" (PCon "True") (PVar "binds")) () (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) () (EApp (EVar "exportedExtern") (EVar "n"))) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedValuesFrom") (EVar "src")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsTypes" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsTypes" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expTypes"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expTypes")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsAbstractData" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsAbstractData" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractData"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expAbstractData")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsCtors" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (EVar "con"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) () (EListLit (EVar "con"))) (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "reexportedCtors")))))
(DTypeSig true "nsTypeCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nsTypeCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "tcType") (EFieldAccess (EVar "r") "tcCtors")))) (EFieldAccess (EVar "exp") "expTypeCtors")))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "n") (EListLit (EVar "con"))))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs"))))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "n") (EListLit (EVar "con"))))) (arm (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "variantName")) (EVar "vs"))))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig true "nsFieldOwners" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsFieldOwners" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "f") (PTuple (PVar "owner") PWild))) (ETuple (EVar "f") (EVar "owner")))) (EFieldAccess (EVar "exp") "expFieldOwners")))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EVar "flatMap") (EVar "variantFieldOwners")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EVar "flatMap") (EVar "variantFieldOwners")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "fieldOwnerKey" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "fieldOwnerKey" ((PTuple (PVar "field") (PVar "owner"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "originKey") (EVar "owner")))) (ELit (LString ""))))
(DTypeSig false "carriedFieldOwners" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "carriedFieldOwners" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "originKey")) (EApp (EApp (EFieldAccess (EVar "nsTypeOrigins") "nsCarry") (EVar "path")) (EVar "src")))) (EVar "omEmpty"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "owner"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "owner"))) (EVar "ctors")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "owner"))) (EVar "types"))))) (EFieldAccess (EVar "src") "expFieldOwners")))))
(DTypeSig true "nsInterfaces" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsInterfaces" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expInterfaces"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" (PVar "n"))) true) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "name" (PVar "n"))) true) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "carriedInterfaceNames")))))
(DTypeSig false "carriedInterfaceNames" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedInterfaceNames" ((PVar "path") (PVar "src")) (EApp (EApp (EVar "filterInSet") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expInterfaces")) (EVar "omEmpty"))) (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))))
(DTypeSig true "nsIfaceMethods" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nsIfaceMethods" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expIfaceMethods"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" (PVar "n")) (rf "methods" None)) true) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "ifaceMethodNm")) (EVar "methods"))))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "map") (EVar "ifaceMethodNm")) (EVar "methods"))))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "ifaceMethodPairs") (EVar "src")) (EApp (EApp (EVar "carriedInterfaceNames") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsIfaceOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsIfaceOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expIfaceOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedOriginsFrom") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EFieldAccess (EVar "src") "expIfaceOrigins")))))))
(DTypeSig true "nsTypeOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsTypeOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expTypeOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedOriginsFrom") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EFieldAccess (EVar "src") "expTypeOrigins")))))))
(DTypeSig true "nsCtorOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsCtorOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expCtorOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "o"))) (EVar "carried")))) (EFieldAccess (EVar "src") "expCtorOrigins")))))))))
(DTypeSig false "carriedOriginsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedOriginsFrom" ((PVar "names") (PVar "origins")) (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "o"))) (EVar "carried")))) (EVar "origins")))))
(DTypeSig false "nsValueOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))
(DFunDef false "nsValueOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (EVar "valueOriginRows")) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedValueOriginsFrom") (EVar "src")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig false "carriedValueOriginsFrom" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))))
(DFunDef false "carriedValueOriginsFrom" ((PVar "src") (PVar "bindings")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "src"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expValues")) (EVar "omEmpty"))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "origin")) (ELam ((PVar "local")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "local") (EVar "d")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls"))))))) (DoLet false true (PVar "methodRowsOf") (ELam ((PVar "owner")) (ELam ((PVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EBinOp "==" (EFieldAccess (EVar "d") "vdModule") (EVar "owner"))))) (EApp (EApp (EVar "rowsOf") (EVar "m")) (EVar "m")))))) (DoExpr (EApp (EApp (EVar "dedupBy") (EVar "valueRowKey")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "l"))) (EApp (EApp (EVar "rowsOf") (EVar "o")) (EVar "l")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "values")))) (EVar "bindings"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "owner") (PVar "m"))) (EApp (EApp (EVar "methodRowsOf") (EVar "owner")) (EVar "m")))) (EApp (EApp (EVar "carriedIfaceMethods") (EVar "src")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bindings")))))))))
(DTypeSig false "valueRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "ValueDecl")) (TyCon "String")))
(DFunDef false "valueRowKey" ((PTuple (PVar "local") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EVar "local")) (EApp (EVar "lenKey") (EFieldAccess (EVar "d") "vdModule"))) (EApp (EVar "lenKey") (EFieldAccess (EVar "d") "vdName"))))
(DData Abstract "ValueOrigins" () ((variant "ValueOrigins" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl")))))))) ())
(DTypeSig true "valueOrigins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyCon "ValueOrigins")))
(DFunDef false "valueOrigins" ((PVar "rows")) (EApp (EApp (EVar "ValueOrigins") (EVar "rows")) (EApp (EVar "Ref") (EVar "None"))))
(DTypeSig true "valueOriginRows" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl")))))
(DFunDef false "valueOriginRows" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expValueOrigins") (arm (PCon "ValueOrigins" (PVar "rows") PWild) () (EVar "rows"))))
(DTypeSig true "valueDeclsByName" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl")))))
(DFunDef false "valueDeclsByName" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expValueOrigins") (arm (PCon "ValueOrigins" (PVar "rows") (PVar "index")) () (EMatch (EUnOp "!" (EVar "index")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m")) (arm (PCon "Some" (PVar "ds")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "d")))) (EVar "ds")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "ds") (EListLit (EVar "d")))) (EVar "m")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "d"))) (EVar "m")))))) (EVar "omEmpty")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "index")) (EApp (EVar "Some") (EVar "found")))) (DoExpr (EVar "found"))))))))
(DTypeSig true "nsEffects" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsEffects" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expEffects"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DEffect" (PCon "True") (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EMatch (EVar "path") (arm (PCon "UseWild" PWild) () (EFieldAccess (EVar "src") "expEffects")) (arm PWild () (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expEffects")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))))
(DTypeSig false "nsEffectOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsEffectOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expEffectOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EMatch (EVar "path") (arm (PCon "UseWild" PWild) () (EFieldAccess (EVar "src") "expEffectOrigins")) (arm PWild () (EApp (EApp (EVar "carriedLabels") (EFieldAccess (EVar "src") "labelDeclarers")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))))
(DTypeSig false "carriedLabels" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedLabels" ((PVar "declarers")) (EApp (EVar "flatMap") (ELam ((PTuple (PVar "o") (PVar "l"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EVar "l") (EVar "m")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "o")) (EVar "declarers")))))))
(DTypeSig true "nsNewtypeCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsNewtypeCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expNewtypeCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "con") (EVar "n")))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "nsAbstractCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsAbstractCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "variantName") (EVar "v")) (EVar "n")))) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "noCarry" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "noCarry" (PWild PWild) (EListLit))
(DTypeSig true "exportsIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "exportsIn" ((PVar "ns") (PVar "exp")) (EApp (EFieldAccess (EVar "ns") "nsGet") (EVar "exp")))
(DTypeSig true "directIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "directIn" ((PVar "ns") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (EFieldAccess (EVar "ns") "nsDirectOf")) (EVar "prog")))
(DTypeSig true "declExportsIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declExportsIn" ((PVar "ns") (PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EFieldAccess (EVar "ns") "nsDirectOf") (EVar "d"))))
(DTypeSig true "declExportsCtors" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declExportsCtors" ((PVar "d")) (EBinOp "&&" (EApp (EApp (EVar "declExportsIn") (EVar "nsTypeCtors")) (EVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "declExportsIn") (EVar "nsNewtypeCtors")) (EVar "d")))))
(DTypeSig true "exportedValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedValueNames" ((PVar "prog")) (EApp (EApp (EVar "valueNamesUnder") (EVar "ExportedView")) (EVar "prog")))
(DTypeSig true "valueNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueNamesUnder" ((PVar "view") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (ELam ((PVar "d")) (EBinOp "++" (EApp (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "nsValues")) (EVar "d")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "d")))))) (EVar "prog")))
(DTypeSig false "scanDecls" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "scanDecls" ((PVar "f") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "scanDecl") (EVar "f"))) (EVar "prog")))
(DTypeSig false "scanDecl" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "scanDecl" ((PVar "f") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "scanDecl") (EVar "f")) (EVar "d")))
(DFunDef false "scanDecl" ((PVar "f") (PVar "d")) (EApp (EVar "f") (EVar "d")))
(DData Public "ExportView" () ((variant "ExportedView" (ConPos)) (variant "FullView" (ConPos))) ())
(DTypeSig true "viewOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "ExportView"))))
(DFunDef false "viewOf" ((PVar "subject") (PVar "mid")) (EIf (EBinOp "==" (EVar "subject") (EApp (EVar "Some") (EVar "mid"))) (EVar "FullView") (EVar "ExportedView")))
(DTypeSig true "subjectOf" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "siblings") (PVar "mid")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "spSubject"))) (EApp (EApp (EVar "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "spSibling") (EVar "mid")))) (EVar "siblings"))))
(DTypeSig true "viewFor" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ExportView")))))
(DFunDef false "viewFor" ((PVar "siblings") (PVar "importer") (PVar "mid")) (EApp (EApp (EVar "viewOf") (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "importer"))) (EVar "mid")))
(DTypeSig true "isSubjectIn" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSubjectIn" ((PVar "siblings") (PVar "mid")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "spSubject") (EVar "mid")))) (EVar "siblings")))
(DTypeSig false "ruleOf" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "ruleOf" ((PCon "ExportedView") (PVar "ns") (PVar "d")) (EApp (EFieldAccess (EVar "ns") "nsDirectOf") (EVar "d")))
(DFunDef false "ruleOf" ((PCon "FullView") (PVar "ns") (PVar "d")) (EApp (EFieldAccess (EVar "ns") "nsFullOf") (EVar "d")))
(DTypeSig true "directUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "directUnder" ((PVar "view") (PVar "ns") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "ns"))) (EVar "prog")))
(DTypeSig true "carriedPaths" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")))))
(DFunDef false "carriedPaths" ((PCon "ExportedView") (PVar "prog")) (EApp (EVar "pubUsePaths") (EVar "prog")))
(DFunDef false "carriedPaths" ((PCon "FullView") (PVar "prog")) (EBinOp "++" (EApp (EVar "pubUsePaths") (EVar "prog")) (EApp (EVar "plainUsePaths") (EVar "prog"))))
(DTypeSig true "carriedRows" (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "carriedRows" ((PVar "nameOf") (PVar "settles") (PVar "rowsOf") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EApp (EApp (EVar "settledNames") (EVar "settles")) (EVar "paths"))) (EVar "nameOf")) (EVar "rowsOf")) (EVar "paths")))
(DTypeSig true "settledNames" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "settledNames" ((PVar "settles") (PVar "paths")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isWildPath") (EVar "p"))))) (EVar "paths")) (arm (PList) () (EVar "omEmpty")) (arm (PVar "explicit") () (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "explicit")) (EApp (EVar "listLen") (EVar "paths"))) (EVar "omEmpty") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "settles")) (EVar "explicit"))) (EVar "omEmpty"))))))
(DTypeSig true "carriedUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "carriedUnder" ((PVar "settled") (PVar "nameOf") (PVar "rowsOf") (PVar "paths")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "settled")) (ELit (LInt 0))) (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EVar "paths")) (EIf (EVar "otherwise") (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isWildPath") (EVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "r"))) (EVar "settled"))))) (EApp (EVar "rowsOf") (EVar "p"))) (EApp (EVar "rowsOf") (EVar "p"))))) (EVar "paths")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isWildPath" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "isWildPath" ((PCon "UseWild" PWild)) (EVar "True"))
(DFunDef false "isWildPath" (PWild) (EVar "False"))
(DTypeSig true "namesWritten" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesWritten" ((PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "namesWritten" ((PCon "UseGroup" PWild (PVar "members"))) (EApp (EApp (EVar "map") (EVar "useMemberLocal")) (EVar "members")))
(DFunDef false "namesWritten" ((POr (PCon "UseWild" PWild) (PCon "UseAlias" PWild PWild))) (EListLit))
(DTypeSig true "buildExportsWith" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleExports")))))))
(DFunDef false "buildExportsWith" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog") (PVar "ifaceVals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildSurface") (EVar "ExportedView")) (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EVar "ifaceVals")))
(DTypeSig true "buildExports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "buildExports" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "buildExportsWith") (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "identity")) (EApp (EVar "pubIfaceMethodSets") (EVar "prog")))))
(DTypeSig true "fullExportsOf" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "fullExportsOf" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildSurface") (EVar "FullView")) (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "prog")))))
(DTypeSig true "withSubjectView" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))))))
(DFunDef false "withSubjectView" (PWild (PVar "known") (PCon "None")) (EVar "known"))
(DFunDef false "withSubjectView" ((PVar "coreExp") (PVar "known") (PCon "Some" (PTuple (PVar "mid") (PVar "prog")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EApp (EApp (EVar "fullExportsOf") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (EVar "known")))
(DTypeSig false "buildSurface" (TyFun (TyCon "ExportView") (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleExports"))))))))
(DFunDef false "buildSurface" ((PVar "view") (PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog") (PVar "ifaceVals")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "prog"))) (DoLet false false (PVar "sourceOf") (EApp (EApp (EVar "reexportSource") (EVar "coreExp")) (EVar "known"))) (DoLet false true (PVar "carriage") (ELam ((PVar "ns")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))))) (DoLet false false (PVar "namedTypes") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsTypes"))) (EVar "paths"))) (DoLet false false (PVar "namedCtors") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsCtors"))) (EVar "paths"))) (DoLet false false (PVar "namedIfaces") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsInterfaces"))) (EVar "paths"))) (DoLet false false (PVar "namedEffects") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsEffects"))) (EVar "paths"))) (DoLet false false (PVar "namedValues") (EApp (EApp (EVar "settledNames") (EVar "namesWritten")) (EVar "paths"))) (DoLet false true (PVar "carried") (ELam ((PVar "settled")) (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "identity")) (EApp (EVar "carriage") (EVar "ns"))) (EVar "paths"))))) (DoLet false true (PVar "carriedRowsOf") (ELam ((PVar "settled")) (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "fst")) (EApp (EVar "carriage") (EVar "ns"))) (EVar "paths"))))) (DoLet false false (PVar "ownedHere") (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "modId"))))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "prog"))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsTypes")) (EVar "prog"))) (DoLet false false (PVar "ctors") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsCtors")) (EVar "prog"))) (DoLet false false (PVar "ifaces") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsInterfaces")) (EVar "prog"))) (DoLet false false (PVar "effects") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsEffects")) (EVar "prog"))) (DoLet false false (PVar "ownRows") (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EApp (EVar "ownValueRow") (EVar "modId")) (EVar "NsValue"))) (EVar "values")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "ownValueRow") (EVar "modId")) (EVar "NsMethod"))) (EVar "ifaceVals")))) (DoLet false false (PVar "valueRows") (EApp (EApp (EApp (EVar "carriedUnder") (EVar "namedValues")) (EVar "fst")) (EApp (EVar "carriage") (EVar "nsValueOrigins")))) (DoLet false false (PVar "imported") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EListLit)) (arm (PCon "FullView") () (EApp (EVar "valueRows") (EApp (EVar "plainUsePaths") (EVar "prog")))))) (DoLet false false (PVar "newtypeCtors") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsNewtypeCtors")) (EVar "prog"))) (DoLet false false (PVar "ownTypes") (EApp (EApp (EVar "omFromNames") (EVar "types")) (EVar "omEmpty"))) (DoLet false false (PVar "ownIfaces") (EApp (EApp (EVar "omFromNames") (EVar "ifaces")) (EVar "omEmpty"))) (DoLet false false (PVar "ownEffects") (EApp (EApp (EVar "omFromNames") (EVar "effects")) (EVar "omEmpty"))) (DoLet false false (PVar "ownCtors") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterNotIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "newtypeCtors"))) (EVar "omEmpty"))) (EVar "ctors"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "indexExports") (ERecordCreate "ModuleExports" ((fa "modId" (EVar "modId")) (fa "expValues" (EBinOp "++" (EBinOp "++" (EVar "values") (EVar "ifaceVals")) (EApp (EApp (EVar "carried") (EVar "namedValues")) (EVar "nsValues")))) (fa "expTypes" (EBinOp "++" (EVar "types") (EApp (EApp (EVar "filterNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carried") (EVar "namedTypes")) (EVar "nsTypes"))))) (fa "expAbstractData" (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractData")) (EVar "prog")) (EApp (EApp (EVar "filterNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carried") (EVar "namedTypes")) (EVar "nsAbstractData"))))) (fa "expCtors" (EBinOp "++" (EVar "ctors") (EApp (EApp (EVar "filterNotIn") (EVar "ownCtors")) (EApp (EApp (EVar "carried") (EVar "namedCtors")) (EVar "nsCtors"))))) (fa "expTypeCtors" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "t") (PVar "cs"))) (ERecordCreate "TypeCtors" ((fa "tcType" (EVar "t")) (fa "tcModule" (EVar "modId")) (fa "tcCtors" (EVar "cs")))))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsTypeCtors")) (EVar "prog"))) (EApp (EApp (EVar "withoutCtors") (EVar "ownCtors")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "tcType")) (EVar "ownTypes"))))) (EApp (EApp (EVar "carriedCtorRows") (EVar "sourceOf")) (EVar "paths")))))) (fa "expFieldOwners" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "f") (PVar "c"))) (ETuple (EVar "f") (ETuple (EVar "c") (EVar "modId"))))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsFieldOwners")) (EVar "prog"))) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple (PVar "owner") PWild))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "ownCtors"))))) (EApp (EApp (EVar "dedupBy") (EVar "fieldOwnerKey")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "namedCtors")) (EBinOp "<<" (EVar "fst") (EVar "snd"))) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "carriedFieldOwners") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path"))))) (EVar "paths")))))) (fa "expInterfaces" (EBinOp "++" (EVar "ifaces") (EApp (EApp (EVar "filterNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carried") (EVar "namedIfaces")) (EVar "nsInterfaces"))))) (fa "expIfaceMethods" (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "prog")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedIfaces")) (EVar "nsIfaceMethods"))))) (fa "expIfaceOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "ifaces")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedIfaces")) (EVar "nsIfaceOrigins"))))) (fa "expTypeOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "types")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedTypes")) (EVar "nsTypeOrigins"))))) (fa "expCtorOrigins" (EApp (EApp (EApp (EVar "ctorOriginRows") (EApp (EVar "ownedHere") (EVar "ctors"))) (EVar "ownCtors")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownCtors")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedCtors")) (EVar "nsCtorOrigins"))))) (fa "expValueOrigins" (EApp (EVar "valueOrigins") (EApp (EApp (EApp (EVar "ownSettled") (EVar "ownRows")) (EApp (EVar "valueRows") (EApp (EVar "pubUsePaths") (EVar "prog")))) (EVar "imported")))) (fa "expEffects" (EBinOp "++" (EVar "effects") (EApp (EApp (EVar "filterNotIn") (EVar "ownEffects")) (EApp (EApp (EVar "carried") (EVar "namedEffects")) (EVar "nsEffects"))))) (fa "expEffectOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "effects")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownEffects")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedEffects")) (EVar "nsEffectOrigins"))))) (fa "expNewtypeCtors" (EVar "newtypeCtors")) (fa "expAbstractCtors" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractCtors")) (EVar "prog"))) (fa "unexportedNames" (ELam (PWild) (EApp (EApp (EVar "unexportedUnder") (EVar "view")) (EVar "prog")))) (fa "abstractFields" (ELam (PWild) (EApp (EApp (EVar "abstractFieldsUnder") (EVar "view")) (EVar "prog")))) (fa "nameSet" (EVar "nsEmpty")) (fa "ctorTypes" (EVar "niEmpty")) (fa "ctorSet" (EVar "nsEmpty")) (fa "typeSet" (EVar "nsEmpty")) (fa "ifaceSet" (EVar "nsEmpty")) (fa "ctorDeclarers" (EVar "omEmpty")) (fa "typeDeclarers" (EVar "omEmpty")) (fa "ifaceDeclarers" (EVar "omEmpty")) (fa "labelDeclarers" (EVar "omEmpty")) (fa "ctorsByType" (EVar "omEmpty")) (fa "valueSet" (EVar "nsEmpty")) (fa "ownerSet" (EVar "nsEmpty"))))))))
(DTypeSig false "carriedCtorRows" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "carriedCtorRows" ((PVar "sourceOf") (PVar "paths")) (EBlock (DoLet false true (PVar "carriageOf") (ELam ((PVar "ns")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))))) (DoLet false false (PVar "types") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EVar "map") (EVar "fst")) (EApp (EVar "carriageOf") (EVar "nsTypeOrigins")))) (EVar "paths"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EVar "map") (EVar "fst")) (EApp (EVar "carriageOf") (EVar "nsCtorOrigins")))) (EVar "paths"))) (DoLet false false (PVar "typeKeys") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EVar "map") (EVar "originKey")) (EApp (EVar "carriageOf") (EVar "nsTypeOrigins")))) (EVar "paths"))) (DoLet false false (PVar "ctorKeys") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EVar "map") (EVar "originKey")) (EApp (EVar "carriageOf") (EVar "nsCtorOrigins")))) (EVar "paths"))) (DoLet false true (PVar "unsettled") (ELam ((PVar "names")) (ELam ((PVar "keys")) (ELam ((PVar "n")) (ELam ((PVar "declarer")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (ETuple (EVar "n") (EVar "declarer")))) (EVar "keys")))))))) (DoLet false true (PVar "keptIn") (ELam ((PVar "r")) (EIf (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "types")) (EVar "typeKeys")) (EFieldAccess (EVar "r") "tcType")) (EFieldAccess (EVar "r") "tcModule")) (EApp (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "ctors")) (EVar "ctorKeys")) (EVar "c")) (EFieldAccess (EVar "r") "tcModule")))) (EVar "r")) (EVar "None")))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "carriedTypeCtors") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))) (DoExpr (EIf (EApp (EVar "isWildPath") (EVar "path")) (EApp (EApp (EVar "filterMap") (EVar "keptIn")) (EVar "rows")) (EVar "rows")))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "rowsOf")) (EVar "paths")))))
(DTypeSig false "withCtors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TypeCtors") (TyApp (TyCon "Option") (TyCon "TypeCtors")))))
(DFunDef false "withCtors" ((PVar "keep") (PVar "r")) (EMatch (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "r") "tcCtors")) (arm (PList) () (EVar "None")) (arm (PVar "kept") () (EApp (EVar "Some") (EVariantUpdate "TypeCtors" (EVar "r") ((fa "tcCtors" (EVar "kept"))))))))
(DTypeSig false "originKey" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "originKey" ((PTuple (PVar "n") (PVar "d"))) (EApp (EApp (EVar "methodKey") (EVar "d")) (EVar "n")))
(DTypeSig false "filterNotIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNotIn" ((PVar "settled") (PVar "names")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "settled"))))) (EVar "names")))
(DTypeSig false "rowsNotIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "rowsNotIn" ((PVar "settled") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "settled"))))) (EVar "rows")))
(DTypeSig false "ctorOriginRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorOriginRows" ((PVar "own") PWild (PList)) (EVar "own"))
(DFunDef false "ctorOriginRows" ((PVar "own") (PVar "settled") (PVar "carried")) (EBlock (DoLet false false (PVar "brought") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "carried"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "c") PWild)) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "settled")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "brought")))))) (EVar "own")) (EVar "carried")))))
(DTypeSig false "withoutCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "withoutCtors" ((PVar "settled")) (EApp (EVar "filterMap") (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "settled")))))))
(DTypeSig false "abstractFieldsUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "abstractFieldsUnder" ((PVar "view") (PVar "prog")) (EBlock (DoLet false false (PVar "withheld") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractCtors")) (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EVar "row"))) (EVar "withheld")))) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsFieldOwners")) (EVar "prog"))))))
(DTypeSig false "unexportedUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unexportedUnder" ((PCon "FullView") PWild) (EListLit))
(DFunDef false "unexportedUnder" ((PCon "ExportedView") (PVar "prog")) (EBlock (DoLet false false (PVar "spaces") (EListLit (EVar "nsValues") (EVar "nsTypes") (EVar "nsCtors") (EVar "nsInterfaces") (EVar "nsEffects"))) (DoLet false true (PVar "under") (ELam ((PVar "view")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "ns")) (EVar "prog")))) (EVar "spaces")))) (DoLet false false (PVar "withheld") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsAbstractCtors")) (EVar "prog"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsNewtypeCtors")) (EVar "prog"))))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "under") (EVar "ExportedView")) (EVar "withheld"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shown"))))) (EApp (EVar "under") (EVar "FullView"))) (EApp (EVar "leftOutNames") (EVar "prog"))))))
(DTypeSig true "leftOutNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leftOutNames" ((PVar "prog")) (ELetGroup ((lgb "namesIn" (clause ((PCon "DFunDef" PWild PWild (PList) (PCon "ELoc" (PVar "site") (PCon "EListLit" (PVar "items"))) PWild PWild)) (EIf (EBinOp "==" (EVar "site") (EVar "declHeadSite")) (EApp (EApp (EVar "flatMap") (EVar "nameOf")) (EVar "items")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause (PWild) (EListLit))) (lgb "nameOf" (clause ((PCon "ELit" (PCon "LString" (PVar "n")))) (EListLit (EVar "n"))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "namesIn")) (EVar "prog"))))
(DTypeSig false "ownValueRow" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))))
(DFunDef false "ownValueRow" ((PVar "modId") (PVar "ns") (PVar "n")) (ETuple (EVar "n") (ERecordCreate "ValueDecl" ((fa "vdModule" (EVar "modId")) (fa "vdName" (EVar "n")) (fa "vdNs" (EVar "ns"))))))
(DTypeSig false "ownSettled" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl")))))))
(DFunDef false "ownSettled" ((PVar "own") (PVar "carried") (PVar "imported")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoLet false false (PVar "ownMethods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")))) (EVar "own")))) (EVar "omEmpty"))) (DoLet false true (PVar "settled") (ELam ((PTuple (PVar "n") (PVar "d"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "declared")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "ownMethods"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "settled") (EVar "r"))))) (EVar "carried"))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "declared"))))) (EVar "imported"))))))
(DTypeSig true "pubIfaceMethodSets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pubIfaceMethodSets" ((PList)) (EListLit))
(DFunDef false "pubIfaceMethodSets" ((PCons (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "map") (EVar "ifaceMethodNm")) (EVar "methods")) (EApp (EVar "pubIfaceMethodSets") (EVar "rest"))))
(DFunDef false "pubIfaceMethodSets" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "pubIfaceMethodSets") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "pubIfaceMethodSets" ((PCons PWild (PVar "rest"))) (EApp (EVar "pubIfaceMethodSets") (EVar "rest")))
(DTypeSig true "reexportBindings" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "reexportBindings" ((PCon "UseName" (PVar "ns")) PWild) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns")))) (DoExpr (EListLit (ETuple (EVar "n") (EVar "n"))))) (EListLit)))
(DFunDef false "reexportBindings" ((PCon "UseGroup" PWild (PVar "members")) (PVar "src")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "em")) (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (EVar "None") (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "em") "emOrigin") (EFieldAccess (EVar "em") "emLocal")))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "expandMemberNames") (EVar "src"))) (EVar "members"))))
(DFunDef false "reexportBindings" ((PCon "UseWild" PWild) (PVar "src")) (EApp (EApp (EVar "map") (EVar "selfBinding")) (EBinOp "++" (EFieldAccess (EVar "src") "expValues") (EApp (EVar "dedup") (EBinOp "++" (EFieldAccess (EVar "src") "expTypes") (EFieldAccess (EVar "src") "expInterfaces"))))))
(DFunDef false "reexportBindings" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DTypeSig false "reexportedCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reexportedCtors" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DFunDef false "reexportedCtors" ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsCtor")) (EVar "path")) (EVar "src")) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "src"))))
(DTypeSig false "reexportedCtorKeys" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reexportedCtorKeys" ((PCon "UseAlias" PWild PWild) PWild) (EVar "omEmpty"))
(DFunDef false "reexportedCtorKeys" ((PVar "path") (PVar "src")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (ELam ((PVar "sp")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "originKey") (ETuple (EFieldAccess (EVar "sp") "spName") (EVar "d"))))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "src")))) (EVar "omEmpty")))
(DTypeSig true "privilegedCarry" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "privilegedCarry" ((PVar "exported") (PVar "full") (PVar "path")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedOnlyBy") (EVar "ns")) (EVar "exported")) (EVar "full")) (EVar "path")))) (EListLit (EVar "nsValues") (EVar "nsTypes") (EVar "nsCtors") (EVar "nsInterfaces") (EVar "nsEffects")))))
(DTypeSig false "carriedOnlyBy" (TyFun (TyApp (TyCon "ExpNs") (TyCon "String")) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "carriedOnlyBy" ((PVar "ns") (PVar "exported") (PVar "full") (PVar "path")) (EBlock (DoLet false false (PVar "viaExports") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path")) (EVar "exported"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "viaExports"))))) (EApp (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path")) (EVar "full"))))))
(DTypeSig false "localsExportedFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "localsExportedFrom" ((PVar "origins") (PVar "bindings")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "omFromNames") (EVar "origins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "dom")))) (EVar "bindings"))))))
(DTypeSig false "carriedValuesFrom" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedValuesFrom" ((PVar "src") (PVar "bindings")) (EBinOp "++" (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expValues")) (EVar "bindings")) (EApp (EApp (EVar "carriedIfaceVals") (EVar "src")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bindings")))))
(DTypeSig false "carriedIfaceVals" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedIfaceVals" ((PVar "src") (PVar "origins")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "carriedIfaceMethods") (EVar "src")) (EVar "origins"))))
(DTypeSig false "carriedIfaceMethods" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedIfaceMethods" ((PVar "src") (PVar "origins")) (EMatch (EApp (EApp (EVar "filterInSet") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expInterfaces")) (EVar "omEmpty"))) (EVar "origins")) (arm (PList) () (EListLit)) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "n") (PVar "d"))) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EApp (EVar "Some") (EApp (EApp (EVar "methodKey") (EFieldAccess (EVar "d") "vdModule")) (EVar "n"))) (EVar "None")))) (EApp (EVar "valueOriginRows") (EVar "src")))) (EVar "omEmpty"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EVar "src") "expIfaceOrigins"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "src") "modId")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "owners")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "methodKey") (EVar "owner")) (EVar "m"))) (EVar "methods")) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "m"))) (EVar "None")))) (EApp (EApp (EVar "ifaceMethodsOf") (EVar "i")) (EFieldAccess (EVar "src") "expIfaceMethods"))))))) (EVar "carried")))))))
(DTypeSig false "methodKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodKey" ((PVar "owner") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))
(DTypeSig false "carriedTypeCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "carriedTypeCtors" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EVar "omEmpty"))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "src") "expTypeCtors") (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "tcType")) (EVar "types"))))) (EApp (EVar "filterMap") (ELam ((PVar "r")) (EApp (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (ETuple (EVar "c") (EFieldAccess (EVar "r") "tcModule")))) (EVar "carried")))) (EVar "r"))))))))
(DTypeSig false "reexportOrigins" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reexportOrigins" ((PVar "path") (PVar "src")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))
(DTypeSig false "ifaceMethodPairs" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodPairs" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodPairs" ((PVar "src") (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "i") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "i")) (EFieldAccess (EVar "src") "expIfaceMethods"))) (EApp (EApp (EVar "ifaceMethodPairs") (EVar "src")) (EVar "rest"))))
(DTypeSig false "reexportSource" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))))
(DFunDef false "reexportSource" ((PVar "coreExp") (PVar "known") (PVar "path")) (EMatch (EApp (EVar "useModId") (EVar "path")) (arm (PLit (LString "core")) () (EApp (EVar "Some") (EVar "coreExp"))) (arm (PVar "mid") () (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "bareDecl" false) (mem "SiblingPair" true) (mem "variantName" false) (mem "letBindName" false) (mem "Loc" true) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "IfaceMethod" true) (mem "DataVis" true) (mem "Field" true) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Ns" true) (mem "qualifiedLocal" false) (mem "Expr" true) (mem "Lit" true) (mem "declHeadSite" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "niLookup" false) (mem "nsEmpty" false) (mem "nsFromNames" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omSize" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "generatedExternSpelling" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "initList" false) (mem "joinDot" false) (mem "filterList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "isNonEmptyL" false) (mem "lenKey" false) (mem "selfBinding" false) (mem "splitOnChar" false))))
(DTypeSig true "ifaceMethodsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ifaceMethodsOf" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodsOf" ((PVar "iface") (PCons (PTuple (PVar "i") (PVar "ms")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "i") (EVar "iface")) (EVar "ms") (EIf (EVar "otherwise") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "iface")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dataRecordNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dataRecordNames" ((PList)) (EListLit))
(DFunDef false "dataRecordNames" ((PCons (PRec "DData" ((rf "dataName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "dataRecordNames") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "dataRecordNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "dataRecordNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "dataRecordNames") (EVar "rest")))
(DTypeSig true "effectNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "effectNames" ((PList)) (EListLit))
(DFunDef false "effectNames" ((PCons (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "effectNames") (EVar "rest"))))
(DFunDef false "effectNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "effectNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "effectNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "effectNames") (EVar "rest")))
(DTypeSig true "ctorNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ctorNames" ((PList)) (EListLit))
(DFunDef false "ctorNames" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs")) (EApp (EVar "ctorNames") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) (PVar "rest"))) (EBinOp "::" (EVar "con") (EApp (EVar "ctorNames") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "ctorNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "ctorNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "ctorNames") (EVar "rest")))
(DTypeSig true "ifaceMethodNm" (TyFun (TyCon "IfaceMethod") (TyCon "String")))
(DFunDef false "ifaceMethodNm" ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DTypeSig true "interfaceList" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "interfaceList" ((PList)) (EListLit))
(DFunDef false "interfaceList" ((PCons (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNm")) (EVar "methods"))) (EApp (EVar "interfaceList") (EVar "rest"))))
(DFunDef false "interfaceList" ((PCons PWild (PVar "rest"))) (EApp (EVar "interfaceList") (EVar "rest")))
(DTypeSig true "fieldOwnersOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "fieldOwnersOf" ((PList)) (EListLit))
(DFunDef false "fieldOwnersOf" ((PCons (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldOwners")) (EVar "vs")) (EApp (EVar "fieldOwnersOf") (EVar "rest"))))
(DFunDef false "fieldOwnersOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "fieldOwnersOf") (EVar "rest")))
(DTypeSig false "recordFieldOwner" (TyFun (TyCon "String") (TyFun (TyCon "Field") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "recordFieldOwner" ((PVar "owner") (PCon "Field" (PVar "fname") PWild)) (ETuple (EVar "fname") (EVar "owner")))
(DTypeSig false "variantFieldOwners" (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "variantFieldOwners" ((PCon "Variant" (PVar "cname") (PCon "ConNamed" (PVar "fs") PWild))) (EApp (EApp (EMethodRef "map") (EApp (EVar "recordFieldOwner") (EVar "cname"))) (EVar "fs")))
(DFunDef false "variantFieldOwners" ((PCon "Variant" PWild (PCon "ConPos" PWild))) (EListLit))
(DTypeSig true "useModId" (TyFun (TyCon "UsePath") (TyCon "String")))
(DFunDef false "useModId" ((PCon "UseName" (PVar "ns"))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "joinDot") (EApp (EVar "initList") (EVar "ns"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EVar "ns")))))
(DFunDef false "useModId" ((PCon "UseGroup" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModId" ((PCon "UseWild" (PVar "ns"))) (EApp (EVar "joinDot") (EVar "ns")))
(DFunDef false "useModId" ((PCon "UseAlias" (PVar "ns") PWild)) (EApp (EVar "joinDot") (EVar "ns")))
(DTypeSig true "importPathOf" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "UsePath"))))
(DFunDef false "importPathOf" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "path") PWild) () (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig true "useModuleIds" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useModuleIds" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "declUseIds")) (EVar "prog")))
(DTypeSig true "declUseIds" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declUseIds" ((PCon "DUse" PWild (PVar "path") PWild)) (EListLit (EApp (EVar "useModId") (EVar "path"))))
(DFunDef false "declUseIds" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declUseIds") (EVar "d")))
(DFunDef false "declUseIds" (PWild) (EListLit))
(DTypeSig true "explicitOverWild" (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyVar "r") (TyCon "Bool")) (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "explicitOverWild" ((PVar "nameOf") (PVar "binds") (PVar "rowsOf") (PVar "prog")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "writtenImportsOf") (EVar "prog"))) (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoLet false false (PVar "perUse") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EApp (EVar "forms") (EVar "d")) (EApp (EVar "rowsOf") (EVar "d"))))) (EVar "decls"))) (DoLet false false (PVar "explicit") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "form") (PVar "rows"))) (EIf (EBinOp "==" (EVar "form") (EVar "ExplicitImport")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "nameOf")) (EApp (EApp (EVar "filterList") (EVar "binds")) (EVar "rows")))) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "perUse"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "dropShadowedWild") (EVar "explicit")) (EVar "nameOf"))) (EVar "perUse")))))
(DTypeSig true "explicitImportNames" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "explicitImportNames" ((PVar "namesOf") (PVar "decls")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EIf (EBinOp "==" (EApp (EVar "forms") (EVar "d")) (EVar "ExplicitImport")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "namesOf") (EVar "d"))) (EVar "acc")) (EVar "acc")))) (EVar "omEmpty")) (EVar "decls")))))
(DTypeSig true "withoutShadowedWild" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "withoutShadowedWild" ((PVar "explicit") (PVar "nameOf") (PVar "rowsOf") (PVar "decls")) (EBlock (DoLet false false (PVar "forms") (EApp (EVar "importFormsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "dropShadowedWild") (EVar "explicit")) (EVar "nameOf")) (ETuple (EApp (EVar "forms") (EVar "d")) (EApp (EVar "rowsOf") (EVar "d")))))) (EApp (EVar "writtenImportsOf") (EVar "decls"))))))
(DTypeSig false "dropShadowedWild" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyTuple (TyCon "ImportForm") (TyApp (TyCon "List") (TyVar "r"))) (TyApp (TyCon "List") (TyVar "r"))))))
(DFunDef false "dropShadowedWild" ((PVar "explicit") (PVar "nameOf") (PTuple (PVar "form") (PVar "rows"))) (EIf (EBinOp "==" (EVar "form") (EVar "WildImport")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "r"))) (EVar "explicit"))))) (EVar "rows")) (EVar "rows")))
(DData Private "ImportForm" () ((variant "ExplicitImport" (ConPos)) (variant "WildImport" (ConPos)) (variant "NoBareImport" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ImportForm")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ExplicitImport") (PCon "ExplicitImport")) () (EVar "True")) (arm (PTuple (PCon "WildImport") (PCon "WildImport")) () (EVar "True")) (arm (PTuple (PCon "NoBareImport") (PCon "NoBareImport")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "importFormsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "ImportForm"))))
(DFunDef false "importFormsOf" ((PVar "decls")) (EBlock (DoLet false false (PVar "sites") (EApp (EVar "aliasImportSites") (EVar "decls"))) (DoExpr (ELam ((PVar "d")) (EApp (EApp (EVar "importFormIn") (EVar "sites")) (EVar "d"))))))
(DTypeSig false "importFormIn" (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "Decl") (TyCon "ImportForm"))))
(DFunDef false "importFormIn" ((PVar "sites") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "importFormIn") (EVar "sites")) (EVar "d")))
(DFunDef false "importFormIn" (PWild (PCon "DUse" PWild (PCon "UseWild" PWild) PWild)) (EVar "WildImport"))
(DFunDef false "importFormIn" (PWild (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild)) (EVar "NoBareImport"))
(DFunDef false "importFormIn" ((PVar "sites") (PAs "d" (PCon "DUse" PWild PWild PWild))) (EIf (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d")) (EVar "NoBareImport") (EVar "ExplicitImport")))
(DFunDef false "importFormIn" (PWild PWild) (EVar "NoBareImport"))
(DTypeSig true "writtenImportsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "writtenImportsOf" ((PVar "prog")) (EMatch (EApp (EVar "aliasImportSites") (EVar "prog")) (arm (PList) () (EVar "prog")) (arm (PVar "sites") () (EApp (EApp (EVar "filterList") (ELam ((PVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d"))))) (EVar "prog")))))
(DData Public "AliasSite" () ((variant "AliasSite" (ConNamed (field "asQuals" (TyApp (TyCon "List") (TyCon "String"))) (field "asAlias" (TyCon "String")) (field "asLoc" (TyCon "Loc"))))) ())
(DTypeSig true "aliasImportSites" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "AliasSite"))))
(DFunDef false "aliasImportSites" ((PList)) (EListLit))
(DFunDef false "aliasImportSites" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EVar "aliasImportSites") (EListLit (EVar "d"))) (EApp (EVar "aliasImportSites") (EVar "rest"))))
(DFunDef false "aliasImportSites" ((PCons (PCon "DUse" PWild (PCon "UseAlias" (PVar "quals") (PVar "alias")) (PVar "loc")) (PVar "rest"))) (EBinOp "::" (ERecordCreate "AliasSite" ((fa "asQuals" (EVar "quals")) (fa "asAlias" (EVar "alias")) (fa "asLoc" (EVar "loc")))) (EApp (EVar "aliasImportSites") (EVar "rest"))))
(DFunDef false "aliasImportSites" ((PCons PWild (PVar "rest"))) (EApp (EVar "aliasImportSites") (EVar "rest")))
(DTypeSig false "isAliasMethodImport" (TyFun (TyApp (TyCon "List") (TyCon "AliasSite")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "isAliasMethodImport" ((PVar "sites") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "isAliasMethodImport") (EVar "sites")) (EVar "d")))
(DFunDef false "isAliasMethodImport" ((PVar "sites") (PCon "DUse" PWild (PCon "UseGroup" (PVar "quals") PWild) (PVar "loc"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "asQuals") (EVar "quals")) (EBinOp "==" (EApp (EVar "aliasMethodLoc") (EFieldAccess (EVar "s") "asLoc")) (EVar "loc"))))) (EVar "sites")))
(DFunDef false "isAliasMethodImport" (PWild PWild) (EVar "False"))
(DTypeSig true "aliasMethodLoc" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "aliasMethodLoc" ((PCon "Loc" PWild (PLit (LInt 1)) (PLit (LInt 0)) (PLit (LInt 1)) (PLit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString "<typecheck:alias-method>"))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))
(DFunDef false "aliasMethodLoc" ((PVar "loc")) (EVar "loc"))
(DData Public "TypeCtors" () ((variant "TypeCtors" (ConNamed (field "tcType" (TyCon "String")) (field "tcModule" (TyCon "String")) (field "tcCtors" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "TypeCtors")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TypeCtors" ((rf "tcType" (PVar "$der$a0")) (rf "tcModule" (PVar "$der$a1")) (rf "tcCtors" (PVar "$der$a2"))) false) (PRec "TypeCtors" ((rf "tcType" (PVar "$der$b0")) (rf "tcModule" (PVar "$der$b1")) (rf "tcCtors" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "TypeCtors")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TypeCtors" ((rf "tcType" (PVar "$der$a0")) (rf "tcModule" (PVar "$der$a1")) (rf "tcCtors" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TypeCtors {")) (ELit (LString " tcType = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tcModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", tcCtors = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "ModuleExports" () ((variant "ModuleExports" (ConNamed (field "modId" (TyCon "String")) (field "expValues" (TyApp (TyCon "List") (TyCon "String"))) (field "expTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "expAbstractData" (TyApp (TyCon "List") (TyCon "String"))) (field "expCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "expTypeCtors" (TyApp (TyCon "List") (TyCon "TypeCtors"))) (field "expFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "expInterfaces" (TyApp (TyCon "List") (TyCon "String"))) (field "expIfaceMethods" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "expIfaceOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expTypeOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expCtorOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expValueOrigins" (TyCon "ValueOrigins")) (field "expEffects" (TyApp (TyCon "List") (TyCon "String"))) (field "expEffectOrigins" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expNewtypeCtors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "expAbstractCtors" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "unexportedNames" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String")))) (field "abstractFields" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))) (field "nameSet" (TyCon "NameSet")) (field "ctorTypes" (TyApp (TyCon "NameIndex") (TyCon "String"))) (field "ctorSet" (TyCon "NameSet")) (field "typeSet" (TyCon "NameSet")) (field "ifaceSet" (TyCon "NameSet")) (field "ctorDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "typeDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ifaceDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "labelDeclarers" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ctorsByType" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "valueSet" (TyCon "NameSet")) (field "ownerSet" (TyCon "NameSet"))))) ())
(DTypeSig true "filterInSet" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterInSet" (PWild (PList)) (EListLit))
(DFunDef false "filterInSet" ((PVar "domain") (PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "domain")) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "filterInSet") (EVar "domain")) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "filterInSet") (EVar "domain")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "findExports" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyApp (TyCon "Option") (TyCon "ModuleExports")))))
(DFunDef false "findExports" ((PVar "mid") (PVar "known")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "known")))
(DTypeSig true "isPubExp" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isPubExp" ((PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "nameSet")))
(DTypeSig false "indexExports" (TyFun (TyCon "ModuleExports") (TyCon "ModuleExports")))
(DFunDef false "indexExports" ((PVar "exp")) (ERecordUpdate (EVar "exp") ((fa "nameSet" (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expCtors")) (EFieldAccess (EVar "exp") "expInterfaces")) (EFieldAccess (EVar "exp") "expEffects")))) (fa "ctorTypes" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EFieldAccess (EVar "r") "tcType")))) (EFieldAccess (EVar "r") "tcCtors")))) (EApp (EApp (EVar "newtypesLast") (EVar "exp")) (EFieldAccess (EVar "exp") "expTypeCtors")))))) (fa "ctorSet" (EApp (EVar "nsFromNames") (EApp (EVar "importableCtors") (EVar "exp")))) (fa "typeSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expTypes"))) (fa "ifaceSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expInterfaces"))) (fa "ctorDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expCtorOrigins"))) (fa "typeDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expTypeOrigins"))) (fa "ifaceDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expIfaceOrigins"))) (fa "labelDeclarers" (EApp (EVar "originsByName") (EFieldAccess (EVar "exp") "expEffectOrigins"))) (fa "ctorsByType" (EApp (EVar "groupedCtors") (EFieldAccess (EVar "exp") "expTypeCtors"))) (fa "valueSet" (EApp (EVar "nsFromNames") (EFieldAccess (EVar "exp") "expValues"))) (fa "ownerSet" (EApp (EVar "nsFromNames") (EBinOp "++" (EFieldAccess (EVar "exp") "expTypes") (EFieldAccess (EVar "exp") "expCtors")))))))
(DTypeSig false "newtypesLast" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "newtypesLast" ((PVar "exp") (PVar "rows")) (EMatch (EFieldAccess (EVar "exp") "expNewtypeCtors") (arm (PList) () (EVar "rows")) (arm PWild () (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "isNewtypeExport") (EFieldAccess (EVar "r") "tcType")) (EVar "exp"))))) (EVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "isNewtypeExport") (EFieldAccess (EVar "r") "tcType")) (EVar "exp")))) (EVar "rows"))))))
(DTypeSig true "typeCtorsOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typeCtorsOf" ((PVar "name") (PVar "exp")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "fst"))) (EApp (EApp (EVar "typeCtorHomesOf") (EVar "name")) (EVar "exp"))))
(DTypeSig false "typeCtorHomesOf" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "typeCtorHomesOf" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorsByType")))
(DTypeSig false "groupedCtors" (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "groupedCtors" ((PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "r")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "r") "tcType")) (EVar "m")) (arm (PCon "Some" (PVar "held")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "tcType")) (EApp (EApp (EVar "withHomes") (EVar "r")) (EVar "held"))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "r") "tcType")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EListLit (EFieldAccess (EVar "r") "tcModule"))))) (EFieldAccess (EVar "r") "tcCtors"))) (EVar "m")))))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "withHomes" (TyFun (TyCon "TypeCtors") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withHomes" ((PVar "r") (PVar "held")) (EBlock (DoLet false false (PVar "brought") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "r") "tcCtors")) (EVar "omEmpty"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "held"))) (EVar "omEmpty"))) (DoLet false false (PVar "home") (EFieldAccess (EVar "r") "tcModule")) (DoLet false true (PVar "added") (ELam ((PTuple (PVar "c") (PVar "homes"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "brought")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "home")) (EVar "homes")))) (ETuple (EVar "c") (EBinOp "++" (EVar "homes") (EListLit (EVar "home")))) (ETuple (EVar "c") (EVar "homes"))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "added")) (EVar "held")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EListLit (EVar "home"))))) (EApp (EApp (EVar "filterNotIn") (EVar "known")) (EFieldAccess (EVar "r") "tcCtors")))))))
(DData Public "TypeDeclKind" () ((variant "DeclData" (ConPos)) (variant "DeclAbstractData" (ConPos)) (variant "DeclNewtype" (ConPos)) (variant "DeclAlias" (ConPos))) ())
(DImpl true "Eq" ((TyCon "TypeDeclKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DeclData") (PCon "DeclData")) () (EVar "True")) (arm (PTuple (PCon "DeclAbstractData") (PCon "DeclAbstractData")) () (EVar "True")) (arm (PTuple (PCon "DeclNewtype") (PCon "DeclNewtype")) () (EVar "True")) (arm (PTuple (PCon "DeclAlias") (PCon "DeclAlias")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "TypeDeclKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DeclData") () (ELit (LString "DeclData"))) (arm (PCon "DeclAbstractData") () (ELit (LString "DeclAbstractData"))) (arm (PCon "DeclNewtype") () (ELit (LString "DeclNewtype"))) (arm (PCon "DeclAlias") () (ELit (LString "DeclAlias")))))))
(DTypeSig true "typeDeclOf" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "TypeDeclKind")))))))
(DFunDef false "typeDeclOf" ((PVar "declarer") (PVar "exp") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expTypeOrigins"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "exp")) (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EVar "Some") (ETuple (EVar "d") (EApp (EApp (EVar "declKindIn") (EVar "name")) (EVar "dexp")))))))))
(DTypeSig false "declKindIn" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "TypeDeclKind"))))
(DFunDef false "declKindIn" ((PVar "name") (PVar "dexp")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "dexp")) (EVar "DeclNewtype") (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "dexp") "expAbstractData")) (EVar "DeclAbstractData") (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "dexp"))) (EVar "DeclData") (EIf (EVar "otherwise") (EVar "DeclAlias") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "typeOfCtor" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "typeOfCtor" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorTypes")))
(DTypeSig true "ctorHomesOn" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorHomesOn" ((PVar "declarer") (PVar "exp") (PVar "name")) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EApp (EVar "Some") (EVar "exp")) (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeOfCtor") (EVar "name")) (EVar "dexp"))) (ELam ((PVar "t")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "t")) (EVar "dexp")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "d") (EVar "t")))))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorDeclarers")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "newtypeTypeOfCtor" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "newtypeTypeOfCtor" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expNewtypeCtors")))
(DTypeSig true "isNewtypeExport" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "Bool"))))
(DFunDef false "isNewtypeExport" ((PVar "name") (PVar "exp")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "exp") "expNewtypeCtors"))))
(DTypeSig true "bindsNonCtorExport" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "bindsNonCtorExport" ((PVar "exp") (PVar "name")) (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "typeSet")) (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ifaceSet"))) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "exp") "labelDeclarers"))))
(DTypeSig true "pubUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "pubUsePaths" ((PVar "decls")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pubUsesLocated") (EVar "decls"))))
(DTypeSig true "pubUsesLocated" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "UsePath") (TyCon "Loc")))))
(DFunDef false "pubUsesLocated" () (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "True") (PVar "path") (PVar "loc")) () (EApp (EVar "Some") (ETuple (EVar "path") (EVar "loc")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "plainUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "plainUsePaths" ((PVar "decls")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DUse" (PCon "False") (PCon "UseAlias" PWild PWild) PWild) () (EVar "None")) (arm (PCon "DUse" (PCon "False") (PVar "path") PWild) () (EApp (EVar "Some") (EApp (EVar "unrenamedPath") (EVar "path")))) (arm PWild () (EVar "None"))))) (EApp (EVar "writtenImportsOf") (EVar "decls"))))
(DTypeSig false "unrenamedPath" (TyFun (TyCon "UsePath") (TyCon "UsePath")))
(DFunDef false "unrenamedPath" ((PCon "UseGroup" (PVar "ns") (PVar "members"))) (EApp (EApp (EVar "UseGroup") (EVar "ns")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "useMemberLocal") (EVar "m")) (EApp (EVar "useMemberName") (EVar "m"))))) (EVar "members"))))
(DFunDef false "unrenamedPath" ((PVar "path")) (EVar "path"))
(DTypeSig true "useMemberName" (TyFun (TyCon "UseMember") (TyCon "String")))
(DFunDef false "useMemberName" ((PCon "UseMember" (PVar "n") PWild PWild PWild)) (EVar "n"))
(DData Public "ExpandedMember" () ((variant "ExpandedMember" (ConNamed (field "emOrigin" (TyCon "String")) (field "emLocal" (TyCon "String")) (field "emLoc" (TyCon "Loc")) (field "emCtorHomes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Spelling" () ((variant "Spelling" (ConNamed (field "spName" (TyCon "String")) (field "spCtorHomes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Spelling")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Spelling" ((rf "spName" (PVar "$der$a0")) (rf "spCtorHomes" (PVar "$der$a1"))) false) (PRec "Spelling" ((rf "spName" (PVar "$der$b0")) (rf "spCtorHomes" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Spelling")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Spelling" ((rf "spName" (PVar "$der$a0")) (rf "spCtorHomes" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Spelling {")) (ELit (LString " spName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", spCtorHomes = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "emBindsCtor" (TyFun (TyCon "ExpandedMember") (TyCon "Bool")))
(DFunDef false "emBindsCtor" ((PVar "em")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "em") "emCtorHomes")))
(DTypeSig true "spBindsCtor" (TyFun (TyCon "Spelling") (TyCon "Bool")))
(DFunDef false "spBindsCtor" ((PVar "sp")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "sp") "spCtorHomes")))
(DTypeSig false "memberEntry" (TyFun (TyCon "UseMember") (TyCon "ExpandedMember")))
(DFunDef false "memberEntry" ((PAs "m" (PCon "UseMember" (PVar "name") PWild (PVar "loc") PWild))) (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "name")) (fa "emLocal" (EApp (EVar "useMemberLocal") (EVar "m"))) (fa "emLoc" (EVar "loc")) (fa "emCtorHomes" (EListLit)))))
(DTypeSig false "ctorEntry" (TyFun (TyCon "Loc") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "ExpandedMember"))))
(DFunDef false "ctorEntry" ((PVar "loc") (PTuple (PVar "c") (PVar "homes"))) (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "c")) (fa "emLocal" (EVar "c")) (fa "emLoc" (EVar "loc")) (fa "emCtorHomes" (EVar "homes")))))
(DTypeSig true "expandMemberNames" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "ExpandedMember")))))
(DFunDef false "expandMemberNames" ((PVar "exp") (PAs "m" (PCon "UseMember" (PVar "name") (PCon "False") PWild PWild))) (EIf (EApp (EApp (EVar "bindsNonCtorExport") (EVar "exp")) (EVar "name")) (EListLit (EApp (EVar "memberEntry") (EVar "m"))) (EIf (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "name")) (EVar "exp")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EFieldAccess (EVar "exp") "expAbstractCtors")) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EListLit (EApp (EVar "memberEntry") (EVar "m"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "expandMemberNames" ((PVar "exp") (PAs "m" (PCon "UseMember" (PVar "name") (PCon "True") (PVar "loc") PWild))) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit (EApp (EVar "memberEntry") (EVar "m"))) (EIf (EApp (EApp (EVar "isLabelOnly") (EVar "name")) (EVar "exp")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "ctors") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorHomesOf") (EVar "name")) (EVar "exp")))) (DoLet false false (PVar "spelled") (EIf (EBinOp "&&" (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "ctorSet")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "fst") (EVar "c")) (EVar "name")))) (EVar "ctors")))) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "ctorHomes") (EVar "exp")) (EVar "name")))) (EListLit))) (DoExpr (EBinOp "::" (EApp (EVar "memberEntry") (EVar "m")) (EApp (EApp (EMethodRef "map") (EApp (EVar "ctorEntry") (EVar "loc"))) (EBinOp "++" (EVar "spelled") (EVar "ctors")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ctorHomes" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorHomes" ((PVar "exp") (PVar "name")) (EApp (EApp (EVar "optionOr") (EListLit (EFieldAccess (EVar "exp") "modId"))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exp") "ctorDeclarers"))))
(DTypeSig true "isLabelOnly" (TyFun (TyCon "String") (TyFun (TyCon "ModuleExports") (TyCon "Bool"))))
(DFunDef false "isLabelOnly" ((PVar "name") (PVar "exp")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "exp") "labelDeclarers")) (EApp (EVar "not") (EApp (EApp (EVar "nsHas") (EVar "name")) (EFieldAccess (EVar "exp") "typeSet")))))
(DTypeSig true "singleImportName" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "singleImportName" ((PVar "ns")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EApp (EVar "last") (EVar "ns")) (EVar "None")))
(DTypeSig true "pathBoundNames" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "Spelling")))))
(DFunDef false "pathBoundNames" ((PCon "UseName" (PVar "ns")) PWild) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (EApp (EApp (EVar "Spelling") (EVar "n")) (EListLit)))) (arm (PCon "None") () (EListLit))))
(DFunDef false "pathBoundNames" ((PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "em")) (EApp (EApp (EVar "Spelling") (EFieldAccess (EVar "em") "emLocal")) (EFieldAccess (EVar "em") "emCtorHomes")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members"))))
(DFunDef false "pathBoundNames" ((PCon "UseWild" PWild) (PVar "exp")) (EApp (EVar "wildBoundNames") (EVar "exp")))
(DFunDef false "pathBoundNames" ((PCon "UseAlias" PWild (PVar "a")) (PVar "exp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "sp")) (EApp (EApp (EVar "Spelling") (EApp (EApp (EVar "qualifiedLocal") (EVar "a")) (EFieldAccess (EVar "sp") "spName"))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EApp (EVar "wildBoundNames") (EVar "exp"))))
(DTypeSig false "wildBoundNames" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "Spelling"))))
(DFunDef false "wildBoundNames" ((PVar "exp")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "Spelling") (EVar "n")) (EListLit)))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expTypes")) (EFieldAccess (EVar "exp") "expInterfaces"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Spelling") (EVar "c")) (EApp (EApp (EVar "ctorHomes") (EVar "exp")) (EVar "c"))))) (EApp (EVar "importableCtors") (EVar "exp")))))
(DTypeSig false "importableCtors" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importableCtors" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expNewtypeCtors") (arm (PList) () (EFieldAccess (EVar "exp") "expCtors")) (arm (PVar "newtypes") () (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "/=" (EVar "d") (EFieldAccess (EVar "exp") "modId")))) (EFieldAccess (EVar "exp") "expCtorOrigins")))) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "newtypes"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "own"))) (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "carried"))))) (EFieldAccess (EVar "exp") "expCtors"))))))))
(DTypeSig true "boundIn" (TyFun (TyCon "Ns") (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "boundIn" ((PCon "NsCtor") PWild PWild (PVar "bound")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "sp")) (EFieldAccess (EVar "sp") "spName"))) (EApp (EApp (EVar "filterList") (EVar "spBindsCtor")) (EVar "bound"))))
(DFunDef false "boundIn" ((PCon "NsType") (PVar "path") (PVar "exp") (PVar "bound")) (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "typeSet")) (EApp (EVar "plainSpellings") (EVar "bound"))))
(DFunDef false "boundIn" ((PCon "NsIface") (PVar "path") (PVar "exp") (PVar "bound")) (EApp (EApp (EApp (EVar "filterNsInSetFor") (EVar "path")) (EFieldAccess (EVar "exp") "ifaceSet")) (EApp (EVar "plainSpellings") (EVar "bound"))))
(DFunDef false "boundIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig true "plainSpellings" (TyFun (TyApp (TyCon "List") (TyCon "Spelling")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "plainSpellings" () (EApp (EMethodRef "filterMap") (ELam ((PVar "sp")) (EIf (EApp (EVar "spBindsCtor") (EVar "sp")) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "sp") "spName"))))))
(DTypeSig true "typeOnlyCtorRows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "typeOnlyCtorRows" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "p"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "c") (PVar "t"))) (ETuple (EVar "c") (ETuple (EApp (EVar "useModId") (EVar "p")) (EVar "t"))))) (EApp (EApp (EVar "typeOnlyCtors") (EVar "p")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "carriedPaths") (EVar "FullView")) (EVar "prog"))))
(DTypeSig true "typeOnlyCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "typeOnlyCtors" ((PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "UseMember" (PVar "name") (PCon "False") PWild PWild) () (EApp (EApp (EVar "ctorsOfNamedType") (EVar "exp")) (EVar "name"))) (arm PWild () (EListLit))))) (EVar "members")))
(DFunDef false "typeOnlyCtors" ((PCon "UseName" (PVar "ns")) (PVar "exp")) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "name")) () (EApp (EApp (EVar "ctorsOfNamedType") (EVar "exp")) (EVar "name"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "typeOnlyCtors" (PWild PWild) (EListLit))
(DTypeSig true "refusedAbstractCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refusedAbstractCtors" ((PVar "known") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EMatch (EApp (EApp (EVar "findExports") (EApp (EVar "useModId") (EVar "p"))) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "refusedInPath") (ELam ((PVar "m")) (EApp (EApp (EVar "findExports") (EVar "m")) (EVar "known")))) (EVar "p")) (EVar "exp"))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EVar "carriedPaths") (EVar "FullView")) (EVar "prog"))))
(DTypeSig false "refusedInPath" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "refusedInPath" ((PVar "declarer") (PCon "UseGroup" PWild (PVar "members")) (PVar "exp")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "UseMember" (PVar "t") (PCon "True") PWild PWild) () (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "row")) (EIf (EBinOp "==" (EApp (EVar "snd") (EVar "row")) (EVar "t")) (EApp (EVar "Some") (EApp (EVar "fst") (EVar "row"))) (EVar "None")))) (EBinOp "++" (EFieldAccess (EVar "exp") "expAbstractCtors") (EFieldAccess (EVar "exp") "expNewtypeCtors"))) (EApp (EApp (EApp (EVar "hiddenCtors") (EVar "declarer")) (EVar "exp")) (EVar "t")))) (arm PWild () (EListLit))))) (EVar "members")))
(DFunDef false "refusedInPath" (PWild PWild PWild) (EListLit))
(DTypeSig true "hiddenCtors" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "hiddenCtors" ((PVar "declarer") (PVar "exp") (PVar "t")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "exp"))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "typeDeclOf") (EVar "declarer")) (EVar "exp")) (EVar "t"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "d") PWild) () (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "==" (EVar "d") (EFieldAccess (EVar "exp") "modId")) (EVar "None") (EApp (EVar "declarer") (EVar "d")))) (ELam ((PVar "dexp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "dexp"))) (ELam ((PVar "cs")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "c")) (EFieldAccess (EVar "exp") "ctorDeclarers")) (EApp (EVar "Some") (EListLit (EFieldAccess (EVar "exp") "modId")))))) (EVar "cs")) (EApp (EVar "Some") (EVar "cs")) (EVar "None"))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ctorsOfNamedType" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorsOfNamedType" ((PVar "exp") (PVar "name")) (EIf (EApp (EApp (EVar "isNewtypeExport") (EVar "name")) (EVar "exp")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EVar "c") (EVar "name")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorsOf") (EVar "name")) (EVar "exp")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "useBaseName" (TyFun (TyCon "UsePath") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "useBaseName" ((PCon "UseAlias" PWild (PVar "a")) (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "p") (PVar "base")) ((GBool (EBinOp "==" (EVar "p") (EVar "a")))) (EVar "base")) (arm PWild () (EVar "n"))))
(DFunDef false "useBaseName" (PWild (PVar "n")) (EVar "n"))
(DTypeSig true "filterNsInSetFor" (TyFun (TyCon "UsePath") (TyFun (TyCon "NameSet") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "filterNsInSetFor" ((PVar "path") (PVar "domain") (PVar "names")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "nsHas") (EApp (EApp (EVar "useBaseName") (EVar "path")) (EVar "n"))) (EVar "domain")))) (EVar "names")))
(DTypeSig true "originsByName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "originsByName" ((PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EApp (EApp (EApp (EVar "addProvenance") (EVar "m")) (EVar "n")) (EVar "d")))) (EVar "omEmpty")) (EVar "rows")))
(DTypeSig false "addProvenance" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "addProvenance" ((PVar "prov") (PVar "n") (PVar "mid")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "prov")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "mid"))) (EVar "prov"))) (arm (PCon "Some" (PVar "mids")) () (EIf (EApp (EApp (EVar "contains") (EVar "mid")) (EVar "mids")) (EVar "prov") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "mids") (EListLit (EVar "mid")))) (EVar "prov"))))))
(DData Public "ValueDecl" () ((variant "ValueDecl" (ConNamed (field "vdModule" (TyCon "String")) (field "vdName" (TyCon "String")) (field "vdNs" (TyCon "Ns"))))) ())
(DImpl true "Eq" ((TyCon "ValueDecl")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$a0")) (rf "vdName" (PVar "$der$a1")) (rf "vdNs" (PVar "$der$a2"))) false) (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$b0")) (rf "vdName" (PVar "$der$b1")) (rf "vdNs" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ValueDecl")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ValueDecl" ((rf "vdModule" (PVar "$der$a0")) (rf "vdName" (PVar "$der$a1")) (rf "vdNs" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ValueDecl {")) (ELit (LString " vdModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", vdName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", vdNs = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "coreExports" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports")))
(DFunDef false "coreExports" ((PVar "preludeDecls")) (EApp (EApp (EApp (EApp (EVar "buildExports") (EVar "coreImports")) (EVar "omEmpty")) (ELit (LString "core"))) (EVar "preludeDecls")))
(DTypeSig false "coreImports" (TyCon "ModuleExports"))
(DFunDef false "coreImports" () (EApp (EVar "indexExports") (ERecordCreate "ModuleExports" ((fa "modId" (ELit (LString "core"))) (fa "expValues" (EListLit)) (fa "expTypes" (EListLit)) (fa "expAbstractData" (EListLit)) (fa "expCtors" (EListLit)) (fa "expTypeCtors" (EListLit)) (fa "expFieldOwners" (EListLit)) (fa "expInterfaces" (EListLit)) (fa "expIfaceMethods" (EListLit)) (fa "expIfaceOrigins" (EListLit)) (fa "expTypeOrigins" (EListLit)) (fa "expCtorOrigins" (EListLit)) (fa "expValueOrigins" (EApp (EVar "valueOrigins") (EListLit))) (fa "expEffects" (EListLit)) (fa "expEffectOrigins" (EListLit)) (fa "expAbstractCtors" (EListLit)) (fa "unexportedNames" (ELam (PWild) (EListLit))) (fa "abstractFields" (ELam (PWild) (EListLit))) (fa "expNewtypeCtors" (EListLit)) (fa "nameSet" (EVar "nsEmpty")) (fa "ctorTypes" (EVar "niEmpty")) (fa "ctorSet" (EVar "nsEmpty")) (fa "typeSet" (EVar "nsEmpty")) (fa "ifaceSet" (EVar "nsEmpty")) (fa "ctorDeclarers" (EVar "omEmpty")) (fa "typeDeclarers" (EVar "omEmpty")) (fa "ifaceDeclarers" (EVar "omEmpty")) (fa "labelDeclarers" (EVar "omEmpty")) (fa "ctorsByType" (EVar "omEmpty")) (fa "valueSet" (EVar "nsEmpty")) (fa "ownerSet" (EVar "nsEmpty"))))))
(DTypeSig true "corePrivateNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "corePrivateNames" ((PVar "preludeDecls")) (EApp (EApp (EVar "omFromNames") (EApp (EFieldAccess (EApp (EVar "coreExports") (EVar "preludeDecls")) "unexportedNames") (ELit LUnit))) (EVar "omEmpty")))
(DData Public "ExpNs" ("a") ((variant "ExpNs" (ConNamed (field "nsGet" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))) (field "nsDirectOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))) (field "nsFullOf" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))) (field "nsCarry" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))))) ())
(DTypeSig false "exportedExtern" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedExtern" ((PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "generatedExternSpelling") (EVar "n"))) (EListLit) (EListLit (EVar "n"))))
(DTypeSig true "nsValues" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsValues" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expValues"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DTypeSig" (PCon "True") (PVar "n") PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edPub" (PCon "True")) (rf "edName" (PVar "n"))) true)) () (EApp (EVar "exportedExtern") (EVar "n"))) (arm (PCon "DFunDef" (PCon "True") (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DLetGroup" (PCon "True") (PVar "binds")) () (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DTypeSig" PWild (PVar "n") PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) () (EApp (EVar "exportedExtern") (EVar "n"))) (arm (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm (PCon "DLetGroup" PWild (PVar "binds")) () (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedValuesFrom") (EVar "src")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsTypes" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsTypes" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expTypes"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DTypeAlias" ((rf "tyAliasPub" (PCon "True")) (rf "tyAliasName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DData" ((rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm (PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expTypes")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsAbstractData" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsAbstractData" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractData"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n"))) false) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expAbstractData")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsCtors" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (EVar "con"))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeCtor" (PVar "con"))) false) () (EListLit (EVar "con"))) (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "reexportedCtors")))))
(DTypeSig true "nsTypeCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nsTypeCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "tcType") (EFieldAccess (EVar "r") "tcCtors")))) (EFieldAccess (EVar "exp") "expTypeCtors")))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "n") (EListLit (EVar "con"))))) (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EListLit (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs"))))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "n") (EListLit (EVar "con"))))) (arm (PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EListLit (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "variantName")) (EVar "vs"))))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig true "nsFieldOwners" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsFieldOwners" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "f") (PTuple (PVar "owner") PWild))) (ETuple (EVar "f") (EVar "owner")))) (EFieldAccess (EVar "exp") "expFieldOwners")))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisPublic")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldOwners")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldOwners")) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "fieldOwnerKey" (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "fieldOwnerKey" ((PTuple (PVar "field") (PVar "owner"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "originKey") (EVar "owner")))) (ELit (LString ""))))
(DTypeSig false "carriedFieldOwners" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "carriedFieldOwners" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "originKey")) (EApp (EApp (EFieldAccess (EVar "nsTypeOrigins") "nsCarry") (EVar "path")) (EVar "src")))) (EVar "omEmpty"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "owner"))) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "owner"))) (EVar "ctors")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "owner"))) (EVar "types"))))) (EFieldAccess (EVar "src") "expFieldOwners")))))
(DTypeSig true "nsInterfaces" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsInterfaces" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expInterfaces"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" (PVar "n"))) true) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "name" (PVar "n"))) true) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (EVar "carriedInterfaceNames")))))
(DTypeSig false "carriedInterfaceNames" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedInterfaceNames" ((PVar "path") (PVar "src")) (EApp (EApp (EVar "filterInSet") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expInterfaces")) (EVar "omEmpty"))) (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))))
(DTypeSig true "nsIfaceMethods" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "nsIfaceMethods" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expIfaceMethods"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "name" (PVar "n")) (rf "methods" None)) true) () (EListLit (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNm")) (EVar "methods"))))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DInterface" ((rf "name" (PVar "n")) (rf "methods" None)) true) () (EListLit (ETuple (EVar "n") (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNm")) (EVar "methods"))))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "ifaceMethodPairs") (EVar "src")) (EApp (EApp (EVar "carriedInterfaceNames") (EVar "path")) (EVar "src"))))))))
(DTypeSig true "nsIfaceOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsIfaceOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expIfaceOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedOriginsFrom") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EFieldAccess (EVar "src") "expIfaceOrigins")))))))
(DTypeSig true "nsTypeOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsTypeOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expTypeOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedOriginsFrom") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EFieldAccess (EVar "src") "expTypeOrigins")))))))
(DTypeSig true "nsCtorOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsCtorOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expCtorOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (EVar "o"))) (EVar "carried")))) (EFieldAccess (EVar "src") "expCtorOrigins")))))))))
(DTypeSig false "carriedOriginsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedOriginsFrom" ((PVar "names") (PVar "origins")) (EBlock (DoLet false false (PVar "carried") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "o"))) (EVar "carried")))) (EVar "origins")))))
(DTypeSig false "nsValueOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))
(DFunDef false "nsValueOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (EVar "valueOriginRows")) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EApp (EApp (EVar "carriedValueOriginsFrom") (EVar "src")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))
(DTypeSig false "carriedValueOriginsFrom" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))))
(DFunDef false "carriedValueOriginsFrom" ((PVar "src") (PVar "bindings")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "src"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expValues")) (EVar "omEmpty"))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "origin")) (ELam ((PVar "local")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "local") (EVar "d")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls"))))))) (DoLet false true (PVar "methodRowsOf") (ELam ((PVar "owner")) (ELam ((PVar "m")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EBinOp "==" (EFieldAccess (EVar "d") "vdModule") (EVar "owner"))))) (EApp (EApp (EVar "rowsOf") (EVar "m")) (EVar "m")))))) (DoExpr (EApp (EApp (EVar "dedupBy") (EVar "valueRowKey")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "l"))) (EApp (EApp (EVar "rowsOf") (EVar "o")) (EVar "l")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "values")))) (EVar "bindings"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "owner") (PVar "m"))) (EApp (EApp (EVar "methodRowsOf") (EVar "owner")) (EVar "m")))) (EApp (EApp (EVar "carriedIfaceMethods") (EVar "src")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bindings")))))))))
(DTypeSig false "valueRowKey" (TyFun (TyTuple (TyCon "String") (TyCon "ValueDecl")) (TyCon "String")))
(DFunDef false "valueRowKey" ((PTuple (PVar "local") (PVar "d"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EVar "local")) (EApp (EVar "lenKey") (EFieldAccess (EVar "d") "vdModule"))) (EApp (EVar "lenKey") (EFieldAccess (EVar "d") "vdName"))))
(DData Abstract "ValueOrigins" () ((variant "ValueOrigins" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl")))))))) ())
(DTypeSig true "valueOrigins" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyCon "ValueOrigins")))
(DFunDef false "valueOrigins" ((PVar "rows")) (EApp (EApp (EVar "ValueOrigins") (EVar "rows")) (EApp (EVar "Ref") (EVar "None"))))
(DTypeSig true "valueOriginRows" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl")))))
(DFunDef false "valueOriginRows" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expValueOrigins") (arm (PCon "ValueOrigins" (PVar "rows") PWild) () (EVar "rows"))))
(DTypeSig true "valueDeclsByName" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "ValueDecl")))))
(DFunDef false "valueDeclsByName" ((PVar "exp")) (EMatch (EFieldAccess (EVar "exp") "expValueOrigins") (arm (PCon "ValueOrigins" (PVar "rows") (PVar "index")) () (EMatch (EUnOp "!" (EMethodRef "index")) (arm (PCon "Some" (PVar "found")) () (EVar "found")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "d"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m")) (arm (PCon "Some" (PVar "ds")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "d")))) (EVar "ds")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "ds") (EListLit (EVar "d")))) (EVar "m")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EListLit (EVar "d"))) (EVar "m")))))) (EVar "omEmpty")) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "$setRef") (EMethodRef "index")) (EApp (EVar "Some") (EVar "found")))) (DoExpr (EVar "found"))))))))
(DTypeSig true "nsEffects" (TyApp (TyCon "ExpNs") (TyCon "String")))
(DFunDef false "nsEffects" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expEffects"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DEffect" (PCon "True") (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PCon "DEffect" PWild (PVar "n") PWild PWild PWild PWild) () (EListLit (EVar "n"))) (arm PWild () (EListLit))))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EMatch (EVar "path") (arm (PCon "UseWild" PWild) () (EFieldAccess (EVar "src") "expEffects")) (arm PWild () (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expEffects")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))))
(DTypeSig false "nsEffectOrigins" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsEffectOrigins" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expEffectOrigins"))) (fa "nsDirectOf" (ELam (PWild) (EListLit))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (ELam ((PVar "path") (PVar "src")) (EMatch (EVar "path") (arm (PCon "UseWild" PWild) () (EFieldAccess (EVar "src") "expEffectOrigins")) (arm PWild () (EApp (EApp (EVar "carriedLabels") (EFieldAccess (EVar "src") "labelDeclarers")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))))))))
(DTypeSig false "carriedLabels" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedLabels" ((PVar "declarers")) (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "o") (PVar "l"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EVar "l") (EVar "m")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "o")) (EVar "declarers")))))))
(DTypeSig true "nsNewtypeCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsNewtypeCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expNewtypeCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DNewtype" ((rf "newtypePub" (PCon "True")) (rf "newtypeName" (PVar "n")) (rf "newtypeCtor" (PVar "con"))) false) () (EListLit (ETuple (EVar "con") (EVar "n")))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "nsAbstractCtors" (TyApp (TyCon "ExpNs") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "nsAbstractCtors" () (ERecordCreate "ExpNs" ((fa "nsGet" (ELam ((PVar "exp")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (fa "nsDirectOf" (ELam ((PVar "d")) (EMatch (EVar "d") (arm (PRec "DData" ((rf "dataVis" (PCon "VisAbstract")) (rf "dataName" (PVar "n")) (rf "dataCtors" (PVar "vs"))) false) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EApp (EVar "variantName") (EVar "v")) (EVar "n")))) (EVar "vs"))) (arm PWild () (EListLit))))) (fa "nsFullOf" (ELam (PWild) (EListLit))) (fa "nsCarry" (EVar "noCarry")))))
(DTypeSig false "noCarry" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "noCarry" (PWild PWild) (EListLit))
(DTypeSig true "exportsIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "exportsIn" ((PVar "ns") (PVar "exp")) (EApp (EFieldAccess (EVar "ns") "nsGet") (EVar "exp")))
(DTypeSig true "directIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "directIn" ((PVar "ns") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (EFieldAccess (EVar "ns") "nsDirectOf")) (EVar "prog")))
(DTypeSig true "declExportsIn" (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "declExportsIn" ((PVar "ns") (PVar "d")) (EApp (EVar "isNonEmptyL") (EApp (EFieldAccess (EVar "ns") "nsDirectOf") (EVar "d"))))
(DTypeSig true "declExportsCtors" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declExportsCtors" ((PVar "d")) (EBinOp "&&" (EApp (EApp (EVar "declExportsIn") (EVar "nsTypeCtors")) (EVar "d")) (EApp (EVar "not") (EApp (EApp (EVar "declExportsIn") (EVar "nsNewtypeCtors")) (EVar "d")))))
(DTypeSig true "exportedValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedValueNames" ((PVar "prog")) (EApp (EApp (EVar "valueNamesUnder") (EVar "ExportedView")) (EVar "prog")))
(DTypeSig true "valueNamesUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueNamesUnder" ((PVar "view") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (ELam ((PVar "d")) (EBinOp "++" (EApp (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "nsValues")) (EVar "d")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "d")))))) (EVar "prog")))
(DTypeSig false "scanDecls" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "scanDecls" ((PVar "f") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "scanDecl") (EVar "f"))) (EVar "prog")))
(DTypeSig false "scanDecl" (TyFun (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "scanDecl" ((PVar "f") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "scanDecl") (EVar "f")) (EVar "d")))
(DFunDef false "scanDecl" ((PVar "f") (PVar "d")) (EApp (EVar "f") (EVar "d")))
(DData Public "ExportView" () ((variant "ExportedView" (ConPos)) (variant "FullView" (ConPos))) ())
(DTypeSig true "viewOf" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "ExportView"))))
(DFunDef false "viewOf" ((PVar "subject") (PVar "mid")) (EIf (EBinOp "==" (EVar "subject") (EApp (EVar "Some") (EVar "mid"))) (EVar "FullView") (EVar "ExportedView")))
(DTypeSig true "subjectOf" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "subjectOf" ((PVar "siblings") (PVar "mid")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EFieldAccess (EVar "p") "spSubject"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "spSibling") (EVar "mid")))) (EVar "siblings"))))
(DTypeSig true "viewFor" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ExportView")))))
(DFunDef false "viewFor" ((PVar "siblings") (PVar "importer") (PVar "mid")) (EApp (EApp (EVar "viewOf") (EApp (EApp (EVar "subjectOf") (EVar "siblings")) (EVar "importer"))) (EVar "mid")))
(DTypeSig true "isSubjectIn" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSubjectIn" ((PVar "siblings") (PVar "mid")) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "spSubject") (EVar "mid")))) (EVar "siblings")))
(DTypeSig false "ruleOf" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "ruleOf" ((PCon "ExportedView") (PVar "ns") (PVar "d")) (EApp (EFieldAccess (EVar "ns") "nsDirectOf") (EVar "d")))
(DFunDef false "ruleOf" ((PCon "FullView") (PVar "ns") (PVar "d")) (EApp (EFieldAccess (EVar "ns") "nsFullOf") (EVar "d")))
(DTypeSig true "directUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "ExpNs") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "directUnder" ((PVar "view") (PVar "ns") (PVar "prog")) (EApp (EApp (EVar "scanDecls") (EApp (EApp (EVar "ruleOf") (EVar "view")) (EVar "ns"))) (EVar "prog")))
(DTypeSig true "carriedPaths" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath")))))
(DFunDef false "carriedPaths" ((PCon "ExportedView") (PVar "prog")) (EApp (EVar "pubUsePaths") (EVar "prog")))
(DFunDef false "carriedPaths" ((PCon "FullView") (PVar "prog")) (EBinOp "++" (EApp (EVar "pubUsePaths") (EVar "prog")) (EApp (EVar "plainUsePaths") (EVar "prog"))))
(DTypeSig true "carriedRows" (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "carriedRows" ((PVar "nameOf") (PVar "settles") (PVar "rowsOf") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EApp (EApp (EVar "settledNames") (EVar "settles")) (EVar "paths"))) (EVar "nameOf")) (EVar "rowsOf")) (EVar "paths")))
(DTypeSig true "settledNames" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "settledNames" ((PVar "settles") (PVar "paths")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isWildPath") (EVar "p"))))) (EVar "paths")) (arm (PList) () (EVar "omEmpty")) (arm (PVar "explicit") () (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "explicit")) (EApp (EVar "listLen") (EVar "paths"))) (EVar "omEmpty") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "settles")) (EVar "explicit"))) (EVar "omEmpty"))))))
(DTypeSig true "carriedUnder" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyVar "r") (TyCon "String")) (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyVar "r"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyVar "r")))))))
(DFunDef false "carriedUnder" ((PVar "settled") (PVar "nameOf") (PVar "rowsOf") (PVar "paths")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "settled")) (ELit (LInt 0))) (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EVar "paths")) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EIf (EApp (EVar "isWildPath") (EVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "nameOf") (EVar "r"))) (EVar "settled"))))) (EApp (EVar "rowsOf") (EVar "p"))) (EApp (EVar "rowsOf") (EVar "p"))))) (EVar "paths")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isWildPath" (TyFun (TyCon "UsePath") (TyCon "Bool")))
(DFunDef false "isWildPath" ((PCon "UseWild" PWild)) (EVar "True"))
(DFunDef false "isWildPath" (PWild) (EVar "False"))
(DTypeSig true "namesWritten" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesWritten" ((PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DFunDef false "namesWritten" ((PCon "UseGroup" PWild (PVar "members"))) (EApp (EApp (EMethodRef "map") (EVar "useMemberLocal")) (EVar "members")))
(DFunDef false "namesWritten" ((POr (PCon "UseWild" PWild) (PCon "UseAlias" PWild PWild))) (EListLit))
(DTypeSig true "buildExportsWith" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleExports")))))))
(DFunDef false "buildExportsWith" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog") (PVar "ifaceVals")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildSurface") (EVar "ExportedView")) (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EVar "ifaceVals")))
(DTypeSig true "buildExports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "buildExports" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "buildExportsWith") (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "identity")) (EApp (EVar "pubIfaceMethodSets") (EVar "prog")))))
(DTypeSig true "fullExportsOf" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ModuleExports"))))))
(DFunDef false "fullExportsOf" ((PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildSurface") (EVar "FullView")) (EVar "coreExp")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsIfaceMethods")) (EVar "prog")))))
(DTypeSig true "withSubjectView" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))))))
(DFunDef false "withSubjectView" (PWild (PVar "known") (PCon "None")) (EVar "known"))
(DFunDef false "withSubjectView" ((PVar "coreExp") (PVar "known") (PCon "Some" (PTuple (PVar "mid") (PVar "prog")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EApp (EApp (EApp (EVar "fullExportsOf") (EVar "coreExp")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (EVar "known")))
(DTypeSig false "buildSurface" (TyFun (TyCon "ExportView") (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ModuleExports"))))))))
(DFunDef false "buildSurface" ((PVar "view") (PVar "coreExp") (PVar "known") (PVar "modId") (PVar "prog") (PVar "ifaceVals")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "prog"))) (DoLet false false (PVar "sourceOf") (EApp (EApp (EVar "reexportSource") (EVar "coreExp")) (EVar "known"))) (DoLet false true (PVar "carriage") (ELam ((PVar "ns")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))))) (DoLet false false (PVar "namedTypes") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsTypes"))) (EVar "paths"))) (DoLet false false (PVar "namedCtors") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsCtors"))) (EVar "paths"))) (DoLet false false (PVar "namedIfaces") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsInterfaces"))) (EVar "paths"))) (DoLet false false (PVar "namedEffects") (EApp (EApp (EVar "settledNames") (EApp (EVar "carriage") (EVar "nsEffects"))) (EVar "paths"))) (DoLet false false (PVar "namedValues") (EApp (EApp (EVar "settledNames") (EVar "namesWritten")) (EVar "paths"))) (DoLet false true (PVar "carried") (ELam ((PVar "settled")) (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "identity")) (EApp (EVar "carriage") (EVar "ns"))) (EVar "paths"))))) (DoLet false true (PVar "carriedRowsOf") (ELam ((PVar "settled")) (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "settled")) (EVar "fst")) (EApp (EVar "carriage") (EVar "ns"))) (EVar "paths"))))) (DoLet false false (PVar "ownedHere") (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "modId"))))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsValues")) (EVar "prog"))) (DoLet false false (PVar "types") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsTypes")) (EVar "prog"))) (DoLet false false (PVar "ctors") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsCtors")) (EVar "prog"))) (DoLet false false (PVar "ifaces") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsInterfaces")) (EVar "prog"))) (DoLet false false (PVar "effects") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsEffects")) (EVar "prog"))) (DoLet false false (PVar "ownRows") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ownValueRow") (EVar "modId")) (EVar "NsValue"))) (EVar "values")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ownValueRow") (EVar "modId")) (EVar "NsMethod"))) (EVar "ifaceVals")))) (DoLet false false (PVar "valueRows") (EApp (EApp (EApp (EVar "carriedUnder") (EVar "namedValues")) (EVar "fst")) (EApp (EVar "carriage") (EVar "nsValueOrigins")))) (DoLet false false (PVar "imported") (EMatch (EVar "view") (arm (PCon "ExportedView") () (EListLit)) (arm (PCon "FullView") () (EApp (EVar "valueRows") (EApp (EVar "plainUsePaths") (EVar "prog")))))) (DoLet false false (PVar "newtypeCtors") (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsNewtypeCtors")) (EVar "prog"))) (DoLet false false (PVar "ownTypes") (EApp (EApp (EVar "omFromNames") (EVar "types")) (EVar "omEmpty"))) (DoLet false false (PVar "ownIfaces") (EApp (EApp (EVar "omFromNames") (EVar "ifaces")) (EVar "omEmpty"))) (DoLet false false (PVar "ownEffects") (EApp (EApp (EVar "omFromNames") (EVar "effects")) (EVar "omEmpty"))) (DoLet false false (PVar "ownCtors") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterNotIn") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "newtypeCtors"))) (EVar "omEmpty"))) (EVar "ctors"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "indexExports") (ERecordCreate "ModuleExports" ((fa "modId" (EVar "modId")) (fa "expValues" (EBinOp "++" (EBinOp "++" (EVar "values") (EVar "ifaceVals")) (EApp (EApp (EVar "carried") (EVar "namedValues")) (EVar "nsValues")))) (fa "expTypes" (EBinOp "++" (EVar "types") (EApp (EApp (EVar "filterNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carried") (EVar "namedTypes")) (EVar "nsTypes"))))) (fa "expAbstractData" (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractData")) (EVar "prog")) (EApp (EApp (EVar "filterNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carried") (EVar "namedTypes")) (EVar "nsAbstractData"))))) (fa "expCtors" (EBinOp "++" (EVar "ctors") (EApp (EApp (EVar "filterNotIn") (EVar "ownCtors")) (EApp (EApp (EVar "carried") (EVar "namedCtors")) (EVar "nsCtors"))))) (fa "expTypeCtors" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "t") (PVar "cs"))) (ERecordCreate "TypeCtors" ((fa "tcType" (EVar "t")) (fa "tcModule" (EVar "modId")) (fa "tcCtors" (EVar "cs")))))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsTypeCtors")) (EVar "prog"))) (EApp (EApp (EVar "withoutCtors") (EVar "ownCtors")) (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "tcType")) (EVar "ownTypes"))))) (EApp (EApp (EVar "carriedCtorRows") (EVar "sourceOf")) (EVar "paths")))))) (fa "expFieldOwners" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "f") (PVar "c"))) (ETuple (EVar "f") (ETuple (EVar "c") (EVar "modId"))))) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsFieldOwners")) (EVar "prog"))) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PTuple (PVar "owner") PWild))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "owner")) (EVar "ownCtors"))))) (EApp (EApp (EVar "dedupBy") (EVar "fieldOwnerKey")) (EApp (EApp (EApp (EApp (EVar "carriedUnder") (EVar "namedCtors")) (EBinOp "<<" (EVar "fst") (EVar "snd"))) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "carriedFieldOwners") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path"))))) (EVar "paths")))))) (fa "expInterfaces" (EBinOp "++" (EVar "ifaces") (EApp (EApp (EVar "filterNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carried") (EVar "namedIfaces")) (EVar "nsInterfaces"))))) (fa "expIfaceMethods" (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "prog")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedIfaces")) (EVar "nsIfaceMethods"))))) (fa "expIfaceOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "ifaces")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownIfaces")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedIfaces")) (EVar "nsIfaceOrigins"))))) (fa "expTypeOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "types")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownTypes")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedTypes")) (EVar "nsTypeOrigins"))))) (fa "expCtorOrigins" (EApp (EApp (EApp (EVar "ctorOriginRows") (EApp (EVar "ownedHere") (EVar "ctors"))) (EVar "ownCtors")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownCtors")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedCtors")) (EVar "nsCtorOrigins"))))) (fa "expValueOrigins" (EApp (EVar "valueOrigins") (EApp (EApp (EApp (EVar "ownSettled") (EVar "ownRows")) (EApp (EVar "valueRows") (EApp (EVar "pubUsePaths") (EVar "prog")))) (EVar "imported")))) (fa "expEffects" (EBinOp "++" (EVar "effects") (EApp (EApp (EVar "filterNotIn") (EVar "ownEffects")) (EApp (EApp (EVar "carried") (EVar "namedEffects")) (EVar "nsEffects"))))) (fa "expEffectOrigins" (EBinOp "++" (EApp (EVar "ownedHere") (EVar "effects")) (EApp (EApp (EVar "rowsNotIn") (EVar "ownEffects")) (EApp (EApp (EVar "carriedRowsOf") (EVar "namedEffects")) (EVar "nsEffectOrigins"))))) (fa "expNewtypeCtors" (EVar "newtypeCtors")) (fa "expAbstractCtors" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractCtors")) (EVar "prog"))) (fa "unexportedNames" (ELam (PWild) (EApp (EApp (EVar "unexportedUnder") (EVar "view")) (EVar "prog")))) (fa "abstractFields" (ELam (PWild) (EApp (EApp (EVar "abstractFieldsUnder") (EVar "view")) (EVar "prog")))) (fa "nameSet" (EVar "nsEmpty")) (fa "ctorTypes" (EVar "niEmpty")) (fa "ctorSet" (EVar "nsEmpty")) (fa "typeSet" (EVar "nsEmpty")) (fa "ifaceSet" (EVar "nsEmpty")) (fa "ctorDeclarers" (EVar "omEmpty")) (fa "typeDeclarers" (EVar "omEmpty")) (fa "ifaceDeclarers" (EVar "omEmpty")) (fa "labelDeclarers" (EVar "omEmpty")) (fa "ctorsByType" (EVar "omEmpty")) (fa "valueSet" (EVar "nsEmpty")) (fa "ownerSet" (EVar "nsEmpty"))))))))
(DTypeSig false "carriedCtorRows" (TyFun (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "carriedCtorRows" ((PVar "sourceOf") (PVar "paths")) (EBlock (DoLet false true (PVar "carriageOf") (ELam ((PVar "ns")) (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))))) (DoLet false false (PVar "types") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "carriageOf") (EVar "nsTypeOrigins")))) (EVar "paths"))) (DoLet false false (PVar "ctors") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "carriageOf") (EVar "nsCtorOrigins")))) (EVar "paths"))) (DoLet false false (PVar "typeKeys") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "originKey")) (EApp (EVar "carriageOf") (EVar "nsTypeOrigins")))) (EVar "paths"))) (DoLet false false (PVar "ctorKeys") (EApp (EApp (EVar "settledNames") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "originKey")) (EApp (EVar "carriageOf") (EVar "nsCtorOrigins")))) (EVar "paths"))) (DoLet false true (PVar "unsettled") (ELam ((PVar "names")) (ELam ((PVar "keys")) (ELam ((PVar "n")) (ELam ((PVar "declarer")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names"))) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (ETuple (EVar "n") (EVar "declarer")))) (EVar "keys")))))))) (DoLet false true (PVar "keptIn") (ELam ((PVar "r")) (EIf (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "types")) (EVar "typeKeys")) (EFieldAccess (EVar "r") "tcType")) (EFieldAccess (EVar "r") "tcModule")) (EApp (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "unsettled") (EVar "ctors")) (EVar "ctorKeys")) (EVar "c")) (EFieldAccess (EVar "r") "tcModule")))) (EVar "r")) (EVar "None")))) (DoLet false true (PVar "rowsOf") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "option") (EListLit)) (EApp (EVar "carriedTypeCtors") (EVar "path"))) (EApp (EVar "sourceOf") (EVar "path")))) (DoExpr (EIf (EApp (EVar "isWildPath") (EVar "path")) (EApp (EApp (EMethodRef "filterMap") (EVar "keptIn")) (EVar "rows")) (EVar "rows")))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "rowsOf")) (EVar "paths")))))
(DTypeSig false "withCtors" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "TypeCtors") (TyApp (TyCon "Option") (TyCon "TypeCtors")))))
(DFunDef false "withCtors" ((PVar "keep") (PVar "r")) (EMatch (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "r") "tcCtors")) (arm (PList) () (EVar "None")) (arm (PVar "kept") () (EApp (EVar "Some") (EVariantUpdate "TypeCtors" (EVar "r") ((fa "tcCtors" (EVar "kept"))))))))
(DTypeSig false "originKey" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String")))
(DFunDef false "originKey" ((PTuple (PVar "n") (PVar "d"))) (EApp (EApp (EVar "methodKey") (EVar "d")) (EVar "n")))
(DTypeSig false "filterNotIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "filterNotIn" ((PVar "settled") (PVar "names")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "settled"))))) (EVar "names")))
(DTypeSig false "rowsNotIn" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "rowsNotIn" ((PVar "settled") (PVar "rows")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "settled"))))) (EVar "rows")))
(DTypeSig false "ctorOriginRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorOriginRows" ((PVar "own") PWild (PList)) (EVar "own"))
(DFunDef false "ctorOriginRows" ((PVar "own") (PVar "settled") (PVar "carried")) (EBlock (DoLet false false (PVar "brought") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "carried"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "c") PWild)) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "settled")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "brought")))))) (EVar "own")) (EVar "carried")))))
(DTypeSig false "withoutCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "TypeCtors")) (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "withoutCtors" ((PVar "settled")) (EApp (EMethodRef "filterMap") (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "c")) (EVar "settled")))))))
(DTypeSig false "abstractFieldsUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "abstractFieldsUnder" ((PVar "view") (PVar "prog")) (EBlock (DoLet false false (PVar "withheld") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsAbstractCtors")) (EVar "prog")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "snd") (EVar "row"))) (EVar "withheld")))) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsFieldOwners")) (EVar "prog"))))))
(DTypeSig false "unexportedUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "unexportedUnder" ((PCon "FullView") PWild) (EListLit))
(DFunDef false "unexportedUnder" ((PCon "ExportedView") (PVar "prog")) (EBlock (DoLet false false (PVar "spaces") (EListLit (EVar "nsValues") (EVar "nsTypes") (EVar "nsCtors") (EVar "nsInterfaces") (EVar "nsEffects"))) (DoLet false true (PVar "under") (ELam ((PVar "view")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "ns")) (EVar "prog")))) (EVar "spaces")))) (DoLet false false (PVar "withheld") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsAbstractCtors")) (EVar "prog"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsNewtypeCtors")) (EVar "prog"))))) (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "under") (EVar "ExportedView")) (EVar "withheld"))) (EVar "omEmpty"))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "shown"))))) (EApp (EVar "under") (EVar "FullView"))) (EApp (EVar "leftOutNames") (EVar "prog"))))))
(DTypeSig true "leftOutNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "leftOutNames" ((PVar "prog")) (ELetGroup ((lgb "namesIn" (clause ((PCon "DFunDef" PWild PWild (PList) (PCon "ELoc" (PVar "site") (PCon "EListLit" (PVar "items"))) PWild PWild)) (EIf (EBinOp "==" (EVar "site") (EVar "declHeadSite")) (EApp (EApp (EDictApp "flatMap") (EVar "nameOf")) (EVar "items")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause (PWild) (EListLit))) (lgb "nameOf" (clause ((PCon "ELit" (PCon "LString" (PVar "n")))) (EListLit (EVar "n"))) (clause (PWild) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "namesIn")) (EVar "prog"))))
(DTypeSig false "ownValueRow" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "ValueDecl"))))))
(DFunDef false "ownValueRow" ((PVar "modId") (PVar "ns") (PVar "n")) (ETuple (EVar "n") (ERecordCreate "ValueDecl" ((fa "vdModule" (EVar "modId")) (fa "vdName" (EVar "n")) (fa "vdNs" (EVar "ns"))))))
(DTypeSig false "ownSettled" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "ValueDecl")))))))
(DFunDef false "ownSettled" ((PVar "own") (PVar "carried") (PVar "imported")) (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "own"))) (EVar "omEmpty"))) (DoLet false false (PVar "ownMethods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "d"))) (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")))) (EVar "own")))) (EVar "omEmpty"))) (DoLet false true (PVar "settled") (ELam ((PTuple (PVar "n") (PVar "d"))) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "declared")) (EApp (EVar "not") (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "ownMethods"))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "own") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EVar "not") (EApp (EVar "settled") (EVar "r"))))) (EVar "carried"))) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "n") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "declared"))))) (EVar "imported"))))))
(DTypeSig true "pubIfaceMethodSets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pubIfaceMethodSets" ((PList)) (EListLit))
(DFunDef false "pubIfaceMethodSets" ((PCons (PRec "DInterface" ((rf "pub" (PCon "True")) (rf "methods" None)) true) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNm")) (EVar "methods")) (EApp (EVar "pubIfaceMethodSets") (EVar "rest"))))
(DFunDef false "pubIfaceMethodSets" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "pubIfaceMethodSets") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "pubIfaceMethodSets" ((PCons PWild (PVar "rest"))) (EApp (EVar "pubIfaceMethodSets") (EVar "rest")))
(DTypeSig true "reexportBindings" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "reexportBindings" ((PCon "UseName" (PVar "ns")) PWild) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "ns")) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "ns")))) (DoExpr (EListLit (ETuple (EVar "n") (EVar "n"))))) (EListLit)))
(DFunDef false "reexportBindings" ((PCon "UseGroup" PWild (PVar "members")) (PVar "src")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "em")) (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (EVar "None") (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "em") "emOrigin") (EFieldAccess (EVar "em") "emLocal")))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "expandMemberNames") (EVar "src"))) (EVar "members"))))
(DFunDef false "reexportBindings" ((PCon "UseWild" PWild) (PVar "src")) (EApp (EApp (EMethodRef "map") (EVar "selfBinding")) (EBinOp "++" (EFieldAccess (EVar "src") "expValues") (EApp (EVar "dedup") (EBinOp "++" (EFieldAccess (EVar "src") "expTypes") (EFieldAccess (EVar "src") "expInterfaces"))))))
(DFunDef false "reexportBindings" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DTypeSig false "reexportedCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reexportedCtors" ((PCon "UseAlias" PWild PWild) PWild) (EListLit))
(DFunDef false "reexportedCtors" ((PVar "path") (PVar "src")) (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "NsCtor")) (EVar "path")) (EVar "src")) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "src"))))
(DTypeSig false "reexportedCtorKeys" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "reexportedCtorKeys" ((PCon "UseAlias" PWild PWild) PWild) (EVar "omEmpty"))
(DFunDef false "reexportedCtorKeys" ((PVar "path") (PVar "src")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "originKey") (ETuple (EFieldAccess (EVar "sp") "spName") (EVar "d"))))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "src")))) (EVar "omEmpty")))
(DTypeSig true "privilegedCarry" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "privilegedCarry" ((PVar "exported") (PVar "full") (PVar "path")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ns")) (EApp (EApp (EApp (EApp (EVar "carriedOnlyBy") (EVar "ns")) (EVar "exported")) (EVar "full")) (EVar "path")))) (EListLit (EVar "nsValues") (EVar "nsTypes") (EVar "nsCtors") (EVar "nsInterfaces") (EVar "nsEffects")))))
(DTypeSig false "carriedOnlyBy" (TyFun (TyApp (TyCon "ExpNs") (TyCon "String")) (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "carriedOnlyBy" ((PVar "ns") (PVar "exported") (PVar "full") (PVar "path")) (EBlock (DoLet false false (PVar "viaExports") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path")) (EVar "exported"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "viaExports"))))) (EApp (EApp (EFieldAccess (EVar "ns") "nsCarry") (EVar "path")) (EVar "full"))))))
(DTypeSig false "localsExportedFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "localsExportedFrom" ((PVar "origins") (PVar "bindings")) (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "omFromNames") (EVar "origins")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "b"))) (EVar "dom")))) (EVar "bindings"))))))
(DTypeSig false "carriedValuesFrom" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedValuesFrom" ((PVar "src") (PVar "bindings")) (EBinOp "++" (EApp (EApp (EVar "localsExportedFrom") (EFieldAccess (EVar "src") "expValues")) (EVar "bindings")) (EApp (EApp (EVar "carriedIfaceVals") (EVar "src")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bindings")))))
(DTypeSig false "carriedIfaceVals" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "carriedIfaceVals" ((PVar "src") (PVar "origins")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "carriedIfaceMethods") (EVar "src")) (EVar "origins"))))
(DTypeSig false "carriedIfaceMethods" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "carriedIfaceMethods" ((PVar "src") (PVar "origins")) (EMatch (EApp (EApp (EVar "filterInSet") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "src") "expInterfaces")) (EVar "omEmpty"))) (EVar "origins")) (arm (PList) () (EListLit)) (arm (PVar "carried") () (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "n") (PVar "d"))) (EIf (EBinOp "==" (EFieldAccess (EVar "d") "vdNs") (EVar "NsMethod")) (EApp (EVar "Some") (EApp (EApp (EVar "methodKey") (EFieldAccess (EVar "d") "vdModule")) (EVar "n"))) (EVar "None")))) (EApp (EVar "valueOriginRows") (EVar "src")))) (EVar "omEmpty"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EFieldAccess (EVar "src") "expIfaceOrigins"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "i")) (EBlock (DoLet false false (PVar "owner") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "src") "modId")) (EApp (EApp (EVar "omLookup") (EVar "i")) (EVar "owners")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "methodKey") (EVar "owner")) (EVar "m"))) (EVar "methods")) (EApp (EVar "Some") (ETuple (EVar "owner") (EVar "m"))) (EVar "None")))) (EApp (EApp (EVar "ifaceMethodsOf") (EVar "i")) (EFieldAccess (EVar "src") "expIfaceMethods"))))))) (EVar "carried")))))))
(DTypeSig false "methodKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodKey" ((PVar "owner") (PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))
(DTypeSig false "carriedTypeCtors" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "TypeCtors")))))
(DFunDef false "carriedTypeCtors" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "types") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "reexportOrigins") (EVar "path")) (EVar "src"))) (EVar "omEmpty"))) (DoLet false false (PVar "carried") (EApp (EApp (EVar "reexportedCtorKeys") (EVar "path")) (EVar "src"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EVar "src") "expTypeCtors") (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "r") "tcType")) (EVar "types"))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "r")) (EApp (EApp (EVar "withCtors") (ELam ((PVar "c")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "originKey") (ETuple (EVar "c") (EFieldAccess (EVar "r") "tcModule")))) (EVar "carried")))) (EVar "r"))))))))
(DTypeSig false "reexportOrigins" (TyFun (TyCon "UsePath") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reexportOrigins" ((PVar "path") (PVar "src")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "reexportBindings") (EVar "path")) (EVar "src"))))
(DTypeSig false "ifaceMethodPairs" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodPairs" (PWild (PList)) (EListLit))
(DFunDef false "ifaceMethodPairs" ((PVar "src") (PCons (PVar "i") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "i") (EApp (EApp (EVar "ifaceMethodsOf") (EVar "i")) (EFieldAccess (EVar "src") "expIfaceMethods"))) (EApp (EApp (EVar "ifaceMethodPairs") (EVar "src")) (EVar "rest"))))
(DTypeSig false "reexportSource" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))))
(DFunDef false "reexportSource" ((PVar "coreExp") (PVar "known") (PVar "path")) (EMatch (EApp (EVar "useModId") (EVar "path")) (arm (PLit (LString "core")) () (EApp (EVar "Some") (EVar "coreExp"))) (arm (PVar "mid") () (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")))))
