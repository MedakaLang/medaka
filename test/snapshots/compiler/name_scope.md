# META
source_lines=1211
stages=DESUGAR,MARK
# SOURCE
-- The binding of every value, interface method, constructor, type, interface
-- and effect-label name one module writes, bare or alias-qualified, by scope
-- alone.  A bare value or method is answered by the module's own top level, its
-- explicit imports, its wildcard imports and the prelude, innermost first
-- (docs/spec/SHADOW-SEMANTICS.md, clauses L2 to L4); the prelude rung answers
-- core's exports and then the runtime catalog's externs, as values of the module
-- `runtime`; an alias-qualified spelling
-- `A.n` by the export surfaces of every import aliased `A` (L10).  Constructors,
-- types, interfaces and effect labels have their own ladder (the same document's
-- scope note): the module's own declaration answers over every import, an
-- explicit import over a wildcard one, and the prelude is the last rung, below
-- every own declaration and import: core's constructors, types, interfaces and
-- effect labels by declaring module, then the language's own (`True` and `False`,
-- the primitive and tuple heads, the built-in labels) of the builtin origin.  The
-- prelude rung binds no ambiguity and names no importer; every import
-- of a module, a bare `import m` included, installs its effect labels, at the
-- explicit rung only when it names the label; and every unaliased import binds
-- a constructor at one rung.  `importRung` states the rung each import form
-- binds at, per namespace.  An explicit import of a name the module declares is
-- a collision in every namespace.  No type, impl, constraint or syntactic
-- position takes part, so the answer needs nothing above the frontend.  Local
-- binders (rung 1) belong to the consumer's own walk and are not represented
-- here.
--
-- A declaration is identified by its namespace, its declaring module and the
-- name it is declared under there, so one declaration reached through two import
-- paths is one binding, and two declarations at one rung are an ambiguity.  The
-- module being scoped is told its own key and names its own declarations under
-- it; no import can reach them.

import frontend.ast.{
  Decl(..),
  Expr(..),
  ExternDecl(..),
  FieldAssign(..),
  Ident(..),
  IfaceMethod(..),
  LetBind(..),
  Loc(..),
  Ns(..),
  Pat(..),
  RecPatField(..),
  TyConOrigin(..),
  UsePath(..),
  identModule,
  identOriginBuiltin,
  mapFieldAssign,
  mkIdent,
  useMemberLoc,
  useMemberLocal,
  useMemberOrigin,
}
import frontend.visibility.{
  ExpandedMember(..),
  ExportView(..),
  ModuleExports,
  Spelling(..),
  emBindsCtor,
  originsByName,
  ValueDecl(..),
  boundIn,
  directUnder,
  expandMemberNames,
  importPathOf,
  nsCtors,
  nsEffects,
  nsInterfaces,
  nsTypes,
  pathBoundNames,
  plainSpellings,
  pubUsesLocated,
  singleImportName,
  useBaseName,
  useModId,
  valueDeclsByName,
  valueOriginRows,
}
import support.name_index.{
  NameIndex,
  NameSet,
  niEmpty,
  niFromPairs,
  niHasKey,
  niLookup,
  niPairs,
  nsFromNames,
  nsHas,
}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
}
import list.{lookup}
import map.{entries, union}
import string.{drop}
import support.util.{
  contains,
  dedup,
  dedupBy,
  orElseOpt,
  reverseL,
  splitOnChar,
}

-- The rungs a module-level binding can come from, innermost first, and the
-- source of an alias-qualified binding.
public export data NameRung =
  | RungOwn
  | RungExplicit
  | RungWild
  -- The explicit and the wildcard rung as one, the rung every unaliased import
  -- binds a constructor at (`importRung`).
  | RungImport
  | RungPrelude
  -- Not a ladder rung: a dotted spelling `A.n` is never bare, nothing shadows
  -- it, and only the surfaces of the imports aliased `A` answer it (L10).
  | RungQualified
  deriving (Eq, Debug)

-- What a name denotes: the one declaration of the innermost rung that binds
-- it, or every distinct declaration that rung binds it to.  A declaration is an
-- `Ident` of its namespace by its declaring module and declared name; one module
-- cannot declare a method name twice, so the pair identifies a method without
-- its interface.
public export data NameBinding =
  | Bound NameRung Ident
  | Ambiguous NameRung (List Ident)
  deriving (Eq, Debug)

-- One import declaration of the module with the export surface of the module
-- it names.
public export data ImportedSurface = ImportedSurface Decl ModuleExports

-- The surfaces of one import declaration of a module, through [lookup] of the
-- module id it names (`core` answers with the prelude's surface); an attributed
-- import keeps its attribute and a module [lookup] cannot find contributes none.
export
importedSurfaces : (String -> Option ModuleExports) ->
  Decl ->
  List ImportedSurface
importedSurfaces lookup d = match importPathOf d
  Some path => match lookup (useModId path)
    Some exp => [ImportedSurface d exp]
    None => []
  None => []

-- A name bound twice where the ladder allows only one: an explicit import of a
-- name the module declares in the same namespace (rungs own and explicit, at the
-- import member), or an interface method and a top-level binding of one module
-- (rungs own and own, at the later declaration).
public export data NameCollision = NameCollision {
  ncName : String,
  ncRungs : (NameRung, NameRung),
  ncLoc : Option Loc,
}

-- `scBound` holds rungs 2 to 4; `scPrelude` holds the prelude bindings prepared
-- for this scope, `scPreludeCtors` the prelude's constructors and
-- `scPreludeSpaces` its types, interfaces and labels; `scExterns`
-- holds the names of the runtime catalog, which the prelude rung answers as
-- values of the module `runtime`.  `scImporters` holds, for a name an import
-- answers, the importing module of each declaration that rung binds it to, in
-- import order.
-- `scAliases` holds, for each module alias, the surface of every import under
-- it, in import order; a dotted spelling is answered from it when asked, so a
-- scope whose consumer asks for none pays only for the table.  `scSpaces` holds,
-- once `scSpacesOf` has built it on the first question, every spelling the
-- module's own declarations and imports bind in each namespace `spaces` lists,
-- so a consumer that asks only the value ladder builds none.
export data NameScope = NameScope {
  scBound : NameIndex NameBinding,
  scImporters : OrdMap (List String),
  scCollisions : List NameCollision,
  scPrelude : NameIndex NameBinding,
  scPreludeCtors : OrdMap NameBinding,
  scPreludeSpaces : List (Ns, OrdMap NameBinding),
  scExterns : NameSet,
  scAliases : OrdMap (List AliasSurface),
  scSpaces : Ref (Option (List (Ns, NameIndex SpaceRow))),
  scSpacesOf : Unit -> List (Ns, NameIndex SpaceRow),
}

-- The value declarations of one import under a module alias, by exported name,
-- with the module it names.
data AliasSurface = AliasSurface {
  asModule : String,
  asExports : ModuleExports,
}

-- One name an import binds, with the declarations it denotes there.
data ImportBind = ImportBind {
  ibName : String,
  ibRung : NameRung,
  ibTargets : List Ident,
  ibLoc : Loc,
  ibModule : String,
}

-- A declaration an import brings, with the importing module.  Built with record
-- syntax and read with `.field`: eval represents positional and record
-- construction differently, so one form per type.
data Brought = Brought { brTarget : Ident, brModule : String }

-- A name an import rung binds, with the declarations it denotes there.
data RungRow = RungRow { rrName : String, rrBrought : List Brought }

-- The part of a scope that depends on the prelude's surface alone: its bare-name
-- bindings, values, constructors and the type, interface and label namespaces apart.  A
-- caller scoping several modules against one prelude builds it once.  The prelude rung
-- answers core's exports, the runtime catalog's externs (values of module `runtime`,
-- held as the set of their names) and the language's own constructors, type heads and
-- effect labels (builtin).
export data PreludeNames = PreludeNames {
  pnBindings : NameIndex NameBinding,
  pnCtors : OrdMap NameBinding,
  pnSpaces : List (Ns, OrdMap NameBinding),
  pnExterns : NameSet,
}

-- The names the language provides itself, which the resolve stage owns: its
-- constructors, type heads and effect labels.  Record form only (see Brought).
public export data BuiltinNames = BuiltinNames {
  bnCtors : List String,
  bnTypes : List String,
  bnLabels : List String,
}

noBuiltinNames : BuiltinNames
noBuiltinNames = BuiltinNames { bnCtors = [], bnTypes = [], bnLabels = [] }

-- [externs] are the names the runtime catalog declares and [builtins] the names
-- the language provides.  A name core declares answers as core's.
export
preludeNamesOf : OrdMap Unit -> BuiltinNames -> ModuleExports -> PreludeNames
preludeNamesOf externs builtins prelude = PreludeNames {
  pnBindings = preludeBindings prelude,
  pnCtors = preludeNsBindings NsCtor builtins.bnCtors prelude.expCtorOrigins,
  pnSpaces = [
    (NsType, preludeNsBindings NsType builtins.bnTypes prelude.expTypeOrigins),
    (NsIface, preludeNsBindings NsIface [] prelude.expIfaceOrigins),
    (
      NsEffect,
      preludeNsBindings NsEffect builtins.bnLabels prelude.expEffectOrigins,
    ),
  ],
  pnExterns = nsFromNames (omKeys externs),
}

-- The scope of the module keyed [key] from its declarations, its import
-- declarations with the surfaces they name, and the prelude's surface.  [key]
-- is the key every stage after the loader names the module by, and is not `""`.
export
nameScopeOf : String ->
  List Decl ->
  List ImportedSurface ->
  ModuleExports ->
  NameScope
nameScopeOf key prog surfaces prelude =
  nameScopeWith
    key
    (preludeNamesOf omEmpty noBuiltinNames prelude)
    prog
    surfaces

-- `nameScopeOf` against prelude tables built by `preludeNamesOf`.
export
nameScopeWith : String ->
  PreludeNames ->
  List Decl ->
  List ImportedSurface ->
  NameScope
nameScopeWith key prelude prog surfaces =
  let walk = ownWalkOf prog
  let own = ownBindings key walk
  let binds = flatMap surfaceBinds surfaces
  let explicit = rungTargets RungExplicit binds
  let wild = rungTargets RungWild binds
  -- The last pair of a name wins, so each inner rung follows the outer one.
  let bound =
    niFromPairs
      (map (rungPair RungWild) wild
        ++ map (rungPair RungExplicit) explicit
        ++ own)
  let importers =
    fold insertImporters (fold insertImporters omEmpty wild) explicit
  NameScope {
    scBound = bound,
    scImporters = importers,
    scCollisions =
      ownCollisionsOf walk
        ++ importClashes bound binds
        ++ spaceClashes prog surfaces,
    scPrelude = prelude.pnBindings,
    scPreludeCtors = prelude.pnCtors,
    scPreludeSpaces = prelude.pnSpaces,
    scExterns = prelude.pnExterns,
    scAliases = fold insertAlias omEmpty surfaces,
    scSpaces = Ref None,
    scSpacesOf = _ => spaceTables key prog surfaces,
  }

-- Whether the prelude binds [n] in some namespace: a value, a runtime
-- primitive, a constructor, a type, an interface or an effect label.
export
preludeBinds : PreludeNames -> String -> Bool
preludeBinds prelude n =
  niHasKey n prelude.pnBindings
    || nsHas n prelude.pnExterns
    || omHasKey n prelude.pnCtors
    || any ((_, names) => omHasKey n names) prelude.pnSpaces

-- The prelude tables [scope] was built over: every scope built against one
-- prelude answers the same, so a caller holding one need not build them again.
export
scopePreludeNames : NameScope -> PreludeNames
scopePreludeNames scope = PreludeNames {
  pnBindings = scope.scPrelude,
  pnCtors = scope.scPreludeCtors,
  pnSpaces = scope.scPreludeSpaces,
  pnExterns = scope.scExterns,
}

-- The collisions among the module's own declarations alone: `nameScopeOf`'s
-- `scopeCollisions` for a module with no imports, without the prelude tables.
export
ownCollisions : List Decl -> List NameCollision
ownCollisions prog = ownCollisionsOf (ownWalkOf prog)

-- The binding of bare [n], if any rung binds it.
export
bareBinding : NameScope -> String -> Option NameBinding
bareBinding scope n = match niLookup n scope.scBound
  Some b => Some b
  None => preludeBinding scope n

-- The binding of [n] at the prelude rung: core's declaration, else the runtime
-- catalog's extern.
preludeBinding : NameScope -> String -> Option NameBinding
preludeBinding scope n =
  orElseWith (niLookup n scope.scPrelude) (_ => catalogBinding scope n)

-- The binding of [n] as a name of the runtime catalog, at the prelude rung, when
-- the catalog declares it.
catalogBinding : NameScope -> String -> Option NameBinding
catalogBinding scope n =
  if nsHas n scope.scExterns then
    map (i => Bound RungPrelude i) (mkIdent NsValue (OriginModule "runtime") n)
  else
    None

-- The binding of the alias-qualified spelling [q], written `A.n` as the
-- occurrence holds it: every distinct declaration the surfaces of the imports
-- aliased `A` bind `n` to, or `None` when none binds it.
export
qualifiedBinding : NameScope -> String -> Option NameBinding
qualifiedBinding scope q = match qualifiedBrought scope q
  [] => None
  ts => Some (rungBinding RungQualified ts)

-- The binding of [spelling] as an occurrence holds it, bare or dotted.  A bare
-- name and a dotted spelling never share a key, so at most one of the two
-- answers.
export
occurrenceBinding : NameScope -> String -> Option NameBinding
occurrenceBinding scope spelling = match bareBinding scope spelling
  Some b => Some b
  None => qualifiedBinding scope spelling

-- The binding of [spelling], bare or dotted, in [ns]: a value or a method by
-- the value ladder (`occurrenceBinding`), a constructor, type, interface or
-- effect label by its namespace's ladder (`importRung`).  The prelude answers
-- a bare constructor, type, interface or label no own declaration or import
-- binds, below every rung and never as an ambiguity; no field is scoped.
export
namespaceBinding : NameScope -> Ns -> String -> Option NameBinding
namespaceBinding scope NsValue spelling = occurrenceBinding scope spelling
namespaceBinding scope NsMethod spelling = occurrenceBinding scope spelling
namespaceBinding scope NsCtor spelling = match spaceRow scope NsCtor spelling
  Some row => Some (rungBinding row.srRung row.srBrought)
  None => orElseWith (omLookup spelling scope.scPreludeCtors) (_ =>
    if initialNs spelling == NsCtor then
      valueReadAsCtor (occurrenceBinding scope spelling)
    else
      None)
namespaceBinding scope ns spelling = match spaceRow scope ns spelling
  Some row => Some (rungBinding row.srRung row.srBrought)
  None => do
    table <- lookup ns scope.scPreludeSpaces
    omLookup spelling table

-- The spellings, bare and dotted, [scope] binds in the constructor, type, interface or
-- label namespace [ns], one that names two declarations included.
export
spellingsIn : NameScope -> Ns -> List String
spellingsIn scope ns =
  let imported = optionOr niEmpty (lookup ns (spaceTablesOf scope))
  let prelude =
    if ns == NsCtor then
      scope.scPreludeCtors
    else
      optionOr omEmpty (lookup ns scope.scPreludeSpaces)
  map fst (niPairs imported)
    ++ filter (n => not (niHasKey n imported)) (omKeys prelude)

-- The value a constructor-reading spelling names when no constructor space
-- answers it: a capitalised extern is a value (`extern Ref`), declared by the
-- module, imported, a catalog name, or reached through an alias (`R.Ref`).  Only
-- a value identity answers; a constructor identity has its own row.
valueReadAsCtor : Option NameBinding -> Option NameBinding
valueReadAsCtor (Some (b@(Bound _ (Ident NsValue _ _)))) = Some b
valueReadAsCtor _ = None

-- The namespace an expression occurrence's [spelling] names: a constructor
-- when the name after its last `.` begins with an upper-case letter (`Some`,
-- `L.Node`), else a value or a method (`f`, `L.f`, `$core.display`).
export
spellingNs : String -> Ns
spellingNs spelling = match stringLastIndexOf "." spelling
  Some i => initialNs (drop (i + 1) spelling)
  None => initialNs spelling

-- Upper case is `charIsUpper`'s: an ASCII letter `A` to `Z`.  The first
-- codepoint is read by its number, which builds nothing.
initialNs : String -> Ns
initialNs name =
  let code = stringCodepointAtByte name 0 / 8
  if code >= 65 && code <= 90 then NsCtor else NsValue

-- Every collision in the module, each kind in source order: the duplicate
-- declarations, the explicit imports of an own value or method, then those of
-- an own constructor, type, interface or label.
export
scopeCollisions : NameScope -> List NameCollision
scopeCollisions scope = scope.scCollisions

-- The module that brought each declaration [n] denotes in [ns], in import
-- order, when an import answers it; empty when the module or the prelude does.
-- A value or a method was brought by its importing module, and a dotted
-- spelling `A.n` by every import aliased `A` whose surface binds `n`, once
-- each.  A constructor, type or interface was brought by its importing module,
-- or by its declaring module when the importing module re-exports two
-- declarations of the name; an effect label by its declaring module.  No field
-- is scoped, so a field name answers empty.
export
bindingImporters : NameScope -> Ns -> String -> List String
bindingImporters scope NsValue n = valueImporters scope n
bindingImporters scope NsMethod n = valueImporters scope n
bindingImporters scope ns n = match spaceRow scope ns n
  Some row => spaceImporters row
  None => []

spaceImporters : SpaceRow -> List String
spaceImporters row =
  if row.srRung == RungOwn then [] else map (b => b.brModule) row.srBrought

-- Constructor, type, interface and effect ambiguities come from the module's
-- namespace rows. Prelude constructors and capitalised externs denote one name.
export
ambiguousSpaceImporters : NameScope -> Ns -> String -> Option (List String)
ambiguousSpaceImporters scope ns spelling = do
  row <- spaceRow scope ns spelling
  match row.srBrought
    [_] => None
    _ => Some (spaceImporters row)

valueImporters : NameScope -> String -> List String
valueImporters scope n = match niLookup n scope.scBound
  Some (Bound RungOwn _) => []
  Some (Ambiguous RungOwn _) => []
  Some _ => optionOr [] (omLookup n scope.scImporters)
  None => qualifiedImporters scope n

-- The module of each import under the alias of [q] whose surface binds its
-- name, in import order, without repeats.
qualifiedImporters : NameScope -> String -> List String
qualifiedImporters scope q = match splitOnChar '.' q
  [a, n] =>
    dedup
      (map
        (s => s.asModule)
        (filter
          (s => omHasKey n (valueDeclsByName s.asExports))
          (optionOr [] (omLookup a scope.scAliases))))
  _ => []

-- ── rung 2: the module's own declarations ──────────────────────────────────

-- The own binding of every name the module declares, under [key]; a name
-- declared both as an interface method and as a top-level binding is an
-- ambiguity of the two.
ownBindings : String -> OwnWalk -> List (String, NameBinding)
ownBindings key walk =
  let clashed = fold (m c => omInsert c.ocName c m) omEmpty walk.owClashes
  let bindingOf b = match omLookup b.bdName clashed
    Some c => (
      b.bdName,
      Ambiguous RungOwn [
        ownIdent key c.ocFirst b.bdName,
        ownIdent key c.ocSecond b.bdName,
      ],
    )
    None => (b.bdName, Bound RungOwn (ownIdent key b.bdNs b.bdName))
  map bindingOf (reverseL walk.owOrder)

-- The identity of a declaration of the module keyed [key].  The key names a
-- loaded module or a single file, never `""`, which no identity carries.
ownIdent : String -> Ns -> String -> Ident
ownIdent key ns n =
  optionOrPanic
    "name_scope: the module key is empty"
    (mkIdent ns (OriginModule key) n)

-- The collisions among the module's own declarations, in source order.
ownCollisionsOf : OwnWalk -> List NameCollision
ownCollisionsOf walk =
  map
    (c => NameCollision {
      ncName = c.ocName,
      ncRungs = (RungOwn, RungOwn),
      ncLoc = c.ocLoc,
    })
    (reverseL walk.owClashes)

-- Each name's first declaration, by name and in source order, and the
-- collisions found so far, latest first.
data OwnWalk = OwnWalk {
  owFirst : OrdMap Binder,
  owOrder : List Binder,
  owClashes : List OwnClash,
}

-- A name declared as both a value and an interface method, with the namespace
-- of its first declaration and of the clashing one.  Record form only (see
-- Brought).
data OwnClash = OwnClash {
  ocName : String,
  ocFirst : Ns,
  ocSecond : Ns,
  ocLoc : Option Loc,
}

-- One name a declaration binds, with its namespace and span.  Record form only
-- (see Brought).
data Binder = Binder { bdName : String, bdNs : Ns, bdLoc : Option Loc }

ownWalkOf : List Decl -> OwnWalk
ownWalkOf prog = fold ownStep emptyOwnWalk (flatMap declBinders prog)

emptyOwnWalk : OwnWalk
emptyOwnWalk = OwnWalk { owFirst = omEmpty, owOrder = [], owClashes = [] }

ownStep : OwnWalk -> Binder -> OwnWalk
ownStep walk b =
  let n = b.bdName
  let l = b.bdLoc
  match omLookup n walk.owFirst
    None => { walk |
      owFirst = omInsert n b walk.owFirst,
      owOrder = b :: walk.owOrder,
    }
    Some prior =>
      if prior.bdNs /= b.bdNs && not (anyClash n walk.owClashes) then
        -- The later declaration's span, else the earlier one's: an interface
        -- method parsed without a span still reports at a real declaration.
        let clash = OwnClash {
          ocName = n,
          ocFirst = prior.bdNs,
          ocSecond = b.bdNs,
          ocLoc = orElse l prior.bdLoc,
        }
        { walk | owClashes = clash :: walk.owClashes }
      else
        walk

anyClash : String -> List OwnClash -> Bool
anyClash n clashes = any (c => c.ocName == n) clashes

-- The names one top-level declaration binds, each with its namespace and span.
-- A signature counts as a declaration of its name, so a signature without a
-- body still keeps an import from answering for it.
declBinders : Decl -> List Binder
declBinders (DFunDef _ n _ _ loc _) = [ownValue n (Some loc)]
declBinders (DTypeSig _ n _ loc) = [ownValue n (Some loc)]
declBinders (DExtern ed) = [ownValue ed.edName (Some ed.edLoc)]
declBinders (DLetGroup _ binds) = map letBinder binds
declBinders (DInterface { methods, ifaceNameLoc, ... }) =
  map (methodBinder ifaceNameLoc) methods
declBinders (DAttrib _ d) = declBinders d
declBinders _ = []

ownValue : String -> Option Loc -> Binder
ownValue n l = Binder { bdName = n, bdNs = NsValue, bdLoc = l }

letBinder : LetBind -> Binder
letBinder (LetBind n _ loc _) = ownValue n (Some loc)

methodBinder : Option Loc -> IfaceMethod -> Binder
methodBinder nameLoc (IfaceMethod m _ _ loc) = Binder {
  bdName = m,
  bdNs = NsMethod,
  bdLoc = orElseOpt loc nameLoc,
}

-- ── rungs 3 and 4: explicit and wildcard imports ───────────────────────────

-- The names one import declaration binds.  A member list and a single dotted
-- name bind at the explicit rung, a wildcard at the wildcard rung; a module
-- alias and a bare module import bind no bare name.  A member that names no
-- exported value (a type, a constructor, an interface) binds no value here.
surfaceBinds : ImportedSurface -> List ImportBind
surfaceBinds (ImportedSurface (DAttrib _ d) exp) =
  surfaceBinds (ImportedSurface d exp)
surfaceBinds (ImportedSurface (DUse _ (UseAlias _ _) _) _) = []
surfaceBinds (ImportedSurface (DUse _ (UseName [_]) _) _) = []
surfaceBinds (ImportedSurface (DUse _ path useLoc) exp) =
  let decls = valueDeclsByName exp
  let mid = useModId path
  let rung = importRung NsValue path
  let bindAt local origin loc = match omLookup origin decls
    Some ds => match filterMap classify ds
      [] => []
      ts => [
        ImportBind {
          ibName = local,
          ibRung = rung,
          ibTargets = ts,
          ibLoc = loc,
          ibModule = mid,
        },
      ]
    None => []
  match path
    UseGroup _ members =>
      flatMap
        (m => bindAt (useMemberLocal m) (useMemberOrigin m) (useMemberLoc m))
        members
    UseName ns => match singleImportName ns
      Some n => bindAt n n (dottedNameLoc useLoc n)
      None => []
    UseWild _ => flatMap (v => bindAt v v useLoc) (dedup exp.expValues)
    UseAlias _ _ => []
surfaceBinds _ = []

-- The identity a declaration row denotes, by the namespace its declaring module
-- gave it: the surface that carries the row is not consulted, so a method
-- re-exported without its interface is still a method.  A row whose module is
-- `""` denotes none, and this file's readers of other modules' rows (here,
-- `labelBind`, `declBinds`) drop it.  No surface carries one: a surface is
-- reached through an import path, which never names `""`.  A module keyed `""`
-- that declares anything, in any namespace, reaches `ownIdent`, which panics.
classify : ValueDecl -> Option Ident
classify d = match d.vdNs
  NsMethod => mkIdent NsMethod (OriginModule d.vdModule) d.vdName
  _ => mkIdent NsValue (OriginModule d.vdModule) d.vdName

-- Every name the imports of [rung] bind, in first-binding order, with its
-- distinct declarations and the importing module that first brought each.
rungTargets : NameRung -> List ImportBind -> List RungRow
rungTargets rung binds =
  let (m, order) =
    fold
      (acc b => if b.ibRung == rung then addBind acc b else acc)
      (omEmpty, [])
      binds
  map (n => RungRow n (targetsOf n m)) (reverseL order)

addBind : (OrdMap (List Brought), List String) ->
  ImportBind ->
  (OrdMap (List Brought), List String)
addBind (m, order) b = match omLookup b.ibName m
  Some known => (
    omInsert b.ibName (bringNew known b.ibModule b.ibTargets) m,
    order,
  )
  None => (
    omInsert b.ibName (bringNew [] b.ibModule b.ibTargets) m,
    b.ibName :: order,
  )

-- [known] followed by each of [ts] that it does not already hold, brought by
-- [mid].
bringNew : List Brought -> String -> List Ident -> List Brought
bringNew known mid ts =
  known
    ++ map
      (t => Brought { brTarget = t, brModule = mid })
      (filter (t => not (any (p => p.brTarget == t) known)) ts)

targetsOf : String -> OrdMap (List Brought) -> List Brought
targetsOf n m = optionOr [] (omLookup n m)

rungPair : NameRung -> RungRow -> (String, NameBinding)
rungPair rung (RungRow n ts) = (n, rungBinding rung ts)

insertImporters : OrdMap (List String) -> RungRow -> OrdMap (List String)
insertImporters m (RungRow n ts) = omInsert n (map (b => b.brModule) ts) m

rungBinding : NameRung -> List Brought -> NameBinding
rungBinding rung [b] = Bound rung b.brTarget
rungBinding rung ts = Ambiguous rung (map (b => b.brTarget) ts)

-- An explicit import of a name the module declares, at the import member.
importClashes : NameIndex NameBinding -> List ImportBind -> List NameCollision
importClashes bound binds =
  flatMap
    (b => match (b.ibRung, niLookup b.ibName bound, b.ibTargets)
      (RungExplicit, Some (Bound RungOwn _), _ :: _) => [ownClash b]
      (RungExplicit, Some (Ambiguous RungOwn (_ :: _)), _ :: _) => [ownClash b]
      _ => [])
    binds

ownClash : ImportBind -> NameCollision
ownClash b = ownClashAt b.ibName b.ibLoc

ownClashAt : String -> Loc -> NameCollision
ownClashAt name loc = NameCollision {
  ncName = name,
  ncRungs = (RungOwn, RungExplicit),
  ncLoc = Some loc,
}

-- ── constructors, types, interfaces and effect labels ──────────────────────

-- The rung an import of the form [path] binds a name of [ns] at, an effect
-- label aside (`labelRung`).  A value, method, type or interface is bound at
-- the explicit rung by a member list or a dotted name and at the wildcard rung
-- by a wildcard, so the explicit import answers (L3).  A constructor is bound at
-- one rung by every unaliased form, so two declarations an explicit and a
-- wildcard import bring are ambiguous (docs/spec/SHADOW-SEMANTICS.md, NS3).  A
-- module alias binds dotted spellings only.
importRung : Ns -> UsePath -> NameRung
importRung _ (UseAlias _ _) = RungQualified
importRung NsCtor _ = RungImport
importRung _ (UseWild _) = RungWild
importRung _ _ = RungExplicit

-- The rung [imp] installs [label] at: the explicit rung when a member list or
-- a dotted name names it, else the wildcard rung, whatever the form, a module
-- alias and a bare import included.
labelRung : SpaceImport -> String -> NameRung
labelRung imp label = match imp.siPath
  UseGroup _ _ | UseName _ =>
    namedRung (contains label (plainSpellings imp.siSpellings))
  _ => RungWild

namedRung : Bool -> NameRung
namedRung named = if named then RungExplicit else RungWild

-- The namespaces a scope answers beside the value ladder.
spaces : List Ns
spaces = [NsCtor, NsType, NsIface, NsEffect]

-- One spelling of a namespace in `spaces`: the rung that answers it and each
-- declaration it denotes there, with the module that brought it.  Record form
-- only (see Brought).
data SpaceRow = SpaceRow { srRung : NameRung, srBrought : List Brought }

spaceRow : NameScope -> Ns -> String -> Option SpaceRow
spaceRow scope ns spelling = do
  rows <- lookup ns (spaceTablesOf scope)
  niLookup spelling rows

spaceTablesOf : NameScope -> List (Ns, NameIndex SpaceRow)
spaceTablesOf scope = match !scope.scSpaces
  Some tables => tables
  None =>
    let tables = scope.scSpacesOf ()
    scope.scSpaces := Some tables
    tables

-- An import of a module other than `core`, with every spelling it binds and
-- whether it binds it as a constructor (`pathBoundNames`), before each
-- namespace narrows them (`boundIn`).
data SpaceImport = SpaceImport {
  siPath : UsePath,
  siLoc : Loc,
  siExports : ModuleExports,
  siSpellings : List Spelling,
}

-- Each namespace's table: the module's own declarations over what its imports
-- bind.  `core` binds none of these names, the prelude being no rung here.
spaceTables : String ->
  List Decl ->
  List ImportedSurface ->
  List (Ns, NameIndex SpaceRow)
spaceTables key prog surfaces =
  let imports = filterMap spaceImport surfaces
  map (ns => (ns, spaceTable key ns prog imports)) spaces

spaceImport : ImportedSurface -> Option SpaceImport
spaceImport (ImportedSurface (DUse _ path loc) exp) =
  if useModId path == "core" then
    None
  else
    Some SpaceImport {
      siPath = path,
      siLoc = loc,
      siExports = exp,
      siSpellings = pathBoundNames path exp,
    }
spaceImport _ = None

-- A declaration an import brings alone is credited to the importing module,
-- before any declaration an import's module re-exports beside another one of
-- the same name, which is credited to its declaring module.  An explicit row
-- answers over a wildcard row of its spelling, and an own declaration over
-- both.
spaceTable : String -> Ns -> List Decl -> List SpaceImport -> NameIndex SpaceRow
spaceTable key ns prog imports =
  let binds = flatMap (spaceBinds ns) imports
  let explicit = importRows (filter (b => b.ibRung == RungExplicit) binds)
  let imported =
    union explicit (importRows (filter (b => b.ibRung /= RungExplicit) binds))
  let ownRow n = SpaceRow {
    srRung = RungOwn,
    srBrought = [Brought { brTarget = ownIdent key ns n, brModule = key }],
  }
  niFromPairs
    (entries
      (fold (m n => omInsert n (ownRow n) m) imported (ownSpaceNames ns prog)))

importRows : List ImportBind -> OrdMap SpaceRow
importRows binds = fold addMerged (fold addSingle omEmpty binds) binds

addSingle : OrdMap SpaceRow -> ImportBind -> OrdMap SpaceRow
addSingle m b = match b.ibTargets
  [t] => addBrought m b (known => bringNew known b.ibModule [t])
  _ => m

addMerged : OrdMap SpaceRow -> ImportBind -> OrdMap SpaceRow
addMerged m b = match b.ibTargets
  _ :: _ :: _ => addBrought m b (known =>
    fold (acc t => bringNew acc (identModule t) [t]) known b.ibTargets)
  _ => m

addBrought : OrdMap SpaceRow ->
  ImportBind ->
  (List Brought -> List Brought) ->
  OrdMap SpaceRow
addBrought m b bring = match omLookup b.ibName m
  Some row => omInsert b.ibName { row | srBrought = bring row.srBrought } m
  None =>
    omInsert b.ibName SpaceRow { srRung = b.ibRung, srBrought = bring [] } m

-- The names of [ns] the module declares.
ownSpaceNames : Ns -> List Decl -> List String
ownSpaceNames NsCtor prog = directUnder FullView nsCtors prog
ownSpaceNames NsType prog = directUnder FullView nsTypes prog
ownSpaceNames NsIface prog = directUnder FullView nsInterfaces prog
ownSpaceNames NsEffect prog = directUnder FullView nsEffects prog
ownSpaceNames _ _ = []

-- The distinct names of [ns] [prog] declares, private ones included: a value or an
-- interface method as `declBinders` names it, any other namespace as
-- `ownSpaceNames` does.
export
declaredNames : Ns -> List Decl -> List String
declaredNames NsValue prog = binderNamesIn NsValue prog
declaredNames NsMethod prog = binderNamesIn NsMethod prog
declaredNames ns prog = ownSpaceNames ns prog

binderNamesIn : Ns -> List Decl -> List String
binderNamesIn ns prog =
  dedup
    (map
      (b => b.bdName)
      (filter (b => b.bdNs == ns) (flatMap declBinders prog)))

-- The names `declaredNames` lists for the values and for the interface
-- methods, as two sets, from one walk of the declarations.
export
declaredValueSets : List Decl -> (OrdMap Unit, OrdMap Unit)
declaredValueSets prog =
  let binders = flatMap declBinders prog
  let namesIn ns =
    fold
      (m b => if b.bdNs == ns then omInsert b.bdName () m else m)
      omEmpty
      binders
  (namesIn NsValue, namesIn NsMethod)

-- What one import binds in [ns]: each spelling with the declarations it
-- denotes in the imported module, and every label of that module, whatever the
-- import names.  A name no origin row declares is declared by the module that
-- exports it.
spaceBinds : Ns -> SpaceImport -> List ImportBind
spaceBinds NsEffect imp =
  flatMap
    ((label, definer) =>
      labelBind imp label (mkIdent NsEffect (OriginModule definer) label))
    imp.siExports.expEffectOrigins
spaceBinds NsCtor imp =
  -- Two members of one import may each bring a constructor of one spelling.
  let homes =
    originsByName
      (flatMap (sp => map (m => (sp.spName, m)) sp.spCtorHomes) imp.siSpellings)
  map ((n, mods) => spaceBind NsCtor imp n mods) (entries homes)
spaceBinds NsType imp = declBinds NsType imp.siExports.typeDeclarers imp
spaceBinds NsIface imp = declBinds NsIface imp.siExports.ifaceDeclarers imp
spaceBinds _ _ = []

-- A label is credited to its declaring module.
labelBind : SpaceImport -> String -> Option Ident -> List ImportBind
labelBind imp label (Some t) = [
  ImportBind {
    ibName = label,
    ibRung = labelRung imp label,
    ibTargets = [t],
    ibLoc = imp.siLoc,
    ibModule = identModule t,
  },
]
labelBind _ _ None = []

declBinds : Ns -> OrdMap (List String) -> SpaceImport -> List ImportBind
declBinds ns declarers imp =
  let exp = imp.siExports
  let homes n =
    optionOr [exp.modId] (omLookup (useBaseName imp.siPath n) declarers)
  map
    (n => spaceBind ns imp n (homes n))
    (boundIn ns imp.siPath exp imp.siSpellings)

-- [n], a name of [ns] import [imp] binds, with the modules [homes] that declare it.
spaceBind : Ns -> SpaceImport -> String -> List String -> ImportBind
spaceBind ns imp n homes =
  let base = useBaseName imp.siPath n
  ImportBind {
    ibName = n,
    ibRung = importRung ns imp.siPath,
    ibTargets = filterMap (m => mkIdent ns (OriginModule m) base) homes,
    ibLoc = imp.siLoc,
    ibModule = useModId imp.siPath,
  }

-- An explicit import of a constructor, type, interface or label the module
-- declares in that namespace, at the import member.  That the import names it
-- decides, not the rung it binds at: a constructor a `T(..)` member brings
-- collides though every import form binds constructors at one rung.  `core`
-- binds none of these names (`spaceTables`).
spaceClashes : List Decl -> List ImportedSurface -> List NameCollision
spaceClashes prog surfaces = match flatMap namedSpellings surfaces
  [] => []
  named =>
    let owns =
      map (ns => (ns, omFromNames (ownSpaceNames ns prog) omEmpty)) spaces
    let clashes (n, _, namedIn, exp) =
      any
        ((ns, own) => elem ns namedIn && omHasKey n own && exportsIn ns exp n)
        owns
    named
      |> filter clashes
      |> dedupBy ((n, _, _, _) => n)
      |> map ((n, l, _, _) => ownClashAt n l)

-- Each spelling one import names, once per namespace class, with the span of
-- the member that first names it in that class, the namespaces that class
-- covers and the surface it is named from: a member list's locals, `T(..)`
-- expanded, and a dotted name's last component.  Only the constructors a
-- `T(..)` member brings are named as constructors, at that member; a plain
-- member and a dotted name name a type, an interface or a label (SYNTAX.md,
-- MedakaLang/medaka#3314).  A wildcard, a module alias and a bare module import
-- name none.
namedSpellings : ImportedSurface -> List (String, Loc, List Ns, ModuleExports)
namedSpellings (ImportedSurface (DUse _ path useLoc) exp) =
  if useModId path == "core" then
    []
  else
    let namedIn isCtor ns = ns == NsCtor == isCtor
    memberSpellings path useLoc exp
      |> dedupBy (em => (if emBindsCtor em then "c" else "o") ++ em.emLocal)
      |> map (em => (
        em.emLocal,
        em.emLoc,
        filter (namedIn (emBindsCtor em)) spaces,
        exp,
      ))
namedSpellings _ = []

-- Each spelling of [path] with its span and whether it is named as a
-- constructor (`expandMemberNames`).
memberSpellings : UsePath -> Loc -> ModuleExports -> List ExpandedMember
memberSpellings (UseGroup _ members) _ exp =
  flatMap (expandMemberNames exp) members
memberSpellings (UseName ns) useLoc _ = match singleImportName ns
  Some n => [
    ExpandedMember {
      emOrigin = n,
      emLocal = n,
      emLoc = dottedNameLoc useLoc n,
      emCtorHomes = [],
    },
  ]
  None => []
memberSpellings _ _ _ = []

-- A name two `export import` members carry for two declarations, at the later
-- member, with the module each reads it from.
public export data ReexportClash = ReexportClash {
  rcName : String,
  rcLoc : Loc,
  rcFirst : String,
  rcSecond : String,
}

-- The clashes among the names [prog]'s `export import`s write, each namespace by
-- itself (docs/spec/SHADOW-SEMANTICS.md, L10(a)), against the exported surfaces
-- [lookup] gives.  A wildcard writes no name and `T(..)` none of the constructors it
-- brings, and one declaration by two paths is one.
export
reexportClashes : (String -> Option ModuleExports) ->
  List Decl ->
  List ReexportClash
reexportClashes lookup prog =
  let written (path, loc) = match lookup (useModId path)
    None => []
    Some exp => flatMap (memberTargets exp) (memberSpellings path loc exp)
  let (_, clashes) =
    fold noteTarget (omEmpty, []) (flatMap written (pubUsesLocated prog))
  dedupBy (c => c.rcName) (reverseL clashes)

-- One name a re-export writes in one namespace: its key there, the member that writes
-- it, the module it is read from and the declarations it denotes in that module.
type MemberTarget = (String, ExpandedMember, String, List String)

memberTargets : ModuleExports -> ExpandedMember -> List MemberTarget
memberTargets exp em
  | emBindsCtor em = []
  | otherwise =
    let n = em.emOrigin
    let declarers m = optionOr [] (omLookup n m)
    let values =
      map
        (d => "\{d.vdModule} \{d.vdName}")
        (optionOr [] (omLookup n (valueDeclsByName exp)))
    [
        ("value", values),
        ("type", declarers exp.typeDeclarers),
        ("interface", declarers exp.ifaceDeclarers),
        ("effect", declarers exp.labelDeclarers),
      ]
      |> filter ((_, targets) => not (isEmpty targets))
      |> map ((space, targets) => ("\{space} \{n}", em, exp.modId, targets))

noteTarget : (OrdMap (String, List String), List ReexportClash) ->
  MemberTarget ->
  (OrdMap (String, List String), List ReexportClash)
noteTarget (seen, clashes) (key, em, mid, targets) = match omLookup key seen
  None => (omInsert key (mid, targets) seen, clashes)
  Some (_, known) if all (t => elem t known) targets
    && all (t => elem t targets) known => (seen, clashes)
  Some (first, _) =>
    let clash = ReexportClash {
      rcName = em.emLocal,
      rcLoc = em.emLoc,
      rcFirst = first,
      rcSecond = mid,
    }
    (seen, clash :: clashes)

-- The span of the last component [n] of the dotted import spanning [useLoc]:
-- the import ends with that one token.
dottedNameLoc : Loc -> String -> Loc
dottedNameLoc (Loc file _ _ endLine endCol) n =
  Loc file endLine (max 0 (endCol - stringLength n)) endLine endCol

-- Whether [exp] exports [n] in [ns].
exportsIn : Ns -> ModuleExports -> String -> Bool
exportsIn NsCtor exp n = nsHas n exp.ctorSet
exportsIn NsType exp n = nsHas n exp.typeSet
exportsIn NsIface exp n = nsHas n exp.ifaceSet
exportsIn NsEffect exp n = contains n exp.expEffects
exportsIn _ _ _ = False

-- ── alias-qualified spellings ──────────────────────────────────────────────

-- [m] with the surface of [s] appended under its alias, if [s] is an alias
-- import.
insertAlias : OrdMap (List AliasSurface) ->
  ImportedSurface ->
  OrdMap (List AliasSurface)
insertAlias m (ImportedSurface (DAttrib _ d) exp) =
  insertAlias m (ImportedSurface d exp)
insertAlias m (ImportedSurface (DUse _ (path@(UseAlias _ a)) _) exp) =
  let surface = AliasSurface { asModule = useModId path, asExports = exp }
  omInsert a (optionOr [] (omLookup a m) ++ [surface]) m
insertAlias m _ = m

-- Every distinct declaration the surfaces under the alias of [q] bind its name
-- to, each with the module of the first import that brought it.  An alias is
-- one identifier and a value name has no dot, so [q] splits at its one dot.
qualifiedBrought : NameScope -> String -> List Brought
qualifiedBrought scope q = match splitOnChar '.' q
  [a, n] =>
    fold
      (known s =>
        bringNew
          known
          s.asModule
          (filterMap
            classify
            (optionOr [] (omLookup n (valueDeclsByName s.asExports)))))
      []
      (optionOr [] (omLookup a scope.scAliases))
  _ => []

-- ── rung 5: the prelude ────────────────────────────────────────────────────

-- Each name of [ns] core declares, at the prelude rung, by its first origin, and
-- each of [builtins] core does not declare as a name of the builtin origin: a
-- core declaration answers over a builtin of its spelling.  A program
-- constructor cannot reuse a prelude constructor's spelling, so in an accepted
-- program this rung never meets an own or imported constructor; a type or label
-- an own declaration or import binds answers over it (NS5).
preludeNsBindings : Ns ->
  List String ->
  List (String, String) ->
  OrdMap NameBinding
preludeNsBindings ns builtins origins =
  fold
    (m n =>
      if omHasKey n m then
        m
      else
        omInsert n (Bound RungPrelude (Ident ns identOriginBuiltin n)) m)
    (firstOriginBindings
      (n definer => mkIdent ns (OriginModule definer) n)
      origins)
    builtins

-- The first origin of a prelude name answers; import ambiguity is handled by
-- the separate explicit and wildcard rungs.
preludeBindings : ModuleExports -> NameIndex NameBinding
preludeBindings prelude =
  niFromPairs
    (entries
      (firstOriginBindings (_ d => classify d) (valueOriginRows prelude)))

-- ── the declaring module of each constructor head ───────────────────────────
-- The walks that write into each constructor or record head of a pattern, a
-- record construction and a variant update the origin [fill] gives for its
-- spelling and the origin it carries.  The spelling is the one written: a
-- caller that shortens `A.C` to `C` fills first, because the bare `C` may be
-- bound to another declaration or to none.

-- [p] with the head of a constructor or record node filled and [g] applied to
-- each of its immediate sub-patterns.
export
fillPatNode : (String -> TyConOrigin -> TyConOrigin) ->
  (Pat -> Pat) ->
  Pat ->
  Pat
fillPatNode fill g (PCon c o ps) = PCon c (fill c o) (map g ps)
fillPatNode fill g (PRec c o fs rest) =
  PRec c (fill c o) (map (fillRecPatField g) fs) rest
fillPatNode _ g (PCons a b) = PCons (g a) (g b)
fillPatNode _ g (PTuple ps) = PTuple (map g ps)
fillPatNode _ g (PList ps) = PList (map g ps)
fillPatNode _ g (PAs x l b p) = PAs x l b (g p)
fillPatNode _ g (PAnn p t) = PAnn (g p) t
fillPatNode _ g (PLoc l p) = PLoc l (g p)
fillPatNode _ g (POr ps) = POr (map g ps)
fillPatNode _ _ (p@(PVar _ _ _ | PWild | PLit _ | PRng _ _ _)) = p

fillRecPatField : (Pat -> Pat) -> RecPatField -> RecPatField
fillRecPatField g (RecPatField f l b (Some p)) = RecPatField f l b (Some (g p))
fillRecPatField _ (f@(RecPatField _ _ _ None)) = f

-- Every head of [p] filled.
export
fillPatHeads : (String -> TyConOrigin -> TyConOrigin) -> Pat -> Pat
fillPatHeads _ (p@(PVar _ _ _ | PWild | PLit _ | PRng _ _ _)) = p
fillPatHeads fill p = fillPatNode fill (fillPatHeads fill) p

-- A record construction or variant update with its head filled, and [g] applied
-- to the immediate sub-expressions of the three record forms; a record update
-- has no head, and any other node is returned as it is.
export
fillRecordNode : (String -> TyConOrigin -> TyConOrigin) ->
  (Expr -> Expr) ->
  Expr ->
  Expr
fillRecordNode fill g (ERecordCreate n o fs) =
  ERecordCreate n (fill n o) (map (mapFieldAssign g) fs)
fillRecordNode _ g (ERecordUpdate e fs r) =
  ERecordUpdate (g e) (map (mapFieldAssign g) fs) r
fillRecordNode fill g (EVariantUpdate n o e fs) =
  EVariantUpdate n (fill n o) (g e) (map (mapFieldAssign g) fs)
fillRecordNode _ _ e = e

-- Each name at the prelude rung, by the first origin of it that [mint] names an
-- identity for.
firstOriginBindings : (String -> a -> Option Ident) ->
  List (String, a) ->
  OrdMap NameBinding
firstOriginBindings mint origins =
  fold
    (m (n, origin) =>
      if omHasKey n m then
        m
      else match mint n origin
        Some i => omInsert n (Bound RungPrelude i) m
        None => m)
    omEmpty
    origins
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FieldAssign" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "RecPatField" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "identModule" false) (mem "identOriginBuiltin" false) (mem "mapFieldAssign" false) (mem "mkIdent" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExpandedMember" true) (mem "ExportView" true) (mem "ModuleExports" false) (mem "Spelling" true) (mem "emBindsCtor" false) (mem "originsByName" false) (mem "ValueDecl" true) (mem "boundIn" false) (mem "directUnder" false) (mem "expandMemberNames" false) (mem "importPathOf" false) (mem "nsCtors" false) (mem "nsEffects" false) (mem "nsInterfaces" false) (mem "nsTypes" false) (mem "pathBoundNames" false) (mem "plainSpellings" false) (mem "pubUsesLocated" false) (mem "singleImportName" false) (mem "useBaseName" false) (mem "useModId" false) (mem "valueDeclsByName" false) (mem "valueOriginRows" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "niHasKey" false) (mem "niLookup" false) (mem "niPairs" false) (mem "nsFromNames" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("map") ((mem "entries" false) (mem "union" false))))
(DUse false (UseGroup ("string") ((mem "drop" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DData Public "NameRung" () ((variant "RungOwn" (ConPos)) (variant "RungExplicit" (ConPos)) (variant "RungWild" (ConPos)) (variant "RungImport" (ConPos)) (variant "RungPrelude" (ConPos)) (variant "RungQualified" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameRung")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EVar "True")) (arm (PTuple (PCon "RungExplicit") (PCon "RungExplicit")) () (EVar "True")) (arm (PTuple (PCon "RungWild") (PCon "RungWild")) () (EVar "True")) (arm (PTuple (PCon "RungImport") (PCon "RungImport")) () (EVar "True")) (arm (PTuple (PCon "RungPrelude") (PCon "RungPrelude")) () (EVar "True")) (arm (PTuple (PCon "RungQualified") (PCon "RungQualified")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRung")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RungOwn") () (ELit (LString "RungOwn"))) (arm (PCon "RungExplicit") () (ELit (LString "RungExplicit"))) (arm (PCon "RungWild") () (ELit (LString "RungWild"))) (arm (PCon "RungImport") () (ELit (LString "RungImport"))) (arm (PCon "RungPrelude") () (ELit (LString "RungPrelude"))) (arm (PCon "RungQualified") () (ELit (LString "RungQualified")))))))
(DData Public "NameBinding" () ((variant "Bound" (ConPos (TyCon "NameRung") (TyCon "Ident"))) (variant "Ambiguous" (ConPos (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))))) ())
(DImpl true "Eq" ((TyCon "NameBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Bound" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Ambiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Bound ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ambiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportedSurface" () ((variant "ImportedSurface" (ConPos (TyCon "Decl") (TyCon "ModuleExports")))) ())
(DTypeSig true "importedSurfaces" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImportedSurface")))))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DData Public "NameCollision" () ((variant "NameCollision" (ConNamed (field "ncName" (TyCon "String")) (field "ncRungs" (TyTuple (TyCon "NameRung") (TyCon "NameRung"))) (field "ncLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Abstract "NameScope" () ((variant "NameScope" (ConNamed (field "scBound" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "scImporters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scCollisions" (TyApp (TyCon "List") (TyCon "NameCollision"))) (field "scPrelude" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "scPreludeCtors" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scPreludeSpaces" (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))) (field "scExterns" (TyCon "NameSet")) (field "scAliases" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface")))) (field "scSpaces" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))) (field "scSpacesOf" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))))) ())
(DData Private "AliasSurface" () ((variant "AliasSurface" (ConNamed (field "asModule" (TyCon "String")) (field "asExports" (TyCon "ModuleExports"))))) ())
(DData Private "ImportBind" () ((variant "ImportBind" (ConNamed (field "ibName" (TyCon "String")) (field "ibRung" (TyCon "NameRung")) (field "ibTargets" (TyApp (TyCon "List") (TyCon "Ident"))) (field "ibLoc" (TyCon "Loc")) (field "ibModule" (TyCon "String"))))) ())
(DData Private "Brought" () ((variant "Brought" (ConNamed (field "brTarget" (TyCon "Ident")) (field "brModule" (TyCon "String"))))) ())
(DData Private "RungRow" () ((variant "RungRow" (ConNamed (field "rrName" (TyCon "String")) (field "rrBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DData Abstract "PreludeNames" () ((variant "PreludeNames" (ConNamed (field "pnBindings" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "pnCtors" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "pnSpaces" (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))) (field "pnExterns" (TyCon "NameSet"))))) ())
(DData Public "BuiltinNames" () ((variant "BuiltinNames" (ConNamed (field "bnCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "bnTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "bnLabels" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "noBuiltinNames" (TyCon "BuiltinNames"))
(DFunDef false "noBuiltinNames" () (ERecordCreate "BuiltinNames" ((fa "bnCtors" (EListLit)) (fa "bnTypes" (EListLit)) (fa "bnLabels" (EListLit)))))
(DTypeSig true "preludeNamesOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "BuiltinNames") (TyFun (TyCon "ModuleExports") (TyCon "PreludeNames")))))
(DFunDef false "preludeNamesOf" ((PVar "externs") (PVar "builtins") (PVar "prelude")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EApp (EVar "preludeBindings") (EVar "prelude"))) (fa "pnCtors" (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsCtor")) (EFieldAccess (EVar "builtins") "bnCtors")) (EFieldAccess (EVar "prelude") "expCtorOrigins"))) (fa "pnSpaces" (EListLit (ETuple (EVar "NsType") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsType")) (EFieldAccess (EVar "builtins") "bnTypes")) (EFieldAccess (EVar "prelude") "expTypeOrigins"))) (ETuple (EVar "NsIface") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsIface")) (EListLit)) (EFieldAccess (EVar "prelude") "expIfaceOrigins"))) (ETuple (EVar "NsEffect") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsEffect")) (EFieldAccess (EVar "builtins") "bnLabels")) (EFieldAccess (EVar "prelude") "expEffectOrigins"))))) (fa "pnExterns" (EApp (EVar "nsFromNames") (EApp (EVar "omKeys") (EVar "externs")))))))
(DTypeSig true "nameScopeOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyFun (TyCon "ModuleExports") (TyCon "NameScope"))))))
(DFunDef false "nameScopeOf" ((PVar "key") (PVar "prog") (PVar "surfaces") (PVar "prelude")) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "key")) (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "omEmpty")) (EVar "noBuiltinNames")) (EVar "prelude"))) (EVar "prog")) (EVar "surfaces")))
(DTypeSig true "nameScopeWith" (TyFun (TyCon "String") (TyFun (TyCon "PreludeNames") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyCon "NameScope"))))))
(DFunDef false "nameScopeWith" ((PVar "key") (PVar "prelude") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "walk") (EApp (EVar "ownWalkOf") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "ownBindings") (EVar "key")) (EVar "walk"))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "flatMap") (EVar "surfaceBinds")) (EVar "surfaces"))) (DoLet false false (PVar "explicit") (EApp (EApp (EVar "rungTargets") (EVar "RungExplicit")) (EVar "binds"))) (DoLet false false (PVar "wild") (EApp (EApp (EVar "rungTargets") (EVar "RungWild")) (EVar "binds"))) (DoLet false false (PVar "bound") (EApp (EVar "niFromPairs") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "rungPair") (EVar "RungWild"))) (EVar "wild")) (EApp (EApp (EVar "map") (EApp (EVar "rungPair") (EVar "RungExplicit"))) (EVar "explicit"))) (EVar "own")))) (DoLet false false (PVar "importers") (EApp (EApp (EApp (EVar "fold") (EVar "insertImporters")) (EApp (EApp (EApp (EVar "fold") (EVar "insertImporters")) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoExpr (ERecordCreate "NameScope" ((fa "scBound" (EVar "bound")) (fa "scImporters" (EVar "importers")) (fa "scCollisions" (EBinOp "++" (EBinOp "++" (EApp (EVar "ownCollisionsOf") (EVar "walk")) (EApp (EApp (EVar "importClashes") (EVar "bound")) (EVar "binds"))) (EApp (EApp (EVar "spaceClashes") (EVar "prog")) (EVar "surfaces")))) (fa "scPrelude" (EFieldAccess (EVar "prelude") "pnBindings")) (fa "scPreludeCtors" (EFieldAccess (EVar "prelude") "pnCtors")) (fa "scPreludeSpaces" (EFieldAccess (EVar "prelude") "pnSpaces")) (fa "scExterns" (EFieldAccess (EVar "prelude") "pnExterns")) (fa "scAliases" (EApp (EApp (EApp (EVar "fold") (EVar "insertAlias")) (EVar "omEmpty")) (EVar "surfaces"))) (fa "scSpaces" (EApp (EVar "Ref") (EVar "None"))) (fa "scSpacesOf" (ELam (PWild) (EApp (EApp (EApp (EVar "spaceTables") (EVar "key")) (EVar "prog")) (EVar "surfaces")))))))))
(DTypeSig true "preludeBinds" (TyFun (TyCon "PreludeNames") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "preludeBinds" ((PVar "prelude") (PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "niHasKey") (EVar "n")) (EFieldAccess (EVar "prelude") "pnBindings")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "prelude") "pnExterns"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "prelude") "pnCtors"))) (EApp (EApp (EVar "any") (ELam ((PTuple PWild (PVar "names"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))) (EFieldAccess (EVar "prelude") "pnSpaces"))))
(DTypeSig true "scopePreludeNames" (TyFun (TyCon "NameScope") (TyCon "PreludeNames")))
(DFunDef false "scopePreludeNames" ((PVar "scope")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EFieldAccess (EVar "scope") "scPrelude")) (fa "pnCtors" (EFieldAccess (EVar "scope") "scPreludeCtors")) (fa "pnSpaces" (EFieldAccess (EVar "scope") "scPreludeSpaces")) (fa "pnExterns" (EFieldAccess (EVar "scope") "scExterns")))))
(DTypeSig true "ownCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisions" ((PVar "prog")) (EApp (EVar "ownCollisionsOf") (EApp (EVar "ownWalkOf") (EVar "prog"))))
(DTypeSig true "bareBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "bareBinding" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "preludeBinding") (EVar "scope")) (EVar "n")))))
(DTypeSig false "preludeBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "preludeBinding" ((PVar "scope") (PVar "n")) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scPrelude"))) (ELam (PWild) (EApp (EApp (EVar "catalogBinding") (EVar "scope")) (EVar "n")))))
(DTypeSig false "catalogBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "catalogBinding" ((PVar "scope") (PVar "n")) (EIf (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "scope") "scExterns")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i")))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (ELit (LString "runtime")))) (EVar "n"))) (EVar "None")))
(DTypeSig true "qualifiedBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "qualifiedBinding" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "qualifiedBrought") (EVar "scope")) (EVar "q")) (arm (PList) () (EVar "None")) (arm (PVar "ts") () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EVar "RungQualified")) (EVar "ts"))))))
(DTypeSig true "occurrenceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "occurrenceBinding" ((PVar "scope") (PVar "spelling")) (EMatch (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "spelling")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedBinding") (EVar "scope")) (EVar "spelling")))))
(DTypeSig true "namespaceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding"))))))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsValue") (PVar "spelling")) (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling")))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsMethod") (PVar "spelling")) (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling")))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsCtor") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "NsCtor")) (EVar "spelling")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EFieldAccess (EVar "row") "srRung")) (EFieldAccess (EVar "row") "srBrought")))) (arm (PCon "None") () (EApp (EApp (EVar "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EFieldAccess (EVar "scope") "scPreludeCtors"))) (ELam (PWild) (EIf (EBinOp "==" (EApp (EVar "initialNs") (EVar "spelling")) (EVar "NsCtor")) (EApp (EVar "valueReadAsCtor") (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling"))) (EVar "None")))))))
(DFunDef false "namespaceBinding" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "spelling")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EFieldAccess (EVar "row") "srRung")) (EFieldAccess (EVar "row") "srBrought")))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "ns")) (EFieldAccess (EVar "scope") "scPreludeSpaces"))) (ELam ((PVar "table")) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EVar "table")))))))
(DTypeSig true "spellingsIn" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spellingsIn" ((PVar "scope") (PVar "ns")) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "optionOr") (EVar "niEmpty")) (EApp (EApp (EVar "lookup") (EVar "ns")) (EApp (EVar "spaceTablesOf") (EVar "scope"))))) (DoLet false false (PVar "prelude") (EIf (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EFieldAccess (EVar "scope") "scPreludeCtors") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "lookup") (EVar "ns")) (EFieldAccess (EVar "scope") "scPreludeSpaces"))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "niPairs") (EVar "imported"))) (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "niHasKey") (EVar "n")) (EVar "imported"))))) (EApp (EVar "omKeys") (EVar "prelude")))))))
(DTypeSig false "valueReadAsCtor" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyApp (TyCon "Option") (TyCon "NameBinding"))))
(DFunDef false "valueReadAsCtor" ((PCon "Some" (PAs "b" (PCon "Bound" PWild (PCon "Ident" (PCon "NsValue") PWild PWild))))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "valueReadAsCtor" (PWild) (EVar "None"))
(DTypeSig true "spellingNs" (TyFun (TyCon "String") (TyCon "Ns")))
(DFunDef false "spellingNs" ((PVar "spelling")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "spelling")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "initialNs") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "spelling")))) (arm (PCon "None") () (EApp (EVar "initialNs") (EVar "spelling")))))
(DTypeSig false "initialNs" (TyFun (TyCon "String") (TyCon "Ns")))
(DFunDef false "initialNs" ((PVar "name")) (EBlock (DoLet false false (PVar "code") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "name")) (ELit (LInt 0))) (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "code") (ELit (LInt 65))) (EBinOp "<=" (EVar "code") (ELit (LInt 90)))) (EVar "NsCtor") (EVar "NsValue")))))
(DTypeSig true "scopeCollisions" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "scopeCollisions" ((PVar "scope")) (EFieldAccess (EVar "scope") "scCollisions"))
(DTypeSig true "bindingImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindingImporters" ((PVar "scope") (PCon "NsValue") (PVar "n")) (EApp (EApp (EVar "valueImporters") (EVar "scope")) (EVar "n")))
(DFunDef false "bindingImporters" ((PVar "scope") (PCon "NsMethod") (PVar "n")) (EApp (EApp (EVar "valueImporters") (EVar "scope")) (EVar "n")))
(DFunDef false "bindingImporters" ((PVar "scope") (PVar "ns") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "n")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "spaceImporters") (EVar "row"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "spaceImporters" (TyFun (TyCon "SpaceRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spaceImporters" ((PVar "row")) (EIf (EBinOp "==" (EFieldAccess (EVar "row") "srRung") (EVar "RungOwn")) (EListLit) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EFieldAccess (EVar "row") "srBrought"))))
(DTypeSig true "ambiguousSpaceImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ambiguousSpaceImporters" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "spelling"))) (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "srBrought") (arm (PList PWild) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "spaceImporters") (EVar "row"))))))))
(DTypeSig false "valueImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueImporters" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scImporters")))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedImporters") (EVar "scope")) (EVar "n")))))
(DTypeSig false "qualifiedImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualifiedImporters" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "asModule"))) (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EApp (EVar "valueDeclsByName") (EFieldAccess (EVar "s") "asExports"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))))) (arm PWild () (EListLit))))
(DTypeSig false "ownBindings" (TyFun (TyCon "String") (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NameBinding"))))))
(DFunDef false "ownBindings" ((PVar "key") (PVar "walk")) (EBlock (DoLet false false (PVar "clashed") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "ocName")) (EVar "c")) (EVar "m")))) (EVar "omEmpty")) (EFieldAccess (EVar "walk") "owClashes"))) (DoLet false true (PVar "bindingOf") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "bdName")) (EVar "clashed")) (arm (PCon "Some" (PVar "c")) () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Ambiguous") (EVar "RungOwn")) (EListLit (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocFirst")) (EFieldAccess (EVar "b") "bdName")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocSecond")) (EFieldAccess (EVar "b") "bdName")))))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Bound") (EVar "RungOwn")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "b") "bdNs")) (EFieldAccess (EVar "b") "bdName")))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "bindingOf")) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owOrder"))))))
(DTypeSig false "ownIdent" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "ownIdent" ((PVar "key") (PVar "ns") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "name_scope: the module key is empty"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "key"))) (EVar "n"))))
(DTypeSig false "ownCollisionsOf" (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisionsOf" ((PVar "walk")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "c") "ocName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungOwn"))) (fa "ncLoc" (EFieldAccess (EVar "c") "ocLoc")))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owClashes"))))
(DData Private "OwnWalk" () ((variant "OwnWalk" (ConNamed (field "owFirst" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "owOrder" (TyApp (TyCon "List") (TyCon "Binder"))) (field "owClashes" (TyApp (TyCon "List") (TyCon "OwnClash")))))) ())
(DData Private "OwnClash" () ((variant "OwnClash" (ConNamed (field "ocName" (TyCon "String")) (field "ocFirst" (TyCon "Ns")) (field "ocSecond" (TyCon "Ns")) (field "ocLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Private "Binder" () ((variant "Binder" (ConNamed (field "bdName" (TyCon "String")) (field "bdNs" (TyCon "Ns")) (field "bdLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ownWalkOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OwnWalk")))
(DFunDef false "ownWalkOf" ((PVar "prog")) (EApp (EApp (EApp (EVar "fold") (EVar "ownStep")) (EVar "emptyOwnWalk")) (EApp (EApp (EVar "flatMap") (EVar "declBinders")) (EVar "prog"))))
(DTypeSig false "emptyOwnWalk" (TyCon "OwnWalk"))
(DFunDef false "emptyOwnWalk" () (ERecordCreate "OwnWalk" ((fa "owFirst" (EVar "omEmpty")) (fa "owOrder" (EListLit)) (fa "owClashes" (EListLit)))))
(DTypeSig false "ownStep" (TyFun (TyCon "OwnWalk") (TyFun (TyCon "Binder") (TyCon "OwnWalk"))))
(DFunDef false "ownStep" ((PVar "walk") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "b") "bdName")) (DoLet false false (PVar "l") (EFieldAccess (EVar "b") "bdLoc")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "walk") "owFirst")) (arm (PCon "None") () (ERecordUpdate (EVar "walk") ((fa "owFirst" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EFieldAccess (EVar "walk") "owFirst"))) (fa "owOrder" (EBinOp "::" (EVar "b") (EFieldAccess (EVar "walk") "owOrder")))))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "prior") "bdNs") (EFieldAccess (EVar "b") "bdNs")) (EApp (EVar "not") (EApp (EApp (EVar "anyClash") (EVar "n")) (EFieldAccess (EVar "walk") "owClashes")))) (EBlock (DoLet false false (PVar "clash") (ERecordCreate "OwnClash" ((fa "ocName" (EVar "n")) (fa "ocFirst" (EFieldAccess (EVar "prior") "bdNs")) (fa "ocSecond" (EFieldAccess (EVar "b") "bdNs")) (fa "ocLoc" (EApp (EApp (EVar "orElse") (EVar "l")) (EFieldAccess (EVar "prior") "bdLoc")))))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "owClashes" (EBinOp "::" (EVar "clash") (EFieldAccess (EVar "walk") "owClashes"))))))) (EVar "walk")))))))
(DTypeSig false "anyClash" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OwnClash")) (TyCon "Bool"))))
(DFunDef false "anyClash" ((PVar "n") (PVar "clashes")) (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EBinOp "==" (EFieldAccess (EVar "c") "ocName") (EVar "n")))) (EVar "clashes")))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "declBinders" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "loc") PWild)) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "loc"))) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DExtern" (PVar "ed"))) (EListLit (EApp (EApp (EVar "ownValue") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "Some") (EFieldAccess (EVar "ed") "edLoc")))))
(DFunDef false "declBinders" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (EVar "letBinder")) (EVar "binds")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EApp (EApp (EVar "map") (EApp (EVar "methodBinder") (EVar "ifaceNameLoc"))) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" (PWild) (EListLit))
(DTypeSig false "ownValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Binder"))))
(DFunDef false "ownValue" ((PVar "n") (PVar "l")) (ERecordCreate "Binder" ((fa "bdName" (EVar "n")) (fa "bdNs" (EVar "NsValue")) (fa "bdLoc" (EVar "l")))))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyCon "Binder")))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "methodBinder" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyCon "Binder"))))
(DFunDef false "methodBinder" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ERecordCreate "Binder" ((fa "bdName" (EVar "m")) (fa "bdNs" (EVar "NsMethod")) (fa "bdLoc" (EApp (EApp (EVar "orElseOpt") (EVar "loc")) (EVar "nameLoc"))))))
(DTypeSig false "surfaceBinds" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyCon "ImportBind"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EVar "surfaceBinds") (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseName" (PList PWild)) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "exp"))) (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "rung") (EApp (EApp (EVar "importRung") (EVar "NsValue")) (EVar "path"))) (DoLet false true (PVar "bindAt") (ELam ((PVar "local")) (ELam ((PVar "origin")) (ELam ((PVar "loc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EApp (EApp (EVar "filterMap") (EVar "classify")) (EVar "ds")) (arm (PList) () (EListLit)) (arm (PVar "ts") () (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "local")) (fa "ibRung" (EVar "rung")) (fa "ibTargets" (EVar "ts")) (fa "ibLoc" (EVar "loc")) (fa "ibModule" (EVar "mid")))))))) (arm (PCon "None") () (EListLit))))))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "bindAt") (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EVar "useMemberOrigin") (EVar "m"))) (EApp (EVar "useMemberLoc") (EVar "m"))))) (EVar "members"))) (arm (PCon "UseName" (PVar "ns")) () (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "bindAt") (EVar "n")) (EVar "n")) (EApp (EApp (EVar "dottedNameLoc") (EVar "useLoc")) (EVar "n")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "bindAt") (EVar "v")) (EVar "v")) (EVar "useLoc")))) (EApp (EVar "dedup") (EFieldAccess (EVar "exp") "expValues")))) (arm (PCon "UseAlias" PWild PWild) () (EListLit))))))
(DFunDef false "surfaceBinds" (PWild) (EListLit))
(DTypeSig false "classify" (TyFun (TyCon "ValueDecl") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "classify" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "vdNs") (arm (PCon "NsMethod") () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName"))) (arm PWild () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName")))))
(DTypeSig false "rungTargets" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "RungRow")))))
(DFunDef false "rungTargets" ((PVar "rung") (PVar "binds")) (EBlock (DoLet false false (PTuple (PVar "m") (PVar "order")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "rung")) (EApp (EApp (EVar "addBind") (EVar "acc")) (EVar "b")) (EVar "acc")))) (ETuple (EVar "omEmpty") (EListLit))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "RungRow") (EVar "n")) (EApp (EApp (EVar "targetsOf") (EVar "n")) (EVar "m"))))) (EApp (EVar "reverseL") (EVar "order"))))))
(DTypeSig false "addBind" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ImportBind") (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "addBind" ((PTuple (PVar "m") (PVar "order")) (PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "known")) () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EVar "order"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EListLit)) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EBinOp "::" (EFieldAccess (EVar "b") "ibName") (EVar "order"))))))
(DTypeSig false "bringNew" (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Brought"))))))
(DFunDef false "bringNew" ((PVar "known") (PVar "mid") (PVar "ts")) (EBinOp "++" (EVar "known") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ERecordCreate "Brought" ((fa "brTarget" (EVar "t")) (fa "brModule" (EVar "mid")))))) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "brTarget") (EVar "t")))) (EVar "known"))))) (EVar "ts")))))
(DTypeSig false "targetsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "targetsOf" ((PVar "n") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))
(DTypeSig false "rungPair" (TyFun (TyCon "NameRung") (TyFun (TyCon "RungRow") (TyTuple (TyCon "String") (TyCon "NameBinding")))))
(DFunDef false "rungPair" ((PVar "rung") (PCon "RungRow" (PVar "n") (PVar "ts"))) (ETuple (EVar "n") (EApp (EApp (EVar "rungBinding") (EVar "rung")) (EVar "ts"))))
(DTypeSig false "insertImporters" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "insertImporters" ((PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EVar "ts"))) (EVar "m")))
(DTypeSig false "rungBinding" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyCon "NameBinding"))))
(DFunDef false "rungBinding" ((PVar "rung") (PList (PVar "b"))) (EApp (EApp (EVar "Bound") (EVar "rung")) (EFieldAccess (EVar "b") "brTarget")))
(DFunDef false "rungBinding" ((PVar "rung") (PVar "ts")) (EApp (EApp (EVar "Ambiguous") (EVar "rung")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brTarget"))) (EVar "ts"))))
(DTypeSig false "importClashes" (TyFun (TyApp (TyCon "NameIndex") (TyCon "NameBinding")) (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "importClashes" ((PVar "bound") (PVar "binds")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EMatch (ETuple (EFieldAccess (EVar "b") "ibRung") (EApp (EApp (EVar "niLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "bound")) (EFieldAccess (EVar "b") "ibTargets")) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") (PCons PWild PWild))) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "ownClash" (TyFun (TyCon "ImportBind") (TyCon "NameCollision")))
(DFunDef false "ownClash" ((PVar "b")) (EApp (EApp (EVar "ownClashAt") (EFieldAccess (EVar "b") "ibName")) (EFieldAccess (EVar "b") "ibLoc")))
(DTypeSig false "ownClashAt" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "NameCollision"))))
(DFunDef false "ownClashAt" ((PVar "name") (PVar "loc")) (ERecordCreate "NameCollision" ((fa "ncName" (EVar "name")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungExplicit"))) (fa "ncLoc" (EApp (EVar "Some") (EVar "loc"))))))
(DTypeSig false "importRung" (TyFun (TyCon "Ns") (TyFun (TyCon "UsePath") (TyCon "NameRung"))))
(DFunDef false "importRung" (PWild (PCon "UseAlias" PWild PWild)) (EVar "RungQualified"))
(DFunDef false "importRung" ((PCon "NsCtor") PWild) (EVar "RungImport"))
(DFunDef false "importRung" (PWild (PCon "UseWild" PWild)) (EVar "RungWild"))
(DFunDef false "importRung" (PWild PWild) (EVar "RungExplicit"))
(DTypeSig false "labelRung" (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyCon "NameRung"))))
(DFunDef false "labelRung" ((PVar "imp") (PVar "label")) (EMatch (EFieldAccess (EVar "imp") "siPath") (arm (POr (PCon "UseGroup" PWild PWild) (PCon "UseName" PWild)) () (EApp (EVar "namedRung") (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "plainSpellings") (EFieldAccess (EVar "imp") "siSpellings"))))) (arm PWild () (EVar "RungWild"))))
(DTypeSig false "namedRung" (TyFun (TyCon "Bool") (TyCon "NameRung")))
(DFunDef false "namedRung" ((PVar "named")) (EIf (EVar "named") (EVar "RungExplicit") (EVar "RungWild")))
(DTypeSig false "spaces" (TyApp (TyCon "List") (TyCon "Ns")))
(DFunDef false "spaces" () (EListLit (EVar "NsCtor") (EVar "NsType") (EVar "NsIface") (EVar "NsEffect")))
(DData Private "SpaceRow" () ((variant "SpaceRow" (ConNamed (field "srRung" (TyCon "NameRung")) (field "srBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DTypeSig false "spaceRow" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SpaceRow"))))))
(DFunDef false "spaceRow" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "ns")) (EApp (EVar "spaceTablesOf") (EVar "scope")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "niLookup") (EVar "spelling")) (EVar "rows")))))
(DTypeSig false "spaceTablesOf" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))
(DFunDef false "spaceTablesOf" ((PVar "scope")) (EMatch (EUnOp "!" (EFieldAccess (EVar "scope") "scSpaces")) (arm (PCon "Some" (PVar "tables")) () (EVar "tables")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "tables") (EApp (EFieldAccess (EVar "scope") "scSpacesOf") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "scSpaces")) (EApp (EVar "Some") (EVar "tables")))) (DoExpr (EVar "tables"))))))
(DData Private "SpaceImport" () ((variant "SpaceImport" (ConNamed (field "siPath" (TyCon "UsePath")) (field "siLoc" (TyCon "Loc")) (field "siExports" (TyCon "ModuleExports")) (field "siSpellings" (TyApp (TyCon "List") (TyCon "Spelling")))))) ())
(DTypeSig false "spaceTables" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))))
(DFunDef false "spaceTables" ((PVar "key") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EVar "filterMap") (EVar "spaceImport")) (EVar "surfaces"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "ns")) (ETuple (EVar "ns") (EApp (EApp (EApp (EApp (EVar "spaceTable") (EVar "key")) (EVar "ns")) (EVar "prog")) (EVar "imports"))))) (EVar "spaces")))))
(DTypeSig false "spaceImport" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "Option") (TyCon "SpaceImport"))))
(DFunDef false "spaceImport" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "exp"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "SpaceImport" ((fa "siPath" (EVar "path")) (fa "siLoc" (EVar "loc")) (fa "siExports" (EVar "exp")) (fa "siSpellings" (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp"))))))))
(DFunDef false "spaceImport" (PWild) (EVar "None"))
(DTypeSig false "spaceTable" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SpaceImport")) (TyApp (TyCon "NameIndex") (TyCon "SpaceRow")))))))
(DFunDef false "spaceTable" ((PVar "key") (PVar "ns") (PVar "prog") (PVar "imports")) (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EVar "flatMap") (EApp (EVar "spaceBinds") (EVar "ns"))) (EVar "imports"))) (DoLet false false (PVar "explicit") (EApp (EVar "importRows") (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "RungExplicit")))) (EVar "binds")))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "union") (EVar "explicit")) (EApp (EVar "importRows") (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "/=" (EFieldAccess (EVar "b") "ibRung") (EVar "RungExplicit")))) (EVar "binds"))))) (DoLet false true (PVar "ownRow") (ELam ((PVar "n")) (ERecordCreate "SpaceRow" ((fa "srRung" (EVar "RungOwn")) (fa "srBrought" (EListLit (ERecordCreate "Brought" ((fa "brTarget" (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EVar "ns")) (EVar "n"))) (fa "brModule" (EVar "key")))))))))) (DoExpr (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ownRow") (EVar "n"))) (EVar "m")))) (EVar "imported")) (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog"))))))))
(DTypeSig false "importRows" (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "OrdMap") (TyCon "SpaceRow"))))
(DFunDef false "importRows" ((PVar "binds")) (EApp (EApp (EApp (EVar "fold") (EVar "addMerged")) (EApp (EApp (EApp (EVar "fold") (EVar "addSingle")) (EVar "omEmpty")) (EVar "binds"))) (EVar "binds")))
(DTypeSig false "addSingle" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")))))
(DFunDef false "addSingle" ((PVar "m") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ibTargets") (arm (PList (PVar "t")) () (EApp (EApp (EApp (EVar "addBrought") (EVar "m")) (EVar "b")) (ELam ((PVar "known")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EListLit (EVar "t")))))) (arm PWild () (EVar "m"))))
(DTypeSig false "addMerged" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")))))
(DFunDef false "addMerged" ((PVar "m") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ibTargets") (arm (PCons PWild (PCons PWild PWild)) () (EApp (EApp (EApp (EVar "addBrought") (EVar "m")) (EVar "b")) (ELam ((PVar "known")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EApp (EVar "bringNew") (EVar "acc")) (EApp (EVar "identModule") (EVar "t"))) (EListLit (EVar "t"))))) (EVar "known")) (EFieldAccess (EVar "b") "ibTargets"))))) (arm PWild () (EVar "m"))))
(DTypeSig false "addBrought" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "OrdMap") (TyCon "SpaceRow"))))))
(DFunDef false "addBrought" ((PVar "m") (PVar "b") (PVar "bring")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (ERecordUpdate (EVar "row") ((fa "srBrought" (EApp (EVar "bring") (EFieldAccess (EVar "row") "srBrought")))))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (ERecordCreate "SpaceRow" ((fa "srRung" (EFieldAccess (EVar "b") "ibRung")) (fa "srBrought" (EApp (EVar "bring") (EListLit)))))) (EVar "m")))))
(DTypeSig false "ownSpaceNames" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownSpaceNames" ((PCon "NsCtor") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsCtors")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsType") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsTypes")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsIface") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsInterfaces")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsEffect") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsEffects")) (EVar "prog")))
(DFunDef false "ownSpaceNames" (PWild PWild) (EListLit))
(DTypeSig true "declaredNames" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredNames" ((PCon "NsValue") (PVar "prog")) (EApp (EApp (EVar "binderNamesIn") (EVar "NsValue")) (EVar "prog")))
(DFunDef false "declaredNames" ((PCon "NsMethod") (PVar "prog")) (EApp (EApp (EVar "binderNamesIn") (EVar "NsMethod")) (EVar "prog")))
(DFunDef false "declaredNames" ((PVar "ns") (PVar "prog")) (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog")))
(DTypeSig false "binderNamesIn" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "binderNamesIn" ((PVar "ns") (PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bdName"))) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "bdNs") (EVar "ns")))) (EApp (EApp (EVar "flatMap") (EVar "declBinders")) (EVar "prog"))))))
(DTypeSig true "declaredValueSets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declaredValueSets" ((PVar "prog")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EVar "flatMap") (EVar "declBinders")) (EVar "prog"))) (DoLet false true (PVar "namesIn") (ELam ((PVar "ns")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "bdNs") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "bdName")) (ELit LUnit)) (EVar "m")) (EVar "m")))) (EVar "omEmpty")) (EVar "binders")))) (DoExpr (ETuple (EApp (EVar "namesIn") (EVar "NsValue")) (EApp (EVar "namesIn") (EVar "NsMethod"))))))
(DTypeSig false "spaceBinds" (TyFun (TyCon "Ns") (TyFun (TyCon "SpaceImport") (TyApp (TyCon "List") (TyCon "ImportBind")))))
(DFunDef false "spaceBinds" ((PCon "NsEffect") (PVar "imp")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "label") (PVar "definer"))) (EApp (EApp (EApp (EVar "labelBind") (EVar "imp")) (EVar "label")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsEffect")) (EApp (EVar "OriginModule") (EVar "definer"))) (EVar "label"))))) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "expEffectOrigins")))
(DFunDef false "spaceBinds" ((PCon "NsCtor") (PVar "imp")) (EBlock (DoLet false false (PVar "homes") (EApp (EVar "originsByName") (EApp (EApp (EVar "flatMap") (ELam ((PVar "sp")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "sp") "spName") (EVar "m")))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EFieldAccess (EVar "imp") "siSpellings")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "mods"))) (EApp (EApp (EApp (EApp (EVar "spaceBind") (EVar "NsCtor")) (EVar "imp")) (EVar "n")) (EVar "mods")))) (EApp (EVar "entries") (EVar "homes"))))))
(DFunDef false "spaceBinds" ((PCon "NsType") (PVar "imp")) (EApp (EApp (EApp (EVar "declBinds") (EVar "NsType")) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "typeDeclarers")) (EVar "imp")))
(DFunDef false "spaceBinds" ((PCon "NsIface") (PVar "imp")) (EApp (EApp (EApp (EVar "declBinds") (EVar "NsIface")) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "ifaceDeclarers")) (EVar "imp")))
(DFunDef false "spaceBinds" (PWild PWild) (EListLit))
(DTypeSig false "labelBind" (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "ImportBind"))))))
(DFunDef false "labelBind" ((PVar "imp") (PVar "label") (PCon "Some" (PVar "t"))) (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "label")) (fa "ibRung" (EApp (EApp (EVar "labelRung") (EVar "imp")) (EVar "label"))) (fa "ibTargets" (EListLit (EVar "t"))) (fa "ibLoc" (EFieldAccess (EVar "imp") "siLoc")) (fa "ibModule" (EApp (EVar "identModule") (EVar "t")))))))
(DFunDef false "labelBind" (PWild PWild (PCon "None")) (EListLit))
(DTypeSig false "declBinds" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "SpaceImport") (TyApp (TyCon "List") (TyCon "ImportBind"))))))
(DFunDef false "declBinds" ((PVar "ns") (PVar "declarers") (PVar "imp")) (EBlock (DoLet false false (PVar "exp") (EFieldAccess (EVar "imp") "siExports")) (DoLet false true (PVar "homes") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit (EFieldAccess (EVar "exp") "modId"))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "useBaseName") (EFieldAccess (EVar "imp") "siPath")) (EVar "n"))) (EVar "declarers"))))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "spaceBind") (EVar "ns")) (EVar "imp")) (EVar "n")) (EApp (EVar "homes") (EVar "n"))))) (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "ns")) (EFieldAccess (EVar "imp") "siPath")) (EVar "exp")) (EFieldAccess (EVar "imp") "siSpellings"))))))
(DTypeSig false "spaceBind" (TyFun (TyCon "Ns") (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImportBind"))))))
(DFunDef false "spaceBind" ((PVar "ns") (PVar "imp") (PVar "n") (PVar "homes")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "useBaseName") (EFieldAccess (EVar "imp") "siPath")) (EVar "n"))) (DoExpr (ERecordCreate "ImportBind" ((fa "ibName" (EVar "n")) (fa "ibRung" (EApp (EApp (EVar "importRung") (EVar "ns")) (EFieldAccess (EVar "imp") "siPath"))) (fa "ibTargets" (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "m"))) (EVar "base")))) (EVar "homes"))) (fa "ibLoc" (EFieldAccess (EVar "imp") "siLoc")) (fa "ibModule" (EApp (EVar "useModId") (EFieldAccess (EVar "imp") "siPath"))))))))
(DTypeSig false "spaceClashes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "spaceClashes" ((PVar "prog") (PVar "surfaces")) (EMatch (EApp (EApp (EVar "flatMap") (EVar "namedSpellings")) (EVar "surfaces")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EBlock (DoLet false false (PVar "owns") (EApp (EApp (EVar "map") (ELam ((PVar "ns")) (ETuple (EVar "ns") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog"))) (EVar "omEmpty"))))) (EVar "spaces"))) (DoLet false true (PVar "clashes") (ELam ((PTuple (PVar "n") PWild (PVar "namedIn") (PVar "exp"))) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "ns") (PVar "own"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "ns")) (EVar "namedIn")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own"))) (EApp (EApp (EApp (EVar "exportsIn") (EVar "ns")) (EVar "exp")) (EVar "n"))))) (EVar "owns")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "named") (EApp (EVar "filter") (EVar "clashes"))) (EApp (EVar "dedupBy") (ELam ((PTuple (PVar "n") PWild PWild PWild)) (EVar "n")))) (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "l") PWild PWild)) (EApp (EApp (EVar "ownClashAt") (EVar "n")) (EVar "l"))))))))))
(DTypeSig false "namedSpellings" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Ns")) (TyCon "ModuleExports")))))
(DFunDef false "namedSpellings" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EBlock (DoLet false true (PVar "namedIn") (ELam ((PVar "isCtor")) (ELam ((PVar "ns")) (EBinOp "==" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EVar "isCtor"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "memberSpellings") (EVar "path")) (EVar "useLoc")) (EVar "exp")) (EApp (EVar "dedupBy") (ELam ((PVar "em")) (EBinOp "++" (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (ELit (LString "c")) (ELit (LString "o"))) (EFieldAccess (EVar "em") "emLocal"))))) (EApp (EVar "map") (ELam ((PVar "em")) (ETuple (EFieldAccess (EVar "em") "emLocal") (EFieldAccess (EVar "em") "emLoc") (EApp (EApp (EVar "filter") (EApp (EVar "namedIn") (EApp (EVar "emBindsCtor") (EVar "em")))) (EVar "spaces")) (EVar "exp")))))))))
(DFunDef false "namedSpellings" (PWild) (EListLit))
(DTypeSig false "memberSpellings" (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ExpandedMember"))))))
(DFunDef false "memberSpellings" ((PCon "UseGroup" PWild (PVar "members")) PWild (PVar "exp")) (EApp (EApp (EVar "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members")))
(DFunDef false "memberSpellings" ((PCon "UseName" (PVar "ns")) (PVar "useLoc") PWild) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "n")) (fa "emLocal" (EVar "n")) (fa "emLoc" (EApp (EApp (EVar "dottedNameLoc") (EVar "useLoc")) (EVar "n"))) (fa "emCtorHomes" (EListLit)))))) (arm (PCon "None") () (EListLit))))
(DFunDef false "memberSpellings" (PWild PWild PWild) (EListLit))
(DData Public "ReexportClash" () ((variant "ReexportClash" (ConNamed (field "rcName" (TyCon "String")) (field "rcLoc" (TyCon "Loc")) (field "rcFirst" (TyCon "String")) (field "rcSecond" (TyCon "String"))))) ())
(DTypeSig true "reexportClashes" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ReexportClash")))))
(DFunDef false "reexportClashes" ((PVar "lookup") (PVar "prog")) (EBlock (DoLet false true (PVar "written") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "memberTargets") (EVar "exp"))) (EApp (EApp (EApp (EVar "memberSpellings") (EVar "path")) (EVar "loc")) (EVar "exp"))))))) (DoLet false false (PTuple PWild (PVar "clashes")) (EApp (EApp (EApp (EVar "fold") (EVar "noteTarget")) (ETuple (EVar "omEmpty") (EListLit))) (EApp (EApp (EVar "flatMap") (EVar "written")) (EApp (EVar "pubUsesLocated") (EVar "prog"))))) (DoExpr (EApp (EApp (EVar "dedupBy") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EApp (EVar "reverseL") (EVar "clashes"))))))
(DTypeAlias false "MemberTarget" () (TyTuple (TyCon "String") (TyCon "ExpandedMember") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "memberTargets" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ExpandedMember") (TyApp (TyCon "List") (TyCon "MemberTarget")))))
(DFunDef false "memberTargets" ((PVar "exp") (PVar "em")) (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "em") "emOrigin")) (DoLet false true (PVar "declarers") (ELam ((PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))) (DoLet false false (PVar "values") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "vdModule"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "vdName"))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EVar "exp")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EListLit (ETuple (ELit (LString "value")) (EVar "values")) (ETuple (ELit (LString "type")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "typeDeclarers"))) (ETuple (ELit (LString "interface")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "ifaceDeclarers"))) (ETuple (ELit (LString "effect")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "labelDeclarers")))) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "targets"))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "targets")))))) (EApp (EVar "map") (ELam ((PTuple (PVar "space") (PVar "targets"))) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "space"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EVar "em") (EFieldAccess (EVar "exp") "modId") (EVar "targets"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteTarget" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "ReexportClash"))) (TyFun (TyCon "MemberTarget") (TyTuple (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "ReexportClash"))))))
(DFunDef false "noteTarget" ((PTuple (PVar "seen") (PVar "clashes")) (PTuple (PVar "key") (PVar "em") (PVar "mid") (PVar "targets"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "mid") (EVar "targets"))) (EVar "seen")) (EVar "clashes"))) (arm (PCon "Some" (PTuple PWild (PVar "known"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "t")) (EApp (EApp (EVar "elem") (EVar "t")) (EVar "known")))) (EVar "targets")) (EApp (EApp (EVar "all") (ELam ((PVar "t")) (EApp (EApp (EVar "elem") (EVar "t")) (EVar "targets")))) (EVar "known"))))) (ETuple (EVar "seen") (EVar "clashes"))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EBlock (DoLet false false (PVar "clash") (ERecordCreate "ReexportClash" ((fa "rcName" (EFieldAccess (EVar "em") "emLocal")) (fa "rcLoc" (EFieldAccess (EVar "em") "emLoc")) (fa "rcFirst" (EVar "first")) (fa "rcSecond" (EVar "mid"))))) (DoExpr (ETuple (EVar "seen") (EBinOp "::" (EVar "clash") (EVar "clashes"))))))))
(DTypeSig false "dottedNameLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Loc"))))
(DFunDef false "dottedNameLoc" ((PCon "Loc" (PVar "file") PWild PWild (PVar "endLine") (PVar "endCol")) (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "endLine")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "endCol") (EApp (EVar "stringLength") (EVar "n"))))) (EVar "endLine")) (EVar "endCol")))
(DTypeSig false "exportsIn" (TyFun (TyCon "Ns") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "exportsIn" ((PCon "NsCtor") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "ctorSet")))
(DFunDef false "exportsIn" ((PCon "NsType") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "typeSet")))
(DFunDef false "exportsIn" ((PCon "NsIface") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "ifaceSet")))
(DFunDef false "exportsIn" ((PCon "NsEffect") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "exp") "expEffects")))
(DFunDef false "exportsIn" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "insertAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))) (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EApp (EVar "insertAlias") (EVar "m")) (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DUse" PWild (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) PWild) (PVar "exp"))) (EBlock (DoLet false false (PVar "surface") (ERecordCreate "AliasSurface" ((fa "asModule" (EApp (EVar "useModId") (EVar "path"))) (fa "asExports" (EVar "exp"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "a")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EVar "m"))) (EListLit (EVar "surface")))) (EVar "m")))))
(DFunDef false "insertAlias" ((PVar "m") PWild) (EVar "m"))
(DTypeSig false "qualifiedBrought" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "qualifiedBrought" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "known") (PVar "s")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "s") "asModule")) (EApp (EApp (EVar "filterMap") (EVar "classify")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EFieldAccess (EVar "s") "asExports")))))))) (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))) (arm PWild () (EListLit))))
(DTypeSig false "preludeNsBindings" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))))
(DFunDef false "preludeNsBindings" ((PVar "ns") (PVar "builtins") (PVar "origins")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "n")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "identOriginBuiltin")) (EVar "n")))) (EVar "m"))))) (EApp (EApp (EVar "firstOriginBindings") (ELam ((PVar "n") (PVar "definer")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "definer"))) (EVar "n")))) (EVar "origins"))) (EVar "builtins")))
(DTypeSig false "preludeBindings" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))))
(DFunDef false "preludeBindings" ((PVar "prelude")) (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "firstOriginBindings") (ELam (PWild (PVar "d")) (EApp (EVar "classify") (EVar "d")))) (EApp (EVar "valueOriginRows") (EVar "prelude"))))))
(DTypeSig true "fillPatNode" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyFun (TyCon "Pat") (TyCon "Pat")) (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "fillPatNode" ((PVar "fill") (PVar "g") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EApp (EApp (EVar "fill") (EVar "c")) (EVar "o"))) (EApp (EApp (EVar "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" ((PVar "fill") (PVar "g") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EApp (EApp (EVar "fill") (EVar "c")) (EVar "o"))) (EApp (EApp (EVar "map") (EApp (EVar "fillRecPatField") (EVar "g"))) (EVar "fs"))) (EVar "rest")))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EVar "g") (EVar "a"))) (EApp (EVar "g") (EVar "b"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PAs" (PVar "x") (PVar "l") (PVar "b") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "b")) (EApp (EVar "g") (EVar "p"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "g") (EVar "p"))) (EVar "t")))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "g") (EVar "p"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "fillRecPatField" (TyFun (TyFun (TyCon "Pat") (TyCon "Pat")) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "fillRecPatField" ((PVar "g") (PCon "RecPatField" (PVar "f") (PVar "l") (PVar "b") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "f")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EVar "g") (EVar "p")))))
(DFunDef false "fillRecPatField" (PWild (PAs "f" (PCon "RecPatField" PWild PWild PWild (PCon "None")))) (EVar "f"))
(DTypeSig true "fillPatHeads" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "fillPatHeads" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DFunDef false "fillPatHeads" ((PVar "fill") (PVar "p")) (EApp (EApp (EApp (EVar "fillPatNode") (EVar "fill")) (EApp (EVar "fillPatHeads") (EVar "fill"))) (EVar "p")))
(DTypeSig true "fillRecordNode" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "fillRecordNode" ((PVar "fill") (PVar "g") (PCon "ERecordCreate" (PVar "n") (PVar "o") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EApp (EApp (EVar "fill") (EVar "n")) (EVar "o"))) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))))
(DFunDef false "fillRecordNode" (PWild (PVar "g") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") (PVar "r"))) (EApp (EApp (EApp (EVar "ERecordUpdate") (EApp (EVar "g") (EVar "e"))) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))) (EVar "r")))
(DFunDef false "fillRecordNode" ((PVar "fill") (PVar "g") (PCon "EVariantUpdate" (PVar "n") (PVar "o") (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "n")) (EApp (EApp (EVar "fill") (EVar "n")) (EVar "o"))) (EApp (EVar "g") (EVar "e"))) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))))
(DFunDef false "fillRecordNode" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "firstOriginBindings" (TyFun (TyFun (TyCon "String") (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyCon "Ident")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyCon "NameBinding")))))
(DFunDef false "firstOriginBindings" ((PVar "mint") (PVar "origins")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "origin"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EMatch (EApp (EApp (EVar "mint") (EVar "n")) (EVar "origin")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i"))) (EVar "m"))) (arm (PCon "None") () (EVar "m")))))) (EVar "omEmpty")) (EVar "origins")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "FieldAssign" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Ns" true) (mem "Pat" true) (mem "RecPatField" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "identModule" false) (mem "identOriginBuiltin" false) (mem "mapFieldAssign" false) (mem "mkIdent" false) (mem "useMemberLoc" false) (mem "useMemberLocal" false) (mem "useMemberOrigin" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExpandedMember" true) (mem "ExportView" true) (mem "ModuleExports" false) (mem "Spelling" true) (mem "emBindsCtor" false) (mem "originsByName" false) (mem "ValueDecl" true) (mem "boundIn" false) (mem "directUnder" false) (mem "expandMemberNames" false) (mem "importPathOf" false) (mem "nsCtors" false) (mem "nsEffects" false) (mem "nsInterfaces" false) (mem "nsTypes" false) (mem "pathBoundNames" false) (mem "plainSpellings" false) (mem "pubUsesLocated" false) (mem "singleImportName" false) (mem "useBaseName" false) (mem "useModId" false) (mem "valueDeclsByName" false) (mem "valueOriginRows" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameIndex" false) (mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "niHasKey" false) (mem "niLookup" false) (mem "niPairs" false) (mem "nsFromNames" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("map") ((mem "entries" false) (mem "union" false))))
(DUse false (UseGroup ("string") ((mem "drop" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false) (mem "dedupBy" false) (mem "orElseOpt" false) (mem "reverseL" false) (mem "splitOnChar" false))))
(DData Public "NameRung" () ((variant "RungOwn" (ConPos)) (variant "RungExplicit" (ConPos)) (variant "RungWild" (ConPos)) (variant "RungImport" (ConPos)) (variant "RungPrelude" (ConPos)) (variant "RungQualified" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameRung")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RungOwn") (PCon "RungOwn")) () (EVar "True")) (arm (PTuple (PCon "RungExplicit") (PCon "RungExplicit")) () (EVar "True")) (arm (PTuple (PCon "RungWild") (PCon "RungWild")) () (EVar "True")) (arm (PTuple (PCon "RungImport") (PCon "RungImport")) () (EVar "True")) (arm (PTuple (PCon "RungPrelude") (PCon "RungPrelude")) () (EVar "True")) (arm (PTuple (PCon "RungQualified") (PCon "RungQualified")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameRung")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RungOwn") () (ELit (LString "RungOwn"))) (arm (PCon "RungExplicit") () (ELit (LString "RungExplicit"))) (arm (PCon "RungWild") () (ELit (LString "RungWild"))) (arm (PCon "RungImport") () (ELit (LString "RungImport"))) (arm (PCon "RungPrelude") () (ELit (LString "RungPrelude"))) (arm (PCon "RungQualified") () (ELit (LString "RungQualified")))))))
(DData Public "NameBinding" () ((variant "Bound" (ConPos (TyCon "NameRung") (TyCon "Ident"))) (variant "Ambiguous" (ConPos (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))))) ())
(DImpl true "Eq" ((TyCon "NameBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Bound" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Ambiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NameBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bound" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Bound ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Ambiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ambiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "ImportedSurface" () ((variant "ImportedSurface" (ConPos (TyCon "Decl") (TyCon "ModuleExports")))) ())
(DTypeSig true "importedSurfaces" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ImportedSurface")))))
(DFunDef false "importedSurfaces" ((PVar "lookup") (PVar "d")) (EMatch (EApp (EVar "importPathOf") (EVar "d")) (arm (PCon "Some" (PVar "path")) () (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DData Public "NameCollision" () ((variant "NameCollision" (ConNamed (field "ncName" (TyCon "String")) (field "ncRungs" (TyTuple (TyCon "NameRung") (TyCon "NameRung"))) (field "ncLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Abstract "NameScope" () ((variant "NameScope" (ConNamed (field "scBound" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "scImporters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "scCollisions" (TyApp (TyCon "List") (TyCon "NameCollision"))) (field "scPrelude" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "scPreludeCtors" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "scPreludeSpaces" (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))) (field "scExterns" (TyCon "NameSet")) (field "scAliases" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface")))) (field "scSpaces" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))) (field "scSpacesOf" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))))) ())
(DData Private "AliasSurface" () ((variant "AliasSurface" (ConNamed (field "asModule" (TyCon "String")) (field "asExports" (TyCon "ModuleExports"))))) ())
(DData Private "ImportBind" () ((variant "ImportBind" (ConNamed (field "ibName" (TyCon "String")) (field "ibRung" (TyCon "NameRung")) (field "ibTargets" (TyApp (TyCon "List") (TyCon "Ident"))) (field "ibLoc" (TyCon "Loc")) (field "ibModule" (TyCon "String"))))) ())
(DData Private "Brought" () ((variant "Brought" (ConNamed (field "brTarget" (TyCon "Ident")) (field "brModule" (TyCon "String"))))) ())
(DData Private "RungRow" () ((variant "RungRow" (ConNamed (field "rrName" (TyCon "String")) (field "rrBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DData Abstract "PreludeNames" () ((variant "PreludeNames" (ConNamed (field "pnBindings" (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))) (field "pnCtors" (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))) (field "pnSpaces" (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))) (field "pnExterns" (TyCon "NameSet"))))) ())
(DData Public "BuiltinNames" () ((variant "BuiltinNames" (ConNamed (field "bnCtors" (TyApp (TyCon "List") (TyCon "String"))) (field "bnTypes" (TyApp (TyCon "List") (TyCon "String"))) (field "bnLabels" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "noBuiltinNames" (TyCon "BuiltinNames"))
(DFunDef false "noBuiltinNames" () (ERecordCreate "BuiltinNames" ((fa "bnCtors" (EListLit)) (fa "bnTypes" (EListLit)) (fa "bnLabels" (EListLit)))))
(DTypeSig true "preludeNamesOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "BuiltinNames") (TyFun (TyCon "ModuleExports") (TyCon "PreludeNames")))))
(DFunDef false "preludeNamesOf" ((PVar "externs") (PVar "builtins") (PVar "prelude")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EApp (EVar "preludeBindings") (EVar "prelude"))) (fa "pnCtors" (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsCtor")) (EFieldAccess (EVar "builtins") "bnCtors")) (EFieldAccess (EVar "prelude") "expCtorOrigins"))) (fa "pnSpaces" (EListLit (ETuple (EVar "NsType") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsType")) (EFieldAccess (EVar "builtins") "bnTypes")) (EFieldAccess (EVar "prelude") "expTypeOrigins"))) (ETuple (EVar "NsIface") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsIface")) (EListLit)) (EFieldAccess (EVar "prelude") "expIfaceOrigins"))) (ETuple (EVar "NsEffect") (EApp (EApp (EApp (EVar "preludeNsBindings") (EVar "NsEffect")) (EFieldAccess (EVar "builtins") "bnLabels")) (EFieldAccess (EVar "prelude") "expEffectOrigins"))))) (fa "pnExterns" (EApp (EVar "nsFromNames") (EApp (EVar "omKeys") (EVar "externs")))))))
(DTypeSig true "nameScopeOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyFun (TyCon "ModuleExports") (TyCon "NameScope"))))))
(DFunDef false "nameScopeOf" ((PVar "key") (PVar "prog") (PVar "surfaces") (PVar "prelude")) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "key")) (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "omEmpty")) (EVar "noBuiltinNames")) (EVar "prelude"))) (EVar "prog")) (EVar "surfaces")))
(DTypeSig true "nameScopeWith" (TyFun (TyCon "String") (TyFun (TyCon "PreludeNames") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyCon "NameScope"))))))
(DFunDef false "nameScopeWith" ((PVar "key") (PVar "prelude") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "walk") (EApp (EVar "ownWalkOf") (EVar "prog"))) (DoLet false false (PVar "own") (EApp (EApp (EVar "ownBindings") (EVar "key")) (EVar "walk"))) (DoLet false false (PVar "binds") (EApp (EApp (EDictApp "flatMap") (EVar "surfaceBinds")) (EVar "surfaces"))) (DoLet false false (PVar "explicit") (EApp (EApp (EVar "rungTargets") (EVar "RungExplicit")) (EVar "binds"))) (DoLet false false (PVar "wild") (EApp (EApp (EVar "rungTargets") (EVar "RungWild")) (EVar "binds"))) (DoLet false false (PVar "bound") (EApp (EVar "niFromPairs") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "rungPair") (EVar "RungWild"))) (EVar "wild")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rungPair") (EVar "RungExplicit"))) (EVar "explicit"))) (EVar "own")))) (DoLet false false (PVar "importers") (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertImporters")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertImporters")) (EVar "omEmpty")) (EVar "wild"))) (EVar "explicit"))) (DoExpr (ERecordCreate "NameScope" ((fa "scBound" (EVar "bound")) (fa "scImporters" (EVar "importers")) (fa "scCollisions" (EBinOp "++" (EBinOp "++" (EApp (EVar "ownCollisionsOf") (EVar "walk")) (EApp (EApp (EVar "importClashes") (EVar "bound")) (EVar "binds"))) (EApp (EApp (EVar "spaceClashes") (EVar "prog")) (EVar "surfaces")))) (fa "scPrelude" (EFieldAccess (EVar "prelude") "pnBindings")) (fa "scPreludeCtors" (EFieldAccess (EVar "prelude") "pnCtors")) (fa "scPreludeSpaces" (EFieldAccess (EVar "prelude") "pnSpaces")) (fa "scExterns" (EFieldAccess (EVar "prelude") "pnExterns")) (fa "scAliases" (EApp (EApp (EApp (EMethodRef "fold") (EVar "insertAlias")) (EVar "omEmpty")) (EVar "surfaces"))) (fa "scSpaces" (EApp (EVar "Ref") (EVar "None"))) (fa "scSpacesOf" (ELam (PWild) (EApp (EApp (EApp (EVar "spaceTables") (EVar "key")) (EVar "prog")) (EVar "surfaces")))))))))
(DTypeSig true "preludeBinds" (TyFun (TyCon "PreludeNames") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "preludeBinds" ((PVar "prelude") (PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "niHasKey") (EVar "n")) (EFieldAccess (EVar "prelude") "pnBindings")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "prelude") "pnExterns"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "prelude") "pnCtors"))) (EApp (EApp (EDictApp "any") (ELam ((PTuple PWild (PVar "names"))) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")))) (EFieldAccess (EVar "prelude") "pnSpaces"))))
(DTypeSig true "scopePreludeNames" (TyFun (TyCon "NameScope") (TyCon "PreludeNames")))
(DFunDef false "scopePreludeNames" ((PVar "scope")) (ERecordCreate "PreludeNames" ((fa "pnBindings" (EFieldAccess (EVar "scope") "scPrelude")) (fa "pnCtors" (EFieldAccess (EVar "scope") "scPreludeCtors")) (fa "pnSpaces" (EFieldAccess (EVar "scope") "scPreludeSpaces")) (fa "pnExterns" (EFieldAccess (EVar "scope") "scExterns")))))
(DTypeSig true "ownCollisions" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisions" ((PVar "prog")) (EApp (EVar "ownCollisionsOf") (EApp (EVar "ownWalkOf") (EVar "prog"))))
(DTypeSig true "bareBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "bareBinding" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "preludeBinding") (EVar "scope")) (EVar "n")))))
(DTypeSig false "preludeBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "preludeBinding" ((PVar "scope") (PVar "n")) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scPrelude"))) (ELam (PWild) (EApp (EApp (EVar "catalogBinding") (EVar "scope")) (EVar "n")))))
(DTypeSig false "catalogBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "catalogBinding" ((PVar "scope") (PVar "n")) (EIf (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "scope") "scExterns")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i")))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (ELit (LString "runtime")))) (EVar "n"))) (EVar "None")))
(DTypeSig true "qualifiedBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "qualifiedBinding" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "qualifiedBrought") (EVar "scope")) (EVar "q")) (arm (PList) () (EVar "None")) (arm (PVar "ts") () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EVar "RungQualified")) (EVar "ts"))))))
(DTypeSig true "occurrenceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding")))))
(DFunDef false "occurrenceBinding" ((PVar "scope") (PVar "spelling")) (EMatch (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "spelling")) (arm (PCon "Some" (PVar "b")) () (EApp (EVar "Some") (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedBinding") (EVar "scope")) (EVar "spelling")))))
(DTypeSig true "namespaceBinding" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameBinding"))))))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsValue") (PVar "spelling")) (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling")))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsMethod") (PVar "spelling")) (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling")))
(DFunDef false "namespaceBinding" ((PVar "scope") (PCon "NsCtor") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "NsCtor")) (EVar "spelling")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EFieldAccess (EVar "row") "srRung")) (EFieldAccess (EVar "row") "srBrought")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EFieldAccess (EVar "scope") "scPreludeCtors"))) (ELam (PWild) (EIf (EBinOp "==" (EApp (EVar "initialNs") (EVar "spelling")) (EVar "NsCtor")) (EApp (EVar "valueReadAsCtor") (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "spelling"))) (EVar "None")))))))
(DFunDef false "namespaceBinding" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "spelling")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "Some") (EApp (EApp (EVar "rungBinding") (EFieldAccess (EVar "row") "srRung")) (EFieldAccess (EVar "row") "srBrought")))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "ns")) (EFieldAccess (EVar "scope") "scPreludeSpaces"))) (ELam ((PVar "table")) (EApp (EApp (EVar "omLookup") (EVar "spelling")) (EVar "table")))))))
(DTypeSig true "spellingsIn" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spellingsIn" ((PVar "scope") (PVar "ns")) (EBlock (DoLet false false (PVar "imported") (EApp (EApp (EVar "optionOr") (EVar "niEmpty")) (EApp (EApp (EVar "lookup") (EVar "ns")) (EApp (EVar "spaceTablesOf") (EVar "scope"))))) (DoLet false false (PVar "prelude") (EIf (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EFieldAccess (EVar "scope") "scPreludeCtors") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "lookup") (EVar "ns")) (EFieldAccess (EVar "scope") "scPreludeSpaces"))))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "niPairs") (EVar "imported"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "niHasKey") (EVar "n")) (EVar "imported"))))) (EApp (EVar "omKeys") (EVar "prelude")))))))
(DTypeSig false "valueReadAsCtor" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyApp (TyCon "Option") (TyCon "NameBinding"))))
(DFunDef false "valueReadAsCtor" ((PCon "Some" (PAs "b" (PCon "Bound" PWild (PCon "Ident" (PCon "NsValue") PWild PWild))))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "valueReadAsCtor" (PWild) (EVar "None"))
(DTypeSig true "spellingNs" (TyFun (TyCon "String") (TyCon "Ns")))
(DFunDef false "spellingNs" ((PVar "spelling")) (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "spelling")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "initialNs") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "spelling")))) (arm (PCon "None") () (EApp (EVar "initialNs") (EVar "spelling")))))
(DTypeSig false "initialNs" (TyFun (TyCon "String") (TyCon "Ns")))
(DFunDef false "initialNs" ((PVar "name")) (EBlock (DoLet false false (PVar "code") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "name")) (ELit (LInt 0))) (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "code") (ELit (LInt 65))) (EBinOp "<=" (EVar "code") (ELit (LInt 90)))) (EVar "NsCtor") (EVar "NsValue")))))
(DTypeSig true "scopeCollisions" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "scopeCollisions" ((PVar "scope")) (EFieldAccess (EVar "scope") "scCollisions"))
(DTypeSig true "bindingImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "bindingImporters" ((PVar "scope") (PCon "NsValue") (PVar "n")) (EApp (EApp (EVar "valueImporters") (EVar "scope")) (EVar "n")))
(DFunDef false "bindingImporters" ((PVar "scope") (PCon "NsMethod") (PVar "n")) (EApp (EApp (EVar "valueImporters") (EVar "scope")) (EVar "n")))
(DFunDef false "bindingImporters" ((PVar "scope") (PVar "ns") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "n")) (arm (PCon "Some" (PVar "row")) () (EApp (EVar "spaceImporters") (EVar "row"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "spaceImporters" (TyFun (TyCon "SpaceRow") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spaceImporters" ((PVar "row")) (EIf (EBinOp "==" (EFieldAccess (EVar "row") "srRung") (EVar "RungOwn")) (EListLit) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EFieldAccess (EVar "row") "srBrought"))))
(DTypeSig true "ambiguousSpaceImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ambiguousSpaceImporters" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "spaceRow") (EVar "scope")) (EVar "ns")) (EVar "spelling"))) (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "srBrought") (arm (PList PWild) () (EVar "None")) (arm PWild () (EApp (EVar "Some") (EApp (EVar "spaceImporters") (EVar "row"))))))))
(DTypeSig false "valueImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "valueImporters" ((PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scBound")) (arm (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") PWild)) () (EListLit)) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "scope") "scImporters")))) (arm (PCon "None") () (EApp (EApp (EVar "qualifiedImporters") (EVar "scope")) (EVar "n")))))
(DTypeSig false "qualifiedImporters" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "qualifiedImporters" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "asModule"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EApp (EVar "valueDeclsByName") (EFieldAccess (EVar "s") "asExports"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))))) (arm PWild () (EListLit))))
(DTypeSig false "ownBindings" (TyFun (TyCon "String") (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "NameBinding"))))))
(DFunDef false "ownBindings" ((PVar "key") (PVar "walk")) (EBlock (DoLet false false (PVar "clashed") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "c")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "c") "ocName")) (EVar "c")) (EVar "m")))) (EVar "omEmpty")) (EFieldAccess (EVar "walk") "owClashes"))) (DoLet false true (PVar "bindingOf") (ELam ((PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "bdName")) (EVar "clashed")) (arm (PCon "Some" (PVar "c")) () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Ambiguous") (EVar "RungOwn")) (EListLit (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocFirst")) (EFieldAccess (EVar "b") "bdName")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "c") "ocSecond")) (EFieldAccess (EVar "b") "bdName")))))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "b") "bdName") (EApp (EApp (EVar "Bound") (EVar "RungOwn")) (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EFieldAccess (EVar "b") "bdNs")) (EFieldAccess (EVar "b") "bdName")))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "bindingOf")) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owOrder"))))))
(DTypeSig false "ownIdent" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyCon "Ident")))))
(DFunDef false "ownIdent" ((PVar "key") (PVar "ns") (PVar "n")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "name_scope: the module key is empty"))) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "key"))) (EVar "n"))))
(DTypeSig false "ownCollisionsOf" (TyFun (TyCon "OwnWalk") (TyApp (TyCon "List") (TyCon "NameCollision"))))
(DFunDef false "ownCollisionsOf" ((PVar "walk")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ERecordCreate "NameCollision" ((fa "ncName" (EFieldAccess (EVar "c") "ocName")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungOwn"))) (fa "ncLoc" (EFieldAccess (EVar "c") "ocLoc")))))) (EApp (EVar "reverseL") (EFieldAccess (EVar "walk") "owClashes"))))
(DData Private "OwnWalk" () ((variant "OwnWalk" (ConNamed (field "owFirst" (TyApp (TyCon "OrdMap") (TyCon "Binder"))) (field "owOrder" (TyApp (TyCon "List") (TyCon "Binder"))) (field "owClashes" (TyApp (TyCon "List") (TyCon "OwnClash")))))) ())
(DData Private "OwnClash" () ((variant "OwnClash" (ConNamed (field "ocName" (TyCon "String")) (field "ocFirst" (TyCon "Ns")) (field "ocSecond" (TyCon "Ns")) (field "ocLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Private "Binder" () ((variant "Binder" (ConNamed (field "bdName" (TyCon "String")) (field "bdNs" (TyCon "Ns")) (field "bdLoc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig false "ownWalkOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "OwnWalk")))
(DFunDef false "ownWalkOf" ((PVar "prog")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "ownStep")) (EVar "emptyOwnWalk")) (EApp (EApp (EDictApp "flatMap") (EVar "declBinders")) (EVar "prog"))))
(DTypeSig false "emptyOwnWalk" (TyCon "OwnWalk"))
(DFunDef false "emptyOwnWalk" () (ERecordCreate "OwnWalk" ((fa "owFirst" (EVar "omEmpty")) (fa "owOrder" (EListLit)) (fa "owClashes" (EListLit)))))
(DTypeSig false "ownStep" (TyFun (TyCon "OwnWalk") (TyFun (TyCon "Binder") (TyCon "OwnWalk"))))
(DFunDef false "ownStep" ((PVar "walk") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "b") "bdName")) (DoLet false false (PVar "l") (EFieldAccess (EVar "b") "bdLoc")) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EFieldAccess (EVar "walk") "owFirst")) (arm (PCon "None") () (ERecordUpdate (EVar "walk") ((fa "owFirst" (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "b")) (EFieldAccess (EVar "walk") "owFirst"))) (fa "owOrder" (EBinOp "::" (EVar "b") (EFieldAccess (EVar "walk") "owOrder")))))) (arm (PCon "Some" (PVar "prior")) () (EIf (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "prior") "bdNs") (EFieldAccess (EVar "b") "bdNs")) (EApp (EVar "not") (EApp (EApp (EVar "anyClash") (EVar "n")) (EFieldAccess (EVar "walk") "owClashes")))) (EBlock (DoLet false false (PVar "clash") (ERecordCreate "OwnClash" ((fa "ocName" (EVar "n")) (fa "ocFirst" (EFieldAccess (EVar "prior") "bdNs")) (fa "ocSecond" (EFieldAccess (EVar "b") "bdNs")) (fa "ocLoc" (EApp (EApp (EMethodRef "orElse") (EVar "l")) (EFieldAccess (EVar "prior") "bdLoc")))))) (DoExpr (ERecordUpdate (EVar "walk") ((fa "owClashes" (EBinOp "::" (EVar "clash") (EFieldAccess (EVar "walk") "owClashes"))))))) (EVar "walk")))))))
(DTypeSig false "anyClash" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OwnClash")) (TyCon "Bool"))))
(DFunDef false "anyClash" ((PVar "n") (PVar "clashes")) (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EBinOp "==" (EFieldAccess (EVar "c") "ocName") (EVar "n")))) (EVar "clashes")))
(DTypeSig false "declBinders" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Binder"))))
(DFunDef false "declBinders" ((PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "loc") PWild)) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DTypeSig" PWild (PVar "n") PWild (PVar "loc"))) (EListLit (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc")))))
(DFunDef false "declBinders" ((PCon "DExtern" (PVar "ed"))) (EListLit (EApp (EApp (EVar "ownValue") (EFieldAccess (EVar "ed") "edName")) (EApp (EVar "Some") (EFieldAccess (EVar "ed") "edLoc")))))
(DFunDef false "declBinders" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "letBinder")) (EVar "binds")))
(DFunDef false "declBinders" ((PRec "DInterface" ((rf "methods" None) (rf "ifaceNameLoc" None)) true)) (EApp (EApp (EMethodRef "map") (EApp (EVar "methodBinder") (EVar "ifaceNameLoc"))) (EVar "methods")))
(DFunDef false "declBinders" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "declBinders") (EVar "d")))
(DFunDef false "declBinders" (PWild) (EListLit))
(DTypeSig false "ownValue" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Binder"))))
(DFunDef false "ownValue" ((PVar "n") (PVar "l")) (ERecordCreate "Binder" ((fa "bdName" (EVar "n")) (fa "bdNs" (EVar "NsValue")) (fa "bdLoc" (EVar "l")))))
(DTypeSig false "letBinder" (TyFun (TyCon "LetBind") (TyCon "Binder")))
(DFunDef false "letBinder" ((PCon "LetBind" (PVar "n") PWild (PVar "loc") PWild)) (EApp (EApp (EVar "ownValue") (EVar "n")) (EApp (EVar "Some") (EVar "loc"))))
(DTypeSig false "methodBinder" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "IfaceMethod") (TyCon "Binder"))))
(DFunDef false "methodBinder" ((PVar "nameLoc") (PCon "IfaceMethod" (PVar "m") PWild PWild (PVar "loc"))) (ERecordCreate "Binder" ((fa "bdName" (EVar "m")) (fa "bdNs" (EVar "NsMethod")) (fa "bdLoc" (EApp (EApp (EVar "orElseOpt") (EVar "loc")) (EVar "nameLoc"))))))
(DTypeSig false "surfaceBinds" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyCon "ImportBind"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EVar "surfaceBinds") (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseAlias" PWild PWild) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PCon "UseName" (PList PWild)) PWild) PWild)) (EListLit))
(DFunDef false "surfaceBinds" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "valueDeclsByName") (EVar "exp"))) (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoLet false false (PVar "rung") (EApp (EApp (EVar "importRung") (EVar "NsValue")) (EVar "path"))) (DoLet false true (PVar "bindAt") (ELam ((PVar "local")) (ELam ((PVar "origin")) (ELam ((PVar "loc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "origin")) (EVar "decls")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EVar "ds")) (arm (PList) () (EListLit)) (arm (PVar "ts") () (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "local")) (fa "ibRung" (EVar "rung")) (fa "ibTargets" (EVar "ts")) (fa "ibLoc" (EVar "loc")) (fa "ibModule" (EVar "mid")))))))) (arm (PCon "None") () (EListLit))))))) (DoExpr (EMatch (EVar "path") (arm (PCon "UseGroup" PWild (PVar "members")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "bindAt") (EApp (EVar "useMemberLocal") (EVar "m"))) (EApp (EVar "useMemberOrigin") (EVar "m"))) (EApp (EVar "useMemberLoc") (EVar "m"))))) (EVar "members"))) (arm (PCon "UseName" (PVar "ns")) () (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EVar "bindAt") (EVar "n")) (EVar "n")) (EApp (EApp (EVar "dottedNameLoc") (EVar "useLoc")) (EVar "n")))) (arm (PCon "None") () (EListLit)))) (arm (PCon "UseWild" PWild) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "bindAt") (EVar "v")) (EVar "v")) (EVar "useLoc")))) (EApp (EVar "dedup") (EFieldAccess (EVar "exp") "expValues")))) (arm (PCon "UseAlias" PWild PWild) () (EListLit))))))
(DFunDef false "surfaceBinds" (PWild) (EListLit))
(DTypeSig false "classify" (TyFun (TyCon "ValueDecl") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "classify" ((PVar "d")) (EMatch (EFieldAccess (EVar "d") "vdNs") (arm (PCon "NsMethod") () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName"))) (arm PWild () (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsValue")) (EApp (EVar "OriginModule") (EFieldAccess (EVar "d") "vdModule"))) (EFieldAccess (EVar "d") "vdName")))))
(DTypeSig false "rungTargets" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "RungRow")))))
(DFunDef false "rungTargets" ((PVar "rung") (PVar "binds")) (EBlock (DoLet false false (PTuple (PVar "m") (PVar "order")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "rung")) (EApp (EApp (EVar "addBind") (EVar "acc")) (EVar "b")) (EVar "acc")))) (ETuple (EVar "omEmpty") (EListLit))) (EVar "binds"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "RungRow") (EVar "n")) (EApp (EApp (EVar "targetsOf") (EVar "n")) (EVar "m"))))) (EApp (EVar "reverseL") (EVar "order"))))))
(DTypeSig false "addBind" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "ImportBind") (TyTuple (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "addBind" ((PTuple (PVar "m") (PVar "order")) (PVar "b")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "known")) () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EVar "order"))) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (EApp (EApp (EApp (EVar "bringNew") (EListLit)) (EFieldAccess (EVar "b") "ibModule")) (EFieldAccess (EVar "b") "ibTargets"))) (EVar "m")) (EBinOp "::" (EFieldAccess (EVar "b") "ibName") (EVar "order"))))))
(DTypeSig false "bringNew" (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "Brought"))))))
(DFunDef false "bringNew" ((PVar "known") (PVar "mid") (PVar "ts")) (EBinOp "++" (EVar "known") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ERecordCreate "Brought" ((fa "brTarget" (EVar "t")) (fa "brModule" (EVar "mid")))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EBinOp "==" (EFieldAccess (EVar "p") "brTarget") (EVar "t")))) (EVar "known"))))) (EVar "ts")))))
(DTypeSig false "targetsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "targetsOf" ((PVar "n") (PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))
(DTypeSig false "rungPair" (TyFun (TyCon "NameRung") (TyFun (TyCon "RungRow") (TyTuple (TyCon "String") (TyCon "NameBinding")))))
(DFunDef false "rungPair" ((PVar "rung") (PCon "RungRow" (PVar "n") (PVar "ts"))) (ETuple (EVar "n") (EApp (EApp (EVar "rungBinding") (EVar "rung")) (EVar "ts"))))
(DTypeSig false "insertImporters" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "RungRow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "insertImporters" ((PVar "m") (PCon "RungRow" (PVar "n") (PVar "ts"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brModule"))) (EVar "ts"))) (EVar "m")))
(DTypeSig false "rungBinding" (TyFun (TyCon "NameRung") (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyCon "NameBinding"))))
(DFunDef false "rungBinding" ((PVar "rung") (PList (PVar "b"))) (EApp (EApp (EVar "Bound") (EVar "rung")) (EFieldAccess (EVar "b") "brTarget")))
(DFunDef false "rungBinding" ((PVar "rung") (PVar "ts")) (EApp (EApp (EVar "Ambiguous") (EVar "rung")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "brTarget"))) (EVar "ts"))))
(DTypeSig false "importClashes" (TyFun (TyApp (TyCon "NameIndex") (TyCon "NameBinding")) (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "importClashes" ((PVar "bound") (PVar "binds")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EMatch (ETuple (EFieldAccess (EVar "b") "ibRung") (EApp (EApp (EVar "niLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "bound")) (EFieldAccess (EVar "b") "ibTargets")) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Bound" (PCon "RungOwn") PWild)) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm (PTuple (PCon "RungExplicit") (PCon "Some" (PCon "Ambiguous" (PCon "RungOwn") (PCons PWild PWild))) (PCons PWild PWild)) () (EListLit (EApp (EVar "ownClash") (EVar "b")))) (arm PWild () (EListLit))))) (EVar "binds")))
(DTypeSig false "ownClash" (TyFun (TyCon "ImportBind") (TyCon "NameCollision")))
(DFunDef false "ownClash" ((PVar "b")) (EApp (EApp (EVar "ownClashAt") (EFieldAccess (EVar "b") "ibName")) (EFieldAccess (EVar "b") "ibLoc")))
(DTypeSig false "ownClashAt" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "NameCollision"))))
(DFunDef false "ownClashAt" ((PVar "name") (PVar "loc")) (ERecordCreate "NameCollision" ((fa "ncName" (EVar "name")) (fa "ncRungs" (ETuple (EVar "RungOwn") (EVar "RungExplicit"))) (fa "ncLoc" (EApp (EVar "Some") (EVar "loc"))))))
(DTypeSig false "importRung" (TyFun (TyCon "Ns") (TyFun (TyCon "UsePath") (TyCon "NameRung"))))
(DFunDef false "importRung" (PWild (PCon "UseAlias" PWild PWild)) (EVar "RungQualified"))
(DFunDef false "importRung" ((PCon "NsCtor") PWild) (EVar "RungImport"))
(DFunDef false "importRung" (PWild (PCon "UseWild" PWild)) (EVar "RungWild"))
(DFunDef false "importRung" (PWild PWild) (EVar "RungExplicit"))
(DTypeSig false "labelRung" (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyCon "NameRung"))))
(DFunDef false "labelRung" ((PVar "imp") (PVar "label")) (EMatch (EFieldAccess (EVar "imp") "siPath") (arm (POr (PCon "UseGroup" PWild PWild) (PCon "UseName" PWild)) () (EApp (EVar "namedRung") (EApp (EApp (EVar "contains") (EVar "label")) (EApp (EVar "plainSpellings") (EFieldAccess (EVar "imp") "siSpellings"))))) (arm PWild () (EVar "RungWild"))))
(DTypeSig false "namedRung" (TyFun (TyCon "Bool") (TyCon "NameRung")))
(DFunDef false "namedRung" ((PVar "named")) (EIf (EVar "named") (EVar "RungExplicit") (EVar "RungWild")))
(DTypeSig false "spaces" (TyApp (TyCon "List") (TyCon "Ns")))
(DFunDef false "spaces" () (EListLit (EVar "NsCtor") (EVar "NsType") (EVar "NsIface") (EVar "NsEffect")))
(DData Private "SpaceRow" () ((variant "SpaceRow" (ConNamed (field "srRung" (TyCon "NameRung")) (field "srBrought" (TyApp (TyCon "List") (TyCon "Brought")))))) ())
(DTypeSig false "spaceRow" (TyFun (TyCon "NameScope") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SpaceRow"))))))
(DFunDef false "spaceRow" ((PVar "scope") (PVar "ns") (PVar "spelling")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookup") (EVar "ns")) (EApp (EVar "spaceTablesOf") (EVar "scope")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "niLookup") (EVar "spelling")) (EVar "rows")))))
(DTypeSig false "spaceTablesOf" (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))
(DFunDef false "spaceTablesOf" ((PVar "scope")) (EMatch (EUnOp "!" (EFieldAccess (EVar "scope") "scSpaces")) (arm (PCon "Some" (PVar "tables")) () (EVar "tables")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "tables") (EApp (EFieldAccess (EVar "scope") "scSpacesOf") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "scope") "scSpaces")) (EApp (EVar "Some") (EVar "tables")))) (DoExpr (EVar "tables"))))))
(DData Private "SpaceImport" () ((variant "SpaceImport" (ConNamed (field "siPath" (TyCon "UsePath")) (field "siLoc" (TyCon "Loc")) (field "siExports" (TyCon "ModuleExports")) (field "siSpellings" (TyApp (TyCon "List") (TyCon "Spelling")))))) ())
(DTypeSig false "spaceTables" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyApp (TyCon "List") (TyTuple (TyCon "Ns") (TyApp (TyCon "NameIndex") (TyCon "SpaceRow"))))))))
(DFunDef false "spaceTables" ((PVar "key") (PVar "prog") (PVar "surfaces")) (EBlock (DoLet false false (PVar "imports") (EApp (EApp (EMethodRef "filterMap") (EVar "spaceImport")) (EVar "surfaces"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "ns")) (ETuple (EVar "ns") (EApp (EApp (EApp (EApp (EVar "spaceTable") (EVar "key")) (EVar "ns")) (EVar "prog")) (EVar "imports"))))) (EVar "spaces")))))
(DTypeSig false "spaceImport" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "Option") (TyCon "SpaceImport"))))
(DFunDef false "spaceImport" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "exp"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EVar "None") (EApp (EVar "Some") (ERecordCreate "SpaceImport" ((fa "siPath" (EVar "path")) (fa "siLoc" (EVar "loc")) (fa "siExports" (EVar "exp")) (fa "siSpellings" (EApp (EApp (EVar "pathBoundNames") (EVar "path")) (EVar "exp"))))))))
(DFunDef false "spaceImport" (PWild) (EVar "None"))
(DTypeSig false "spaceTable" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "SpaceImport")) (TyApp (TyCon "NameIndex") (TyCon "SpaceRow")))))))
(DFunDef false "spaceTable" ((PVar "key") (PVar "ns") (PVar "prog") (PVar "imports")) (EBlock (DoLet false false (PVar "binds") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "spaceBinds") (EVar "ns"))) (EVar "imports"))) (DoLet false false (PVar "explicit") (EApp (EVar "importRows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "ibRung") (EVar "RungExplicit")))) (EVar "binds")))) (DoLet false false (PVar "imported") (EApp (EApp (EVar "union") (EVar "explicit")) (EApp (EVar "importRows") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "/=" (EFieldAccess (EVar "b") "ibRung") (EVar "RungExplicit")))) (EVar "binds"))))) (DoLet false true (PVar "ownRow") (ELam ((PVar "n")) (ERecordCreate "SpaceRow" ((fa "srRung" (EVar "RungOwn")) (fa "srBrought" (EListLit (ERecordCreate "Brought" ((fa "brTarget" (EApp (EApp (EApp (EVar "ownIdent") (EVar "key")) (EVar "ns")) (EVar "n"))) (fa "brModule" (EVar "key")))))))))) (DoExpr (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EVar "ownRow") (EVar "n"))) (EVar "m")))) (EVar "imported")) (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog"))))))))
(DTypeSig false "importRows" (TyFun (TyApp (TyCon "List") (TyCon "ImportBind")) (TyApp (TyCon "OrdMap") (TyCon "SpaceRow"))))
(DFunDef false "importRows" ((PVar "binds")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addMerged")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addSingle")) (EVar "omEmpty")) (EVar "binds"))) (EVar "binds")))
(DTypeSig false "addSingle" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")))))
(DFunDef false "addSingle" ((PVar "m") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ibTargets") (arm (PList (PVar "t")) () (EApp (EApp (EApp (EVar "addBrought") (EVar "m")) (EVar "b")) (ELam ((PVar "known")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "b") "ibModule")) (EListLit (EVar "t")))))) (arm PWild () (EVar "m"))))
(DTypeSig false "addMerged" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")))))
(DFunDef false "addMerged" ((PVar "m") (PVar "b")) (EMatch (EFieldAccess (EVar "b") "ibTargets") (arm (PCons PWild (PCons PWild PWild)) () (EApp (EApp (EApp (EVar "addBrought") (EVar "m")) (EVar "b")) (ELam ((PVar "known")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EApp (EVar "bringNew") (EVar "acc")) (EApp (EVar "identModule") (EVar "t"))) (EListLit (EVar "t"))))) (EVar "known")) (EFieldAccess (EVar "b") "ibTargets"))))) (arm PWild () (EVar "m"))))
(DTypeSig false "addBrought" (TyFun (TyApp (TyCon "OrdMap") (TyCon "SpaceRow")) (TyFun (TyCon "ImportBind") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Brought")) (TyApp (TyCon "List") (TyCon "Brought"))) (TyApp (TyCon "OrdMap") (TyCon "SpaceRow"))))))
(DFunDef false "addBrought" ((PVar "m") (PVar "b") (PVar "bring")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "b") "ibName")) (EVar "m")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (ERecordUpdate (EVar "row") ((fa "srBrought" (EApp (EVar "bring") (EFieldAccess (EVar "row") "srBrought")))))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "ibName")) (ERecordCreate "SpaceRow" ((fa "srRung" (EFieldAccess (EVar "b") "ibRung")) (fa "srBrought" (EApp (EVar "bring") (EListLit)))))) (EVar "m")))))
(DTypeSig false "ownSpaceNames" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ownSpaceNames" ((PCon "NsCtor") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsCtors")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsType") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsTypes")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsIface") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsInterfaces")) (EVar "prog")))
(DFunDef false "ownSpaceNames" ((PCon "NsEffect") (PVar "prog")) (EApp (EApp (EApp (EVar "directUnder") (EVar "FullView")) (EVar "nsEffects")) (EVar "prog")))
(DFunDef false "ownSpaceNames" (PWild PWild) (EListLit))
(DTypeSig true "declaredNames" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declaredNames" ((PCon "NsValue") (PVar "prog")) (EApp (EApp (EVar "binderNamesIn") (EVar "NsValue")) (EVar "prog")))
(DFunDef false "declaredNames" ((PCon "NsMethod") (PVar "prog")) (EApp (EApp (EVar "binderNamesIn") (EVar "NsMethod")) (EVar "prog")))
(DFunDef false "declaredNames" ((PVar "ns") (PVar "prog")) (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog")))
(DTypeSig false "binderNamesIn" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "binderNamesIn" ((PVar "ns") (PVar "prog")) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "bdName"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "bdNs") (EVar "ns")))) (EApp (EApp (EDictApp "flatMap") (EVar "declBinders")) (EVar "prog"))))))
(DTypeSig true "declaredValueSets" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "declaredValueSets" ((PVar "prog")) (EBlock (DoLet false false (PVar "binders") (EApp (EApp (EDictApp "flatMap") (EVar "declBinders")) (EVar "prog"))) (DoLet false true (PVar "namesIn") (ELam ((PVar "ns")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "bdNs") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "bdName")) (ELit LUnit)) (EVar "m")) (EVar "m")))) (EVar "omEmpty")) (EVar "binders")))) (DoExpr (ETuple (EApp (EVar "namesIn") (EVar "NsValue")) (EApp (EVar "namesIn") (EVar "NsMethod"))))))
(DTypeSig false "spaceBinds" (TyFun (TyCon "Ns") (TyFun (TyCon "SpaceImport") (TyApp (TyCon "List") (TyCon "ImportBind")))))
(DFunDef false "spaceBinds" ((PCon "NsEffect") (PVar "imp")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "label") (PVar "definer"))) (EApp (EApp (EApp (EVar "labelBind") (EVar "imp")) (EVar "label")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsEffect")) (EApp (EVar "OriginModule") (EVar "definer"))) (EVar "label"))))) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "expEffectOrigins")))
(DFunDef false "spaceBinds" ((PCon "NsCtor") (PVar "imp")) (EBlock (DoLet false false (PVar "homes") (EApp (EVar "originsByName") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sp")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EFieldAccess (EVar "sp") "spName") (EVar "m")))) (EFieldAccess (EVar "sp") "spCtorHomes")))) (EFieldAccess (EVar "imp") "siSpellings")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "mods"))) (EApp (EApp (EApp (EApp (EVar "spaceBind") (EVar "NsCtor")) (EVar "imp")) (EVar "n")) (EVar "mods")))) (EApp (EVar "entries") (EVar "homes"))))))
(DFunDef false "spaceBinds" ((PCon "NsType") (PVar "imp")) (EApp (EApp (EApp (EVar "declBinds") (EVar "NsType")) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "typeDeclarers")) (EVar "imp")))
(DFunDef false "spaceBinds" ((PCon "NsIface") (PVar "imp")) (EApp (EApp (EApp (EVar "declBinds") (EVar "NsIface")) (EFieldAccess (EFieldAccess (EVar "imp") "siExports") "ifaceDeclarers")) (EVar "imp")))
(DFunDef false "spaceBinds" (PWild PWild) (EListLit))
(DTypeSig false "labelBind" (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "ImportBind"))))))
(DFunDef false "labelBind" ((PVar "imp") (PVar "label") (PCon "Some" (PVar "t"))) (EListLit (ERecordCreate "ImportBind" ((fa "ibName" (EVar "label")) (fa "ibRung" (EApp (EApp (EVar "labelRung") (EVar "imp")) (EVar "label"))) (fa "ibTargets" (EListLit (EVar "t"))) (fa "ibLoc" (EFieldAccess (EVar "imp") "siLoc")) (fa "ibModule" (EApp (EVar "identModule") (EVar "t")))))))
(DFunDef false "labelBind" (PWild PWild (PCon "None")) (EListLit))
(DTypeSig false "declBinds" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "SpaceImport") (TyApp (TyCon "List") (TyCon "ImportBind"))))))
(DFunDef false "declBinds" ((PVar "ns") (PVar "declarers") (PVar "imp")) (EBlock (DoLet false false (PVar "exp") (EFieldAccess (EVar "imp") "siExports")) (DoLet false true (PVar "homes") (ELam ((PVar "n")) (EApp (EApp (EVar "optionOr") (EListLit (EFieldAccess (EVar "exp") "modId"))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "useBaseName") (EFieldAccess (EVar "imp") "siPath")) (EVar "n"))) (EVar "declarers"))))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "spaceBind") (EVar "ns")) (EVar "imp")) (EVar "n")) (EApp (EVar "homes") (EVar "n"))))) (EApp (EApp (EApp (EApp (EVar "boundIn") (EVar "ns")) (EFieldAccess (EVar "imp") "siPath")) (EVar "exp")) (EFieldAccess (EVar "imp") "siSpellings"))))))
(DTypeSig false "spaceBind" (TyFun (TyCon "Ns") (TyFun (TyCon "SpaceImport") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImportBind"))))))
(DFunDef false "spaceBind" ((PVar "ns") (PVar "imp") (PVar "n") (PVar "homes")) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EVar "useBaseName") (EFieldAccess (EVar "imp") "siPath")) (EVar "n"))) (DoExpr (ERecordCreate "ImportBind" ((fa "ibName" (EVar "n")) (fa "ibRung" (EApp (EApp (EVar "importRung") (EVar "ns")) (EFieldAccess (EVar "imp") "siPath"))) (fa "ibTargets" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "m"))) (EVar "base")))) (EVar "homes"))) (fa "ibLoc" (EFieldAccess (EVar "imp") "siLoc")) (fa "ibModule" (EApp (EVar "useModId") (EFieldAccess (EVar "imp") "siPath"))))))))
(DTypeSig false "spaceClashes" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "ImportedSurface")) (TyApp (TyCon "List") (TyCon "NameCollision")))))
(DFunDef false "spaceClashes" ((PVar "prog") (PVar "surfaces")) (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "namedSpellings")) (EVar "surfaces")) (arm (PList) () (EListLit)) (arm (PVar "named") () (EBlock (DoLet false false (PVar "owns") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ns")) (ETuple (EVar "ns") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "ownSpaceNames") (EVar "ns")) (EVar "prog"))) (EVar "omEmpty"))))) (EVar "spaces"))) (DoLet false true (PVar "clashes") (ELam ((PTuple (PVar "n") PWild (PVar "namedIn") (PVar "exp"))) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "ns") (PVar "own"))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "ns")) (EVar "namedIn")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own"))) (EApp (EApp (EApp (EVar "exportsIn") (EVar "ns")) (EVar "exp")) (EVar "n"))))) (EVar "owns")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "named") (EApp (EMethodRef "filter") (EVar "clashes"))) (EApp (EVar "dedupBy") (ELam ((PTuple (PVar "n") PWild PWild PWild)) (EVar "n")))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "l") PWild PWild)) (EApp (EApp (EVar "ownClashAt") (EVar "n")) (EVar "l"))))))))))
(DTypeSig false "namedSpellings" (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Ns")) (TyCon "ModuleExports")))))
(DFunDef false "namedSpellings" ((PCon "ImportedSurface" (PCon "DUse" PWild (PVar "path") (PVar "useLoc")) (PVar "exp"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EBlock (DoLet false true (PVar "namedIn") (ELam ((PVar "isCtor")) (ELam ((PVar "ns")) (EBinOp "==" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EVar "isCtor"))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "memberSpellings") (EVar "path")) (EVar "useLoc")) (EVar "exp")) (EApp (EVar "dedupBy") (ELam ((PVar "em")) (EBinOp "++" (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (ELit (LString "c")) (ELit (LString "o"))) (EFieldAccess (EVar "em") "emLocal"))))) (EApp (EMethodRef "map") (ELam ((PVar "em")) (ETuple (EFieldAccess (EVar "em") "emLocal") (EFieldAccess (EVar "em") "emLoc") (EApp (EApp (EMethodRef "filter") (EApp (EVar "namedIn") (EApp (EVar "emBindsCtor") (EVar "em")))) (EVar "spaces")) (EVar "exp")))))))))
(DFunDef false "namedSpellings" (PWild) (EListLit))
(DTypeSig false "memberSpellings" (TyFun (TyCon "UsePath") (TyFun (TyCon "Loc") (TyFun (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ExpandedMember"))))))
(DFunDef false "memberSpellings" ((PCon "UseGroup" PWild (PVar "members")) PWild (PVar "exp")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "expandMemberNames") (EVar "exp"))) (EVar "members")))
(DFunDef false "memberSpellings" ((PCon "UseName" (PVar "ns")) (PVar "useLoc") PWild) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) () (EListLit (ERecordCreate "ExpandedMember" ((fa "emOrigin" (EVar "n")) (fa "emLocal" (EVar "n")) (fa "emLoc" (EApp (EApp (EVar "dottedNameLoc") (EVar "useLoc")) (EVar "n"))) (fa "emCtorHomes" (EListLit)))))) (arm (PCon "None") () (EListLit))))
(DFunDef false "memberSpellings" (PWild PWild PWild) (EListLit))
(DData Public "ReexportClash" () ((variant "ReexportClash" (ConNamed (field "rcName" (TyCon "String")) (field "rcLoc" (TyCon "Loc")) (field "rcFirst" (TyCon "String")) (field "rcSecond" (TyCon "String"))))) ())
(DTypeSig true "reexportClashes" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ReexportClash")))))
(DFunDef false "reexportClashes" ((PVar "lookup") (PVar "prog")) (EBlock (DoLet false true (PVar "written") (ELam ((PTuple (PVar "path") (PVar "loc"))) (EMatch (EApp (EVar "lookup") (EApp (EVar "useModId") (EVar "path"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "memberTargets") (EVar "exp"))) (EApp (EApp (EApp (EVar "memberSpellings") (EVar "path")) (EVar "loc")) (EVar "exp"))))))) (DoLet false false (PTuple PWild (PVar "clashes")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteTarget")) (ETuple (EVar "omEmpty") (EListLit))) (EApp (EApp (EDictApp "flatMap") (EVar "written")) (EApp (EVar "pubUsesLocated") (EVar "prog"))))) (DoExpr (EApp (EApp (EVar "dedupBy") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "rcName"))) (EApp (EVar "reverseL") (EVar "clashes"))))))
(DTypeAlias false "MemberTarget" () (TyTuple (TyCon "String") (TyCon "ExpandedMember") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "memberTargets" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ExpandedMember") (TyApp (TyCon "List") (TyCon "MemberTarget")))))
(DFunDef false "memberTargets" ((PVar "exp") (PVar "em")) (EIf (EApp (EVar "emBindsCtor") (EVar "em")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "n") (EFieldAccess (EVar "em") "emOrigin")) (DoLet false true (PVar "declarers") (ELam ((PVar "m")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m"))))) (DoLet false false (PVar "values") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "vdModule"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "d") "vdName"))) (ELit (LString ""))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EVar "exp")))))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EListLit (ETuple (ELit (LString "value")) (EVar "values")) (ETuple (ELit (LString "type")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "typeDeclarers"))) (ETuple (ELit (LString "interface")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "ifaceDeclarers"))) (ETuple (ELit (LString "effect")) (EApp (EVar "declarers") (EFieldAccess (EVar "exp") "labelDeclarers")))) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "targets"))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "targets")))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "space") (PVar "targets"))) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "space"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EVar "em") (EFieldAccess (EVar "exp") "modId") (EVar "targets"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "noteTarget" (TyFun (TyTuple (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "ReexportClash"))) (TyFun (TyCon "MemberTarget") (TyTuple (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "ReexportClash"))))))
(DFunDef false "noteTarget" ((PTuple (PVar "seen") (PVar "clashes")) (PTuple (PVar "key") (PVar "em") (PVar "mid") (PVar "targets"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "mid") (EVar "targets"))) (EVar "seen")) (EVar "clashes"))) (arm (PCon "Some" (PTuple PWild (PVar "known"))) ((GBool (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "t")) (EApp (EApp (EDictApp "elem") (EVar "t")) (EVar "known")))) (EVar "targets")) (EApp (EApp (EDictApp "all") (ELam ((PVar "t")) (EApp (EApp (EDictApp "elem") (EVar "t")) (EVar "targets")))) (EVar "known"))))) (ETuple (EVar "seen") (EVar "clashes"))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EBlock (DoLet false false (PVar "clash") (ERecordCreate "ReexportClash" ((fa "rcName" (EFieldAccess (EVar "em") "emLocal")) (fa "rcLoc" (EFieldAccess (EVar "em") "emLoc")) (fa "rcFirst" (EVar "first")) (fa "rcSecond" (EVar "mid"))))) (DoExpr (ETuple (EVar "seen") (EBinOp "::" (EVar "clash") (EVar "clashes"))))))))
(DTypeSig false "dottedNameLoc" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyCon "Loc"))))
(DFunDef false "dottedNameLoc" ((PCon "Loc" (PVar "file") PWild PWild (PVar "endLine") (PVar "endCol")) (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "endLine")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "endCol") (EApp (EVar "stringLength") (EVar "n"))))) (EVar "endLine")) (EVar "endCol")))
(DTypeSig false "exportsIn" (TyFun (TyCon "Ns") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "exportsIn" ((PCon "NsCtor") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "ctorSet")))
(DFunDef false "exportsIn" ((PCon "NsType") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "typeSet")))
(DFunDef false "exportsIn" ((PCon "NsIface") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "exp") "ifaceSet")))
(DFunDef false "exportsIn" ((PCon "NsEffect") (PVar "exp") (PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "exp") "expEffects")))
(DFunDef false "exportsIn" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "insertAlias" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))) (TyFun (TyCon "ImportedSurface") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "AliasSurface"))))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DAttrib" PWild (PVar "d")) (PVar "exp"))) (EApp (EApp (EVar "insertAlias") (EVar "m")) (EApp (EApp (EVar "ImportedSurface") (EVar "d")) (EVar "exp"))))
(DFunDef false "insertAlias" ((PVar "m") (PCon "ImportedSurface" (PCon "DUse" PWild (PAs "path" (PCon "UseAlias" PWild (PVar "a"))) PWild) (PVar "exp"))) (EBlock (DoLet false false (PVar "surface") (ERecordCreate "AliasSurface" ((fa "asModule" (EApp (EVar "useModId") (EVar "path"))) (fa "asExports" (EVar "exp"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "a")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EVar "m"))) (EListLit (EVar "surface")))) (EVar "m")))))
(DFunDef false "insertAlias" ((PVar "m") PWild) (EVar "m"))
(DTypeSig false "qualifiedBrought" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Brought")))))
(DFunDef false "qualifiedBrought" ((PVar "scope") (PVar "q")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "q")) (arm (PList (PVar "a") (PVar "n")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "known") (PVar "s")) (EApp (EApp (EApp (EVar "bringNew") (EVar "known")) (EFieldAccess (EVar "s") "asModule")) (EApp (EApp (EMethodRef "filterMap") (EVar "classify")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EFieldAccess (EVar "s") "asExports")))))))) (EListLit)) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "a")) (EFieldAccess (EVar "scope") "scAliases"))))) (arm PWild () (EListLit))))
(DTypeSig false "preludeNsBindings" (TyFun (TyCon "Ns") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "NameBinding"))))))
(DFunDef false "preludeNsBindings" ((PVar "ns") (PVar "builtins") (PVar "origins")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "n")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EApp (EApp (EApp (EVar "Ident") (EVar "ns")) (EVar "identOriginBuiltin")) (EVar "n")))) (EVar "m"))))) (EApp (EApp (EVar "firstOriginBindings") (ELam ((PVar "n") (PVar "definer")) (EApp (EApp (EApp (EVar "mkIdent") (EVar "ns")) (EApp (EVar "OriginModule") (EVar "definer"))) (EVar "n")))) (EVar "origins"))) (EVar "builtins")))
(DTypeSig false "preludeBindings" (TyFun (TyCon "ModuleExports") (TyApp (TyCon "NameIndex") (TyCon "NameBinding"))))
(DFunDef false "preludeBindings" ((PVar "prelude")) (EApp (EVar "niFromPairs") (EApp (EVar "entries") (EApp (EApp (EVar "firstOriginBindings") (ELam (PWild (PVar "d")) (EApp (EVar "classify") (EVar "d")))) (EApp (EVar "valueOriginRows") (EVar "prelude"))))))
(DTypeSig true "fillPatNode" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyFun (TyCon "Pat") (TyCon "Pat")) (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "fillPatNode" ((PVar "fill") (PVar "g") (PCon "PCon" (PVar "c") (PVar "o") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EApp (EApp (EVar "fill") (EVar "c")) (EVar "o"))) (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" ((PVar "fill") (PVar "g") (PCon "PRec" (PVar "c") (PVar "o") (PVar "fs") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "c")) (EApp (EApp (EVar "fill") (EVar "c")) (EVar "o"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "fillRecPatField") (EVar "g"))) (EVar "fs"))) (EVar "rest")))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "PCons") (EApp (EVar "g") (EVar "a"))) (EApp (EVar "g") (EVar "b"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PAs" (PVar "x") (PVar "l") (PVar "b") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "b")) (EApp (EVar "g") (EVar "p"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EVar "g") (EVar "p"))) (EVar "t")))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "PLoc" (PVar "l") (PVar "p"))) (EApp (EApp (EVar "PLoc") (EVar "l")) (EApp (EVar "g") (EVar "p"))))
(DFunDef false "fillPatNode" (PWild (PVar "g") (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EVar "g")) (EVar "ps"))))
(DFunDef false "fillPatNode" (PWild PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DTypeSig false "fillRecPatField" (TyFun (TyFun (TyCon "Pat") (TyCon "Pat")) (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "fillRecPatField" ((PVar "g") (PCon "RecPatField" (PVar "f") (PVar "l") (PVar "b") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "f")) (EVar "l")) (EVar "b")) (EApp (EVar "Some") (EApp (EVar "g") (EVar "p")))))
(DFunDef false "fillRecPatField" (PWild (PAs "f" (PCon "RecPatField" PWild PWild PWild (PCon "None")))) (EVar "f"))
(DTypeSig true "fillPatHeads" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "fillPatHeads" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild)))) (EVar "p"))
(DFunDef false "fillPatHeads" ((PVar "fill") (PVar "p")) (EApp (EApp (EApp (EVar "fillPatNode") (EVar "fill")) (EApp (EVar "fillPatHeads") (EVar "fill"))) (EVar "p")))
(DTypeSig true "fillRecordNode" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "TyConOrigin"))) (TyFun (TyFun (TyCon "Expr") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "fillRecordNode" ((PVar "fill") (PVar "g") (PCon "ERecordCreate" (PVar "n") (PVar "o") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EApp (EApp (EVar "fill") (EVar "n")) (EVar "o"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))))
(DFunDef false "fillRecordNode" (PWild (PVar "g") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") (PVar "r"))) (EApp (EApp (EApp (EVar "ERecordUpdate") (EApp (EVar "g") (EVar "e"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))) (EVar "r")))
(DFunDef false "fillRecordNode" ((PVar "fill") (PVar "g") (PCon "EVariantUpdate" (PVar "n") (PVar "o") (PVar "e") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "n")) (EApp (EApp (EVar "fill") (EVar "n")) (EVar "o"))) (EApp (EVar "g") (EVar "e"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldAssign") (EVar "g"))) (EVar "fs"))))
(DFunDef false "fillRecordNode" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "firstOriginBindings" (TyFun (TyFun (TyCon "String") (TyFun (TyVar "a") (TyApp (TyCon "Option") (TyCon "Ident")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "OrdMap") (TyCon "NameBinding")))))
(DFunDef false "firstOriginBindings" ((PVar "mint") (PVar "origins")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "n") (PVar "origin"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "m")) (EVar "m") (EMatch (EApp (EApp (EVar "mint") (EVar "n")) (EVar "origin")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EApp (EApp (EVar "Bound") (EVar "RungPrelude")) (EVar "i"))) (EVar "m"))) (arm (PCon "None") () (EVar "m")))))) (EVar "omEmpty")) (EVar "origins")))
