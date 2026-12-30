# META
source_lines=622
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_refs.mdk - the errors of one occurrence of a name: a
-- variable, constructor, interface or effect label that is unbound, ambiguous,
-- private or withheld by the module that declares it.

import string as S
import char as Char
import support.foreign_names.{
  foreignValueAliases, haskellValueAliases, libraryRenames
}
import frontend.ast.{
  Ident(..), Ns(..), identModule, Loc(..), qualifiedLocal, Decl(..)
}
import support.name_index.{niLookup, nsHas}
import support.ordmap.{omLookup}
import list.{findMap}
import support.util.{
  contains, listLen, lookupAssoc, filterList, anyList, dedup, dedupBy,
  splitOnChar, startsWith, sortUniqS
}
import frontend.visibility.{
  ModuleExports(..), typeCtorsOf, TypeDeclKind(..), typeDeclOf, ctorHomesOn,
  valueDeclsByName, newtypeTypeOfCtor, nsValues, nsTypes, directIn
}
import frontend.import_qualifier.{moduleQualifier}
import frontend.name_scope.{
  NameBinding(..), NameRung(..), bindingImporters, namespaceBinding, spellingNs,
  ambiguousSpaceImporters, occurrenceBinding
}
import frontend.resolve_builtins.{builtInEffects}
import frontend.resolve_env.{
  Env(..), guardedPrimitive, ownersOf, Scope(..), emptyScope, scopeMem,
  lookupValue, moduleBindsValue, hasValue, hasType, hasCtor, localBinding
}
import frontend.resolve_error.{
  AmbigDecl(..), CtorPlace(..), ResError(..), homeKey
}
import frontend.resolve_error_text.{dottedBare, foreignKeywordNotes}
import frontend.resolve_suggest.{
  suggestName, aliasAmong, nearestAmong, suggestCtor, startsUpper
}

export
checkEffect : Option Loc -> Env -> String -> List ResError
checkEffect cur env e = match ambiguousSpaceImporters env.bareScope NsEffect e
  Some mods => [AmbiguousEffect e mods cur]
  None =>
    if contains e builtInEffects || contains e env.effects then
      []
    else
      [UnknownEffect e cur]

-- The ambiguity verdict of a type occurrence (`checkType`'s `TyCon` arm).
export
ambiguousTypeErrors : Env -> String -> Option Loc -> List ResError
ambiguousTypeErrors env n loc =
  match ambiguousSpaceImporters env.bareScope NsType n
    Some mods => [AmbiguousType n mods loc]
    None => []

-- The ambiguity verdict of a constructor occurrence the scope binds, one for every
-- position a constructor is written in (an expression, `checkVar`; a pattern or a
-- record head, `ctorOccurrenceErrs`), so `MkT 1` and `MkT { fx = 1 }` cannot get
-- different verdicts.  A pattern head or a record head
-- is a position no local binder can take, so it gets no `scopeMem` guard.
ambiguousCtorErrors : Env -> String -> Option Loc -> List ResError
ambiguousCtorErrors env n loc =
  match ambiguousSpaceImporters env.bareScope NsCtor n
    Some mods => [AmbiguousConstructor n mods loc]
    None => []

-- A constructor pattern `C ps`, a record pattern or construction `C { .. }` and a
-- variant update `C { e | .. }` are constructor occurrences: bound exactly when the
-- module's scope binds a constructor spelled [n], else one error.  A type the
-- scope binds alone (a plain member, a dotted name, a hub that carries it without
-- `(..)`) binds no constructor, so it admits none of these.
export
ctorOccurrenceErrs : Env -> String -> Option Loc -> List ResError
ctorOccurrenceErrs env n cur
  | refusedCtorOccurrence env n = []
  | otherwise = match unboundCtorErrs env n cur
    [] =>
      if isSome (namespaceBinding env.bareScope NsCtor n) then
        ambiguousCtorErrors env n cur
      else
        unknownCtorErrors env n cur
    errs => errs

-- A constructor [n] that a `T(..)` import of an abstractly exported type was
-- refused, which nothing else binds.  The import already carries the error;
-- an occurrence of the name adds none (Rust reports a private item at its
-- `use` once, E0603).
refusedCtorOccurrence : Env -> String -> Bool
refusedCtorOccurrence env n =
  nsHas n env.refusedCtors
    && not (hasValue env n || hasCtor env n)
    && isNone (namespaceBinding env.bareScope NsCtor n)

-- The error for a constructor spelling [n] in a pattern, which nothing binds:
-- the import that would bind it, when a module the file imports has it.
unknownCtorErrors : Env -> String -> Option Loc -> List ResError
unknownCtorErrors env n cur = match ctorHomes env n
  [] if importsNewtypeCtor env n => [NewtypeCtorUnbound n cur]
  [] if (Some (q, member)) <- qualifiedParts n, readsTypeAsModule
    env
    emptyScope
    q
    member => [TypeAsQualifier q member True cur]
  [] => match withheldCtorOf env n
    Some (t, m) => [AbstractCtorImport n t m cur]
    None => [UnknownConstructor n cur (suggestCtor env n) AtConstructor]
  homes => [CtorTypeNotImported n homes cur]

-- The type and the module of a constructor [n] that a module the file imports
-- declares and exports abstractly.
withheldCtorOf : Env -> String -> Option (String, String)
withheldCtorOf env n =
  findMap
    (row => do
      exp <- env.exportsOf (fst row)
      t <- lookupAssoc n exp.expAbstractCtors
      pure (t, fst row))
    env.importedModuleValues

-- (declaring module, type) for each type with a constructor [n] that a module
-- the file imports exports.  The import of the module was made for another of
-- its names; the constructor comes with its type, as `T(..)`.
ctorHomes : Env -> String -> List (String, String)
ctorHomes env n =
  dedupBy
    homeKey
    (flatMap (ctorHomeIn env n) (map fst env.importedModuleValues))

ctorHomeIn : Env -> String -> String -> List (String, String)
ctorHomeIn env n mid = match env.exportsOf mid
  Some exp => ctorHomesOn env.exportsOf exp n
  None => []

-- Whether a module the file imports declares a `newtype` with constructor [n],
-- which no import form binds.
importsNewtypeCtor : Env -> String -> Bool
importsNewtypeCtor env n =
  any
    (p => match env.exportsOf (fst p)
      Some exp => isSome (newtypeTypeOfCtor n exp)
      None => False)
    env.importedModuleValues

-- The interface peer, shared by all four interface-occurrence positions.  [loc]
-- is the span of the interface name at the occurrence.
export
ambiguousIfaceErrors : Env -> String -> Option Loc -> List ResError
ambiguousIfaceErrors env n loc =
  match ambiguousSpaceImporters env.bareScope NsIface n
    Some mods => [AmbiguousInterface n mods loc]
    None => []

export
checkVar : Option Loc -> Env -> Scope -> String -> List ResError
checkVar cur env scope n
  | scopeMem n scope = []
  -- an internal-only extern, referenced from an untrusted module.
  | (Some primitive) <- guardedPrimitive env n =
    [internalAccessError env primitive cur]
  | refusedCtorOccurrence env n = []
  | errs@(_ :: _) <- unboundCtorErrs env n cur = errs
  | not (moduleBindsValue env n) = unboundVarErrors cur env scope n
  -- use-time ambiguity: resolves, not shadowed by a local, exported by ≥2
  -- non-core modules (same-module top-levels already excluded from the set).
  | (Some amb) <- ambiguousBinding env n = ambiguityErrors cur env n amb
  | otherwise = ambiguousCtorErrors env n cur

internalAccessError : Env -> String -> Option Loc -> ResError
internalAccessError env n cur = match publicTwin env.importedModuleValues n
  Some (mid, member) => InternalExternWrapped n mid member cur
  None => InternalExternAccess n env.internalClass cur

-- The module of [exports] that exports an internal primitive's operation under
-- its own name, and that name.  A primitive is spelled `<module><Member>`
-- (`u8ToInt`), and the module that wraps it exports `member` (`u8.toInt`); a
-- primitive spelled otherwise, or one no module of [exports] wraps, has none.
publicTwin : List (String, List String) -> String -> Option (String, String)
publicTwin exports n = findMap (twinIn n) exports

twinIn : String -> (String, List String) -> Option (String, String)
twinIn n (mid, vals) = match memberAfter mid n
  Some member if contains member vals => Some (mid, member)
  _ => None

-- `toInt` for the module `u8` and the primitive `u8ToInt`.
memberAfter : String -> String -> Option String
memberAfter mid n =
  let k = stringLength mid
  let rest = stringSlice k (stringLength n) n
  if startsWith mid n && startsUpper rest then Some (lowerFirst rest) else None

lowerFirst : String -> String
lowerFirst s =
  stringToLower (stringSlice 0 1 s) ++ stringSlice 1 (stringLength s) s

-- Every member name a primitive's spelling could stand for: the tail from
-- each capital on, its first letter lowered (`toInt` and `int` for `u8ToInt`).
memberGuesses : String -> List String
memberGuesses n = match S.chars n
  [] => []
  _ :: rest => tailGuesses rest

tailGuesses : List Char -> List String
tailGuesses [] = []
tailGuesses (cs@(c :: rest))
  | Char.isUpperAscii c = lowerFirst (S.fromChars cs) :: tailGuesses rest
  | otherwise = tailGuesses rest

-- The errors for a name that failed `lookupValue`: if it's exported by an
-- already-imported module (audit #5 — the user needs a selective import, not
-- a typo fix), report that specifically; otherwise fall back to the generic
-- edit-distance/Haskell-alias UnboundVariable suggestion.
-- An alias-qualified reference (`Alias.name`) has no unqualified spelling of
-- its own — it only ever reaches `checkVar` as a joined "\{alias}.\{name}"
-- string via `qualifiedLocal` (`pathBoundNames`' `UseAlias` arm) — so a SINGLE
-- dot reliably marks one.  When the bare suffix resolves via the prelude or
-- another module but the qualified form doesn't, the aliased module simply
-- doesn't define/re-export that name itself (#1287); that is a more specific
-- diagnosis than the generic UnboundVariable fallback below. But when the bare
-- suffix instead resolves to a binding of THIS file — its own top-level
-- definition, or a local scope binder of the same name — there is no
-- "elsewhere" to point at: the diagnosis and its "call it unqualified" advice
-- would both be false, so that case falls through to the generic path.
unboundVarErrors : Option Loc -> Env -> Scope -> String -> List ResError
unboundVarErrors cur env scope n = match splitOnChar '.' n
  [q, bare] if readsTypeAsModule env scope q bare =>
    [TypeAsQualifier q bare False cur]
  [alias, bare] if lookupValue env scope bare
    && not (localBinding env scope bare) =>
    [UnboundQualifiedElsewhere n alias bare cur]
  [alias, bare] =>
    match andThen (lookupAssoc alias env.aliasModules) env.exportsOf
      Some exp => [missingMember env scope exp n alias bare cur]
      None => unboundBareErrors cur env scope n
  _ => unboundBareErrors cur env scope n

-- Whether `q.member` takes the type [q] for a module that holds [member], a name
-- in scope as it is: `Result.mapErr`, `Color.Red`.
export
readsTypeAsModule : Env -> Scope -> String -> String -> Bool
readsTypeAsModule env scope q member =
  hasType env q
    && not (lookupValue env scope q)
    && isNone (lookupAssoc q env.aliasModules)
    && lookupValue env scope member

-- The error for `alias.bare`, a name the module `exp` aliased as [alias] does
-- not export: that the module declares it, when it does, and otherwise what to
-- write instead (`memberSuggestion`).
missingMember : Env ->
  Scope ->
  ModuleExports ->
  String ->
  String ->
  String ->
  Option Loc ->
  ResError
missingMember env scope exp n alias bare cur =
  if contains bare (exp.unexportedNames ()) then
    UnexportedName bare exp.modId cur
  else
    UnboundQualifiedMember
      n
      exp.modId
      bare
      cur
      (memberSuggestion env scope exp alias bare)

-- What to write for `alias.bare`, a name the module `exp` does not export.  The
-- module's own name for what another language calls [bare] comes first, under
-- the alias.  Then the prelude's name for it, with no alias: `L.len` is
-- `length`, which no module has to export.  Last the nearest value or
-- constructor the module exports; the candidates are that module's alone, as a
-- near name under another alias is another module's function.
memberSuggestion : Env ->
  Scope ->
  ModuleExports ->
  String ->
  String ->
  Option String
memberSuggestion env scope exp alias bare =
  let names = exp.expValues ++ exp.expCtors
  match aliasAmong exp.modId names bare
    Some sug => Some (qualifiedLocal alias sug)
    None => match preludeAlias env scope bare
      Some sug => Some sug
      None => map (qualifiedLocal alias) (nearestAmong names bare)

-- The prelude's name for [bare], a name another language has for one of its
-- values, when the scope still binds that name to the prelude's value.
preludeAlias : Env -> Scope -> String -> Option String
preludeAlias env scope bare =
  match lookupAssoc bare (haskellValueAliases ++ foreignValueAliases)
    Some sug if lookupValue env scope sug && not (localBinding env scope sug) =>
      Some sug
    _ => None

unboundBareErrors : Option Loc -> Env -> Scope -> String -> List ResError
unboundBareErrors cur env scope n = match dedup (modulesExportingName env n)
  mods@(_ :: _) => [UnboundVariableExported n mods cur]
  [] => match ctorHomes env n
    homes@(_ :: _) => [CtorTypeNotImported n homes cur]
    [] if importsNewtypeCtor env n => [NewtypeCtorUnbound n cur]
    [] => unexportedBareErrors cur env scope n

-- The error for [n], a name that no module the file imports exports under
-- that spelling, as a value or as a constructor.
unexportedBareErrors : Option Loc -> Env -> Scope -> String -> List ResError
unexportedBareErrors cur env scope n = match renamedIn env n
  Some (sug, mods) => [UnboundVariableRenamed n sug mods cur]
  None =>
    if isImportedModuleName env n then
      [UnboundVariableIsModule n cur]
    else if isSome (lookupAssoc n foreignKeywordNotes) then
      [UnboundVariable n cur None]
    else match (ownersOf n env.fieldOwnersIdx, withheldCtorOf env n)
      ((owner, "") :: _, _) => [UnboundVariableIsField n owner cur]
      (_, Some (t, m)) => [AbstractCtorImport n t m cur]
      _ => [UnboundVariable n cur (suggestName env scope n)]

-- The driver's post-pass over a module's resolve errors: an
-- `UnboundVariable` or an `UnknownType` whose name a module of `exports`
-- exports becomes the import hint, naming every such module, ahead of any
-- edit-distance guess.  `exports` is (module id, exported value and type
-- names) for modules this file does not import, so the import arm of
-- `unboundVarErrors` or `unknownTypeErrors` cannot have fired for them.  Where
-- it fired for a module the file does import, the others follow it: an import
-- made for another name says nothing about which module this one was meant to
-- come from.  A value is spelled lowercase and a type capitalized, so one list
-- holds both; a constructor spelling in an expression is not a type's name to
-- import, and is left as it is.
export
withStdlibExports : List (String, List String) -> List ResError -> List ResError
withStdlibExports [] errs = errs
withStdlibExports exports errs = map (hintFromExports exports) errs

hintFromExports : List (String, List String) -> ResError -> ResError
hintFromExports exports (UnboundVariable n l s)
  | spellingNs n
    == NsCtor = match filter (m => moduleQualifier m == n) (map fst exports)
    [] => UnboundVariable n l s
    mods => UnboundQualifier n (sortUniqS mods) (UnboundVariable n l None)
  | any (row => fst row == n) exports =
    UnboundVariableIsUnimportedModule
      n
      (sortUniqS (flatMap (matchesExport n) exports))
      l
  | otherwise = match sortUniqS (flatMap (matchesExport n) exports)
    [] => renamedHint exports n l s
    mods => UnboundVariableExported n mods l
hintFromExports exports (UnboundVariableExported n imported l) =
  let others = sortUniqS (flatMap (matchesExport n) exports)
  UnboundVariableExported
    n
    (imported ++ filter (m => not (contains m imported)) others)
    l
hintFromExports exports (UnknownType n l s) =
  match sortUniqS (flatMap (matchesExport n) exports)
    mods@(_ :: _) if spellingNs n == NsCtor => UnknownTypeExported n mods l
    _ => match qualifiedParts n
      Some (q, member) =>
        let homes =
          filter
            (m => moduleQualifier m == q)
            (flatMap (matchesExport member) exports)
        if isEmpty homes then
          UnknownType n l s
        else
          UnboundQualifier q (sortUniqS homes) (UnknownType n l None)
      None => UnknownType n l s
hintFromExports exports (UnknownTypeExported n imported l) =
  let others = sortUniqS (flatMap (matchesExport n) exports)
  UnknownTypeExported
    n
    (imported ++ filter (m => not (contains m imported)) others)
    l
hintFromExports exports (PrivateNameAccess n m l None) =
  match filter (/= m) (sortUniqS (flatMap (matchesExport n) exports))
    [] => PrivateNameAccess n m l None
    mods => PrivateNameElsewhere n m mods l
hintFromExports exports (InternalExternAccess n cls l) =
  match publicTwin exports n
    Some (mid, member) => InternalExternWrapped n mid member l
    None => InternalExternAccess n cls l
hintFromExports _ e = e

-- `Q.name` as its qualifier and its name.
qualifiedParts : String -> Option (String, String)
qualifiedParts n = match splitOnChar '.' n
  [q, member] => Some (q, member)
  _ => None

-- The hint for a name no module exports as written: the library's own spelling
-- of it, when a module of `exports` exports that.
renamedHint : List (String, List String) ->
  String ->
  Option Loc ->
  Option String ->
  ResError
renamedHint exports n l s = match lookupAssoc n libraryRenames
  None => UnboundVariable n l s
  Some (sug, homes) =>
    let exporters = sortUniqS (flatMap (matchesExport sug) exports)
    match filter (m => contains m homes) exporters
      [] => UnboundVariable n l s
      mods => UnboundVariableRenamed n sug mods l

-- The library's spelling of `n` and the imported modules that export it.
renamedIn : Env -> String -> Option (String, List String)
renamedIn env n = do
  (sug, homes) <- lookupAssoc n libraryRenames
  let exporters = dedup (modulesExportingName env sug)
  match filter (m => contains m homes) exporters
    [] => None
    mods => Some (sug, mods)

-- The names `withStdlibExports` could hint, deduplicated.  Empty means the
-- driver has nothing to look up and reads no module.  An alias-qualified value
-- (`A.x`) is never a module's export, so it is left out; a qualified type is
-- looked up as its two parts.
export
hintableUnboundNames : List ResError -> List String
hintableUnboundNames errs = dedup (flatMap hintableName errs)

hintableName : ResError -> List String
hintableName (UnboundVariable n _ _) = match splitOnChar '.' n
  [_] => match lookupAssoc n libraryRenames
    Some (sug, _) => [n, sug]
    None => [n]
  _ => []
hintableName (UnboundVariableExported n _ _) = [n]
hintableName (UnknownType n _ _) = match qualifiedParts n
  Some (q, member) => [q, member]
  None => [n]
hintableName (UnknownTypeExported n _ _) = [n]
hintableName (InternalExternAccess n _ _) = memberGuesses n
hintableName (PrivateNameAccess n _ _ None) = [n]
hintableName _ = []

-- The value names a module's own declarations export: the direct half of
-- `buildExports`' `expValues`, read from the parsed decls alone, with no `Env`.
export
exportedValueNames : List Decl -> List String
exportedValueNames prog = directIn nsValues prog

-- The type names a module's own declarations export, read the same way.
export
exportedTypeNames : List Decl -> List String
exportedTypeNames prog = directIn nsTypes prog

-- module ids (of modules this file already imports) that export `n` as a
-- value — deliberately NOT scope/local-shadow aware, since `unboundVarErrors`
-- only reaches this after `lookupValue` already failed (so `n` cannot be a
-- shadowed local).
modulesExportingName : Env -> String -> List String
modulesExportingName env n = flatMap (matchesExport n) env.importedModuleValues

export
matchesExport : String -> (String, List String) -> List String
matchesExport n (mid, vals) = if contains n vals then [mid] else []

-- is `n` itself the module id of something this file `import`s (#514) —
-- e.g. `import string` then a bare reference to `string`.  Checked only
-- after `modulesExportingName` already failed, so `n` is not a value any
-- imported module exports.
isImportedModuleName : Env -> String -> Bool
isImportedModuleName env n = anyList (isModId n) env.importedModuleValues

isModId : String -> (String, List String) -> Bool
isModId n (mid, _) = mid == n

-- The two or more declarations [n] is bound to by its answering import rung,
-- or, for a dotted spelling `A.n`, by the surfaces of the imports aliased `A`.
-- Two at the module's own rung are a declaration error, reported where declared.
ambiguousBinding : Env -> String -> Option (NameRung, List Ident)
ambiguousBinding env n = match occurrenceBinding env.bareScope n
  Some (Ambiguous RungExplicit ts) => Some (RungExplicit, ts)
  Some (Ambiguous RungWild ts) => Some (RungWild, ts)
  Some (Ambiguous RungQualified ts) => Some (RungQualified, ts)
  _ => None

-- The error for an occurrence `ambiguousBinding` holds.
ambiguityErrors : Option Loc ->
  Env ->
  String ->
  (NameRung, List Ident) ->
  List ResError
ambiguityErrors cur env n (rung, ts) = match rung
  RungQualified => [
    AmbiguousQualifiedOccurrence
      n
      (ambigMods env n)
      (map (ambigDecl env) ts)
      cur,
  ]
  _ => [
    AmbiguousOccurrence
      n
      (repeatShared env n (ambigMods env n))
      (map (ambigDecl env) ts)
      cur,
  ]

-- The importing modules [mods] of [n], a module whose own surface binds [n] to several
-- declarations at least twice when there are others: importing [n] from it alone is
-- ambiguous again.
repeatShared : Env -> String -> List String -> List String
repeatShared env n mods = match dedup mods
  [_] => mods
  distinct => mods ++ filterList (m => not (surfaceBindsAlone env m n)) distinct

-- Whether [m]'s export surface binds the value name [n] to one declaration at most.
surfaceBindsAlone : Env -> String -> String -> Bool
surfaceBindsAlone env m n = match env.exportsOf m
  Some exp => listLen (optionOr [] (omLookup n (valueDeclsByName exp))) <= 1
  None => True

ambigDecl : Env -> Ident -> AmbigDecl
ambigDecl env t =
  let m = identModule t
  let (Ident _ _ name) = t
  AmbigDecl {
    adModule = m,
    adName = name,
    adAlone = surfaceBindsAlone env m name,
  }

ambigMods : Env -> String -> List String
ambigMods env n = bindingImporters env.bareScope NsValue n

-- The alias-qualified spelling's ABSTRACT-EXPORT peer: the aliased module,
-- when the DOTTED spelling names a type that module exports abstractly
-- (`export data`, no `public`) — an occurrence resolve otherwise reports as a
-- bare `Unbound variable`, though the alias and the type both resolve; only
-- the constructor is hidden.  Keyed by the dotted spelling, so it can only
-- answer at an occurrence the author actually wrote.
aliasAbstractCtorMod : Env -> String -> Option String
aliasAbstractCtorMod env n = niLookup n env.aliasAbstractCtor

-- A constructor [n] nothing binds as a value or a constructor, whose type an
-- import names without `(..)`: the error naming the module that declares the
-- type, else none.  Read before `env.imported`, which holds the type's spelling.
typeOnlyCtorErrs : Env -> String -> Option Loc -> List ResError
typeOnlyCtorErrs env n cur = match niLookup n env.typeOnlyCtorTable
  Some (m, t) if not (hasValue env n || hasCtor env n) =>
    [TypeOnlyCtor n t (typeDeclarer env m t) cur]
  _ => []

-- The module that declares type [t] as the module [m] exports it; [m] when no
-- surface says.
typeDeclarer : Env -> String -> String -> String
typeDeclarer env m t = match env.exportsOf m
  Some exp => option m fst (typeDeclOf env.exportsOf exp t)
  None => m

-- `unboundCtorErrs`' answer for the peer above: the error the bare spelling
-- gets, naming the module that declares the type.
aliasAbstractCtorErrs : Env -> String -> Option Loc -> List ResError
aliasAbstractCtorErrs env n cur = match aliasAbstractCtorMod env n
  Some mid => [AbstractCtorUnbound n (typeDeclarer env mid (dottedBare n)) cur]
  None => []

-- The errors for a constructor occurrence [n] that nothing binds, when an
-- import names the spelling: the import binds the type alone (a plain member,
-- a dotted name, or a hub that carries the type without `(..)`) or, for a
-- spelling no constructor of the type has, binds nothing a constructor could
-- be.  The remedy is read from the type's declaration (`typeDeclOf`), not
-- from the surface of the module the import names: a `newtype`'s constructor
-- has no import form, an abstract type's is withheld by its declaring module,
-- a public type's is brought by `(..)` on the declaring module.  No error when
-- the spelling is not such an occurrence.
-- `Alias.Ctor` where the aliased module exports `Ctor`'s type abstractly
-- is answered first: `env.imported` binds the dotted spelling once a
-- type of that name is exported (a type and a same-named abstract constructor
-- share one string under an alias), so `lookupValue` reports it bound; the alias
-- and the type both resolve, only the constructor is hidden.
unboundCtorErrs : Env -> String -> Option Loc -> List ResError
unboundCtorErrs env n cur
  | isSome (aliasAbstractCtorMod env n) && not bound =
    aliasAbstractCtorErrs env n cur
  | otherwise = match typeOnlyCtorErrs env n cur
    [] if spellingNs n == NsCtor
      && nsHas n env.imported
      && not (hasValue env n || hasCtor env n)
      && not bound => typeSpelledCtorErrs env n cur
    errs => errs
  where
    -- An abstract type's spelling may also be another type's constructor.
    bound = isSome (namespaceBinding env.bareScope NsCtor n)

typeSpelledCtorErrs : Env -> String -> Option Loc -> List ResError
typeSpelledCtorErrs env n cur
  | anyList (d => snd d == DeclNewtype) decls = [NewtypeCtorUnbound n cur]
  | (d, DeclAbstractData) :: _ <- withCtor = [AbstractCtorUnbound n d cur]
  | (d, DeclData) :: _ <- withCtor = [TypeOnlyCtor n t d cur]
  | otherwise = [UnknownConstructor n cur (suggestCtor env n) AtConstructor]
  where
    t = dottedBare n
    decls =
      flatMap
        (m => match env.exportsOf m
          Some exp => match typeDeclOf env.exportsOf exp t
            Some d => [d]
            None => []
          None => [])
        (bindingImporters env.bareScope NsType n)
    withCtor = filterList (declaresCtor env t) decls

-- Does the module [d] that declares type [t] as a [kind] give it a constructor
-- spelled as the type?  A remedy that binds the declared constructors does not
-- help an occurrence spelled otherwise.
declaresCtor : Env -> String -> (String, TypeDeclKind) -> Bool
declaresCtor env t (d, kind) = match env.exportsOf d
  Some dexp => match kind
    DeclData => contains t (optionOr [] (typeCtorsOf t dexp))
    DeclAbstractData => lookupAssoc t dexp.expAbstractCtors == Some t
    _ => False
  None => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "foreignValueAliases" false) (mem "haskellValueAliases" false) (mem "libraryRenames" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "Loc" true) (mem "qualifiedLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("support" "name_index") ((mem "niLookup" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "typeCtorsOf" false) (mem "TypeDeclKind" true) (mem "typeDeclOf" false) (mem "ctorHomesOn" false) (mem "valueDeclsByName" false) (mem "newtypeTypeOfCtor" false) (mem "nsValues" false) (mem "nsTypes" false) (mem "directIn" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameRung" true) (mem "bindingImporters" false) (mem "namespaceBinding" false) (mem "spellingNs" false) (mem "ambiguousSpaceImporters" false) (mem "occurrenceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "guardedPrimitive" false) (mem "ownersOf" false) (mem "Scope" true) (mem "emptyScope" false) (mem "scopeMem" false) (mem "lookupValue" false) (mem "moduleBindsValue" false) (mem "hasValue" false) (mem "hasType" false) (mem "hasCtor" false) (mem "localBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "AmbigDecl" true) (mem "CtorPlace" true) (mem "ResError" true) (mem "homeKey" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "dottedBare" false) (mem "foreignKeywordNotes" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestName" false) (mem "aliasAmong" false) (mem "nearestAmong" false) (mem "suggestCtor" false) (mem "startsUpper" false))))
(DTypeSig true "checkEffect" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkEffect" ((PVar "cur") (PVar "env") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsEffect")) (EVar "e")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousEffect") (EVar "e")) (EVar "mods")) (EVar "cur")))) (arm (PCon "None") () (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "e")) (EVar "builtInEffects")) (EApp (EApp (EVar "contains") (EVar "e")) (EFieldAccess (EVar "env") "effects"))) (EListLit) (EListLit (EApp (EApp (EVar "UnknownEffect") (EVar "e")) (EVar "cur")))))))
(DTypeSig true "ambiguousTypeErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousTypeErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsType")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousType") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "ambiguousCtorErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousCtorErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousConstructor") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "ctorOccurrenceErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ctorOccurrenceErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EIf (EApp (EApp (EVar "refusedCtorOccurrence") (EVar "env")) (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "unboundCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PList) () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n"))) (EApp (EApp (EApp (EVar "ambiguousCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")) (EApp (EApp (EApp (EVar "unknownCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")))) (arm (PVar "errs") () (EVar "errs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refusedCtorOccurrence" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refusedCtorOccurrence" ((PVar "env") (PVar "n")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "refusedCtors")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")))))
(DTypeSig false "unknownCtorErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unknownCtorErrors" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "ctorHomes") (EVar "env")) (EVar "n")) (arm (PList) ((GBool (EApp (EApp (EVar "importsNewtypeCtor") (EVar "env")) (EVar "n")))) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur")))) (arm (PList) ((GBind (PCon "Some" (PTuple (PVar "q") (PVar "member"))) (EApp (EVar "qualifiedParts") (EVar "n"))) (GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "emptyScope")) (EVar "q")) (EVar "member")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "member")) (EVar "True")) (EVar "cur")))) (arm (PList) () (EMatch (EApp (EApp (EVar "withheldCtorOf") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "m"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "n")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "cur")) (EApp (EApp (EVar "suggestCtor") (EVar "env")) (EVar "n"))) (EVar "AtConstructor")))))) (arm (PVar "homes") () (EListLit (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EVar "homes")) (EVar "cur"))))))
(DTypeSig false "withheldCtorOf" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withheldCtorOf" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "row")))) (ELam ((PVar "exp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (ELam ((PVar "t")) (EApp (EVar "pure") (ETuple (EVar "t") (EApp (EVar "fst") (EVar "row")))))))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "ctorHomes" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorHomes" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "dedupBy") (EVar "homeKey")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "ctorHomeIn") (EVar "env")) (EVar "n"))) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "env") "importedModuleValues")))))
(DTypeSig false "ctorHomeIn" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorHomeIn" ((PVar "env") (PVar "n") (PVar "mid")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "mid")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "ctorHomesOn") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importsNewtypeCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "importsNewtypeCtor" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "any") (ELam ((PVar "p")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "p"))) (arm (PCon "Some" (PVar "exp")) () (EApp (EVar "isSome") (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "n")) (EVar "exp")))) (arm (PCon "None") () (EVar "False"))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig true "ambiguousIfaceErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousIfaceErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsIface")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousInterface") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "checkVar" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkVar" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EIf (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EListLit) (EMatch (EApp (EApp (EVar "guardedPrimitive") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "primitive")) () (EListLit (EApp (EApp (EApp (EVar "internalAccessError") (EVar "env")) (EVar "primitive")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EIf (EApp (EApp (EVar "refusedCtorOccurrence") (EVar "env")) (EVar "n")) (EListLit) (EMatch (EApp (EApp (EApp (EVar "unboundCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PAs "errs" (PCons PWild PWild)) () (EVar "errs")) (arm (PVar "$guard$miss") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "moduleBindsValue") (EVar "env")) (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "unboundVarErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")) (EMatch (EApp (EApp (EVar "ambiguousBinding") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "amb")) () (EApp (EApp (EApp (EApp (EVar "ambiguityErrors") (EVar "cur")) (EVar "env")) (EVar "n")) (EVar "amb"))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ambiguousCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "internalAccessError" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))
(DFunDef false "internalAccessError" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "publicTwin") (EFieldAccess (EVar "env") "importedModuleValues")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "member"))) () (EApp (EApp (EApp (EApp (EVar "InternalExternWrapped") (EVar "n")) (EVar "mid")) (EVar "member")) (EVar "cur"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "InternalExternAccess") (EVar "n")) (EFieldAccess (EVar "env") "internalClass")) (EVar "cur")))))
(DTypeSig false "publicTwin" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "publicTwin" ((PVar "exports") (PVar "n")) (EApp (EApp (EVar "findMap") (EApp (EVar "twinIn") (EVar "n"))) (EVar "exports")))
(DTypeSig false "twinIn" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "twinIn" ((PVar "n") (PTuple (PVar "mid") (PVar "vals"))) (EMatch (EApp (EApp (EVar "memberAfter") (EVar "mid")) (EVar "n")) (arm (PCon "Some" (PVar "member")) ((GBool (EApp (EApp (EVar "contains") (EVar "member")) (EVar "vals")))) (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "member")))) (arm PWild () (EVar "None"))))
(DTypeSig false "memberAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "memberAfter" ((PVar "mid") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "mid"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "n"))) (EVar "n"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "mid")) (EVar "n")) (EApp (EVar "startsUpper") (EVar "rest"))) (EApp (EVar "Some") (EApp (EVar "lowerFirst") (EVar "rest"))) (EVar "None")))))
(DTypeSig false "lowerFirst" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lowerFirst" ((PVar "s")) (EBinOp "++" (EApp (EVar "stringToLower") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))
(DTypeSig false "memberGuesses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "memberGuesses" ((PVar "n")) (EMatch (EApp (EVar "S.chars") (EVar "n")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EVar "tailGuesses") (EVar "rest")))))
(DTypeSig false "tailGuesses" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tailGuesses" ((PList)) (EListLit))
(DFunDef false "tailGuesses" ((PAs "cs" (PCons (PVar "c") (PVar "rest")))) (EIf (EApp (EVar "Char.isUpperAscii") (EVar "c")) (EBinOp "::" (EApp (EVar "lowerFirst") (EApp (EVar "S.fromChars") (EVar "cs"))) (EApp (EVar "tailGuesses") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "tailGuesses") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unboundVarErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundVarErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "q") (PVar "bare")) ((GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "bare")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "bare")) (EVar "False")) (EVar "cur")))) (arm (PList (PVar "alias") (PVar "bare")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "bare")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "localBinding") (EVar "env")) (EVar "scope")) (EVar "bare")))))) (EListLit (EApp (EApp (EApp (EApp (EVar "UnboundQualifiedElsewhere") (EVar "n")) (EVar "alias")) (EVar "bare")) (EVar "cur")))) (arm (PList (PVar "alias") (PVar "bare")) () (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "alias")) (EFieldAccess (EVar "env") "aliasModules"))) (EFieldAccess (EVar "env") "exportsOf")) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingMember") (EVar "env")) (EVar "scope")) (EVar "exp")) (EVar "n")) (EVar "alias")) (EVar "bare")) (EVar "cur")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unboundBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unboundBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))))
(DTypeSig true "readsTypeAsModule" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "readsTypeAsModule" ((PVar "env") (PVar "scope") (PVar "q") (PVar "member")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "q")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "q")))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "q")) (EFieldAccess (EVar "env") "aliasModules")))) (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "member"))))
(DTypeSig false "missingMember" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))))))
(DFunDef false "missingMember" ((PVar "env") (PVar "scope") (PVar "exp") (PVar "n") (PVar "alias") (PVar "bare") (PVar "cur")) (EIf (EApp (EApp (EVar "contains") (EVar "bare")) (EApp (EFieldAccess (EVar "exp") "unexportedNames") (ELit LUnit))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "bare")) (EFieldAccess (EVar "exp") "modId")) (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundQualifiedMember") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "bare")) (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "memberSuggestion") (EVar "env")) (EVar "scope")) (EVar "exp")) (EVar "alias")) (EVar "bare")))))
(DTypeSig false "memberSuggestion" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "memberSuggestion" ((PVar "env") (PVar "scope") (PVar "exp") (PVar "alias") (PVar "bare")) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expCtors"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "aliasAmong") (EFieldAccess (EVar "exp") "modId")) (EVar "names")) (EVar "bare")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EApp (EApp (EVar "qualifiedLocal") (EVar "alias")) (EVar "sug")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "preludeAlias") (EVar "env")) (EVar "scope")) (EVar "bare")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EApp (EVar "qualifiedLocal") (EVar "alias"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "bare"))))))))))
(DTypeSig false "preludeAlias" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeAlias" ((PVar "env") (PVar "scope") (PVar "bare")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "bare")) (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases"))) (arm (PCon "Some" (PVar "sug")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "sug")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "localBinding") (EVar "env")) (EVar "scope")) (EVar "sug")))))) (EApp (EVar "Some") (EVar "sug"))) (arm PWild () (EVar "None"))))
(DTypeSig false "unboundBareErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundBareErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingName") (EVar "env")) (EVar "n"))) (arm (PAs "mods" (PCons PWild PWild)) () (EListLit (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "cur")))) (arm (PList) () (EMatch (EApp (EApp (EVar "ctorHomes") (EVar "env")) (EVar "n")) (arm (PAs "homes" (PCons PWild PWild)) () (EListLit (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EVar "homes")) (EVar "cur")))) (arm (PList) ((GBool (EApp (EApp (EVar "importsNewtypeCtor") (EVar "env")) (EVar "n")))) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur")))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "unexportedBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))))))
(DTypeSig false "unexportedBareErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unexportedBareErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "renamedIn") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "sug") (PVar "mods"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EVar "mods")) (EVar "cur")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isImportedModuleName") (EVar "env")) (EVar "n")) (EListLit (EApp (EApp (EVar "UnboundVariableIsModule") (EVar "n")) (EVar "cur"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "foreignKeywordNotes"))) (EListLit (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "cur")) (EVar "None"))) (EMatch (ETuple (EApp (EApp (EVar "ownersOf") (EVar "n")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (EApp (EApp (EVar "withheldCtorOf") (EVar "env")) (EVar "n"))) (arm (PTuple (PCons (PTuple (PVar "owner") (PLit (LString ""))) PWild) PWild) () (EListLit (EApp (EApp (EApp (EVar "UnboundVariableIsField") (EVar "n")) (EVar "owner")) (EVar "cur")))) (arm (PTuple PWild (PCon "Some" (PTuple (PVar "t") (PVar "m")))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "n")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "cur")) (EApp (EApp (EApp (EVar "suggestName") (EVar "env")) (EVar "scope")) (EVar "n")))))))))))
(DTypeSig true "withStdlibExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "withStdlibExports" ((PList) (PVar "errs")) (EVar "errs"))
(DFunDef false "withStdlibExports" ((PVar "exports") (PVar "errs")) (EApp (EApp (EVar "map") (EApp (EVar "hintFromExports") (EVar "exports"))) (EVar "errs")))
(DTypeSig false "hintFromExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s"))) (EIf (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "n")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "exports"))) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "n")) (EApp (EVar "sortUniqS") (EVar "mods"))) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "None"))))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "n")))) (EVar "exports")) (EApp (EApp (EApp (EVar "UnboundVariableIsUnimportedModule") (EVar "n")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (EVar "l")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "renamedHint") (EVar "exports")) (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "l")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnboundVariableExported" (PVar "n") (PVar "imported") (PVar "l"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (DoExpr (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EBinOp "++" (EVar "imported") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "m")) (EVar "imported"))))) (EVar "others")))) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnknownType" (PVar "n") (PVar "l") (PVar "s"))) (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports"))) (arm (PAs "mods" (PCons PWild PWild)) ((GBool (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "l"))) (arm PWild () (EMatch (EApp (EVar "qualifiedParts") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "q") (PVar "member"))) () (EBlock (DoLet false false (PVar "homes") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "q")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "member"))) (EVar "exports")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "homes")) (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "s")) (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "q")) (EApp (EVar "sortUniqS") (EVar "homes"))) (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "None"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "s")))))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnknownTypeExported" (PVar "n") (PVar "imported") (PVar "l"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (DoExpr (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EBinOp "++" (EVar "imported") (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "m")) (EVar "imported"))))) (EVar "others")))) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PVar "l") (PCon "None"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "m")))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EVar "l")) (EVar "None"))) (arm (PVar "mods") () (EApp (EApp (EApp (EApp (EVar "PrivateNameElsewhere") (EVar "n")) (EVar "m")) (EVar "mods")) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "InternalExternAccess" (PVar "n") (PVar "cls") (PVar "l"))) (EMatch (EApp (EApp (EVar "publicTwin") (EVar "exports")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "member"))) () (EApp (EApp (EApp (EApp (EVar "InternalExternWrapped") (EVar "n")) (EVar "mid")) (EVar "member")) (EVar "l"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "InternalExternAccess") (EVar "n")) (EVar "cls")) (EVar "l")))))
(DFunDef false "hintFromExports" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "qualifiedParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "qualifiedParts" ((PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "q") (PVar "member")) () (EApp (EVar "Some") (ETuple (EVar "q") (EVar "member")))) (arm PWild () (EVar "None"))))
(DTypeSig false "renamedHint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "ResError"))))))
(DFunDef false "renamedHint" ((PVar "exports") (PVar "n") (PVar "l") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PCon "Some" (PTuple (PVar "sug") (PVar "homes"))) () (EBlock (DoLet false false (PVar "exporters") (EApp (EVar "sortUniqS") (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "sug"))) (EVar "exports")))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "homes")))) (EVar "exporters")) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EVar "mods")) (EVar "l")))))))))
(DTypeSig false "renamedIn" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renamedIn" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sug") (PVar "homes")) () (ELet false (PVar "exporters") (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingName") (EVar "env")) (EVar "sug"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "homes")))) (EVar "exporters")) (arm (PList) () (EVar "None")) (arm (PVar "mods") () (EApp (EVar "Some") (ETuple (EVar "sug") (EVar "mods")))))))))))
(DTypeSig true "hintableUnboundNames" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hintableUnboundNames" ((PVar "errs")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (EVar "hintableName")) (EVar "errs"))))
(DTypeSig false "hintableName" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hintableName" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList PWild) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames")) (arm (PCon "Some" (PTuple (PVar "sug") PWild)) () (EListLit (EVar "n") (EVar "sug"))) (arm (PCon "None") () (EListLit (EVar "n"))))) (arm PWild () (EListLit))))
(DFunDef false "hintableName" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "hintableName" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EMatch (EApp (EVar "qualifiedParts") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "q") (PVar "member"))) () (EListLit (EVar "q") (EVar "member"))) (arm (PCon "None") () (EListLit (EVar "n")))))
(DFunDef false "hintableName" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "hintableName" ((PCon "InternalExternAccess" (PVar "n") PWild PWild)) (EApp (EVar "memberGuesses") (EVar "n")))
(DFunDef false "hintableName" ((PCon "PrivateNameAccess" (PVar "n") PWild PWild (PCon "None"))) (EListLit (EVar "n")))
(DFunDef false "hintableName" (PWild) (EListLit))
(DTypeSig true "exportedValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedValueNames" ((PVar "prog")) (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "prog")))
(DTypeSig true "exportedTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedTypeNames" ((PVar "prog")) (EApp (EApp (EVar "directIn") (EVar "nsTypes")) (EVar "prog")))
(DTypeSig false "modulesExportingName" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesExportingName" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig true "matchesExport" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchesExport" ((PVar "n") (PTuple (PVar "mid") (PVar "vals"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "vals")) (EListLit (EVar "mid")) (EListLit)))
(DTypeSig false "isImportedModuleName" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isImportedModuleName" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "anyList") (EApp (EVar "isModId") (EVar "n"))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "isModId" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "isModId" ((PVar "n") (PTuple (PVar "mid") PWild)) (EBinOp "==" (EVar "mid") (EVar "n")))
(DTypeSig false "ambiguousBinding" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident")))))))
(DFunDef false "ambiguousBinding" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "occurrenceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "n")) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungExplicit") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungExplicit") (EVar "ts")))) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungWild") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungWild") (EVar "ts")))) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungQualified") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungQualified") (EVar "ts")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ambiguityErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "ambiguityErrors" ((PVar "cur") (PVar "env") (PVar "n") (PTuple (PVar "rung") (PVar "ts"))) (EMatch (EVar "rung") (arm (PCon "RungQualified") () (EListLit (EApp (EApp (EApp (EApp (EVar "AmbiguousQualifiedOccurrence") (EVar "n")) (EApp (EApp (EVar "ambigMods") (EVar "env")) (EVar "n"))) (EApp (EApp (EVar "map") (EApp (EVar "ambigDecl") (EVar "env"))) (EVar "ts"))) (EVar "cur")))) (arm PWild () (EListLit (EApp (EApp (EApp (EApp (EVar "AmbiguousOccurrence") (EVar "n")) (EApp (EApp (EApp (EVar "repeatShared") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "ambigMods") (EVar "env")) (EVar "n")))) (EApp (EApp (EVar "map") (EApp (EVar "ambigDecl") (EVar "env"))) (EVar "ts"))) (EVar "cur"))))))
(DTypeSig false "repeatShared" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "repeatShared" ((PVar "env") (PVar "n") (PVar "mods")) (EMatch (EApp (EVar "dedup") (EVar "mods")) (arm (PList PWild) () (EVar "mods")) (arm (PVar "distinct") () (EBinOp "++" (EVar "mods") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "surfaceBindsAlone") (EVar "env")) (EVar "m")) (EVar "n"))))) (EVar "distinct"))))))
(DTypeSig false "surfaceBindsAlone" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "surfaceBindsAlone" ((PVar "env") (PVar "m") (PVar "n")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EBinOp "<=" (EApp (EVar "listLen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EVar "exp"))))) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "ambigDecl" (TyFun (TyCon "Env") (TyFun (TyCon "Ident") (TyCon "AmbigDecl"))))
(DFunDef false "ambigDecl" ((PVar "env") (PVar "t")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "identModule") (EVar "t"))) (DoLet false false (PCon "Ident" PWild PWild (PVar "name")) (EVar "t")) (DoExpr (ERecordCreate "AmbigDecl" ((fa "adModule" (EVar "m")) (fa "adName" (EVar "name")) (fa "adAlone" (EApp (EApp (EApp (EVar "surfaceBindsAlone") (EVar "env")) (EVar "m")) (EVar "name"))))))))
(DTypeSig false "ambigMods" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ambigMods" ((PVar "env") (PVar "n")) (EApp (EApp (EApp (EVar "bindingImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsValue")) (EVar "n")))
(DTypeSig false "aliasAbstractCtorMod" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "aliasAbstractCtorMod" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "env") "aliasAbstractCtor")))
(DTypeSig false "typeOnlyCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "typeOnlyCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "env") "typeOnlyCtorTable")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "t"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n")))))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EApp (EApp (EApp (EVar "typeDeclarer") (EVar "env")) (EVar "m")) (EVar "t"))) (EVar "cur")))) (arm PWild () (EListLit))))
(DTypeSig false "typeDeclarer" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeDeclarer" ((PVar "env") (PVar "m") (PVar "t")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "option") (EVar "m")) (EVar "fst")) (EApp (EApp (EApp (EVar "typeDeclOf") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "t")))) (arm (PCon "None") () (EVar "m"))))
(DTypeSig false "aliasAbstractCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "aliasAbstractCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "aliasAbstractCtorMod") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EApp (EApp (EApp (EVar "AbstractCtorUnbound") (EVar "n")) (EApp (EApp (EApp (EVar "typeDeclarer") (EVar "env")) (EVar "mid")) (EApp (EVar "dottedBare") (EVar "n")))) (EVar "cur")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "unboundCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unboundCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (ELetGroup ((lgb "bound" (clause () (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")))))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "aliasAbstractCtorMod") (EVar "env")) (EVar "n"))) (EApp (EVar "not") (EVar "bound"))) (EApp (EApp (EApp (EVar "aliasAbstractCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "typeOnlyCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "imported"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))))) (EApp (EVar "not") (EVar "bound"))))) (EApp (EApp (EApp (EVar "typeSpelledCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur"))) (arm (PVar "errs") () (EVar "errs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "typeSpelledCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "typeSpelledCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (ELetGroup ((lgb "t" (clause () (EApp (EVar "dottedBare") (EVar "n")))) (lgb "decls" (clause () (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EMatch (EApp (EApp (EApp (EVar "typeDeclOf") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "t")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EVar "bindingImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsType")) (EVar "n"))))) (lgb "withCtor" (clause () (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "declaresCtor") (EVar "env")) (EVar "t"))) (EVar "decls"))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "snd") (EVar "d")) (EVar "DeclNewtype")))) (EVar "decls")) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur"))) (EMatch (EVar "withCtor") (arm (PCons (PTuple (PVar "d") (PCon "DeclAbstractData")) PWild) () (EListLit (EApp (EApp (EApp (EVar "AbstractCtorUnbound") (EVar "n")) (EVar "d")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EMatch (EVar "withCtor") (arm (PCons (PTuple (PVar "d") (PCon "DeclData")) PWild) () (EListLit (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EVar "d")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "cur")) (EApp (EApp (EVar "suggestCtor") (EVar "env")) (EVar "n"))) (EVar "AtConstructor"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "declaresCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "TypeDeclKind")) (TyCon "Bool")))))
(DFunDef false "declaresCtor" ((PVar "env") (PVar "t") (PTuple (PVar "d") (PVar "kind"))) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "d")) (arm (PCon "Some" (PVar "dexp")) () (EMatch (EVar "kind") (arm (PCon "DeclData") () (EApp (EApp (EVar "contains") (EVar "t")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "dexp"))))) (arm (PCon "DeclAbstractData") () (EBinOp "==" (EApp (EApp (EVar "lookupAssoc") (EVar "t")) (EFieldAccess (EVar "dexp") "expAbstractCtors")) (EApp (EVar "Some") (EVar "t")))) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("char") "Char"))
(DUse false (UseGroup ("support" "foreign_names") ((mem "foreignValueAliases" false) (mem "haskellValueAliases" false) (mem "libraryRenames" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "Loc" true) (mem "qualifiedLocal" false) (mem "Decl" true))))
(DUse false (UseGroup ("support" "name_index") ((mem "niLookup" false) (mem "nsHas" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "dedupBy" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "sortUniqS" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "typeCtorsOf" false) (mem "TypeDeclKind" true) (mem "typeDeclOf" false) (mem "ctorHomesOn" false) (mem "valueDeclsByName" false) (mem "newtypeTypeOfCtor" false) (mem "nsValues" false) (mem "nsTypes" false) (mem "directIn" false))))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameRung" true) (mem "bindingImporters" false) (mem "namespaceBinding" false) (mem "spellingNs" false) (mem "ambiguousSpaceImporters" false) (mem "occurrenceBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtInEffects" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "guardedPrimitive" false) (mem "ownersOf" false) (mem "Scope" true) (mem "emptyScope" false) (mem "scopeMem" false) (mem "lookupValue" false) (mem "moduleBindsValue" false) (mem "hasValue" false) (mem "hasType" false) (mem "hasCtor" false) (mem "localBinding" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "AmbigDecl" true) (mem "CtorPlace" true) (mem "ResError" true) (mem "homeKey" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "dottedBare" false) (mem "foreignKeywordNotes" false))))
(DUse false (UseGroup ("frontend" "resolve_suggest") ((mem "suggestName" false) (mem "aliasAmong" false) (mem "nearestAmong" false) (mem "suggestCtor" false) (mem "startsUpper" false))))
(DTypeSig true "checkEffect" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "checkEffect" ((PVar "cur") (PVar "env") (PVar "e")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsEffect")) (EVar "e")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousEffect") (EVar "e")) (EVar "mods")) (EVar "cur")))) (arm (PCon "None") () (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "e")) (EVar "builtInEffects")) (EApp (EApp (EVar "contains") (EVar "e")) (EFieldAccess (EVar "env") "effects"))) (EListLit) (EListLit (EApp (EApp (EVar "UnknownEffect") (EVar "e")) (EVar "cur")))))))
(DTypeSig true "ambiguousTypeErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousTypeErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsType")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousType") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "ambiguousCtorErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousCtorErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousConstructor") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "ctorOccurrenceErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ctorOccurrenceErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EIf (EApp (EApp (EVar "refusedCtorOccurrence") (EVar "env")) (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "unboundCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PList) () (EIf (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n"))) (EApp (EApp (EApp (EVar "ambiguousCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")) (EApp (EApp (EApp (EVar "unknownCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")))) (arm (PVar "errs") () (EVar "errs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refusedCtorOccurrence" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refusedCtorOccurrence" ((PVar "env") (PVar "n")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "refusedCtors")) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")))))
(DTypeSig false "unknownCtorErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unknownCtorErrors" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "ctorHomes") (EVar "env")) (EVar "n")) (arm (PList) ((GBool (EApp (EApp (EVar "importsNewtypeCtor") (EVar "env")) (EVar "n")))) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur")))) (arm (PList) ((GBind (PCon "Some" (PTuple (PVar "q") (PVar "member"))) (EApp (EVar "qualifiedParts") (EVar "n"))) (GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "emptyScope")) (EVar "q")) (EVar "member")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "member")) (EVar "True")) (EVar "cur")))) (arm (PList) () (EMatch (EApp (EApp (EVar "withheldCtorOf") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "t") (PVar "m"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "n")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "cur")) (EApp (EApp (EVar "suggestCtor") (EVar "env")) (EVar "n"))) (EVar "AtConstructor")))))) (arm (PVar "homes") () (EListLit (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EVar "homes")) (EVar "cur"))))))
(DTypeSig false "withheldCtorOf" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "withheldCtorOf" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "findMap") (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "row")))) (ELam ((PVar "exp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "exp") "expAbstractCtors"))) (ELam ((PVar "t")) (EApp (EMethodRef "pure") (ETuple (EVar "t") (EApp (EVar "fst") (EVar "row")))))))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "ctorHomes" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "ctorHomes" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "dedupBy") (EVar "homeKey")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "ctorHomeIn") (EVar "env")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "env") "importedModuleValues")))))
(DTypeSig false "ctorHomeIn" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ctorHomeIn" ((PVar "env") (PVar "n") (PVar "mid")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "mid")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "ctorHomesOn") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "n"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "importsNewtypeCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "importsNewtypeCtor" ((PVar "env") (PVar "n")) (EApp (EApp (EDictApp "any") (ELam ((PVar "p")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EApp (EVar "fst") (EVar "p"))) (arm (PCon "Some" (PVar "exp")) () (EApp (EVar "isSome") (EApp (EApp (EVar "newtypeTypeOfCtor") (EVar "n")) (EVar "exp")))) (arm (PCon "None") () (EVar "False"))))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig true "ambiguousIfaceErrors" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "ambiguousIfaceErrors" ((PVar "env") (PVar "n") (PVar "loc")) (EMatch (EApp (EApp (EApp (EVar "ambiguousSpaceImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsIface")) (EVar "n")) (arm (PCon "Some" (PVar "mods")) () (EListLit (EApp (EApp (EApp (EVar "AmbiguousInterface") (EVar "n")) (EVar "mods")) (EVar "loc")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "checkVar" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "checkVar" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EIf (EApp (EApp (EVar "scopeMem") (EVar "n")) (EVar "scope")) (EListLit) (EMatch (EApp (EApp (EVar "guardedPrimitive") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "primitive")) () (EListLit (EApp (EApp (EApp (EVar "internalAccessError") (EVar "env")) (EVar "primitive")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EIf (EApp (EApp (EVar "refusedCtorOccurrence") (EVar "env")) (EVar "n")) (EListLit) (EMatch (EApp (EApp (EApp (EVar "unboundCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PAs "errs" (PCons PWild PWild)) () (EVar "errs")) (arm (PVar "$guard$miss") () (EIf (EApp (EVar "not") (EApp (EApp (EVar "moduleBindsValue") (EVar "env")) (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "unboundVarErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")) (EMatch (EApp (EApp (EVar "ambiguousBinding") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "amb")) () (EApp (EApp (EApp (EApp (EVar "ambiguityErrors") (EVar "cur")) (EVar "env")) (EVar "n")) (EVar "amb"))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "ambiguousCtorErrors") (EVar "env")) (EVar "n")) (EVar "cur")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "internalAccessError" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))
(DFunDef false "internalAccessError" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "publicTwin") (EFieldAccess (EVar "env") "importedModuleValues")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "member"))) () (EApp (EApp (EApp (EApp (EVar "InternalExternWrapped") (EVar "n")) (EVar "mid")) (EVar "member")) (EVar "cur"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "InternalExternAccess") (EVar "n")) (EFieldAccess (EVar "env") "internalClass")) (EVar "cur")))))
(DTypeSig false "publicTwin" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "publicTwin" ((PVar "exports") (PVar "n")) (EApp (EApp (EVar "findMap") (EApp (EVar "twinIn") (EVar "n"))) (EVar "exports")))
(DTypeSig false "twinIn" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "twinIn" ((PVar "n") (PTuple (PVar "mid") (PVar "vals"))) (EMatch (EApp (EApp (EVar "memberAfter") (EVar "mid")) (EVar "n")) (arm (PCon "Some" (PVar "member")) ((GBool (EApp (EApp (EVar "contains") (EVar "member")) (EVar "vals")))) (EApp (EVar "Some") (ETuple (EVar "mid") (EVar "member")))) (arm PWild () (EVar "None"))))
(DTypeSig false "memberAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "memberAfter" ((PVar "mid") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "stringLength") (EVar "mid"))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "n"))) (EVar "n"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "mid")) (EVar "n")) (EApp (EVar "startsUpper") (EVar "rest"))) (EApp (EVar "Some") (EApp (EVar "lowerFirst") (EVar "rest"))) (EVar "None")))))
(DTypeSig false "lowerFirst" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lowerFirst" ((PVar "s")) (EBinOp "++" (EApp (EVar "stringToLower") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))))
(DTypeSig false "memberGuesses" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "memberGuesses" ((PVar "n")) (EMatch (EApp (EVar "S.chars") (EVar "n")) (arm (PList) () (EListLit)) (arm (PCons PWild (PVar "rest")) () (EApp (EVar "tailGuesses") (EVar "rest")))))
(DTypeSig false "tailGuesses" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "tailGuesses" ((PList)) (EListLit))
(DFunDef false "tailGuesses" ((PAs "cs" (PCons (PVar "c") (PVar "rest")))) (EIf (EApp (EVar "Char.isUpperAscii") (EVar "c")) (EBinOp "::" (EApp (EVar "lowerFirst") (EApp (EVar "S.fromChars") (EVar "cs"))) (EApp (EVar "tailGuesses") (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EVar "tailGuesses") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unboundVarErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundVarErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "q") (PVar "bare")) ((GBool (EApp (EApp (EApp (EApp (EVar "readsTypeAsModule") (EVar "env")) (EVar "scope")) (EVar "q")) (EVar "bare")))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeAsQualifier") (EVar "q")) (EVar "bare")) (EVar "False")) (EVar "cur")))) (arm (PList (PVar "alias") (PVar "bare")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "bare")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "localBinding") (EVar "env")) (EVar "scope")) (EVar "bare")))))) (EListLit (EApp (EApp (EApp (EApp (EVar "UnboundQualifiedElsewhere") (EVar "n")) (EVar "alias")) (EVar "bare")) (EVar "cur")))) (arm (PList (PVar "alias") (PVar "bare")) () (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "alias")) (EFieldAccess (EVar "env") "aliasModules"))) (EFieldAccess (EVar "env") "exportsOf")) (arm (PCon "Some" (PVar "exp")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "missingMember") (EVar "env")) (EVar "scope")) (EVar "exp")) (EVar "n")) (EVar "alias")) (EVar "bare")) (EVar "cur")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unboundBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "unboundBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))))
(DTypeSig true "readsTypeAsModule" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "readsTypeAsModule" ((PVar "env") (PVar "scope") (PVar "q") (PVar "member")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "hasType") (EVar "env")) (EVar "q")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "q")))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "q")) (EFieldAccess (EVar "env") "aliasModules")))) (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "member"))))
(DTypeSig false "missingMember" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "ResError")))))))))
(DFunDef false "missingMember" ((PVar "env") (PVar "scope") (PVar "exp") (PVar "n") (PVar "alias") (PVar "bare") (PVar "cur")) (EIf (EApp (EApp (EVar "contains") (EVar "bare")) (EApp (EFieldAccess (EVar "exp") "unexportedNames") (ELit LUnit))) (EApp (EApp (EApp (EVar "UnexportedName") (EVar "bare")) (EFieldAccess (EVar "exp") "modId")) (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "UnboundQualifiedMember") (EVar "n")) (EFieldAccess (EVar "exp") "modId")) (EVar "bare")) (EVar "cur")) (EApp (EApp (EApp (EApp (EApp (EVar "memberSuggestion") (EVar "env")) (EVar "scope")) (EVar "exp")) (EVar "alias")) (EVar "bare")))))
(DTypeSig false "memberSuggestion" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "ModuleExports") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "memberSuggestion" ((PVar "env") (PVar "scope") (PVar "exp") (PVar "alias") (PVar "bare")) (EBlock (DoLet false false (PVar "names") (EBinOp "++" (EFieldAccess (EVar "exp") "expValues") (EFieldAccess (EVar "exp") "expCtors"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "aliasAmong") (EFieldAccess (EVar "exp") "modId")) (EVar "names")) (EVar "bare")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EApp (EApp (EVar "qualifiedLocal") (EVar "alias")) (EVar "sug")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "preludeAlias") (EVar "env")) (EVar "scope")) (EVar "bare")) (arm (PCon "Some" (PVar "sug")) () (EApp (EVar "Some") (EVar "sug"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EApp (EVar "qualifiedLocal") (EVar "alias"))) (EApp (EApp (EVar "nearestAmong") (EVar "names")) (EVar "bare"))))))))))
(DTypeSig false "preludeAlias" (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "preludeAlias" ((PVar "env") (PVar "scope") (PVar "bare")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "bare")) (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases"))) (arm (PCon "Some" (PVar "sug")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "lookupValue") (EVar "env")) (EVar "scope")) (EVar "sug")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "localBinding") (EVar "env")) (EVar "scope")) (EVar "sug")))))) (EApp (EVar "Some") (EVar "sug"))) (arm PWild () (EVar "None"))))
(DTypeSig false "unboundBareErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unboundBareErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingName") (EVar "env")) (EVar "n"))) (arm (PAs "mods" (PCons PWild PWild)) () (EListLit (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "cur")))) (arm (PList) () (EMatch (EApp (EApp (EVar "ctorHomes") (EVar "env")) (EVar "n")) (arm (PAs "homes" (PCons PWild PWild)) () (EListLit (EApp (EApp (EApp (EVar "CtorTypeNotImported") (EVar "n")) (EVar "homes")) (EVar "cur")))) (arm (PList) ((GBool (EApp (EApp (EVar "importsNewtypeCtor") (EVar "env")) (EVar "n")))) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur")))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "unexportedBareErrors") (EVar "cur")) (EVar "env")) (EVar "scope")) (EVar "n")))))))
(DTypeSig false "unexportedBareErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "Scope") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "unexportedBareErrors" ((PVar "cur") (PVar "env") (PVar "scope") (PVar "n")) (EMatch (EApp (EApp (EVar "renamedIn") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "sug") (PVar "mods"))) () (EListLit (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EVar "mods")) (EVar "cur")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isImportedModuleName") (EVar "env")) (EVar "n")) (EListLit (EApp (EApp (EVar "UnboundVariableIsModule") (EVar "n")) (EVar "cur"))) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "foreignKeywordNotes"))) (EListLit (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "cur")) (EVar "None"))) (EMatch (ETuple (EApp (EApp (EVar "ownersOf") (EVar "n")) (EFieldAccess (EVar "env") "fieldOwnersIdx")) (EApp (EApp (EVar "withheldCtorOf") (EVar "env")) (EVar "n"))) (arm (PTuple (PCons (PTuple (PVar "owner") (PLit (LString ""))) PWild) PWild) () (EListLit (EApp (EApp (EApp (EVar "UnboundVariableIsField") (EVar "n")) (EVar "owner")) (EVar "cur")))) (arm (PTuple PWild (PCon "Some" (PTuple (PVar "t") (PVar "m")))) () (EListLit (EApp (EApp (EApp (EApp (EVar "AbstractCtorImport") (EVar "n")) (EVar "t")) (EVar "m")) (EVar "cur")))) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "cur")) (EApp (EApp (EApp (EVar "suggestName") (EVar "env")) (EVar "scope")) (EVar "n")))))))))))
(DTypeSig true "withStdlibExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "withStdlibExports" ((PList) (PVar "errs")) (EVar "errs"))
(DFunDef false "withStdlibExports" ((PVar "exports") (PVar "errs")) (EApp (EApp (EMethodRef "map") (EApp (EVar "hintFromExports") (EVar "exports"))) (EVar "errs")))
(DTypeSig false "hintFromExports" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnboundVariable" (PVar "n") (PVar "l") (PVar "s"))) (EIf (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "n")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "exports"))) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "n")) (EApp (EVar "sortUniqS") (EVar "mods"))) (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "None"))))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "n")))) (EVar "exports")) (EApp (EApp (EApp (EVar "UnboundVariableIsUnimportedModule") (EVar "n")) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (EVar "l")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "renamedHint") (EVar "exports")) (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EVar "mods")) (EVar "l")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnboundVariableExported" (PVar "n") (PVar "imported") (PVar "l"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (DoExpr (EApp (EApp (EApp (EVar "UnboundVariableExported") (EVar "n")) (EBinOp "++" (EVar "imported") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "m")) (EVar "imported"))))) (EVar "others")))) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnknownType" (PVar "n") (PVar "l") (PVar "s"))) (EMatch (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports"))) (arm (PAs "mods" (PCons PWild PWild)) ((GBool (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")))) (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EVar "mods")) (EVar "l"))) (arm PWild () (EMatch (EApp (EVar "qualifiedParts") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "q") (PVar "member"))) () (EBlock (DoLet false false (PVar "homes") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EBinOp "==" (EApp (EVar "moduleQualifier") (EVar "m")) (EVar "q")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "member"))) (EVar "exports")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "homes")) (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "s")) (EApp (EApp (EApp (EVar "UnboundQualifier") (EVar "q")) (EApp (EVar "sortUniqS") (EVar "homes"))) (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "None"))))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "UnknownType") (EVar "n")) (EVar "l")) (EVar "s")))))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "UnknownTypeExported" (PVar "n") (PVar "imported") (PVar "l"))) (EBlock (DoLet false false (PVar "others") (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (DoExpr (EApp (EApp (EApp (EVar "UnknownTypeExported") (EVar "n")) (EBinOp "++" (EVar "imported") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "m")) (EVar "imported"))))) (EVar "others")))) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PVar "l") (PCon "None"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "m")))) (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EVar "exports")))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "PrivateNameAccess") (EVar "n")) (EVar "m")) (EVar "l")) (EVar "None"))) (arm (PVar "mods") () (EApp (EApp (EApp (EApp (EVar "PrivateNameElsewhere") (EVar "n")) (EVar "m")) (EVar "mods")) (EVar "l")))))
(DFunDef false "hintFromExports" ((PVar "exports") (PCon "InternalExternAccess" (PVar "n") (PVar "cls") (PVar "l"))) (EMatch (EApp (EApp (EVar "publicTwin") (EVar "exports")) (EVar "n")) (arm (PCon "Some" (PTuple (PVar "mid") (PVar "member"))) () (EApp (EApp (EApp (EApp (EVar "InternalExternWrapped") (EVar "n")) (EVar "mid")) (EVar "member")) (EVar "l"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "InternalExternAccess") (EVar "n")) (EVar "cls")) (EVar "l")))))
(DFunDef false "hintFromExports" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "qualifiedParts" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "qualifiedParts" ((PVar "n")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList (PVar "q") (PVar "member")) () (EApp (EVar "Some") (ETuple (EVar "q") (EVar "member")))) (arm PWild () (EVar "None"))))
(DTypeSig false "renamedHint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "ResError"))))))
(DFunDef false "renamedHint" ((PVar "exports") (PVar "n") (PVar "l") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PCon "Some" (PTuple (PVar "sug") (PVar "homes"))) () (EBlock (DoLet false false (PVar "exporters") (EApp (EVar "sortUniqS") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "sug"))) (EVar "exports")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "homes")))) (EVar "exporters")) (arm (PList) () (EApp (EApp (EApp (EVar "UnboundVariable") (EVar "n")) (EVar "l")) (EVar "s"))) (arm (PVar "mods") () (EApp (EApp (EApp (EApp (EVar "UnboundVariableRenamed") (EVar "n")) (EVar "sug")) (EVar "mods")) (EVar "l")))))))))
(DTypeSig false "renamedIn" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "renamedIn" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "sug") (PVar "homes")) () (ELet false (PVar "exporters") (EApp (EVar "dedup") (EApp (EApp (EVar "modulesExportingName") (EVar "env")) (EVar "sug"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "m")) (EApp (EApp (EVar "contains") (EVar "m")) (EVar "homes")))) (EVar "exporters")) (arm (PList) () (EVar "None")) (arm (PVar "mods") () (EApp (EVar "Some") (ETuple (EVar "sug") (EVar "mods")))))))))))
(DTypeSig true "hintableUnboundNames" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hintableUnboundNames" ((PVar "errs")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (EVar "hintableName")) (EVar "errs"))))
(DTypeSig false "hintableName" (TyFun (TyCon "ResError") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "hintableName" ((PCon "UnboundVariable" (PVar "n") PWild PWild)) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "."))) (EVar "n")) (arm (PList PWild) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "libraryRenames")) (arm (PCon "Some" (PTuple (PVar "sug") PWild)) () (EListLit (EVar "n") (EVar "sug"))) (arm (PCon "None") () (EListLit (EVar "n"))))) (arm PWild () (EListLit))))
(DFunDef false "hintableName" ((PCon "UnboundVariableExported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "hintableName" ((PCon "UnknownType" (PVar "n") PWild PWild)) (EMatch (EApp (EVar "qualifiedParts") (EVar "n")) (arm (PCon "Some" (PTuple (PVar "q") (PVar "member"))) () (EListLit (EVar "q") (EVar "member"))) (arm (PCon "None") () (EListLit (EVar "n")))))
(DFunDef false "hintableName" ((PCon "UnknownTypeExported" (PVar "n") PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "hintableName" ((PCon "InternalExternAccess" (PVar "n") PWild PWild)) (EApp (EVar "memberGuesses") (EVar "n")))
(DFunDef false "hintableName" ((PCon "PrivateNameAccess" (PVar "n") PWild PWild (PCon "None"))) (EListLit (EVar "n")))
(DFunDef false "hintableName" (PWild) (EListLit))
(DTypeSig true "exportedValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedValueNames" ((PVar "prog")) (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "prog")))
(DTypeSig true "exportedTypeNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "exportedTypeNames" ((PVar "prog")) (EApp (EApp (EVar "directIn") (EVar "nsTypes")) (EVar "prog")))
(DTypeSig false "modulesExportingName" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "modulesExportingName" ((PVar "env") (PVar "n")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "matchesExport") (EVar "n"))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig true "matchesExport" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "matchesExport" ((PVar "n") (PTuple (PVar "mid") (PVar "vals"))) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "vals")) (EListLit (EVar "mid")) (EListLit)))
(DTypeSig false "isImportedModuleName" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isImportedModuleName" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "anyList") (EApp (EVar "isModId") (EVar "n"))) (EFieldAccess (EVar "env") "importedModuleValues")))
(DTypeSig false "isModId" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Bool"))))
(DFunDef false "isModId" ((PVar "n") (PTuple (PVar "mid") PWild)) (EBinOp "==" (EVar "mid") (EVar "n")))
(DTypeSig false "ambiguousBinding" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident")))))))
(DFunDef false "ambiguousBinding" ((PVar "env") (PVar "n")) (EMatch (EApp (EApp (EVar "occurrenceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "n")) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungExplicit") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungExplicit") (EVar "ts")))) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungWild") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungWild") (EVar "ts")))) (arm (PCon "Some" (PCon "Ambiguous" (PCon "RungQualified") (PVar "ts"))) () (EApp (EVar "Some") (ETuple (EVar "RungQualified") (EVar "ts")))) (arm PWild () (EVar "None"))))
(DTypeSig false "ambiguityErrors" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "NameRung") (TyApp (TyCon "List") (TyCon "Ident"))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "ambiguityErrors" ((PVar "cur") (PVar "env") (PVar "n") (PTuple (PVar "rung") (PVar "ts"))) (EMatch (EVar "rung") (arm (PCon "RungQualified") () (EListLit (EApp (EApp (EApp (EApp (EVar "AmbiguousQualifiedOccurrence") (EVar "n")) (EApp (EApp (EVar "ambigMods") (EVar "env")) (EVar "n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ambigDecl") (EVar "env"))) (EVar "ts"))) (EVar "cur")))) (arm PWild () (EListLit (EApp (EApp (EApp (EApp (EVar "AmbiguousOccurrence") (EVar "n")) (EApp (EApp (EApp (EVar "repeatShared") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "ambigMods") (EVar "env")) (EVar "n")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ambigDecl") (EVar "env"))) (EVar "ts"))) (EVar "cur"))))))
(DTypeSig false "repeatShared" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "repeatShared" ((PVar "env") (PVar "n") (PVar "mods")) (EMatch (EApp (EVar "dedup") (EVar "mods")) (arm (PList PWild) () (EVar "mods")) (arm (PVar "distinct") () (EBinOp "++" (EVar "mods") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "surfaceBindsAlone") (EVar "env")) (EVar "m")) (EVar "n"))))) (EVar "distinct"))))))
(DTypeSig false "surfaceBindsAlone" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "surfaceBindsAlone" ((PVar "env") (PVar "m") (PVar "n")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EBinOp "<=" (EApp (EVar "listLen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EApp (EVar "valueDeclsByName") (EVar "exp"))))) (ELit (LInt 1)))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "ambigDecl" (TyFun (TyCon "Env") (TyFun (TyCon "Ident") (TyCon "AmbigDecl"))))
(DFunDef false "ambigDecl" ((PVar "env") (PVar "t")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "identModule") (EVar "t"))) (DoLet false false (PCon "Ident" PWild PWild (PVar "name")) (EVar "t")) (DoExpr (ERecordCreate "AmbigDecl" ((fa "adModule" (EVar "m")) (fa "adName" (EVar "name")) (fa "adAlone" (EApp (EApp (EApp (EVar "surfaceBindsAlone") (EVar "env")) (EVar "m")) (EVar "name"))))))))
(DTypeSig false "ambigMods" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ambigMods" ((PVar "env") (PVar "n")) (EApp (EApp (EApp (EVar "bindingImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsValue")) (EVar "n")))
(DTypeSig false "aliasAbstractCtorMod" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "aliasAbstractCtorMod" ((PVar "env") (PVar "n")) (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "env") "aliasAbstractCtor")))
(DTypeSig false "typeOnlyCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "typeOnlyCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "niLookup") (EVar "n")) (EFieldAccess (EVar "env") "typeOnlyCtorTable")) (arm (PCon "Some" (PTuple (PVar "m") (PVar "t"))) ((GBool (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n")))))) (EListLit (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EApp (EApp (EApp (EVar "typeDeclarer") (EVar "env")) (EVar "m")) (EVar "t"))) (EVar "cur")))) (arm PWild () (EListLit))))
(DTypeSig false "typeDeclarer" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "typeDeclarer" ((PVar "env") (PVar "m") (PVar "t")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "option") (EVar "m")) (EVar "fst")) (EApp (EApp (EApp (EVar "typeDeclOf") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "t")))) (arm (PCon "None") () (EVar "m"))))
(DTypeSig false "aliasAbstractCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "aliasAbstractCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (EMatch (EApp (EApp (EVar "aliasAbstractCtorMod") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "mid")) () (EListLit (EApp (EApp (EApp (EVar "AbstractCtorUnbound") (EVar "n")) (EApp (EApp (EApp (EVar "typeDeclarer") (EVar "env")) (EVar "mid")) (EApp (EVar "dottedBare") (EVar "n")))) (EVar "cur")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "unboundCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "unboundCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (ELetGroup ((lgb "bound" (clause () (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "namespaceBinding") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsCtor")) (EVar "n")))))) (EIf (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "aliasAbstractCtorMod") (EVar "env")) (EVar "n"))) (EApp (EVar "not") (EVar "bound"))) (EApp (EApp (EApp (EVar "aliasAbstractCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "typeOnlyCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur")) (arm (PList) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "spellingNs") (EVar "n")) (EVar "NsCtor")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EFieldAccess (EVar "env") "imported"))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "hasValue") (EVar "env")) (EVar "n")) (EApp (EApp (EVar "hasCtor") (EVar "env")) (EVar "n"))))) (EApp (EVar "not") (EVar "bound"))))) (EApp (EApp (EApp (EVar "typeSpelledCtorErrs") (EVar "env")) (EVar "n")) (EVar "cur"))) (arm (PVar "errs") () (EVar "errs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "typeSpelledCtorErrs" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "typeSpelledCtorErrs" ((PVar "env") (PVar "n") (PVar "cur")) (ELetGroup ((lgb "t" (clause () (EApp (EVar "dottedBare") (EVar "n")))) (lgb "decls" (clause () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EMatch (EApp (EApp (EApp (EVar "typeDeclOf") (EFieldAccess (EVar "env") "exportsOf")) (EVar "exp")) (EVar "t")) (arm (PCon "Some" (PVar "d")) () (EListLit (EVar "d"))) (arm (PCon "None") () (EListLit)))) (arm (PCon "None") () (EListLit))))) (EApp (EApp (EApp (EVar "bindingImporters") (EFieldAccess (EVar "env") "bareScope")) (EVar "NsType")) (EVar "n"))))) (lgb "withCtor" (clause () (EApp (EApp (EVar "filterList") (EApp (EApp (EVar "declaresCtor") (EVar "env")) (EVar "t"))) (EVar "decls"))))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "d")) (EBinOp "==" (EApp (EVar "snd") (EVar "d")) (EVar "DeclNewtype")))) (EVar "decls")) (EListLit (EApp (EApp (EVar "NewtypeCtorUnbound") (EVar "n")) (EVar "cur"))) (EMatch (EVar "withCtor") (arm (PCons (PTuple (PVar "d") (PCon "DeclAbstractData")) PWild) () (EListLit (EApp (EApp (EApp (EVar "AbstractCtorUnbound") (EVar "n")) (EVar "d")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EMatch (EVar "withCtor") (arm (PCons (PTuple (PVar "d") (PCon "DeclData")) PWild) () (EListLit (EApp (EApp (EApp (EApp (EVar "TypeOnlyCtor") (EVar "n")) (EVar "t")) (EVar "d")) (EVar "cur")))) (arm (PVar "$guard$miss") () (EIf (EVar "otherwise") (EListLit (EApp (EApp (EApp (EApp (EVar "UnknownConstructor") (EVar "n")) (EVar "cur")) (EApp (EApp (EVar "suggestCtor") (EVar "env")) (EVar "n"))) (EVar "AtConstructor"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "declaresCtor" (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "TypeDeclKind")) (TyCon "Bool")))))
(DFunDef false "declaresCtor" ((PVar "env") (PVar "t") (PTuple (PVar "d") (PVar "kind"))) (EMatch (EApp (EFieldAccess (EVar "env") "exportsOf") (EVar "d")) (arm (PCon "Some" (PVar "dexp")) () (EMatch (EVar "kind") (arm (PCon "DeclData") () (EApp (EApp (EVar "contains") (EVar "t")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "typeCtorsOf") (EVar "t")) (EVar "dexp"))))) (arm (PCon "DeclAbstractData") () (EBinOp "==" (EApp (EApp (EVar "lookupAssoc") (EVar "t")) (EFieldAccess (EVar "dexp") "expAbstractCtors")) (EApp (EVar "Some") (EVar "t")))) (arm PWild () (EVar "False")))) (arm (PCon "None") () (EVar "False"))))
