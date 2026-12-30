# META
source_lines=1151
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve.mdk - the resolve stage: builds each module's `Env`,
-- runs the checks over its declarations, and answers a `ResolvedProgram`.  It runs
-- after desugar.
--
-- The checks are the `resolve_*` siblings: `resolve_decls` walks a declaration with
-- `resolve_exprs`, `resolve_types` and `resolve_refs`; `resolve_definitions` finds
-- names defined twice or in part; `resolve_imports` judges the import lines.  Each
-- returns a `List ResError` (`resolve_error`) and mutates nothing.  A module's
-- export surface (`ModuleExports`) is `frontend/visibility.mdk`.

import support.foreign_names.{exportAliases, preludeAliases}
import support.stage_count.{stageBump}
import support.region.{RegionSite(..), withRegion}
import frontend.ast.{
  letBindName, Loc(..), noDeclLoc, UseMember(..), UsePath(..), useMemberLocal,
  useMemberOrigin, useMemberAlias, qualifiedLocal, variantName, Decl(..),
  ExternDecl(..), SiblingPair
}
import support.name_index.{NameSet, niEmpty, niFromPairs, nsEmpty, nsFromNames}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromNames, omFromPairs,
  omMapValues
}
import support.util.{
  contains, joinNl, lookupAssoc, reverseL, filterList, anyList, dedup, isEmptyL,
  isNonEmptyL, preludeModuleId
}
import frontend.visibility.{
  ModuleExports(..), dataRecordNames, effectNames, ctorNames, ifaceMethodNm,
  interfaceList, fieldOwnersOf, useModId, useModuleIds, findExports, isPubExp,
  pubUsesLocated, coreExports, nsFieldOwners, exportsIn, buildExports,
  withSubjectView, privilegedCarry, singleImportName, typeOnlyCtorRows,
  refusedAbstractCtors
}
import frontend.desugar.{collectRecordNames, punImportedRecords}
import frontend.name_scope.{
  ReexportClash(..), reexportClashes, NameRung(..), NameScope, importedSurfaces,
  PreludeNames, preludeBinds, nameScopeWith, preludeNamesOf, scopeCollisions,
  scopePreludeNames
}
import frontend.resolve_builtins.{
  builtinNames, primitiveTypes, primitiveConstructors
}
import frontend.resolve_decls.{checkDecl}
import frontend.resolve_definitions.{
  splitMemberErrors, whenL, dvbName, dupSigName, dbName, filterOutNamesIn,
  dupSignatureErrors, orphanSignatureErrors, dupValueBindingErrors,
  topClauseArityErrors, declClauseArityErrors, contiguityErrors,
  externWithBodyErrors, duplicateErrors, methodValueCollisions
}
import frontend.resolve_env.{Env(..), buildFieldOwnerIndex}
import frontend.resolve_error.{
  ResError(..), OwnDecl(..), resErrorSexp, withResErrorLoc
}
import frontend.resolve_error_text.{resErrorText, dedupResErrors, ppResError}
import frontend.resolve_imports.{
  useStubNames, usePathsOf, importedNamesMM, ImportAdds(..), collectImports,
  aliasAbstractCtors, importedIfaceMethods, importedEffects,
  importedModuleValueSets, importerSubject, hintPastSubject
}
import frontend.resolve_origins.{aliasModuleOf}
import frontend.resolve_trust.{
  moduleTrusted, TrustClasses(..), noClasses, moduleClass, InternalGuard(..),
  internalGuardFor, openGuard
}

-- One module's interfaces with their methods, each name's being those of every
-- declaration of it, so that an impl of a name declared twice, which
-- `DuplicateDefinition` reports, is held to neither declaration's place.
unionSameName : List (String, List String) -> List (String, List String)
unionSameName ifaces =
  let addTo acc (n, ms) = omInsert n (ms :: optionOr [] (omLookup n acc)) acc
  let union =
    omMapValues (flatMap identity << reverseL) (fold addTo omEmpty ifaces)
  map ((n, ms) => (n, optionOr ms (omLookup n union))) ifaces

-- ── Name extractors (over runtime / prelude / user decls) ─────────────────
-- The top-level extern names of [decls], a desugared program.
externNames : List Decl -> List String
externNames [] = []
externNames ((DExtern (ExternDecl { edName = n, ... })) :: rest) =
  n :: externNames rest
externNames (_ :: rest) = externNames rest

-- user value names (DFunDef/DTypeSig/DExtern + DInterface methods; NOT DImpl)
userValueNames : List Decl -> List String
userValueNames [] = []
userValueNames ((DFunDef _ n _ _ _ _) :: rest) = n :: userValueNames rest
userValueNames ((DTypeSig _ n _ _) :: rest) = n :: userValueNames rest
userValueNames ((DExtern (ExternDecl { edName = n, ... })) :: rest) =
  n :: userValueNames rest
userValueNames ((DLetGroup _ bs) :: rest) =
  map letBindName bs ++ userValueNames rest
userValueNames ((DInterface { methods, ... }) :: rest) =
  map ifaceMethodNm methods ++ userValueNames rest
userValueNames ((DAttrib _ d) :: rest) = userValueNames (d :: rest)
userValueNames (_ :: rest) = userValueNames rest

-- single-file import stub: names brought into scope (core import = no-op)
importedNames : List Decl -> List String
importedNames [] = []
importedNames ((DUse _ path _) :: rest) =
  useImportNames path ++ importedNames rest
importedNames (_ :: rest) = importedNames rest

useImportNames : UsePath -> List String
useImportNames path = if useModId path == "core" then [] else useStubNames path

-- ── the prelude's alias / member-rename bindings ───────────────────────────
-- A `core` use-path binds nothing for scope (`useImportNames`, `oneImport`): the
-- prelude is prepended to every module, so every core name is already in scope under
-- its OWN spelling and re-binding it would be a no-op.  An alias is the exception,
-- because it introduces a spelling the prelude did NOT supply — `import core as C`
-- asks for `C.isEven`, `import core.{isEven as even2}` asks for even2, and neither
-- name is anywhere in scope.  These two functions are the whole of what a core
-- use-path contributes; the unaliased forms still contribute nothing.
--
-- The name set is core's exported values, as an alias of any module binds the
-- module's exports, so `C.indexGo` reaches no private helper.  Pinned by
-- `test/shadow_fixtures/x21_prelude_alias_private_helper_reject.mdk`.
--
-- A name core does not export is bound where it is written, as an import of any
-- module binds one: `coreUseErrors` refuses it at the import, and a use of it is
-- not a second error.
coreAliasNames : ModuleExports -> UsePath -> List String
coreAliasNames exp (UseAlias _ a) = map (qualifiedLocal a) exp.expValues
coreAliasNames exp (UseGroup _ ms) = flatMap (coreMemberName exp) ms
coreAliasNames exp (UseName ns) = match singleImportName ns
  Some n if not (isPubExp exp n) => [n]
  _ => []
coreAliasNames _ (UseWild _) = []

coreMemberName : ModuleExports -> UseMember -> List String
coreMemberName exp m
  | not (isPubExp exp (useMemberOrigin m)) = [useMemberLocal m]
  | contains (useMemberOrigin m) exp.expValues =
    option [] (local => [local]) (useMemberAlias m)
  | otherwise = []

-- The names the program's `core` use-paths contribute.
coreAliasImports : ModuleExports -> List Decl -> List String
coreAliasImports exp prog = flatMap (coreAliasNames exp) (coreUsePaths prog)

coreUsePaths : List Decl -> List UsePath
coreUsePaths prog = filterList (p => useModId p == "core") (usePathsOf prog)

-- ── build_env ─────────────────────────────────────────────────────────────
export
buildEnv : String ->
  NameScope ->
  List Decl ->
  ModuleExports ->
  List Decl ->
  InternalGuard ->
  Env
buildEnv modId scope runtimeDecls coreExp prog (InternalGuard cls guardedNames) =
  let seed = modId /= preludeModuleId
  let pTypes = whenL seed coreExp.expTypes
  let pCtors = whenL seed coreExp.expCtors
  let pIfaces = whenL seed coreExp.expIfaceMethods
  let pValues = whenL seed coreExp.expValues
  let pFieldOwners = whenL seed (exportsIn nsFieldOwners coreExp)
  let owners = ownedBy "core" pFieldOwners ++ ownedBy "" (fieldOwnersOf prog)
  let ownValues = userValueNames prog
  let uIfaces = interfaceList prog
  let imported =
    importedNames prog ++ whenL seed (coreAliasImports coreExp prog)
  let valuesM =
    nsFromNames (externNames runtimeDecls ++ pValues ++ ownValues ++ imported)
  let typesM =
    nsFromNames (primitiveTypes ++ pTypes ++ dataRecordNames prog ++ imported)
  let ctorsM = nsFromNames (primitiveConstructors ++ pCtors ++ ctorNames prog)
  let importedM = nsFromNames imported
  let ownM = nsFromNames ownValues
  Env {
    values = valuesM,
    types = typesM,
    ctors = ctorsM,
    preludeValues = nsEmpty,
    preludeTypes = nsEmpty,
    preludeCtors = nsEmpty,
    fieldOwnersIdx = buildFieldOwnerIndex owners,
    interfaces = omFromNames (map fst pIfaces ++ map fst uIfaces) omEmpty,
    ifaceMethods = pIfaces ++ unionSameName uIfaces,
    effects = effectNames prog,
    imported = importedM,
    importedModuleValues = [],
    aliasModules = flatMap aliasModuleOf (usePathsOf prog),
    bareScope = scope,
    exportsOf = mid => if mid == "core" then Some coreExp else None,
    aliasAbstractCtor = niEmpty,
    typeOnlyCtorTable = niEmpty,
    refusedCtors = nsEmpty,
    internalGuard = nsFromNames guardedNames,
    internalClass = cls,
    sugValuesMemo = Ref None,
    sugTypesMemo = Ref None,
    sugCtorsMemo = Ref None,
    localValues = ownM,
  }

-- (field, constructor) pairs as field owners whose constructors module [m] declares.
ownedBy : String -> List (String, String) -> List (String, (String, String))
ownedBy m pairs = map (p => (fst p, (snd p, m))) pairs

-- ── build-time errors: ExternWithBody + DuplicateDefinition ──────────────
-- S-2: dupSignatureErrors is the unambiguous "two signatures ⇒ two
-- definitions" check (see DuplicateSignature's doc comment).  Its findings
-- take priority over the two older, position-based checks, which can
-- otherwise ALSO fire on the very same name and produce a misleading second
-- message (contiguityErrors' "must be contiguous, merge them" advice is wrong
-- when the two same-named runs are genuinely unrelated definitions):
--   - a name flagged by dupValueBindingErrors (nullary duplicate, case (c))
--     is excluded from dupSignatureErrors' own findings — that check already
--     fires correctly and unconditionally (no signature needed), so it is
--     left untouched rather than doubled up.
--   - a name flagged by dupSignatureErrors is excluded from contiguityErrors'
--     findings — the accurate "already defined at line NNN" message replaces
--     the "must be contiguous" one for that name.
buildErrors : String ->
  NameScope ->
  List Decl ->
  ModuleExports ->
  List Decl ->
  List ResError
buildErrors modId scope preludeDecls coreExp prog =
  let dupValErrs = dupValueBindingErrors prog
  let nullaryDupNames = map dvbName dupValErrs
  let sigDups =
    filterOutNamesIn nullaryDupNames dupSigName (dupSignatureErrors prog)
  let sigDupNames = map dupSigName sigDups
  let contigErrs = filterOutNamesIn sigDupNames dbName (contiguityErrors prog)
  externWithBodyErrors (externNames prog) prog
    ++ duplicateErrors modId preludeDecls prog
    ++ methodValueCollisions scope prog
    ++ coreUseErrors coreExp prog
    ++ sigDups
    ++ orphanSignatureErrors prog
    ++ contigErrs
    ++ flatMap splitMemberErrors prog
    ++ dupValErrs
    ++ filterOutNamesIn nullaryDupNames dvbName (topClauseArityErrors prog)
    ++ flatMap declClauseArityErrors prog

-- Validate every `core` use-path's members against the prelude's real surface.
--
-- Lives in buildErrors because buildErrors is the ONE import-independent error pass
-- both resolve paths run — `resolveProgram` (single-file: `medaka check one.mdk`, which
-- the CLI routes to whenever the graph is ONE module) and `resolveModuleG` (multi-module).
-- The multi-module path's `oneImport` cannot host this: the single-file path never
-- consults an import table at all, and a module whose only imports are `core` IS a
-- one-module graph — precisely the shape of `stdlib/list.mdk`.  Validating in the import
-- table alone would leave the EXPORT SITE, checked on its own, silent: the exact hole that
-- let `export import core.{filter}` re-export nothing while `medaka check stdlib/list.mdk`
-- reported no problem at all.
--
-- Non-core paths are NOT validated here — they need the loader's `known` exports, which
-- buildErrors does not have; the multi-module path validates them in `oneImport`.
-- `coreExp` is the caller's `coreExports` (the memoised `psCoreExports` on
-- the module path), so the surface is built once, not per module.
coreUseErrors : ModuleExports -> List Decl -> List ResError
coreUseErrors coreExp prog = flatMap (coreUseErrorsOf coreExp) prog

coreUseErrorsOf : ModuleExports -> Decl -> List ResError
coreUseErrorsOf coreExp (DAttrib _ d) = coreUseErrorsOf coreExp d
coreUseErrorsOf coreExp (DUse _ path loc)
  | useModId path == "core" =
    let (_, errs) = importedNamesMM (_ => None) path coreExp
    map (withResErrorLoc loc) errs
  | otherwise = []
coreUseErrorsOf _ _ = []

-- ── resolve_program ───────────────────────────────────────────────────────
-- runtimeDecls = runtime.mdk externs; preludeDecls = core.mdk; prog = target.
export
resolveProgram : List Decl -> List Decl -> List Decl -> List ResError
resolveProgram runtimeDecls preludeDecls prog =
  resolveProgramG2 openGuard runtimeDecls preludeDecls prog

-- Like resolveProgram but flags references to internal-only externs listed in
-- `internalGuard` (empty ⇒ unrestricted).  The single-file `medaka check` error
-- path passes `internalGuardFor allowInternal cls`.
export
resolveProgramG2 : InternalGuard ->
  List Decl ->
  List Decl ->
  List Decl ->
  List ResError
resolveProgramG2 internalGuard runtimeDecls preludeDecls prog =
  resolvedModuleErrors
    (fileModule internalGuard runtimeDecls preludeDecls userModuleId prog)

-- The single-file resolve of [prog] as the module [name], which is not `""`: the
-- module's scope is keyed by it.  A single file builds no exports (nothing after it
-- reads them), and the only surface its imports bring is core's.
fileModule : InternalGuard ->
  List Decl ->
  List Decl ->
  String ->
  List Decl ->
  ResolvedModule
fileModule internalGuard runtimeDecls preludeDecls name prog =
  stageBump "resolve"
  let coreExp = coreExports preludeDecls
  let externs = omFromNames (externNames runtimeDecls) omEmpty
  let surfaces =
    flatMap
      (importedSurfaces (mid => if mid == "core" then Some coreExp else None))
      prog
  -- The names of `psNames` (`preludeScopeOf`), without the rest of its record,
  -- which a single file never reads and the record would build eagerly; a change
  -- to how the prelude rung's names are built goes to both.
  let prelude = preludeNamesOf externs builtinNames coreExp
  let scope = nameScopeWith name prelude prog surfaces
  let env = buildEnv name scope runtimeDecls coreExp prog internalGuard
  let errs =
    dedupResErrors
      (buildErrors name scope preludeDecls coreExp prog
        ++ importOwnNameErrors prog scope
        ++ flatMap (checkDecl env) prog)
  ResolvedModule name prog errs None scope

-- one human-readable error message per line (the harness sorts)
export
resolveToLines : List Decl -> List Decl -> List Decl -> String
resolveToLines runtimeDecls preludeDecls prog =
  joinNl (map ppResError (resolveProgram runtimeDecls preludeDecls prog))

-- ── Single-file import validation ─────────────────────────────────────────
-- In single-file mode the loader is absent, so resolve_program stubs unknown
-- imports into scope.
-- This function catches DUse declarations that reference a non-core module and
-- emits UnknownModule — used by check.mdk BEFORE running resolveToLines so the
-- pipeline halts with the correct error category rather than falling through to
-- a spurious typecheck "Unbound variable".
export
singleFileImportErrors : List Decl -> List ResError
singleFileImportErrors [] = []
singleFileImportErrors ((DUse _ path _) :: rest) =
  let mid = useModId path
  if mid == "core" || mid == "" then
    singleFileImportErrors rest
  else
    UnknownModule mid None :: singleFileImportErrors rest
singleFileImportErrors (_ :: rest) = singleFileImportErrors rest

-- ── the prelude's half of a module's scope ─────────────────────────────────
-- What an `Env` needs of the prelude alone, derived once per prelude and shared by
-- every module: a module's own names are a layer over these sets (`hasValue`,
-- `hasType`, `hasCtor`), so no module copies the prelude's.
--
-- The record is kept for the life of the process, so each field is a pure function of
-- `runtimeDecls` and `preludeDecls`: a field read from mutable state would pin the
-- value it had at the first use.
--
-- Testing two layers in turn answers what one merged set would only because the sets
-- hold membership; a map with values could disagree on a name both layers hold.  The
-- did-you-mean pools read the merged names, so they are fields of `Env`.
data PreludeScope = PreludeScope {
  psValuesM : NameSet,
  psTypesM : NameSet,
  psCtorsM : NameSet,
  psExternsM : NameSet,
  -- core's field owner rows, which every module's index starts with.
  psFieldOwners : List (String, (String, String)),
  psCoreExports : ModuleExports,
  psNames : PreludeNames,
}

preludeScopeMemoRef : Ref (Option ((Int, Int), PreludeScope))
preludeScopeMemoRef = Ref None

preludeScopeOf : List Decl -> List Decl -> PreludeScope
preludeScopeOf runtimeDecls preludeDecls =
  let coreExp = coreExports preludeDecls
  let externsM = omFromNames (externNames runtimeDecls) omEmpty
  PreludeScope {
    psValuesM = nsFromNames (externNames runtimeDecls ++ coreExp.expValues),
    psTypesM = nsFromNames (primitiveTypes ++ coreExp.expTypes),
    psCtorsM = nsFromNames (primitiveConstructors ++ coreExp.expCtors),
    psExternsM = nsFromNames (externNames runtimeDecls),
    psFieldOwners = ownedBy "core" (exportsIn nsFieldOwners coreExp),
    psCoreExports = coreExp,
    psNames = preludeNamesOf externsM builtinNames coreExp,
  }

-- The key is the `desugaredPreludeKey` generation pair the typechecker's own
-- prelude memos use: the decls carry mutable route Refs and no equality, so their
-- identity cannot be recovered from the trees, and a caller handing in a MODIFIED
-- prelude passes `None`.  An unkeyed call neither hits nor stores, so a caller
-- without a key pays exactly what it paid before.  One entry: the prelude does not
-- change under a process, and a different one simply misses and replaces it.
preludeScopeFor : Option (Int, Int) -> List Decl -> List Decl -> PreludeScope
preludeScopeFor None runtimeDecls preludeDecls =
  preludeScopeOf runtimeDecls preludeDecls
preludeScopeFor (Some k) runtimeDecls preludeDecls = match !preludeScopeMemoRef
  Some entry =>
    if fst entry == k then
      snd entry
    else
      preludeScopeStore k runtimeDecls preludeDecls
  None => preludeScopeStore k runtimeDecls preludeDecls

preludeScopeStore : (Int, Int) -> List Decl -> List Decl -> PreludeScope
preludeScopeStore k runtimeDecls preludeDecls =
  let ps = preludeScopeOf runtimeDecls preludeDecls
  preludeScopeMemoRef := Some (k, ps)
  ps

buildEnvMM : String ->
  NameScope ->
  PreludeScope ->
  OrdMap ModuleExports ->
  List Decl ->
  ImportAdds ->
  InternalGuard ->
  Env
buildEnvMM modId scope ps known prog adds (InternalGuard cls guardedNames) =
  -- `ps` is the caller's (`resolveModuleG` derives or looks it up once per
  -- module), so an unkeyed caller pays one derivation per module, as it did
  -- before the scope was hoisted.
  -- `seed` is False for exactly one program — the prelude resolved AS a module —
  -- which gets no prelude names seeded into its own scope and so cannot resume
  -- from the shared maps.  It builds its three from `omEmpty` as before.
  let seed = modId /= preludeModuleId
  let pIfaces = whenL seed ps.psCoreExports.expIfaceMethods
  let uIfaces = interfaceList prog
  let owners = ownedBy "" (fieldOwnersOf prog) ++ adds.iaFieldOwners
  let ownValues = userValueNames prog
  let baseIfaces = map fst pIfaces ++ map fst uIfaces ++ adds.iaIfaces
  let impIfaceMethods = importedIfaceMethods known prog
  let impEffects = importedEffects known prog
  let impModValues = importedModuleValueSets known prog
  let valuesM = nsFromNames (ownValues ++ adds.iaValues)
  let ctorsM = nsFromNames (ctorNames prog ++ adds.iaCtors)
  -- `oneImport` gives `core` no adds at all; its alias/rename bindings come from the
  -- prelude scope instead, which is the only place this path holds core's surface.
  let coreAliased = whenL seed (coreAliasImports ps.psCoreExports prog)
  let importedM = nsFromNames (adds.iaImported ++ coreAliased)
  let typesM = nsFromNames (dataRecordNames prog ++ adds.iaTypes ++ coreAliased)
  let ownM = nsFromNames ownValues
  Env {
    values = valuesM,
    types = typesM,
    ctors = ctorsM,
    preludeValues = if seed then ps.psValuesM else ps.psExternsM,
    preludeTypes = if seed then ps.psTypesM else nsFromNames primitiveTypes,
    preludeCtors =
      if seed then ps.psCtorsM else nsFromNames primitiveConstructors,
    fieldOwnersIdx =
      buildFieldOwnerIndex ((if seed then ps.psFieldOwners else []) ++ owners),
    interfaces = omFromNames baseIfaces omEmpty,
    ifaceMethods = pIfaces ++ unionSameName uIfaces ++ impIfaceMethods,
    effects = effectNames prog ++ impEffects,
    imported = importedM,
    importedModuleValues = impModValues,
    aliasModules = flatMap aliasModuleOf (usePathsOf prog),
    bareScope = scope,
    exportsOf = surfaceOfModule ps known,
    -- The first import that supplies a spelling answers for it.
    aliasAbstractCtor = niFromPairs (reverseL (aliasAbstractCtors known prog)),
    typeOnlyCtorTable = niFromPairs (reverseL (typeOnlyCtorRows known prog)),
    refusedCtors = nsFromNames (refusedAbstractCtors known prog),
    internalGuard = nsFromNames guardedNames,
    internalClass = cls,
    sugValuesMemo = Ref None,
    sugTypesMemo = Ref None,
    sugCtorsMemo = Ref None,
    localValues = ownM,
  }

-- The export surface of the module [mid] names; `core` is never in [known], so
-- its surface is the prelude's.
surfaceOfModule : PreludeScope ->
  OrdMap ModuleExports ->
  String ->
  Option ModuleExports
surfaceOfModule ps known mid
  | mid == "core" = Some ps.psCoreExports
  | otherwise = findExports mid known

-- An explicit import of a name the module declares in the same namespace
-- (`frontend/name_scope.mdk`, rung 3 against rung 2), at the import member.
-- The declaration is looked up only for a collision, so a module without one
-- walks nothing.
importOwnNameErrors : List Decl -> NameScope -> List ResError
importOwnNameErrors prog scope =
  flatMap
    (c => match c.ncRungs
      (RungOwn, RungExplicit) =>
        [ImportOwnName c.ncName c.ncLoc (firstOwnDecl c.ncName prog)]
      _ => [])
    (scopeCollisions scope)

duplicateReexport : ReexportClash -> ResError
duplicateReexport c =
  DuplicateReexport c.rcName c.rcFirst c.rcSecond (Some c.rcLoc)

firstOwnDecl : String -> List Decl -> Option OwnDecl
firstOwnDecl _ [] = None
firstOwnDecl name (d :: rest) = match ownDeclOf name d
  Some found => Some found
  None => firstOwnDecl name rest

-- The declaration of [name] in one top-level declaration, when it has a span.
-- A type's own name is tried before its constructors, so `data T = T` reports
-- the type for an import of either.
ownDeclOf : String -> Decl -> Option OwnDecl
ownDeclOf name (DAttrib _ d) = ownDeclOf name d
ownDeclOf name (DTypeSig _ n _ l)
  | n == name = map OwnValue (spannedLine l)
ownDeclOf name (DFunDef _ n _ _ l _)
  | n == name = map OwnValue (spannedLine l)
ownDeclOf name (DData { dataName, dataCtors, dataNameLoc = (Some (Loc _ line _ _ _)) })
  | dataName == name = Some (OwnType line)
  | anyList (v => variantName v == name) dataCtors =
    Some (OwnCtorOf dataName line)
-- Other declarations bind no name an import can collide with here, or carry no
-- span to point at.
-- lint-disable-next-line rule-walker-wildcard
ownDeclOf _ _ = None

-- The line of a span the parser read; a synthesized declaration has none.
spannedLine : Loc -> Option Int
spannedLine (l@(Loc _ line _ _ _))
  | l == noDeclLoc = None
  | otherwise = Some line

-- ── resolve_module + multi-module driver ───────────────────────────────────
export
resolveModule : List Decl ->
  List Decl ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  (ModuleExports, List ResError)
resolveModule runtimeDecls preludeDecls known modId prog =
  let (exp, errs, _) =
    resolveModuleG
      openGuard
      None
      None
      runtimeDecls
      preludeDecls
      known
      modId
      prog
  (exp, errs)

-- Like resolveModule but with an explicit internal-extern guard list for this
-- module (empty ⇒ trusted: a stdlib module, or `--allow-internal`) and the
-- module's test subject, its id and decls, when the module is that subject's
-- sibling (`importerSubject`).  The sibling's imports are judged against the
-- subject's full view; its own exports are built from the exported views, so
-- they never carry a name the subject withholds.  Beside the exports and the
-- errors it returns the module's scope, which its imports are judged by.
export
resolveModuleG : InternalGuard ->
  Option (String, List Decl) ->
  Option (Int, Int) ->
  List Decl ->
  List Decl ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  (ModuleExports, List ResError, NameScope)
resolveModuleG = resolveModuleUnder False

-- A name a module does not export may be one the prelude binds: the import was
-- written for a name that needs none, and the nearest export of the module is
-- no help then.  So may another language's name for one, which no export answers.
preludeNameImport : PreludeNames -> ResError -> ResError
preludeNameImport prelude (e@(PrivateNameAccess n m loc sug))
  | preludeBinds prelude n = PreludeNameImport n m loc
  | any (row => fst row == n && Some (snd row) == sug) (exportAliases m) = e
  | otherwise = match lookupAssoc n preludeAliases
    Some meant if preludeBinds prelude meant => PreludeNameMeant n meant m loc
    _ => e
preludeNameImport _ e = e

resolveModuleUnder : Bool ->
  InternalGuard ->
  Option (String, List Decl) ->
  Option (Int, Int) ->
  List Decl ->
  List Decl ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  (ModuleExports, List ResError, NameScope)
resolveModuleUnder checked internalGuard subject preludeKey runtimeDecls preludeDecls known modId prog =
  let body _ =
    stageBump "resolve"
    let ps = preludeScopeFor preludeKey runtimeDecls preludeDecls
    let seen = withSubjectView ps.psCoreExports known subject
    let scope =
      nameScopeWith
        modId
        ps.psNames
        prog
        (flatMap (importedSurfaces (surfaceOfModule ps seen)) prog)
    let adds = collectImports seen prog
    let importErrs =
      map (preludeNameImport ps.psNames) adds.iaErrors
        ++ importOwnNameErrors prog scope
        ++ map
          duplicateReexport
          (reexportClashes (surfaceOfModule ps known) prog)
        ++ privilegedReexportErrors known seen subject prog
    let errors =
      if checked then
        importErrs
      else
        let env = buildEnvMM modId scope ps seen prog adds internalGuard
        buildErrors modId scope preludeDecls ps.psCoreExports prog
          ++ importErrs
          ++ flatMap (checkDecl env) prog
    let errs =
      dedupResErrors
        (map
          (hintPastSubject known subject << privateAmbiguity known subject)
          errors)
    (buildExports ps.psCoreExports known modId prog, errs, scope)
  withRegion ResolveModule body

-- An ambiguity that involves the sibling's subject holding the name privately
-- is reported as such: the subject's exported view [known] lacks the name.
privateAmbiguity : OrdMap ModuleExports ->
  Option (String, List Decl) ->
  ResError ->
  ResError
privateAmbiguity known (Some (subj, _)) (e@(AmbiguousOccurrence n mods _ loc)) =
  match findExports subj known
    Some exported =>
      if contains subj mods && not (contains n exported.expValues) then
        AmbiguousPrivateOccurrence
          n
          subj
          (filterList (/= subj) (dedup mods))
          loc
      else
        e
    None => e
privateAmbiguity _ _ e = e

-- One `PrivilegedReexport` per name a sibling's `export import` of its subject
-- carries only through the privilege: [known] holds the exported views and
-- [seen] the views its imports are judged against.
privilegedReexportErrors : OrdMap ModuleExports ->
  OrdMap ModuleExports ->
  Option (String, List Decl) ->
  List Decl ->
  List ResError
privilegedReexportErrors _ _ None _ = []
privilegedReexportErrors known seen (Some (subj, _)) prog = match (
  findExports subj known,
  findExports subj seen,
)
  (Some exported, Some full) =>
    flatMap
      (reexportLeaks exported full)
      (filterList (u => useModId (fst u) == subj) (pubUsesLocated prog))
  _ => []

reexportLeaks : ModuleExports ->
  ModuleExports ->
  (UsePath, Loc) ->
  List ResError
reexportLeaks exported full (UseGroup ns members, _) =
  flatMap
    ((m@(UseMember _ _ loc _)) =>
      map
        (n => PrivilegedReexport n full.modId (Some loc))
        (privilegedCarry exported full (UseGroup ns [m])))
    members
-- A glob re-exports the exported view alone (as Rust's `pub use super::*` skips
-- private items), so it carries nothing privileged.
reexportLeaks _ _ (UseWild _, _) = []
reexportLeaks exported full (path, loc) =
  map
    (n => PrivilegedReexport n full.modId (Some loc))
    (privilegedCarry exported full path)

-- The per-graph inputs of the multi-module resolve walk.  A module is trusted
-- (no internal-extern restriction) when `rwAllowInternal` is set OR its modId is
-- in `rwTrusted` (the stdlib-owned modules, per the loader's owning-root);
-- untrusted modules get the `internalExterns` guard list, with the class
-- `rwClasses` gives them for the remedy.  `rwSibling` is the
-- graph's test sibling pairs.
public export data ResolveWalk = ResolveWalk {
  rwAllowInternal : Bool,
  rwTrusted : List String,
  rwClasses : TrustClasses,
  rwSibling : List SiblingPair,
  rwPreludeKey : Option (Int, Int),
  rwRuntime : List Decl,
  rwPrelude : List Decl,
}

-- thread resolveModule over modules in dependency-first order, accumulating
-- exports; collect the union of every module's errors (the harness sorts).
resolveModulesErrors : List Decl ->
  List Decl ->
  OrdMap ModuleExports ->
  List (String, List Decl) ->
  List ResError
resolveModulesErrors rt pre known mods =
  resolveModulesErrorsG (openWalk rt pre) known mods

-- Guarded variant: trust is decided per module by the `ResolveWalk`.
--
-- The ONE recursive walker (#1440 dedup): `resolveModulesErrorsG` and
-- the by-path walker must not fork into two verbatim-identical copies of
-- this recursion, differing only in how each module's errors get rendered.
-- There is one walker returning each module's RAW `(modId, errs)` pair;
-- the two renderers (flat union of raw errors vs per-module `file:L:C:`
-- located-by-path) are lifted to the two callers below instead of duplicated
-- here.
resolveModulesErrorsPairsG : ResolveWalk ->
  OrdMap ModuleExports ->
  List (String, List Decl) ->
  List (String, List ResError)
resolveModulesErrorsPairsG walk known mods =
  map moduleErrorPair (resolveGraphFrom omEmpty walk known mods)

-- Flat union of every module's raw errors, in dependency-first order — the shape
-- `resolveModulesErrors` wants.
resolveModulesErrorsG : ResolveWalk ->
  OrdMap ModuleExports ->
  List (String, List Decl) ->
  List ResError
resolveModulesErrorsG walk known mods =
  flatMap snd (resolveModulesErrorsPairsG walk known mods)

-- one S-expression per diagnostic (the harness sorts); matches
-- `diagdump --resolve-modules` over the same ordered module list.
export
resolveModulesToLines : List Decl ->
  List Decl ->
  List (String, List Decl) ->
  String
resolveModulesToLines runtimeDecls preludeDecls mods =
  joinNl
    (map
      resErrorSexp
      (resolveModulesErrors runtimeDecls preludeDecls omEmpty mods))

-- Rendering lives at ONE place, `driver.diagnostics.ppResolveErrorsByFile`, which
-- walks the pairs `resolvedErrorsByFile` hands it and formats each
-- `ResError` through `diagOfResError` + `ppDiagCliLines`.  It cannot live HERE:
-- the caret block needs the module's SOURCE TEXT (resolve is pure, and the
-- loader drops source after parsing), and `diagnostics.mdk` imports THIS module,
-- so the dependency only runs one way.  The per-module ATTRIBUTION is owned here:
-- see `resolvedErrorsByFile`.

fileOfModuleErrors : List (String, String) ->
  (String, List ResError) ->
  (String, List ResError)
fileOfModuleErrors modPaths (mid, errs) =
  let file = optionOr "" (lookupAssoc mid modPaths)
  (file, errs)

-- ── the resolved program ────────────────────────────────────────────────────
-- Resolve's output as a value only this module constructs (design §3.8, N7):
-- what a typecheck drive is handed, so a door that never resolved has nothing
-- to hand it.  A module carries its id, the desugared decls resolve read, its
-- errors, the exports it built for the modules after it (`None` for a single
-- file), and the scope its names were resolved in (law A4: the one producer of
-- the module's scope).  A program carries its modules in dependency order, the
-- entry last, and the prelude they were resolved against with that prelude's
-- memo key.
export data ResolvedModule =
  ResolvedModule String (List Decl) (List ResError) (Option ModuleExports) NameScope

export data ResolvedProgram =
  ResolvedProgram (Option (Int, Int)) (List Decl) (List Decl) (List ResolvedModule)

-- A walk that guards no module, judges no test sibling and keys no prelude
-- memo, over [runtimeDecls] and [preludeDecls].
export
openWalk : List Decl -> List Decl -> ResolveWalk
openWalk runtimeDecls preludeDecls = ResolveWalk {
  rwAllowInternal = True,
  rwTrusted = [],
  rwClasses = noClasses,
  rwSibling = [],
  rwPreludeKey = None,
  rwRuntime = runtimeDecls,
  rwPrelude = preludeDecls,
}

-- `openWalk` with the prelude memo key [key] set: a drive handed the value this
-- walk produces serves and records the prelude's check under that key.
export
keyedWalk : List Decl -> List Decl -> (Int, Int) -> ResolveWalk
keyedWalk runtimeDecls preludeDecls key =
  { openWalk runtimeDecls preludeDecls | rwPreludeKey = Some key }

-- The module id of a single file that belongs to no loaded module: the flat
-- entry of a one-file check, its binders stamped under no module.
export
userModuleId : String
userModuleId = "__user__"

-- The name the single file [modId] is resolved and driven under: `userModuleId`,
-- except that the prelude, whose id says there is no other beside it, keeps its own.
export
fileDriveName : String -> String
fileDriveName modId =
  if modId == preludeModuleId then preludeModuleId else userModuleId

-- [errs] one per line, or [clean ()] when resolve found none: the report of a
-- single-file check, which typechecks only a program resolve accepted.
export
resolveErrorsReport : List ResError -> (Unit -> String) -> String
resolveErrorsReport [] clean = clean ()
resolveErrorsReport errs _ = joinNl (map resErrorText errs)

-- [prog] as a single file named [name], under the internal-extern guard
-- [walk] gives that name (`resolveProgramG2`'s resolve).
export
resolveFile : ResolveWalk -> String -> List Decl -> ResolvedProgram
resolveFile walk name prog =
  let trusted = moduleTrusted walk.rwAllowInternal walk.rwTrusted name
  assembleResolved walk [
    fileModule
      (internalGuardFor trusted (moduleClass walk.rwClasses name))
      walk.rwRuntime
      walk.rwPrelude
      name
      prog,
  ]

-- A graph, its modules dependency-first, each resolved against the exports of
-- the modules before it.
export
resolveGraph : ResolveWalk -> List (String, List Decl) -> ResolvedProgram
resolveGraph = resolveGraphWithCheckedLibraries [] []

-- A verified interface records a successful check of the module and its
-- import closure. Resolve still builds its live scope and checks its imports.
-- [libraries] are stdlib modules served from the files beside their sources,
-- [stored] modules a check's store serves under the answer their check had to
-- whether they may name an internal extern (`BodyChecks`).
export
resolveGraphWithCheckedLibraries : List String ->
  List String ->
  ResolveWalk ->
  List (String, List Decl) ->
  ResolvedProgram
resolveGraphWithCheckedLibraries libraries stored walk mods =
  let checked =
    omFromPairs
      (map (mid => (mid, LibraryFile)) libraries
        ++ map (mid => (mid, StoredCheck)) stored)
      omEmpty
  assembleResolved walk (resolveGraphFrom checked walk omEmpty mods)

resolveGraphFrom : OrdMap BodyChecks ->
  ResolveWalk ->
  OrdMap ModuleExports ->
  List (String, List Decl) ->
  List ResolvedModule
resolveGraphFrom checked walk known0 mods = go known0 mods
  where
    subjectOf = importerSubject walk.rwSibling mods
    go _ [] = []
    go known ((mid, prog) :: rest) =
      let bodies =
        if isNonEmptyL rest then
          optionOr ReadBodies (omLookup mid checked)
        else
          ReadBodies
      let m = resolveModuleBodies bodies walk (subjectOf mid) known mid prog
      m :: go (knownAfter m known) rest

-- One module of a graph: [known] holds the exports of the modules before it and
-- [subject] its test subject when it is that subject's sibling
-- (`importerSubject`).
export
resolveModuleIn : ResolveWalk ->
  Option (String, List Decl) ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ResolvedModule
resolveModuleIn = resolveGraphModule False

-- `resolveModuleIn`, with [checked] the module's file stands for its body checks.
export
resolveGraphModule : Bool ->
  ResolveWalk ->
  Option (String, List Decl) ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ResolvedModule
resolveGraphModule checked =
  resolveModuleBodies (if checked then LibraryFile else ReadBodies)

-- What stands for the checks of a module's bodies: resolve reads them; or the
-- file beside a stdlib module's source, which records a check of it as a
-- module that may name an internal extern, so it stands only for a module that
-- may; or a check's store, which names a module so only when it holds, under
-- the module's key and this answer, that resolve read them and gave no error
-- (`driver.module_store.bodiesPath`).  A test
-- sibling's bodies are read in every case: they see its subject's private
-- names, which no file of the sibling's records.
data BodyChecks = ReadBodies | LibraryFile | StoredCheck

resolveModuleBodies : BodyChecks ->
  ResolveWalk ->
  Option (String, List Decl) ->
  OrdMap ModuleExports ->
  String ->
  List Decl ->
  ResolvedModule
resolveModuleBodies bodies walk subject known mid written =
  let prog =
    punImportedRecords (importedRecordCtors known subject written) written
  let trusted = moduleTrusted walk.rwAllowInternal walk.rwTrusted mid
  let filed = match bodies
    ReadBodies => False
    LibraryFile => trusted
    StoredCheck => True
  let (exp, errs, scope) =
    resolveModuleUnder
      (filed && isNone subject)
      (internalGuardFor trusted (moduleClass walk.rwClasses mid))
      subject
      walk.rwPreludeKey
      walk.rwRuntime
      walk.rwPrelude
      known
      mid
      prog
  ResolvedModule mid prog errs (Some exp) scope

-- The record constructors a punned `Name { a, b }` in [prog] may name beyond its
-- own: those of the modules it imports, bare and through an alias, and every record
-- of its test subject, whose private names a test sibling sees.  A constructor an
-- import does not bring is still refused at the occurrence, as a record built with `=`
-- is.
importedRecordCtors : OrdMap ModuleExports ->
  Option (String, List Decl) ->
  List Decl ->
  List String
importedRecordCtors known subject prog =
  let imported =
    flatMap (recordCtorsOf known) (useModuleIds prog)
      ++ flatMap (aliasRecordCtors known) (usePathsOf prog)
  match subject
    Some (_, own) => collectRecordNames own ++ imported
    None => imported

recordCtorsOf : OrdMap ModuleExports -> String -> List String
recordCtorsOf known mid = match findExports mid known
  Some exp => map snd (exportsIn nsFieldOwners exp)
  None => []

-- The record constructors `import m as A` brings, as `A.C`.
aliasRecordCtors : OrdMap ModuleExports -> UsePath -> List String
aliasRecordCtors known (path@(UseAlias _ a)) =
  map (qualifiedLocal a) (recordCtorsOf known (useModId path))
aliasRecordCtors _ _ = []

-- [prog], resolved under [walk], with its last module resolved again from
-- [decls]: what `resolveGraph walk` gives for the same modules with the last
-- one's decls replaced, since a module's resolve reads only the modules before
-- it, whose values are kept as they are.  The last module is never served from
-- a cache, so a module whose decls changed under the same path and source is
-- judged by its new decls.
export
resolveLastAgain : ResolveWalk ->
  ResolvedProgram ->
  List Decl ->
  ResolvedProgram
resolveLastAgain walk (ResolvedProgram _ _ _ mods) decls = match reverseL mods
  [] => assembleResolved walk []
  lastM :: earlierRev =>
    let earlier = reverseL earlierRev
    let mid = resolvedModuleId lastM
    let known = fold (flip knownAfter) omEmpty earlier
    let pairs =
      map (m => (resolvedModuleId m, resolvedDecls m)) earlier ++ [(mid, decls)]
    assembleResolved
      walk
      (earlier
        ++ [
          resolveModuleIn
            walk
            (importerSubject walk.rwSibling pairs mid)
            known
            mid
            decls,
        ])

-- [mods], dependency-first, as one program resolved under [walk].
export
assembleResolved : ResolveWalk -> List ResolvedModule -> ResolvedProgram
assembleResolved walk mods =
  ResolvedProgram walk.rwPreludeKey walk.rwRuntime walk.rwPrelude mods

-- [r] with only the modules [keep] names, in their order.
export
restrictResolved : List String -> ResolvedProgram -> ResolvedProgram
restrictResolved keep (ResolvedProgram key rt core mods) =
  let kept = omFromNames keep omEmpty
  ResolvedProgram
    key
    rt
    core
    (filterList (m => omHasKey (resolvedModuleId m) kept) mods)

-- [known] with [m]'s exports, when it built any.
knownAfter : ResolvedModule -> OrdMap ModuleExports -> OrdMap ModuleExports
knownAfter m known = match resolvedExports m
  Some exp => omInsert exp.modId exp known
  None => known

export
resolvedExportTable : ResolvedProgram -> OrdMap ModuleExports
resolvedExportTable (ResolvedProgram _ _ _ mods) =
  fold (flip knownAfter) omEmpty mods

export
resolvedPreludeKey : ResolvedProgram -> Option (Int, Int)
resolvedPreludeKey (ResolvedProgram key _ _ _) = key

export
resolvedRuntime : ResolvedProgram -> List Decl
resolvedRuntime (ResolvedProgram _ rt _ _) = rt

export
resolvedCore : ResolvedProgram -> List Decl
resolvedCore (ResolvedProgram _ _ core _) = core

-- Each module's id and decls, dependency-first.
export
resolvedModules : ResolvedProgram -> List (String, List Decl)
resolvedModules (ResolvedProgram _ _ _ mods) =
  map (m => (resolvedModuleId m, resolvedDecls m)) mods

-- The errors of every module, dependency-first, flattened.
export
resolvedErrors : ResolvedProgram -> List ResError
resolvedErrors r = flatMap snd (resolvedErrorsByModule r)

-- Each module's id and errors, dependency-first.
export
resolvedErrorsByModule : ResolvedProgram -> List (String, List ResError)
resolvedErrorsByModule (ResolvedProgram _ _ _ mods) = map moduleErrorPair mods

-- The ids of the modules whose resolve verdict is "rejected": each module with a
-- resolve error, and each module that imports one of those, directly or through
-- others (the modules are dependency-first, so one pass reaches every importer).
-- A drive answers a method occurrence nothing binds in such a module as it answers
-- a value occurrence nothing binds; in any other module the miss is a typechecker
-- defect and stays a panic.
export
resolvedRejectedModules : ResolvedProgram -> List String
resolvedRejectedModules (ResolvedProgram _ _ _ mods) = go [] omEmpty mods
  where
    go acc _ [] = acc
    go acc seen (m :: rest) =
      if rejected seen m then
        go
          (resolvedModuleId m :: acc)
          (omInsert (resolvedModuleId m) () seen)
          rest
      else
        go acc seen rest
    rejected seen m =
      isNonEmptyL (resolvedModuleErrors m)
        || anyList
          (p => omHasKey (useModId p) seen)
          (usePathsOf (resolvedDecls m))

-- Each module's errors against that module's OWN file, looked up in [modPaths]
-- (a modId -> real file path assoc the loader carries); it stops one step short
-- of rendering.  `check` (#41), `run` and `build` (#186/#1360) all gate on this
-- seam.  The multi-module `parseLocated` Locs carry `file == ""`, so a single
-- shared fallback file would send EVERY module's errors to the entry; pairing
-- each error with its module's path fixes the attribution at the render
-- boundary.  A modId absent from `modPaths` degrades to `""` (which renders as
-- `<unknown location>`), never to another module's file: that must not be
-- "improved" into a single-`target` fallback.
export
resolvedErrorsByFile : List (String, String) ->
  ResolvedProgram ->
  List (String, List ResError)
resolvedErrorsByFile modPaths r =
  map (fileOfModuleErrors modPaths) (resolvedErrorsByModule r)

moduleErrorPair : ResolvedModule -> (String, List ResError)
moduleErrorPair m = (resolvedModuleId m, resolvedModuleErrors m)

resolvedModuleId : ResolvedModule -> String
resolvedModuleId (ResolvedModule mid _ _ _ _) = mid

resolvedDecls : ResolvedModule -> List Decl
resolvedDecls (ResolvedModule _ prog _ _ _) = prog

export
resolvedModuleErrors : ResolvedModule -> List ResError
resolvedModuleErrors (ResolvedModule _ _ errs _ _) = errs

export
resolvedExports : ResolvedModule -> Option ModuleExports
resolvedExports (ResolvedModule _ _ _ exp _) = exp

-- Each module's scope by module id: the scope resolve judged the module's names
-- in, and the one a drive of the program marks them by, so the two answer every
-- bare name alike.
export
resolvedScopes : ResolvedProgram -> OrdMap NameScope
resolvedScopes (ResolvedProgram _ _ _ mods) =
  omFromPairs (map (m => (resolvedModuleId m, resolvedScope m)) mods) omEmpty

resolvedScope : ResolvedModule -> NameScope
resolvedScope (ResolvedModule _ _ _ _ scope) = scope

-- The scope of the program's prelude, core, built by the rule every module's is
-- (`resolveModuleG`): its own declarations over the prelude rung.  Core's text
-- imports nothing, so no surface is built.  Built on each call, so a drive asks
-- for it only when it stamps core's text.
export
resolvedCoreScope : ResolvedProgram -> NameScope
resolvedCoreScope (rp@(ResolvedProgram _ _ core _)) =
  nameScopeWith "core" (programPreludeNames rp) core []

-- The scope of no declarations and no imports over [prelude], the prelude a drive
-- of the program checks it after: the prelude rung alone, which the runtime
-- catalog's signatures are stamped from.  A drive of core's own text has none,
-- and its rung holds the builtins only.  A non-empty prelude is the program's.
export
resolvedPreludeScope : ResolvedProgram -> List Decl -> NameScope
resolvedPreludeScope (rp@(ResolvedProgram _ rt _ _)) prelude =
  let names =
    if isEmptyL prelude then
      (preludeScopeOf rt []).psNames
    else
      programPreludeNames rp
  nameScopeWith "runtime" names [] []

-- The prelude rung every module of [rp] was resolved over, taken from the first
-- module's scope; only a program of no module derives it.
programPreludeNames : ResolvedProgram -> PreludeNames
programPreludeNames (ResolvedProgram key rt core mods) = match mods
  m :: _ => scopePreludeNames (resolvedScope m)
  [] => (preludeScopeFor key rt core).psNames
# DESUGAR
(DUse false (UseGroup ("support" "foreign_names") ((mem "exportAliases" false) (mem "preludeAliases" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Loc" true) (mem "noDeclLoc" false) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "qualifiedLocal" false) (mem "variantName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "nsEmpty" false) (mem "nsFromNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinNl" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "dataRecordNames" false) (mem "effectNames" false) (mem "ctorNames" false) (mem "ifaceMethodNm" false) (mem "interfaceList" false) (mem "fieldOwnersOf" false) (mem "useModId" false) (mem "useModuleIds" false) (mem "findExports" false) (mem "isPubExp" false) (mem "pubUsesLocated" false) (mem "coreExports" false) (mem "nsFieldOwners" false) (mem "exportsIn" false) (mem "buildExports" false) (mem "withSubjectView" false) (mem "privilegedCarry" false) (mem "singleImportName" false) (mem "typeOnlyCtorRows" false) (mem "refusedAbstractCtors" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "collectRecordNames" false) (mem "punImportedRecords" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "ReexportClash" true) (mem "reexportClashes" false) (mem "NameRung" true) (mem "NameScope" false) (mem "importedSurfaces" false) (mem "PreludeNames" false) (mem "preludeBinds" false) (mem "nameScopeWith" false) (mem "preludeNamesOf" false) (mem "scopeCollisions" false) (mem "scopePreludeNames" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtinNames" false) (mem "primitiveTypes" false) (mem "primitiveConstructors" false))))
(DUse false (UseGroup ("frontend" "resolve_decls") ((mem "checkDecl" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "splitMemberErrors" false) (mem "whenL" false) (mem "dvbName" false) (mem "dupSigName" false) (mem "dbName" false) (mem "filterOutNamesIn" false) (mem "dupSignatureErrors" false) (mem "orphanSignatureErrors" false) (mem "dupValueBindingErrors" false) (mem "topClauseArityErrors" false) (mem "declClauseArityErrors" false) (mem "contiguityErrors" false) (mem "externWithBodyErrors" false) (mem "duplicateErrors" false) (mem "methodValueCollisions" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "buildFieldOwnerIndex" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "OwnDecl" true) (mem "resErrorSexp" false) (mem "withResErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "resErrorText" false) (mem "dedupResErrors" false) (mem "ppResError" false))))
(DUse false (UseGroup ("frontend" "resolve_imports") ((mem "useStubNames" false) (mem "usePathsOf" false) (mem "importedNamesMM" false) (mem "ImportAdds" true) (mem "collectImports" false) (mem "aliasAbstractCtors" false) (mem "importedIfaceMethods" false) (mem "importedEffects" false) (mem "importedModuleValueSets" false) (mem "importerSubject" false) (mem "hintPastSubject" false))))
(DUse false (UseGroup ("frontend" "resolve_origins") ((mem "aliasModuleOf" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "moduleTrusted" false) (mem "TrustClasses" true) (mem "noClasses" false) (mem "moduleClass" false) (mem "InternalGuard" true) (mem "internalGuardFor" false) (mem "openGuard" false))))
(DTypeSig false "unionSameName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unionSameName" ((PVar "ifaces")) (EBlock (DoLet false true (PVar "addTo") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "n") (PVar "ms"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc"))))) (DoLet false false (PVar "union") (EApp (EApp (EVar "omMapValues") (EBinOp "<<" (EApp (EVar "flatMap") (EVar "identity")) (EVar "reverseL"))) (EApp (EApp (EApp (EVar "fold") (EVar "addTo")) (EVar "omEmpty")) (EVar "ifaces")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "ms"))) (ETuple (EVar "n") (EApp (EApp (EVar "optionOr") (EVar "ms")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "union")))))) (EVar "ifaces")))))
(DTypeSig false "externNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externNames" ((PList)) (EListLit))
(DFunDef false "externNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "externNames") (EVar "rest"))))
(DFunDef false "externNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "externNames") (EVar "rest")))
(DTypeSig false "userValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userValueNames" ((PList)) (EListLit))
(DFunDef false "userValueNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DLetGroup" PWild (PVar "bs")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "bs")) (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "ifaceMethodNm")) (EVar "methods")) (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "userValueNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "userValueNames") (EVar "rest")))
(DTypeSig false "importedNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedNames" ((PList)) (EListLit))
(DFunDef false "importedNames" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EVar "useImportNames") (EVar "path")) (EApp (EVar "importedNames") (EVar "rest"))))
(DFunDef false "importedNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedNames") (EVar "rest")))
(DTypeSig false "useImportNames" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useImportNames" ((PVar "path")) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EApp (EVar "useStubNames") (EVar "path"))))
(DTypeSig false "coreAliasNames" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EFieldAccess (EVar "exp") "expValues")))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "coreMemberName") (EVar "exp"))) (EVar "ms")))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n"))))) (EListLit (EVar "n"))) (arm PWild () (EListLit))))
(DFunDef false "coreAliasNames" (PWild (PCon "UseWild" PWild)) (EListLit))
(DTypeSig false "coreMemberName" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreMemberName" ((PVar "exp") (PVar "m")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (EListLit (EApp (EVar "useMemberLocal") (EVar "m"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "useMemberOrigin") (EVar "m"))) (EFieldAccess (EVar "exp") "expValues")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "local")) (EListLit (EVar "local")))) (EApp (EVar "useMemberAlias") (EVar "m"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "coreAliasImports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreAliasImports" ((PVar "exp") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "coreAliasNames") (EVar "exp"))) (EApp (EVar "coreUsePaths") (EVar "prog"))))
(DTypeSig false "coreUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "coreUsePaths" ((PVar "prog")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "useModId") (EVar "p")) (ELit (LString "core"))))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig true "buildEnv" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "InternalGuard") (TyCon "Env"))))))))
(DFunDef false "buildEnv" ((PVar "modId") (PVar "scope") (PVar "runtimeDecls") (PVar "coreExp") (PVar "prog") (PCon "InternalGuard" (PVar "cls") (PVar "guardedNames"))) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "pTypes") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expTypes"))) (DoLet false false (PVar "pCtors") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expCtors"))) (DoLet false false (PVar "pIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expIfaceMethods"))) (DoLet false false (PVar "pValues") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expValues"))) (DoLet false false (PVar "pFieldOwners") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "coreExp")))) (DoLet false false (PVar "owners") (EBinOp "++" (EApp (EApp (EVar "ownedBy") (ELit (LString "core"))) (EVar "pFieldOwners")) (EApp (EApp (EVar "ownedBy") (ELit (LString ""))) (EApp (EVar "fieldOwnersOf") (EVar "prog"))))) (DoLet false false (PVar "ownValues") (EApp (EVar "userValueNames") (EVar "prog"))) (DoLet false false (PVar "uIfaces") (EApp (EVar "interfaceList") (EVar "prog"))) (DoLet false false (PVar "imported") (EBinOp "++" (EApp (EVar "importedNames") (EVar "prog")) (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "coreAliasImports") (EVar "coreExp")) (EVar "prog"))))) (DoLet false false (PVar "valuesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "externNames") (EVar "runtimeDecls")) (EVar "pValues")) (EVar "ownValues")) (EVar "imported")))) (DoLet false false (PVar "typesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "primitiveTypes") (EVar "pTypes")) (EApp (EVar "dataRecordNames") (EVar "prog"))) (EVar "imported")))) (DoLet false false (PVar "ctorsM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EVar "primitiveConstructors") (EVar "pCtors")) (EApp (EVar "ctorNames") (EVar "prog"))))) (DoLet false false (PVar "importedM") (EApp (EVar "nsFromNames") (EVar "imported"))) (DoLet false false (PVar "ownM") (EApp (EVar "nsFromNames") (EVar "ownValues"))) (DoExpr (ERecordCreate "Env" ((fa "values" (EVar "valuesM")) (fa "types" (EVar "typesM")) (fa "ctors" (EVar "ctorsM")) (fa "preludeValues" (EVar "nsEmpty")) (fa "preludeTypes" (EVar "nsEmpty")) (fa "preludeCtors" (EVar "nsEmpty")) (fa "fieldOwnersIdx" (EApp (EVar "buildFieldOwnerIndex") (EVar "owners"))) (fa "interfaces" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pIfaces")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "uIfaces")))) (EVar "omEmpty"))) (fa "ifaceMethods" (EBinOp "++" (EVar "pIfaces") (EApp (EVar "unionSameName") (EVar "uIfaces")))) (fa "effects" (EApp (EVar "effectNames") (EVar "prog"))) (fa "imported" (EVar "importedM")) (fa "importedModuleValues" (EListLit)) (fa "aliasModules" (EApp (EApp (EVar "flatMap") (EVar "aliasModuleOf")) (EApp (EVar "usePathsOf") (EVar "prog")))) (fa "bareScope" (EVar "scope")) (fa "exportsOf" (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExp")) (EVar "None")))) (fa "aliasAbstractCtor" (EVar "niEmpty")) (fa "typeOnlyCtorTable" (EVar "niEmpty")) (fa "refusedCtors" (EVar "nsEmpty")) (fa "internalGuard" (EApp (EVar "nsFromNames") (EVar "guardedNames"))) (fa "internalClass" (EVar "cls")) (fa "sugValuesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugTypesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugCtorsMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "localValues" (EVar "ownM")))))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ownedBy" ((PVar "m") (PVar "pairs")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EVar "m"))))) (EVar "pairs")))
(DTypeSig false "buildErrors" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "buildErrors" ((PVar "modId") (PVar "scope") (PVar "preludeDecls") (PVar "coreExp") (PVar "prog")) (EBlock (DoLet false false (PVar "dupValErrs") (EApp (EVar "dupValueBindingErrors") (EVar "prog"))) (DoLet false false (PVar "nullaryDupNames") (EApp (EApp (EVar "map") (EVar "dvbName")) (EVar "dupValErrs"))) (DoLet false false (PVar "sigDups") (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "nullaryDupNames")) (EVar "dupSigName")) (EApp (EVar "dupSignatureErrors") (EVar "prog")))) (DoLet false false (PVar "sigDupNames") (EApp (EApp (EVar "map") (EVar "dupSigName")) (EVar "sigDups"))) (DoLet false false (PVar "contigErrs") (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "sigDupNames")) (EVar "dbName")) (EApp (EVar "contiguityErrors") (EVar "prog")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "externWithBodyErrors") (EApp (EVar "externNames") (EVar "prog"))) (EVar "prog")) (EApp (EApp (EApp (EVar "duplicateErrors") (EVar "modId")) (EVar "preludeDecls")) (EVar "prog"))) (EApp (EApp (EVar "methodValueCollisions") (EVar "scope")) (EVar "prog"))) (EApp (EApp (EVar "coreUseErrors") (EVar "coreExp")) (EVar "prog"))) (EVar "sigDups")) (EApp (EVar "orphanSignatureErrors") (EVar "prog"))) (EVar "contigErrs")) (EApp (EApp (EVar "flatMap") (EVar "splitMemberErrors")) (EVar "prog"))) (EVar "dupValErrs")) (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "nullaryDupNames")) (EVar "dvbName")) (EApp (EVar "topClauseArityErrors") (EVar "prog")))) (EApp (EApp (EVar "flatMap") (EVar "declClauseArityErrors")) (EVar "prog"))))))
(DTypeSig false "coreUseErrors" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "coreUseErrors" ((PVar "coreExp") (PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "coreUseErrorsOf") (EVar "coreExp"))) (EVar "prog")))
(DTypeSig false "coreUseErrorsOf" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "coreUseErrorsOf" ((PVar "coreExp") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "coreUseErrorsOf") (EVar "coreExp")) (EVar "d")))
(DFunDef false "coreUseErrorsOf" ((PVar "coreExp") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EBlock (DoLet false false (PTuple PWild (PVar "errs")) (EApp (EApp (EApp (EVar "importedNamesMM") (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "coreExp"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "withResErrorLoc") (EVar "loc"))) (EVar "errs")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "coreUseErrorsOf" (PWild PWild) (EListLit))
(DTypeSig true "resolveProgram" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolveProgram" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EVar "openGuard")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "prog")))
(DTypeSig true "resolveProgramG2" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolveProgramG2" ((PVar "internalGuard") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EVar "resolvedModuleErrors") (EApp (EApp (EApp (EApp (EApp (EVar "fileModule") (EVar "internalGuard")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "userModuleId")) (EVar "prog"))))
(DTypeSig false "fileModule" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule")))))))
(DFunDef false "fileModule" ((PVar "internalGuard") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "name") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "resolve")))) (DoLet false false (PVar "coreExp") (EApp (EVar "coreExports") (EVar "preludeDecls"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "omFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls"))) (EVar "omEmpty"))) (DoLet false false (PVar "surfaces") (EApp (EApp (EVar "flatMap") (EApp (EVar "importedSurfaces") (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExp")) (EVar "None"))))) (EVar "prog"))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "externs")) (EVar "builtinNames")) (EVar "coreExp"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "name")) (EVar "prelude")) (EVar "prog")) (EVar "surfaces"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEnv") (EVar "name")) (EVar "scope")) (EVar "runtimeDecls")) (EVar "coreExp")) (EVar "prog")) (EVar "internalGuard"))) (DoLet false false (PVar "errs") (EApp (EVar "dedupResErrors") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "buildErrors") (EVar "name")) (EVar "scope")) (EVar "preludeDecls")) (EVar "coreExp")) (EVar "prog")) (EApp (EApp (EVar "importOwnNameErrors") (EVar "prog")) (EVar "scope"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkDecl") (EVar "env"))) (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ResolvedModule") (EVar "name")) (EVar "prog")) (EVar "errs")) (EVar "None")) (EVar "scope")))))
(DTypeSig true "resolveToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "resolveToLines" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "ppResError")) (EApp (EApp (EApp (EVar "resolveProgram") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "prog")))))
(DTypeSig true "singleFileImportErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "singleFileImportErrors" ((PList)) (EListLit))
(DFunDef false "singleFileImportErrors" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EBinOp "==" (EVar "mid") (ELit (LString "")))) (EApp (EVar "singleFileImportErrors") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "UnknownModule") (EVar "mid")) (EVar "None")) (EApp (EVar "singleFileImportErrors") (EVar "rest")))))))
(DFunDef false "singleFileImportErrors" ((PCons PWild (PVar "rest"))) (EApp (EVar "singleFileImportErrors") (EVar "rest")))
(DData Private "PreludeScope" () ((variant "PreludeScope" (ConNamed (field "psValuesM" (TyCon "NameSet")) (field "psTypesM" (TyCon "NameSet")) (field "psCtorsM" (TyCon "NameSet")) (field "psExternsM" (TyCon "NameSet")) (field "psFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "psCoreExports" (TyCon "ModuleExports")) (field "psNames" (TyCon "PreludeNames"))))) ())
(DTypeSig false "preludeScopeMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeMemoRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeScopeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope"))))
(DFunDef false "preludeScopeOf" ((PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoLet false false (PVar "coreExp") (EApp (EVar "coreExports") (EVar "preludeDecls"))) (DoLet false false (PVar "externsM") (EApp (EApp (EVar "omFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "PreludeScope" ((fa "psValuesM" (EApp (EVar "nsFromNames") (EBinOp "++" (EApp (EVar "externNames") (EVar "runtimeDecls")) (EFieldAccess (EVar "coreExp") "expValues")))) (fa "psTypesM" (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "primitiveTypes") (EFieldAccess (EVar "coreExp") "expTypes")))) (fa "psCtorsM" (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "primitiveConstructors") (EFieldAccess (EVar "coreExp") "expCtors")))) (fa "psExternsM" (EApp (EVar "nsFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls")))) (fa "psFieldOwners" (EApp (EApp (EVar "ownedBy") (ELit (LString "core"))) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "coreExp")))) (fa "psCoreExports" (EVar "coreExp")) (fa "psNames" (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "externsM")) (EVar "builtinNames")) (EVar "coreExp"))))))))
(DTypeSig false "preludeScopeFor" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeFor" ((PCon "None") (PVar "runtimeDecls") (PVar "preludeDecls")) (EApp (EApp (EVar "preludeScopeOf") (EVar "runtimeDecls")) (EVar "preludeDecls")))
(DFunDef false "preludeScopeFor" ((PCon "Some" (PVar "k")) (PVar "runtimeDecls") (PVar "preludeDecls")) (EMatch (EUnOp "!" (EVar "preludeScopeMemoRef")) (arm (PCon "Some" (PVar "entry")) () (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "k")) (EApp (EVar "snd") (EVar "entry")) (EApp (EApp (EApp (EVar "preludeScopeStore") (EVar "k")) (EVar "runtimeDecls")) (EVar "preludeDecls")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "preludeScopeStore") (EVar "k")) (EVar "runtimeDecls")) (EVar "preludeDecls")))))
(DTypeSig false "preludeScopeStore" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeStore" ((PVar "k") (PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "preludeScopeOf") (EVar "runtimeDecls")) (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeScopeMemoRef")) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "ps"))))) (DoExpr (EVar "ps"))))
(DTypeSig false "buildEnvMM" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyCon "PreludeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ImportAdds") (TyFun (TyCon "InternalGuard") (TyCon "Env")))))))))
(DFunDef false "buildEnvMM" ((PVar "modId") (PVar "scope") (PVar "ps") (PVar "known") (PVar "prog") (PVar "adds") (PCon "InternalGuard" (PVar "cls") (PVar "guardedNames"))) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "pIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EFieldAccess (EVar "ps") "psCoreExports") "expIfaceMethods"))) (DoLet false false (PVar "uIfaces") (EApp (EVar "interfaceList") (EVar "prog"))) (DoLet false false (PVar "owners") (EBinOp "++" (EApp (EApp (EVar "ownedBy") (ELit (LString ""))) (EApp (EVar "fieldOwnersOf") (EVar "prog"))) (EFieldAccess (EVar "adds") "iaFieldOwners"))) (DoLet false false (PVar "ownValues") (EApp (EVar "userValueNames") (EVar "prog"))) (DoLet false false (PVar "baseIfaces") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pIfaces")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "uIfaces"))) (EFieldAccess (EVar "adds") "iaIfaces"))) (DoLet false false (PVar "impIfaceMethods") (EApp (EApp (EVar "importedIfaceMethods") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "impEffects") (EApp (EApp (EVar "importedEffects") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "impModValues") (EApp (EApp (EVar "importedModuleValueSets") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "valuesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "ownValues") (EFieldAccess (EVar "adds") "iaValues")))) (DoLet false false (PVar "ctorsM") (EApp (EVar "nsFromNames") (EBinOp "++" (EApp (EVar "ctorNames") (EVar "prog")) (EFieldAccess (EVar "adds") "iaCtors")))) (DoLet false false (PVar "coreAliased") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "coreAliasImports") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "prog")))) (DoLet false false (PVar "importedM") (EApp (EVar "nsFromNames") (EBinOp "++" (EFieldAccess (EVar "adds") "iaImported") (EVar "coreAliased")))) (DoLet false false (PVar "typesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "dataRecordNames") (EVar "prog")) (EFieldAccess (EVar "adds") "iaTypes")) (EVar "coreAliased")))) (DoLet false false (PVar "ownM") (EApp (EVar "nsFromNames") (EVar "ownValues"))) (DoExpr (ERecordCreate "Env" ((fa "values" (EVar "valuesM")) (fa "types" (EVar "typesM")) (fa "ctors" (EVar "ctorsM")) (fa "preludeValues" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psValuesM") (EFieldAccess (EVar "ps") "psExternsM"))) (fa "preludeTypes" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psTypesM") (EApp (EVar "nsFromNames") (EVar "primitiveTypes")))) (fa "preludeCtors" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psCtorsM") (EApp (EVar "nsFromNames") (EVar "primitiveConstructors")))) (fa "fieldOwnersIdx" (EApp (EVar "buildFieldOwnerIndex") (EBinOp "++" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psFieldOwners") (EListLit)) (EVar "owners")))) (fa "interfaces" (EApp (EApp (EVar "omFromNames") (EVar "baseIfaces")) (EVar "omEmpty"))) (fa "ifaceMethods" (EBinOp "++" (EBinOp "++" (EVar "pIfaces") (EApp (EVar "unionSameName") (EVar "uIfaces"))) (EVar "impIfaceMethods"))) (fa "effects" (EBinOp "++" (EApp (EVar "effectNames") (EVar "prog")) (EVar "impEffects"))) (fa "imported" (EVar "importedM")) (fa "importedModuleValues" (EVar "impModValues")) (fa "aliasModules" (EApp (EApp (EVar "flatMap") (EVar "aliasModuleOf")) (EApp (EVar "usePathsOf") (EVar "prog")))) (fa "bareScope" (EVar "scope")) (fa "exportsOf" (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "known"))) (fa "aliasAbstractCtor" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "aliasAbstractCtors") (EVar "known")) (EVar "prog"))))) (fa "typeOnlyCtorTable" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "typeOnlyCtorRows") (EVar "known")) (EVar "prog"))))) (fa "refusedCtors" (EApp (EVar "nsFromNames") (EApp (EApp (EVar "refusedAbstractCtors") (EVar "known")) (EVar "prog")))) (fa "internalGuard" (EApp (EVar "nsFromNames") (EVar "guardedNames"))) (fa "internalClass" (EVar "cls")) (fa "sugValuesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugTypesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugCtorsMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "localValues" (EVar "ownM")))))))
(DTypeSig false "surfaceOfModule" (TyFun (TyCon "PreludeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))))
(DFunDef false "surfaceOfModule" ((PVar "ps") (PVar "known") (PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EFieldAccess (EVar "ps") "psCoreExports")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "importOwnNameErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "importOwnNameErrors" ((PVar "prog") (PVar "scope")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "ncRungs") (arm (PTuple (PCon "RungOwn") (PCon "RungExplicit")) () (EListLit (EApp (EApp (EApp (EVar "ImportOwnName") (EFieldAccess (EVar "c") "ncName")) (EFieldAccess (EVar "c") "ncLoc")) (EApp (EApp (EVar "firstOwnDecl") (EFieldAccess (EVar "c") "ncName")) (EVar "prog"))))) (arm PWild () (EListLit))))) (EApp (EVar "scopeCollisions") (EVar "scope"))))
(DTypeSig false "duplicateReexport" (TyFun (TyCon "ReexportClash") (TyCon "ResError")))
(DFunDef false "duplicateReexport" ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "DuplicateReexport") (EFieldAccess (EVar "c") "rcName")) (EFieldAccess (EVar "c") "rcFirst")) (EFieldAccess (EVar "c") "rcSecond")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "rcLoc"))))
(DTypeSig false "firstOwnDecl" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "OwnDecl")))))
(DFunDef false "firstOwnDecl" (PWild (PList)) (EVar "None"))
(DFunDef false "firstOwnDecl" ((PVar "name") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EApp (EVar "ownDeclOf") (EVar "name")) (EVar "d")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstOwnDecl") (EVar "name")) (EVar "rest")))))
(DTypeSig false "ownDeclOf" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "OwnDecl")))))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "ownDeclOf") (EVar "name")) (EVar "d")))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") PWild (PVar "l"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EVar "map") (EVar "OwnValue")) (EApp (EVar "spannedLine") (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EVar "map") (EVar "OwnValue")) (EApp (EVar "spannedLine") (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ownDeclOf" ((PVar "name") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataNameLoc" (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) false)) (EIf (EBinOp "==" (EVar "dataName") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "OwnType") (EVar "line"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "variantName") (EVar "v")) (EVar "name")))) (EVar "dataCtors")) (EApp (EVar "Some") (EApp (EApp (EVar "OwnCtorOf") (EVar "dataName")) (EVar "line"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "ownDeclOf" (PWild PWild) (EVar "None"))
(DTypeSig false "spannedLine" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "spannedLine" ((PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp "==" (EVar "l") (EVar "noDeclLoc")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "resolveModule" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")))))))))
(DFunDef false "resolveModule" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "known") (PVar "modId") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "exp") (PVar "errs") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleG") (EVar "openGuard")) (EVar "None")) (EVar "None")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "known")) (EVar "modId")) (EVar "prog"))) (DoExpr (ETuple (EVar "exp") (EVar "errs")))))
(DTypeSig true "resolveModuleG" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "NameScope")))))))))))
(DFunDef false "resolveModuleG" () (EApp (EVar "resolveModuleUnder") (EVar "False")))
(DTypeSig false "preludeNameImport" (TyFun (TyCon "PreludeNames") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "preludeNameImport" ((PVar "prelude") (PAs "e" (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PVar "loc") (PVar "sug")))) (EIf (EApp (EApp (EVar "preludeBinds") (EVar "prelude")) (EVar "n")) (EApp (EApp (EApp (EVar "PreludeNameImport") (EVar "n")) (EVar "m")) (EVar "loc")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "row")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "n")) (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row"))) (EVar "sug"))))) (EApp (EVar "exportAliases") (EVar "m"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "preludeAliases")) (arm (PCon "Some" (PVar "meant")) ((GBool (EApp (EApp (EVar "preludeBinds") (EVar "prelude")) (EVar "meant")))) (EApp (EApp (EApp (EApp (EVar "PreludeNameMeant") (EVar "n")) (EVar "meant")) (EVar "m")) (EVar "loc"))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "preludeNameImport" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "resolveModuleUnder" (TyFun (TyCon "Bool") (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "NameScope"))))))))))))
(DFunDef false "resolveModuleUnder" ((PVar "checked") (PVar "internalGuard") (PVar "subject") (PVar "preludeKey") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "known") (PVar "modId") (PVar "prog")) (EBlock (DoLet false true (PVar "body") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "resolve")))) (DoLet false false (PVar "ps") (EApp (EApp (EApp (EVar "preludeScopeFor") (EVar "preludeKey")) (EVar "runtimeDecls")) (EVar "preludeDecls"))) (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "withSubjectView") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "known")) (EVar "subject"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "modId")) (EFieldAccess (EVar "ps") "psNames")) (EVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "importedSurfaces") (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "seen")))) (EVar "prog")))) (DoLet false false (PVar "adds") (EApp (EApp (EVar "collectImports") (EVar "seen")) (EVar "prog"))) (DoLet false false (PVar "importErrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EApp (EVar "preludeNameImport") (EFieldAccess (EVar "ps") "psNames"))) (EFieldAccess (EVar "adds") "iaErrors")) (EApp (EApp (EVar "importOwnNameErrors") (EVar "prog")) (EVar "scope"))) (EApp (EApp (EVar "map") (EVar "duplicateReexport")) (EApp (EApp (EVar "reexportClashes") (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "known"))) (EVar "prog")))) (EApp (EApp (EApp (EApp (EVar "privilegedReexportErrors") (EVar "known")) (EVar "seen")) (EVar "subject")) (EVar "prog")))) (DoLet false false (PVar "errors") (EIf (EVar "checked") (EVar "importErrs") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEnvMM") (EVar "modId")) (EVar "scope")) (EVar "ps")) (EVar "seen")) (EVar "prog")) (EVar "adds")) (EVar "internalGuard"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "buildErrors") (EVar "modId")) (EVar "scope")) (EVar "preludeDecls")) (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "prog")) (EVar "importErrs")) (EApp (EApp (EVar "flatMap") (EApp (EVar "checkDecl") (EVar "env"))) (EVar "prog"))))))) (DoLet false false (PVar "errs") (EApp (EVar "dedupResErrors") (EApp (EApp (EVar "map") (EBinOp "<<" (EApp (EApp (EVar "hintPastSubject") (EVar "known")) (EVar "subject")) (EApp (EApp (EVar "privateAmbiguity") (EVar "known")) (EVar "subject")))) (EVar "errors")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "buildExports") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EVar "errs") (EVar "scope")))))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "ResolveModule")) (EVar "body")))))
(DTypeSig false "privateAmbiguity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "privateAmbiguity" ((PVar "known") (PCon "Some" (PTuple (PVar "subj") PWild)) (PAs "e" (PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") PWild (PVar "loc")))) (EMatch (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "known")) (arm (PCon "Some" (PVar "exported")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "subj")) (EVar "mods")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "exported") "expValues")))) (EApp (EApp (EApp (EApp (EVar "AmbiguousPrivateOccurrence") (EVar "n")) (EVar "subj")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "subj")))) (EApp (EVar "dedup") (EVar "mods")))) (EVar "loc")) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "privateAmbiguity" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "privilegedReexportErrors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "privilegedReexportErrors" (PWild PWild (PCon "None") PWild) (EListLit))
(DFunDef false "privilegedReexportErrors" ((PVar "known") (PVar "seen") (PCon "Some" (PTuple (PVar "subj") PWild)) (PVar "prog")) (EMatch (ETuple (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "known")) (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "seen"))) (arm (PTuple (PCon "Some" (PVar "exported")) (PCon "Some" (PVar "full"))) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "reexportLeaks") (EVar "exported")) (EVar "full"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "useModId") (EApp (EVar "fst") (EVar "u"))) (EVar "subj")))) (EApp (EVar "pubUsesLocated") (EVar "prog"))))) (arm PWild () (EListLit))))
(DTypeSig false "reexportLeaks" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyTuple (TyCon "UsePath") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "reexportLeaks" ((PVar "exported") (PVar "full") (PTuple (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PAs "m" (PCon "UseMember" PWild PWild (PVar "loc") PWild))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PrivilegedReexport") (EVar "n")) (EFieldAccess (EVar "full") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (EApp (EApp (EApp (EVar "privilegedCarry") (EVar "exported")) (EVar "full")) (EApp (EApp (EVar "UseGroup") (EVar "ns")) (EListLit (EVar "m"))))))) (EVar "members")))
(DFunDef false "reexportLeaks" (PWild PWild (PTuple (PCon "UseWild" PWild) PWild)) (EListLit))
(DFunDef false "reexportLeaks" ((PVar "exported") (PVar "full") (PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PrivilegedReexport") (EVar "n")) (EFieldAccess (EVar "full") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (EApp (EApp (EApp (EVar "privilegedCarry") (EVar "exported")) (EVar "full")) (EVar "path"))))
(DData Public "ResolveWalk" () ((variant "ResolveWalk" (ConNamed (field "rwAllowInternal" (TyCon "Bool")) (field "rwTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "rwClasses" (TyCon "TrustClasses")) (field "rwSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "rwPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "rwRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "rwPrelude" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "resolveModulesErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolveModulesErrors" ((PVar "rt") (PVar "pre") (PVar "known") (PVar "mods")) (EApp (EApp (EApp (EVar "resolveModulesErrorsG") (EApp (EApp (EVar "openWalk") (EVar "rt")) (EVar "pre"))) (EVar "known")) (EVar "mods")))
(DTypeSig false "resolveModulesErrorsPairsG" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "resolveModulesErrorsPairsG" ((PVar "walk") (PVar "known") (PVar "mods")) (EApp (EApp (EVar "map") (EVar "moduleErrorPair")) (EApp (EApp (EApp (EApp (EVar "resolveGraphFrom") (EVar "omEmpty")) (EVar "walk")) (EVar "known")) (EVar "mods"))))
(DTypeSig false "resolveModulesErrorsG" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolveModulesErrorsG" ((PVar "walk") (PVar "known") (PVar "mods")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "resolveModulesErrorsPairsG") (EVar "walk")) (EVar "known")) (EVar "mods"))))
(DTypeSig true "resolveModulesToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "resolveModulesToLines" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "mods")) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "resErrorSexp")) (EApp (EApp (EApp (EApp (EVar "resolveModulesErrors") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "omEmpty")) (EVar "mods")))))
(DTypeSig false "fileOfModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "fileOfModuleErrors" ((PVar "modPaths") (PTuple (PVar "mid") (PVar "errs"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "modPaths")))) (DoExpr (ETuple (EVar "file") (EVar "errs")))))
(DData Abstract "ResolvedModule" () ((variant "ResolvedModule" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "Option") (TyCon "ModuleExports")) (TyCon "NameScope")))) ())
(DData Abstract "ResolvedProgram" () ((variant "ResolvedProgram" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResolvedModule"))))) ())
(DTypeSig true "openWalk" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolveWalk"))))
(DFunDef false "openWalk" ((PVar "runtimeDecls") (PVar "preludeDecls")) (ERecordCreate "ResolveWalk" ((fa "rwAllowInternal" (EVar "True")) (fa "rwTrusted" (EListLit)) (fa "rwClasses" (EVar "noClasses")) (fa "rwSibling" (EListLit)) (fa "rwPreludeKey" (EVar "None")) (fa "rwRuntime" (EVar "runtimeDecls")) (fa "rwPrelude" (EVar "preludeDecls")))))
(DTypeSig true "keyedWalk" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "ResolveWalk")))))
(DFunDef false "keyedWalk" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "key")) (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "preludeDecls")) ((fa "rwPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "userModuleId" (TyCon "String"))
(DFunDef false "userModuleId" () (ELit (LString "__user__")))
(DTypeSig true "fileDriveName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileDriveName" ((PVar "modId")) (EIf (EBinOp "==" (EVar "modId") (EVar "preludeModuleId")) (EVar "preludeModuleId") (EVar "userModuleId")))
(DTypeSig true "resolveErrorsReport" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyFun (TyCon "Unit") (TyCon "String")) (TyCon "String"))))
(DFunDef false "resolveErrorsReport" ((PList) (PVar "clean")) (EApp (EVar "clean") (ELit LUnit)))
(DFunDef false "resolveErrorsReport" ((PVar "errs") PWild) (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "resErrorText")) (EVar "errs"))))
(DTypeSig true "resolveFile" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "resolveFile" ((PVar "walk") (PVar "name") (PVar "prog")) (EBlock (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "fileModule") (EApp (EApp (EVar "internalGuardFor") (EVar "trusted")) (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "name")))) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "name")) (EVar "prog")))))))
(DTypeSig true "resolveGraph" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ResolvedProgram"))))
(DFunDef false "resolveGraph" () (EApp (EApp (EVar "resolveGraphWithCheckedLibraries") (EListLit)) (EListLit)))
(DTypeSig true "resolveGraphWithCheckedLibraries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveGraphWithCheckedLibraries" ((PVar "libraries") (PVar "stored") (PVar "walk") (PVar "mods")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EVar "LibraryFile")))) (EVar "libraries")) (EApp (EApp (EVar "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EVar "StoredCheck")))) (EVar "stored")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "resolveGraphFrom") (EVar "checked")) (EVar "walk")) (EVar "omEmpty")) (EVar "mods"))))))
(DTypeSig false "resolveGraphFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BodyChecks")) (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResolvedModule")))))))
(DFunDef false "resolveGraphFrom" ((PVar "checked") (PVar "walk") (PVar "known0") (PVar "mods")) (ELetGroup ((lgb "subjectOf" (clause () (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "mods")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "known") (PCons (PTuple (PVar "mid") (PVar "prog")) (PVar "rest"))) (EBlock (DoLet false false (PVar "bodies") (EIf (EApp (EVar "isNonEmptyL") (EVar "rest")) (EApp (EApp (EVar "optionOr") (EVar "ReadBodies")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "checked"))) (EVar "ReadBodies"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleBodies") (EVar "bodies")) (EVar "walk")) (EApp (EVar "subjectOf") (EVar "mid"))) (EVar "known")) (EVar "mid")) (EVar "prog"))) (DoExpr (EBinOp "::" (EVar "m") (EApp (EApp (EVar "go") (EApp (EApp (EVar "knownAfter") (EVar "m")) (EVar "known"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "known0")) (EVar "mods"))))
(DTypeSig true "resolveModuleIn" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule")))))))
(DFunDef false "resolveModuleIn" () (EApp (EVar "resolveGraphModule") (EVar "False")))
(DTypeSig true "resolveGraphModule" (TyFun (TyCon "Bool") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule"))))))))
(DFunDef false "resolveGraphModule" ((PVar "checked")) (EApp (EVar "resolveModuleBodies") (EIf (EVar "checked") (EVar "LibraryFile") (EVar "ReadBodies"))))
(DData Private "BodyChecks" () ((variant "ReadBodies" (ConPos)) (variant "LibraryFile" (ConPos)) (variant "StoredCheck" (ConPos))) ())
(DTypeSig false "resolveModuleBodies" (TyFun (TyCon "BodyChecks") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule"))))))))
(DFunDef false "resolveModuleBodies" ((PVar "bodies") (PVar "walk") (PVar "subject") (PVar "known") (PVar "mid") (PVar "written")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "punImportedRecords") (EApp (EApp (EApp (EVar "importedRecordCtors") (EVar "known")) (EVar "subject")) (EVar "written"))) (EVar "written"))) (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "mid"))) (DoLet false false (PVar "filed") (EMatch (EVar "bodies") (arm (PCon "ReadBodies") () (EVar "False")) (arm (PCon "LibraryFile") () (EVar "trusted")) (arm (PCon "StoredCheck") () (EVar "True")))) (DoLet false false (PTuple (PVar "exp") (PVar "errs") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleUnder") (EBinOp "&&" (EVar "filed") (EApp (EVar "isNone") (EVar "subject")))) (EApp (EApp (EVar "internalGuardFor") (EVar "trusted")) (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "mid")))) (EVar "subject")) (EFieldAccess (EVar "walk") "rwPreludeKey")) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ResolvedModule") (EVar "mid")) (EVar "prog")) (EVar "errs")) (EApp (EVar "Some") (EVar "exp"))) (EVar "scope")))))
(DTypeSig false "importedRecordCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importedRecordCtors" ((PVar "known") (PVar "subject") (PVar "prog")) (EBlock (DoLet false false (PVar "imported") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "recordCtorsOf") (EVar "known"))) (EApp (EVar "useModuleIds") (EVar "prog"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasRecordCtors") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))) (DoExpr (EMatch (EVar "subject") (arm (PCon "Some" (PTuple PWild (PVar "own"))) () (EBinOp "++" (EApp (EVar "collectRecordNames") (EVar "own")) (EVar "imported"))) (arm (PCon "None") () (EVar "imported"))))))
(DTypeSig false "recordCtorsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recordCtorsOf" ((PVar "known") (PVar "mid")) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "aliasRecordCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasRecordCtors" ((PVar "known") (PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EApp (EApp (EVar "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EApp (EApp (EVar "recordCtorsOf") (EVar "known")) (EApp (EVar "useModId") (EVar "path")))))
(DFunDef false "aliasRecordCtors" (PWild PWild) (EListLit))
(DTypeSig true "resolveLastAgain" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "resolveLastAgain" ((PVar "walk") (PCon "ResolvedProgram" PWild PWild PWild (PVar "mods")) (PVar "decls")) (EMatch (EApp (EVar "reverseL") (EVar "mods")) (arm (PList) () (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EListLit))) (arm (PCons (PVar "lastM") (PVar "earlierRev")) () (EBlock (DoLet false false (PVar "earlier") (EApp (EVar "reverseL") (EVar "earlierRev"))) (DoLet false false (PVar "mid") (EApp (EVar "resolvedModuleId") (EVar "lastM"))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "knownAfter"))) (EVar "omEmpty")) (EVar "earlier"))) (DoLet false false (PVar "pairs") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedDecls") (EVar "m"))))) (EVar "earlier")) (EListLit (ETuple (EVar "mid") (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EBinOp "++" (EVar "earlier") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EApp (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "pairs")) (EVar "mid"))) (EVar "known")) (EVar "mid")) (EVar "decls"))))))))))
(DTypeSig true "assembleResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "ResolvedModule")) (TyCon "ResolvedProgram"))))
(DFunDef false "assembleResolved" ((PVar "walk") (PVar "mods")) (EApp (EApp (EApp (EApp (EVar "ResolvedProgram") (EFieldAccess (EVar "walk") "rwPreludeKey")) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "mods")))
(DTypeSig true "restrictResolved" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "ResolvedProgram"))))
(DFunDef false "restrictResolved" ((PVar "keep") (PCon "ResolvedProgram" (PVar "key") (PVar "rt") (PVar "core") (PVar "mods"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EVar "keep")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ResolvedProgram") (EVar "key")) (EVar "rt")) (EVar "core")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "resolvedModuleId") (EVar "m"))) (EVar "kept")))) (EVar "mods"))))))
(DTypeSig false "knownAfter" (TyFun (TyCon "ResolvedModule") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")))))
(DFunDef false "knownAfter" ((PVar "m") (PVar "known")) (EMatch (EApp (EVar "resolvedExports") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known"))) (arm (PCon "None") () (EVar "known"))))
(DTypeSig true "resolvedExportTable" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))))
(DFunDef false "resolvedExportTable" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "flip") (EVar "knownAfter"))) (EVar "omEmpty")) (EVar "mods")))
(DTypeSig true "resolvedPreludeKey" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "resolvedPreludeKey" ((PCon "ResolvedProgram" (PVar "key") PWild PWild PWild)) (EVar "key"))
(DTypeSig true "resolvedRuntime" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedRuntime" ((PCon "ResolvedProgram" PWild (PVar "rt") PWild PWild)) (EVar "rt"))
(DTypeSig true "resolvedCore" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedCore" ((PCon "ResolvedProgram" PWild PWild (PVar "core") PWild)) (EVar "core"))
(DTypeSig true "resolvedModules" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "resolvedModules" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedDecls") (EVar "m"))))) (EVar "mods")))
(DTypeSig true "resolvedErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "resolvedErrors" ((PVar "r")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "resolvedErrorsByModule") (EVar "r"))))
(DTypeSig true "resolvedErrorsByModule" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolvedErrorsByModule" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EVar "map") (EVar "moduleErrorPair")) (EVar "mods")))
(DTypeSig true "resolvedRejectedModules" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "resolvedRejectedModules" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "seen") (PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EApp (EVar "rejected") (EVar "seen")) (EVar "m")) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EVar "resolvedModuleId") (EVar "m")) (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "resolvedModuleId") (EVar "m"))) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "seen")) (EVar "rest"))))) (lgb "rejected" (clause ((PVar "seen") (PVar "m")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "resolvedModuleErrors") (EVar "m"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "useModId") (EVar "p"))) (EVar "seen")))) (EApp (EVar "usePathsOf") (EApp (EVar "resolvedDecls") (EVar "m")))))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig true "resolvedErrorsByFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolvedErrorsByFile" ((PVar "modPaths") (PVar "r")) (EApp (EApp (EVar "map") (EApp (EVar "fileOfModuleErrors") (EVar "modPaths"))) (EApp (EVar "resolvedErrorsByModule") (EVar "r"))))
(DTypeSig false "moduleErrorPair" (TyFun (TyCon "ResolvedModule") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "moduleErrorPair" ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedModuleErrors") (EVar "m"))))
(DTypeSig false "resolvedModuleId" (TyFun (TyCon "ResolvedModule") (TyCon "String")))
(DFunDef false "resolvedModuleId" ((PCon "ResolvedModule" (PVar "mid") PWild PWild PWild PWild)) (EVar "mid"))
(DTypeSig false "resolvedDecls" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedDecls" ((PCon "ResolvedModule" PWild (PVar "prog") PWild PWild PWild)) (EVar "prog"))
(DTypeSig true "resolvedModuleErrors" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "resolvedModuleErrors" ((PCon "ResolvedModule" PWild PWild (PVar "errs") PWild PWild)) (EVar "errs"))
(DTypeSig true "resolvedExports" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))
(DFunDef false "resolvedExports" ((PCon "ResolvedModule" PWild PWild PWild (PVar "exp") PWild)) (EVar "exp"))
(DTypeSig true "resolvedScopes" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "OrdMap") (TyCon "NameScope"))))
(DFunDef false "resolvedScopes" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedScope") (EVar "m"))))) (EVar "mods"))) (EVar "omEmpty")))
(DTypeSig false "resolvedScope" (TyFun (TyCon "ResolvedModule") (TyCon "NameScope")))
(DFunDef false "resolvedScope" ((PCon "ResolvedModule" PWild PWild PWild PWild (PVar "scope"))) (EVar "scope"))
(DTypeSig true "resolvedCoreScope" (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))
(DFunDef false "resolvedCoreScope" ((PAs "rp" (PCon "ResolvedProgram" PWild PWild (PVar "core") PWild))) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (ELit (LString "core"))) (EApp (EVar "programPreludeNames") (EVar "rp"))) (EVar "core")) (EListLit)))
(DTypeSig true "resolvedPreludeScope" (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "NameScope"))))
(DFunDef false "resolvedPreludeScope" ((PAs "rp" (PCon "ResolvedProgram" PWild (PVar "rt") PWild PWild)) (PVar "prelude")) (EBlock (DoLet false false (PVar "names") (EIf (EApp (EVar "isEmptyL") (EVar "prelude")) (EFieldAccess (EApp (EApp (EVar "preludeScopeOf") (EVar "rt")) (EListLit)) "psNames") (EApp (EVar "programPreludeNames") (EVar "rp")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (ELit (LString "runtime"))) (EVar "names")) (EListLit)) (EListLit)))))
(DTypeSig false "programPreludeNames" (TyFun (TyCon "ResolvedProgram") (TyCon "PreludeNames")))
(DFunDef false "programPreludeNames" ((PCon "ResolvedProgram" (PVar "key") (PVar "rt") (PVar "core") (PVar "mods"))) (EMatch (EVar "mods") (arm (PCons (PVar "m") PWild) () (EApp (EVar "scopePreludeNames") (EApp (EVar "resolvedScope") (EVar "m")))) (arm (PList) () (EFieldAccess (EApp (EApp (EApp (EVar "preludeScopeFor") (EVar "key")) (EVar "rt")) (EVar "core")) "psNames"))))
# MARK
(DUse false (UseGroup ("support" "foreign_names") ((mem "exportAliases" false) (mem "preludeAliases" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "region") ((mem "RegionSite" true) (mem "withRegion" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "letBindName" false) (mem "Loc" true) (mem "noDeclLoc" false) (mem "UseMember" true) (mem "UsePath" true) (mem "useMemberLocal" false) (mem "useMemberOrigin" false) (mem "useMemberAlias" false) (mem "qualifiedLocal" false) (mem "variantName" false) (mem "Decl" true) (mem "ExternDecl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "NameSet" false) (mem "niEmpty" false) (mem "niFromPairs" false) (mem "nsEmpty" false) (mem "nsFromNames" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "joinNl" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "filterList" false) (mem "anyList" false) (mem "dedup" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ModuleExports" true) (mem "dataRecordNames" false) (mem "effectNames" false) (mem "ctorNames" false) (mem "ifaceMethodNm" false) (mem "interfaceList" false) (mem "fieldOwnersOf" false) (mem "useModId" false) (mem "useModuleIds" false) (mem "findExports" false) (mem "isPubExp" false) (mem "pubUsesLocated" false) (mem "coreExports" false) (mem "nsFieldOwners" false) (mem "exportsIn" false) (mem "buildExports" false) (mem "withSubjectView" false) (mem "privilegedCarry" false) (mem "singleImportName" false) (mem "typeOnlyCtorRows" false) (mem "refusedAbstractCtors" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "collectRecordNames" false) (mem "punImportedRecords" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "ReexportClash" true) (mem "reexportClashes" false) (mem "NameRung" true) (mem "NameScope" false) (mem "importedSurfaces" false) (mem "PreludeNames" false) (mem "preludeBinds" false) (mem "nameScopeWith" false) (mem "preludeNamesOf" false) (mem "scopeCollisions" false) (mem "scopePreludeNames" false))))
(DUse false (UseGroup ("frontend" "resolve_builtins") ((mem "builtinNames" false) (mem "primitiveTypes" false) (mem "primitiveConstructors" false))))
(DUse false (UseGroup ("frontend" "resolve_decls") ((mem "checkDecl" false))))
(DUse false (UseGroup ("frontend" "resolve_definitions") ((mem "splitMemberErrors" false) (mem "whenL" false) (mem "dvbName" false) (mem "dupSigName" false) (mem "dbName" false) (mem "filterOutNamesIn" false) (mem "dupSignatureErrors" false) (mem "orphanSignatureErrors" false) (mem "dupValueBindingErrors" false) (mem "topClauseArityErrors" false) (mem "declClauseArityErrors" false) (mem "contiguityErrors" false) (mem "externWithBodyErrors" false) (mem "duplicateErrors" false) (mem "methodValueCollisions" false))))
(DUse false (UseGroup ("frontend" "resolve_env") ((mem "Env" true) (mem "buildFieldOwnerIndex" false))))
(DUse false (UseGroup ("frontend" "resolve_error") ((mem "ResError" true) (mem "OwnDecl" true) (mem "resErrorSexp" false) (mem "withResErrorLoc" false))))
(DUse false (UseGroup ("frontend" "resolve_error_text") ((mem "resErrorText" false) (mem "dedupResErrors" false) (mem "ppResError" false))))
(DUse false (UseGroup ("frontend" "resolve_imports") ((mem "useStubNames" false) (mem "usePathsOf" false) (mem "importedNamesMM" false) (mem "ImportAdds" true) (mem "collectImports" false) (mem "aliasAbstractCtors" false) (mem "importedIfaceMethods" false) (mem "importedEffects" false) (mem "importedModuleValueSets" false) (mem "importerSubject" false) (mem "hintPastSubject" false))))
(DUse false (UseGroup ("frontend" "resolve_origins") ((mem "aliasModuleOf" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "moduleTrusted" false) (mem "TrustClasses" true) (mem "noClasses" false) (mem "moduleClass" false) (mem "InternalGuard" true) (mem "internalGuardFor" false) (mem "openGuard" false))))
(DTypeSig false "unionSameName" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "unionSameName" ((PVar "ifaces")) (EBlock (DoLet false true (PVar "addTo") (ELam ((PVar "acc")) (ELam ((PTuple (PVar "n") (PVar "ms"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "ms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc"))))) (EVar "acc"))))) (DoLet false false (PVar "union") (EApp (EApp (EVar "omMapValues") (EBinOp "<<" (EApp (EDictApp "flatMap") (EVar "identity")) (EVar "reverseL"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "addTo")) (EVar "omEmpty")) (EVar "ifaces")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "ms"))) (ETuple (EVar "n") (EApp (EApp (EVar "optionOr") (EVar "ms")) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "union")))))) (EVar "ifaces")))))
(DTypeSig false "externNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "externNames" ((PList)) (EListLit))
(DFunDef false "externNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "externNames") (EVar "rest"))))
(DFunDef false "externNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "externNames") (EVar "rest")))
(DTypeSig false "userValueNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "userValueNames" ((PList)) (EListLit))
(DFunDef false "userValueNames" ((PCons (PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DTypeSig" PWild (PVar "n") PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true)) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DLetGroup" PWild (PVar "bs")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "bs")) (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PRec "DInterface" ((rf "methods" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "ifaceMethodNm")) (EVar "methods")) (EApp (EVar "userValueNames") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EVar "userValueNames") (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "userValueNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "userValueNames") (EVar "rest")))
(DTypeSig false "importedNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedNames" ((PList)) (EListLit))
(DFunDef false "importedNames" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBinOp "++" (EApp (EVar "useImportNames") (EVar "path")) (EApp (EVar "importedNames") (EVar "rest"))))
(DFunDef false "importedNames" ((PCons PWild (PVar "rest"))) (EApp (EVar "importedNames") (EVar "rest")))
(DTypeSig false "useImportNames" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "useImportNames" ((PVar "path")) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EListLit) (EApp (EVar "useStubNames") (EVar "path"))))
(DTypeSig false "coreAliasNames" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EFieldAccess (EVar "exp") "expValues")))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "coreMemberName") (EVar "exp"))) (EVar "ms")))
(DFunDef false "coreAliasNames" ((PVar "exp") (PCon "UseName" (PVar "ns"))) (EMatch (EApp (EVar "singleImportName") (EVar "ns")) (arm (PCon "Some" (PVar "n")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EVar "n"))))) (EListLit (EVar "n"))) (arm PWild () (EListLit))))
(DFunDef false "coreAliasNames" (PWild (PCon "UseWild" PWild)) (EListLit))
(DTypeSig false "coreMemberName" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "UseMember") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreMemberName" ((PVar "exp") (PVar "m")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPubExp") (EVar "exp")) (EApp (EVar "useMemberOrigin") (EVar "m")))) (EListLit (EApp (EVar "useMemberLocal") (EVar "m"))) (EIf (EApp (EApp (EVar "contains") (EApp (EVar "useMemberOrigin") (EVar "m"))) (EFieldAccess (EVar "exp") "expValues")) (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "local")) (EListLit (EVar "local")))) (EApp (EVar "useMemberAlias") (EVar "m"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "coreAliasImports" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "coreAliasImports" ((PVar "exp") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "coreAliasNames") (EVar "exp"))) (EApp (EVar "coreUsePaths") (EVar "prog"))))
(DTypeSig false "coreUsePaths" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "UsePath"))))
(DFunDef false "coreUsePaths" ((PVar "prog")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EBinOp "==" (EApp (EVar "useModId") (EVar "p")) (ELit (LString "core"))))) (EApp (EVar "usePathsOf") (EVar "prog"))))
(DTypeSig true "buildEnv" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "InternalGuard") (TyCon "Env"))))))))
(DFunDef false "buildEnv" ((PVar "modId") (PVar "scope") (PVar "runtimeDecls") (PVar "coreExp") (PVar "prog") (PCon "InternalGuard" (PVar "cls") (PVar "guardedNames"))) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "pTypes") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expTypes"))) (DoLet false false (PVar "pCtors") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expCtors"))) (DoLet false false (PVar "pIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expIfaceMethods"))) (DoLet false false (PVar "pValues") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EVar "coreExp") "expValues"))) (DoLet false false (PVar "pFieldOwners") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "coreExp")))) (DoLet false false (PVar "owners") (EBinOp "++" (EApp (EApp (EVar "ownedBy") (ELit (LString "core"))) (EVar "pFieldOwners")) (EApp (EApp (EVar "ownedBy") (ELit (LString ""))) (EApp (EVar "fieldOwnersOf") (EVar "prog"))))) (DoLet false false (PVar "ownValues") (EApp (EVar "userValueNames") (EVar "prog"))) (DoLet false false (PVar "uIfaces") (EApp (EVar "interfaceList") (EVar "prog"))) (DoLet false false (PVar "imported") (EBinOp "++" (EApp (EVar "importedNames") (EVar "prog")) (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "coreAliasImports") (EVar "coreExp")) (EVar "prog"))))) (DoLet false false (PVar "valuesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EVar "externNames") (EVar "runtimeDecls")) (EVar "pValues")) (EVar "ownValues")) (EVar "imported")))) (DoLet false false (PVar "typesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "primitiveTypes") (EVar "pTypes")) (EApp (EVar "dataRecordNames") (EVar "prog"))) (EVar "imported")))) (DoLet false false (PVar "ctorsM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EVar "primitiveConstructors") (EVar "pCtors")) (EApp (EVar "ctorNames") (EVar "prog"))))) (DoLet false false (PVar "importedM") (EApp (EVar "nsFromNames") (EVar "imported"))) (DoLet false false (PVar "ownM") (EApp (EVar "nsFromNames") (EVar "ownValues"))) (DoExpr (ERecordCreate "Env" ((fa "values" (EVar "valuesM")) (fa "types" (EVar "typesM")) (fa "ctors" (EVar "ctorsM")) (fa "preludeValues" (EVar "nsEmpty")) (fa "preludeTypes" (EVar "nsEmpty")) (fa "preludeCtors" (EVar "nsEmpty")) (fa "fieldOwnersIdx" (EApp (EVar "buildFieldOwnerIndex") (EVar "owners"))) (fa "interfaces" (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pIfaces")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "uIfaces")))) (EVar "omEmpty"))) (fa "ifaceMethods" (EBinOp "++" (EVar "pIfaces") (EApp (EVar "unionSameName") (EVar "uIfaces")))) (fa "effects" (EApp (EVar "effectNames") (EVar "prog"))) (fa "imported" (EVar "importedM")) (fa "importedModuleValues" (EListLit)) (fa "aliasModules" (EApp (EApp (EDictApp "flatMap") (EVar "aliasModuleOf")) (EApp (EVar "usePathsOf") (EVar "prog")))) (fa "bareScope" (EVar "scope")) (fa "exportsOf" (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExp")) (EVar "None")))) (fa "aliasAbstractCtor" (EVar "niEmpty")) (fa "typeOnlyCtorTable" (EVar "niEmpty")) (fa "refusedCtors" (EVar "nsEmpty")) (fa "internalGuard" (EApp (EVar "nsFromNames") (EVar "guardedNames"))) (fa "internalClass" (EVar "cls")) (fa "sugValuesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugTypesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugCtorsMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "localValues" (EVar "ownM")))))))
(DTypeSig false "ownedBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "ownedBy" ((PVar "m") (PVar "pairs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "fst") (EVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EVar "m"))))) (EVar "pairs")))
(DTypeSig false "buildErrors" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "buildErrors" ((PVar "modId") (PVar "scope") (PVar "preludeDecls") (PVar "coreExp") (PVar "prog")) (EBlock (DoLet false false (PVar "dupValErrs") (EApp (EVar "dupValueBindingErrors") (EVar "prog"))) (DoLet false false (PVar "nullaryDupNames") (EApp (EApp (EMethodRef "map") (EVar "dvbName")) (EVar "dupValErrs"))) (DoLet false false (PVar "sigDups") (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "nullaryDupNames")) (EVar "dupSigName")) (EApp (EVar "dupSignatureErrors") (EVar "prog")))) (DoLet false false (PVar "sigDupNames") (EApp (EApp (EMethodRef "map") (EVar "dupSigName")) (EVar "sigDups"))) (DoLet false false (PVar "contigErrs") (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "sigDupNames")) (EVar "dbName")) (EApp (EVar "contiguityErrors") (EVar "prog")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "externWithBodyErrors") (EApp (EVar "externNames") (EVar "prog"))) (EVar "prog")) (EApp (EApp (EApp (EVar "duplicateErrors") (EVar "modId")) (EVar "preludeDecls")) (EVar "prog"))) (EApp (EApp (EVar "methodValueCollisions") (EVar "scope")) (EVar "prog"))) (EApp (EApp (EVar "coreUseErrors") (EVar "coreExp")) (EVar "prog"))) (EVar "sigDups")) (EApp (EVar "orphanSignatureErrors") (EVar "prog"))) (EVar "contigErrs")) (EApp (EApp (EDictApp "flatMap") (EVar "splitMemberErrors")) (EVar "prog"))) (EVar "dupValErrs")) (EApp (EApp (EApp (EVar "filterOutNamesIn") (EVar "nullaryDupNames")) (EVar "dvbName")) (EApp (EVar "topClauseArityErrors") (EVar "prog")))) (EApp (EApp (EDictApp "flatMap") (EVar "declClauseArityErrors")) (EVar "prog"))))))
(DTypeSig false "coreUseErrors" (TyFun (TyCon "ModuleExports") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "coreUseErrors" ((PVar "coreExp") (PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "coreUseErrorsOf") (EVar "coreExp"))) (EVar "prog")))
(DTypeSig false "coreUseErrorsOf" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "coreUseErrorsOf" ((PVar "coreExp") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "coreUseErrorsOf") (EVar "coreExp")) (EVar "d")))
(DFunDef false "coreUseErrorsOf" ((PVar "coreExp") (PCon "DUse" PWild (PVar "path") (PVar "loc"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (ELit (LString "core"))) (EBlock (DoLet false false (PTuple PWild (PVar "errs")) (EApp (EApp (EApp (EVar "importedNamesMM") (ELam (PWild) (EVar "None"))) (EVar "path")) (EVar "coreExp"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "withResErrorLoc") (EVar "loc"))) (EVar "errs")))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "coreUseErrorsOf" (PWild PWild) (EListLit))
(DTypeSig true "resolveProgram" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolveProgram" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "resolveProgramG2") (EVar "openGuard")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "prog")))
(DTypeSig true "resolveProgramG2" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolveProgramG2" ((PVar "internalGuard") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EVar "resolvedModuleErrors") (EApp (EApp (EApp (EApp (EApp (EVar "fileModule") (EVar "internalGuard")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "userModuleId")) (EVar "prog"))))
(DTypeSig false "fileModule" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule")))))))
(DFunDef false "fileModule" ((PVar "internalGuard") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "name") (PVar "prog")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "resolve")))) (DoLet false false (PVar "coreExp") (EApp (EVar "coreExports") (EVar "preludeDecls"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "omFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls"))) (EVar "omEmpty"))) (DoLet false false (PVar "surfaces") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "importedSurfaces") (ELam ((PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EVar "coreExp")) (EVar "None"))))) (EVar "prog"))) (DoLet false false (PVar "prelude") (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "externs")) (EVar "builtinNames")) (EVar "coreExp"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "name")) (EVar "prelude")) (EVar "prog")) (EVar "surfaces"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEnv") (EVar "name")) (EVar "scope")) (EVar "runtimeDecls")) (EVar "coreExp")) (EVar "prog")) (EVar "internalGuard"))) (DoLet false false (PVar "errs") (EApp (EVar "dedupResErrors") (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "buildErrors") (EVar "name")) (EVar "scope")) (EVar "preludeDecls")) (EVar "coreExp")) (EVar "prog")) (EApp (EApp (EVar "importOwnNameErrors") (EVar "prog")) (EVar "scope"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkDecl") (EVar "env"))) (EVar "prog"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ResolvedModule") (EVar "name")) (EVar "prog")) (EVar "errs")) (EVar "None")) (EVar "scope")))))
(DTypeSig true "resolveToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))))
(DFunDef false "resolveToLines" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "prog")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "ppResError")) (EApp (EApp (EApp (EVar "resolveProgram") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "prog")))))
(DTypeSig true "singleFileImportErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "singleFileImportErrors" ((PList)) (EListLit))
(DFunDef false "singleFileImportErrors" ((PCons (PCon "DUse" PWild (PVar "path") PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "mid") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EBinOp "==" (EVar "mid") (ELit (LString "")))) (EApp (EVar "singleFileImportErrors") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "UnknownModule") (EVar "mid")) (EVar "None")) (EApp (EVar "singleFileImportErrors") (EVar "rest")))))))
(DFunDef false "singleFileImportErrors" ((PCons PWild (PVar "rest"))) (EApp (EVar "singleFileImportErrors") (EVar "rest")))
(DData Private "PreludeScope" () ((variant "PreludeScope" (ConNamed (field "psValuesM" (TyCon "NameSet")) (field "psTypesM" (TyCon "NameSet")) (field "psCtorsM" (TyCon "NameSet")) (field "psExternsM" (TyCon "NameSet")) (field "psFieldOwners" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))) (field "psCoreExports" (TyCon "ModuleExports")) (field "psNames" (TyCon "PreludeNames"))))) ())
(DTypeSig false "preludeScopeMemoRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeMemoRef" () (EApp (EVar "Ref") (EVar "None")))
(DTypeSig false "preludeScopeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope"))))
(DFunDef false "preludeScopeOf" ((PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoLet false false (PVar "coreExp") (EApp (EVar "coreExports") (EVar "preludeDecls"))) (DoLet false false (PVar "externsM") (EApp (EApp (EVar "omFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "PreludeScope" ((fa "psValuesM" (EApp (EVar "nsFromNames") (EBinOp "++" (EApp (EVar "externNames") (EVar "runtimeDecls")) (EFieldAccess (EVar "coreExp") "expValues")))) (fa "psTypesM" (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "primitiveTypes") (EFieldAccess (EVar "coreExp") "expTypes")))) (fa "psCtorsM" (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "primitiveConstructors") (EFieldAccess (EVar "coreExp") "expCtors")))) (fa "psExternsM" (EApp (EVar "nsFromNames") (EApp (EVar "externNames") (EVar "runtimeDecls")))) (fa "psFieldOwners" (EApp (EApp (EVar "ownedBy") (ELit (LString "core"))) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "coreExp")))) (fa "psCoreExports" (EVar "coreExp")) (fa "psNames" (EApp (EApp (EApp (EVar "preludeNamesOf") (EVar "externsM")) (EVar "builtinNames")) (EVar "coreExp"))))))))
(DTypeSig false "preludeScopeFor" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeFor" ((PCon "None") (PVar "runtimeDecls") (PVar "preludeDecls")) (EApp (EApp (EVar "preludeScopeOf") (EVar "runtimeDecls")) (EVar "preludeDecls")))
(DFunDef false "preludeScopeFor" ((PCon "Some" (PVar "k")) (PVar "runtimeDecls") (PVar "preludeDecls")) (EMatch (EUnOp "!" (EVar "preludeScopeMemoRef")) (arm (PCon "Some" (PVar "entry")) () (EIf (EBinOp "==" (EApp (EVar "fst") (EVar "entry")) (EVar "k")) (EApp (EVar "snd") (EVar "entry")) (EApp (EApp (EApp (EVar "preludeScopeStore") (EVar "k")) (EVar "runtimeDecls")) (EVar "preludeDecls")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "preludeScopeStore") (EVar "k")) (EVar "runtimeDecls")) (EVar "preludeDecls")))))
(DTypeSig false "preludeScopeStore" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeScope")))))
(DFunDef false "preludeScopeStore" ((PVar "k") (PVar "runtimeDecls") (PVar "preludeDecls")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "preludeScopeOf") (EVar "runtimeDecls")) (EVar "preludeDecls"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "preludeScopeMemoRef")) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "ps"))))) (DoExpr (EVar "ps"))))
(DTypeSig false "buildEnvMM" (TyFun (TyCon "String") (TyFun (TyCon "NameScope") (TyFun (TyCon "PreludeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "ImportAdds") (TyFun (TyCon "InternalGuard") (TyCon "Env")))))))))
(DFunDef false "buildEnvMM" ((PVar "modId") (PVar "scope") (PVar "ps") (PVar "known") (PVar "prog") (PVar "adds") (PCon "InternalGuard" (PVar "cls") (PVar "guardedNames"))) (EBlock (DoLet false false (PVar "seed") (EBinOp "/=" (EVar "modId") (EVar "preludeModuleId"))) (DoLet false false (PVar "pIfaces") (EApp (EApp (EVar "whenL") (EVar "seed")) (EFieldAccess (EFieldAccess (EVar "ps") "psCoreExports") "expIfaceMethods"))) (DoLet false false (PVar "uIfaces") (EApp (EVar "interfaceList") (EVar "prog"))) (DoLet false false (PVar "owners") (EBinOp "++" (EApp (EApp (EVar "ownedBy") (ELit (LString ""))) (EApp (EVar "fieldOwnersOf") (EVar "prog"))) (EFieldAccess (EVar "adds") "iaFieldOwners"))) (DoLet false false (PVar "ownValues") (EApp (EVar "userValueNames") (EVar "prog"))) (DoLet false false (PVar "baseIfaces") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pIfaces")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "uIfaces"))) (EFieldAccess (EVar "adds") "iaIfaces"))) (DoLet false false (PVar "impIfaceMethods") (EApp (EApp (EVar "importedIfaceMethods") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "impEffects") (EApp (EApp (EVar "importedEffects") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "impModValues") (EApp (EApp (EVar "importedModuleValueSets") (EVar "known")) (EVar "prog"))) (DoLet false false (PVar "valuesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EVar "ownValues") (EFieldAccess (EVar "adds") "iaValues")))) (DoLet false false (PVar "ctorsM") (EApp (EVar "nsFromNames") (EBinOp "++" (EApp (EVar "ctorNames") (EVar "prog")) (EFieldAccess (EVar "adds") "iaCtors")))) (DoLet false false (PVar "coreAliased") (EApp (EApp (EVar "whenL") (EVar "seed")) (EApp (EApp (EVar "coreAliasImports") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "prog")))) (DoLet false false (PVar "importedM") (EApp (EVar "nsFromNames") (EBinOp "++" (EFieldAccess (EVar "adds") "iaImported") (EVar "coreAliased")))) (DoLet false false (PVar "typesM") (EApp (EVar "nsFromNames") (EBinOp "++" (EBinOp "++" (EApp (EVar "dataRecordNames") (EVar "prog")) (EFieldAccess (EVar "adds") "iaTypes")) (EVar "coreAliased")))) (DoLet false false (PVar "ownM") (EApp (EVar "nsFromNames") (EVar "ownValues"))) (DoExpr (ERecordCreate "Env" ((fa "values" (EVar "valuesM")) (fa "types" (EVar "typesM")) (fa "ctors" (EVar "ctorsM")) (fa "preludeValues" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psValuesM") (EFieldAccess (EVar "ps") "psExternsM"))) (fa "preludeTypes" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psTypesM") (EApp (EVar "nsFromNames") (EVar "primitiveTypes")))) (fa "preludeCtors" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psCtorsM") (EApp (EVar "nsFromNames") (EVar "primitiveConstructors")))) (fa "fieldOwnersIdx" (EApp (EVar "buildFieldOwnerIndex") (EBinOp "++" (EIf (EVar "seed") (EFieldAccess (EVar "ps") "psFieldOwners") (EListLit)) (EVar "owners")))) (fa "interfaces" (EApp (EApp (EVar "omFromNames") (EVar "baseIfaces")) (EVar "omEmpty"))) (fa "ifaceMethods" (EBinOp "++" (EBinOp "++" (EVar "pIfaces") (EApp (EVar "unionSameName") (EVar "uIfaces"))) (EVar "impIfaceMethods"))) (fa "effects" (EBinOp "++" (EApp (EVar "effectNames") (EVar "prog")) (EVar "impEffects"))) (fa "imported" (EVar "importedM")) (fa "importedModuleValues" (EVar "impModValues")) (fa "aliasModules" (EApp (EApp (EDictApp "flatMap") (EVar "aliasModuleOf")) (EApp (EVar "usePathsOf") (EVar "prog")))) (fa "bareScope" (EVar "scope")) (fa "exportsOf" (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "known"))) (fa "aliasAbstractCtor" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "aliasAbstractCtors") (EVar "known")) (EVar "prog"))))) (fa "typeOnlyCtorTable" (EApp (EVar "niFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "typeOnlyCtorRows") (EVar "known")) (EVar "prog"))))) (fa "refusedCtors" (EApp (EVar "nsFromNames") (EApp (EApp (EVar "refusedAbstractCtors") (EVar "known")) (EVar "prog")))) (fa "internalGuard" (EApp (EVar "nsFromNames") (EVar "guardedNames"))) (fa "internalClass" (EVar "cls")) (fa "sugValuesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugTypesMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "sugCtorsMemo" (EApp (EVar "Ref") (EVar "None"))) (fa "localValues" (EVar "ownM")))))))
(DTypeSig false "surfaceOfModule" (TyFun (TyCon "PreludeScope") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))))
(DFunDef false "surfaceOfModule" ((PVar "ps") (PVar "known") (PVar "mid")) (EIf (EBinOp "==" (EVar "mid") (ELit (LString "core"))) (EApp (EVar "Some") (EFieldAccess (EVar "ps") "psCoreExports")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "importOwnNameErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "NameScope") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "importOwnNameErrors" ((PVar "prog") (PVar "scope")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "ncRungs") (arm (PTuple (PCon "RungOwn") (PCon "RungExplicit")) () (EListLit (EApp (EApp (EApp (EVar "ImportOwnName") (EFieldAccess (EVar "c") "ncName")) (EFieldAccess (EVar "c") "ncLoc")) (EApp (EApp (EVar "firstOwnDecl") (EFieldAccess (EVar "c") "ncName")) (EVar "prog"))))) (arm PWild () (EListLit))))) (EApp (EVar "scopeCollisions") (EVar "scope"))))
(DTypeSig false "duplicateReexport" (TyFun (TyCon "ReexportClash") (TyCon "ResError")))
(DFunDef false "duplicateReexport" ((PVar "c")) (EApp (EApp (EApp (EApp (EVar "DuplicateReexport") (EFieldAccess (EVar "c") "rcName")) (EFieldAccess (EVar "c") "rcFirst")) (EFieldAccess (EVar "c") "rcSecond")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "rcLoc"))))
(DTypeSig false "firstOwnDecl" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "OwnDecl")))))
(DFunDef false "firstOwnDecl" (PWild (PList)) (EVar "None"))
(DFunDef false "firstOwnDecl" ((PVar "name") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EApp (EVar "ownDeclOf") (EVar "name")) (EVar "d")) (arm (PCon "Some" (PVar "found")) () (EApp (EVar "Some") (EVar "found"))) (arm (PCon "None") () (EApp (EApp (EVar "firstOwnDecl") (EVar "name")) (EVar "rest")))))
(DTypeSig false "ownDeclOf" (TyFun (TyCon "String") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "OwnDecl")))))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "ownDeclOf") (EVar "name")) (EVar "d")))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DTypeSig" PWild (PVar "n") PWild (PVar "l"))) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "OwnValue")) (EApp (EVar "spannedLine") (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ownDeclOf" ((PVar "name") (PCon "DFunDef" PWild (PVar "n") PWild PWild (PVar "l") PWild)) (EIf (EBinOp "==" (EVar "n") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "OwnValue")) (EApp (EVar "spannedLine") (EVar "l"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "ownDeclOf" ((PVar "name") (PRec "DData" ((rf "dataName" None) (rf "dataCtors" None) (rf "dataNameLoc" (PCon "Some" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) false)) (EIf (EBinOp "==" (EVar "dataName") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "OwnType") (EVar "line"))) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "variantName") (EVar "v")) (EVar "name")))) (EVar "dataCtors")) (EApp (EVar "Some") (EApp (EApp (EVar "OwnCtorOf") (EVar "dataName")) (EVar "line"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "ownDeclOf" (PWild PWild) (EVar "None"))
(DTypeSig false "spannedLine" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "spannedLine" ((PAs "l" (PCon "Loc" PWild (PVar "line") PWild PWild PWild))) (EIf (EBinOp "==" (EVar "l") (EVar "noDeclLoc")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "Some") (EVar "line")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "resolveModule" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")))))))))
(DFunDef false "resolveModule" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "known") (PVar "modId") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "exp") (PVar "errs") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleG") (EVar "openGuard")) (EVar "None")) (EVar "None")) (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "known")) (EVar "modId")) (EVar "prog"))) (DoExpr (ETuple (EVar "exp") (EVar "errs")))))
(DTypeSig true "resolveModuleG" (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "NameScope")))))))))))
(DFunDef false "resolveModuleG" () (EApp (EVar "resolveModuleUnder") (EVar "False")))
(DTypeSig false "preludeNameImport" (TyFun (TyCon "PreludeNames") (TyFun (TyCon "ResError") (TyCon "ResError"))))
(DFunDef false "preludeNameImport" ((PVar "prelude") (PAs "e" (PCon "PrivateNameAccess" (PVar "n") (PVar "m") (PVar "loc") (PVar "sug")))) (EIf (EApp (EApp (EVar "preludeBinds") (EVar "prelude")) (EVar "n")) (EApp (EApp (EApp (EVar "PreludeNameImport") (EVar "n")) (EVar "m")) (EVar "loc")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "row")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "n")) (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "snd") (EVar "row"))) (EVar "sug"))))) (EApp (EVar "exportAliases") (EVar "m"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "preludeAliases")) (arm (PCon "Some" (PVar "meant")) ((GBool (EApp (EApp (EVar "preludeBinds") (EVar "prelude")) (EVar "meant")))) (EApp (EApp (EApp (EApp (EVar "PreludeNameMeant") (EVar "n")) (EVar "meant")) (EVar "m")) (EVar "loc"))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "preludeNameImport" (PWild (PVar "e")) (EVar "e"))
(DTypeSig false "resolveModuleUnder" (TyFun (TyCon "Bool") (TyFun (TyCon "InternalGuard") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyCon "ModuleExports") (TyApp (TyCon "List") (TyCon "ResError")) (TyCon "NameScope"))))))))))))
(DFunDef false "resolveModuleUnder" ((PVar "checked") (PVar "internalGuard") (PVar "subject") (PVar "preludeKey") (PVar "runtimeDecls") (PVar "preludeDecls") (PVar "known") (PVar "modId") (PVar "prog")) (EBlock (DoLet false true (PVar "body") (ELam (PWild) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "resolve")))) (DoLet false false (PVar "ps") (EApp (EApp (EApp (EVar "preludeScopeFor") (EVar "preludeKey")) (EVar "runtimeDecls")) (EVar "preludeDecls"))) (DoLet false false (PVar "seen") (EApp (EApp (EApp (EVar "withSubjectView") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "known")) (EVar "subject"))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (EVar "modId")) (EFieldAccess (EVar "ps") "psNames")) (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "importedSurfaces") (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "seen")))) (EVar "prog")))) (DoLet false false (PVar "adds") (EApp (EApp (EVar "collectImports") (EVar "seen")) (EVar "prog"))) (DoLet false false (PVar "importErrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EApp (EVar "preludeNameImport") (EFieldAccess (EVar "ps") "psNames"))) (EFieldAccess (EVar "adds") "iaErrors")) (EApp (EApp (EVar "importOwnNameErrors") (EVar "prog")) (EVar "scope"))) (EApp (EApp (EMethodRef "map") (EVar "duplicateReexport")) (EApp (EApp (EVar "reexportClashes") (EApp (EApp (EVar "surfaceOfModule") (EVar "ps")) (EVar "known"))) (EVar "prog")))) (EApp (EApp (EApp (EApp (EVar "privilegedReexportErrors") (EVar "known")) (EVar "seen")) (EVar "subject")) (EVar "prog")))) (DoLet false false (PVar "errors") (EIf (EVar "checked") (EVar "importErrs") (EBlock (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEnvMM") (EVar "modId")) (EVar "scope")) (EVar "ps")) (EVar "seen")) (EVar "prog")) (EVar "adds")) (EVar "internalGuard"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "buildErrors") (EVar "modId")) (EVar "scope")) (EVar "preludeDecls")) (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "prog")) (EVar "importErrs")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "checkDecl") (EVar "env"))) (EVar "prog"))))))) (DoLet false false (PVar "errs") (EApp (EVar "dedupResErrors") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EApp (EApp (EVar "hintPastSubject") (EVar "known")) (EVar "subject")) (EApp (EApp (EVar "privateAmbiguity") (EVar "known")) (EVar "subject")))) (EVar "errors")))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "buildExports") (EFieldAccess (EVar "ps") "psCoreExports")) (EVar "known")) (EVar "modId")) (EVar "prog")) (EVar "errs") (EVar "scope")))))) (DoExpr (EApp (EApp (EVar "withRegion") (EVar "ResolveModule")) (EVar "body")))))
(DTypeSig false "privateAmbiguity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ResError") (TyCon "ResError")))))
(DFunDef false "privateAmbiguity" ((PVar "known") (PCon "Some" (PTuple (PVar "subj") PWild)) (PAs "e" (PCon "AmbiguousOccurrence" (PVar "n") (PVar "mods") PWild (PVar "loc")))) (EMatch (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "known")) (arm (PCon "Some" (PVar "exported")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "subj")) (EVar "mods")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "exported") "expValues")))) (EApp (EApp (EApp (EApp (EVar "AmbiguousPrivateOccurrence") (EVar "n")) (EVar "subj")) (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "subj")))) (EApp (EVar "dedup") (EVar "mods")))) (EVar "loc")) (EVar "e"))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "privateAmbiguity" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "privilegedReexportErrors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "privilegedReexportErrors" (PWild PWild (PCon "None") PWild) (EListLit))
(DFunDef false "privilegedReexportErrors" ((PVar "known") (PVar "seen") (PCon "Some" (PTuple (PVar "subj") PWild)) (PVar "prog")) (EMatch (ETuple (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "known")) (EApp (EApp (EVar "findExports") (EVar "subj")) (EVar "seen"))) (arm (PTuple (PCon "Some" (PVar "exported")) (PCon "Some" (PVar "full"))) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "reexportLeaks") (EVar "exported")) (EVar "full"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "useModId") (EApp (EVar "fst") (EVar "u"))) (EVar "subj")))) (EApp (EVar "pubUsesLocated") (EVar "prog"))))) (arm PWild () (EListLit))))
(DTypeSig false "reexportLeaks" (TyFun (TyCon "ModuleExports") (TyFun (TyCon "ModuleExports") (TyFun (TyTuple (TyCon "UsePath") (TyCon "Loc")) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "reexportLeaks" ((PVar "exported") (PVar "full") (PTuple (PCon "UseGroup" (PVar "ns") (PVar "members")) PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PAs "m" (PCon "UseMember" PWild PWild (PVar "loc") PWild))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PrivilegedReexport") (EVar "n")) (EFieldAccess (EVar "full") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (EApp (EApp (EApp (EVar "privilegedCarry") (EVar "exported")) (EVar "full")) (EApp (EApp (EVar "UseGroup") (EVar "ns")) (EListLit (EVar "m"))))))) (EVar "members")))
(DFunDef false "reexportLeaks" (PWild PWild (PTuple (PCon "UseWild" PWild) PWild)) (EListLit))
(DFunDef false "reexportLeaks" ((PVar "exported") (PVar "full") (PTuple (PVar "path") (PVar "loc"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PrivilegedReexport") (EVar "n")) (EFieldAccess (EVar "full") "modId")) (EApp (EVar "Some") (EVar "loc"))))) (EApp (EApp (EApp (EVar "privilegedCarry") (EVar "exported")) (EVar "full")) (EVar "path"))))
(DData Public "ResolveWalk" () ((variant "ResolveWalk" (ConNamed (field "rwAllowInternal" (TyCon "Bool")) (field "rwTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "rwClasses" (TyCon "TrustClasses")) (field "rwSibling" (TyApp (TyCon "List") (TyCon "SiblingPair"))) (field "rwPreludeKey" (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))) (field "rwRuntime" (TyApp (TyCon "List") (TyCon "Decl"))) (field "rwPrelude" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "resolveModulesErrors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolveModulesErrors" ((PVar "rt") (PVar "pre") (PVar "known") (PVar "mods")) (EApp (EApp (EApp (EVar "resolveModulesErrorsG") (EApp (EApp (EVar "openWalk") (EVar "rt")) (EVar "pre"))) (EVar "known")) (EVar "mods")))
(DTypeSig false "resolveModulesErrorsPairsG" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))))
(DFunDef false "resolveModulesErrorsPairsG" ((PVar "walk") (PVar "known") (PVar "mods")) (EApp (EApp (EMethodRef "map") (EVar "moduleErrorPair")) (EApp (EApp (EApp (EApp (EVar "resolveGraphFrom") (EVar "omEmpty")) (EVar "walk")) (EVar "known")) (EVar "mods"))))
(DTypeSig false "resolveModulesErrorsG" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolveModulesErrorsG" ((PVar "walk") (PVar "known") (PVar "mods")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EApp (EApp (EVar "resolveModulesErrorsPairsG") (EVar "walk")) (EVar "known")) (EVar "mods"))))
(DTypeSig true "resolveModulesToLines" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))))
(DFunDef false "resolveModulesToLines" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "mods")) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "resErrorSexp")) (EApp (EApp (EApp (EApp (EVar "resolveModulesErrors") (EVar "runtimeDecls")) (EVar "preludeDecls")) (EVar "omEmpty")) (EVar "mods")))))
(DTypeSig false "fileOfModuleErrors" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "fileOfModuleErrors" ((PVar "modPaths") (PTuple (PVar "mid") (PVar "errs"))) (EBlock (DoLet false false (PVar "file") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lookupAssoc") (EVar "mid")) (EVar "modPaths")))) (DoExpr (ETuple (EVar "file") (EVar "errs")))))
(DData Abstract "ResolvedModule" () ((variant "ResolvedModule" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResError")) (TyApp (TyCon "Option") (TyCon "ModuleExports")) (TyCon "NameScope")))) ())
(DData Abstract "ResolvedProgram" () ((variant "ResolvedProgram" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ResolvedModule"))))) ())
(DTypeSig true "openWalk" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolveWalk"))))
(DFunDef false "openWalk" ((PVar "runtimeDecls") (PVar "preludeDecls")) (ERecordCreate "ResolveWalk" ((fa "rwAllowInternal" (EVar "True")) (fa "rwTrusted" (EListLit)) (fa "rwClasses" (EVar "noClasses")) (fa "rwSibling" (EListLit)) (fa "rwPreludeKey" (EVar "None")) (fa "rwRuntime" (EVar "runtimeDecls")) (fa "rwPrelude" (EVar "preludeDecls")))))
(DTypeSig true "keyedWalk" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "ResolveWalk")))))
(DFunDef false "keyedWalk" ((PVar "runtimeDecls") (PVar "preludeDecls") (PVar "key")) (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtimeDecls")) (EVar "preludeDecls")) ((fa "rwPreludeKey" (EApp (EVar "Some") (EVar "key"))))))
(DTypeSig true "userModuleId" (TyCon "String"))
(DFunDef false "userModuleId" () (ELit (LString "__user__")))
(DTypeSig true "fileDriveName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileDriveName" ((PVar "modId")) (EIf (EBinOp "==" (EVar "modId") (EVar "preludeModuleId")) (EVar "preludeModuleId") (EVar "userModuleId")))
(DTypeSig true "resolveErrorsReport" (TyFun (TyApp (TyCon "List") (TyCon "ResError")) (TyFun (TyFun (TyCon "Unit") (TyCon "String")) (TyCon "String"))))
(DFunDef false "resolveErrorsReport" ((PList) (PVar "clean")) (EApp (EVar "clean") (ELit LUnit)))
(DFunDef false "resolveErrorsReport" ((PVar "errs") PWild) (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "resErrorText")) (EVar "errs"))))
(DTypeSig true "resolveFile" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "resolveFile" ((PVar "walk") (PVar "name") (PVar "prog")) (EBlock (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "fileModule") (EApp (EApp (EVar "internalGuardFor") (EVar "trusted")) (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "name")))) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "name")) (EVar "prog")))))))
(DTypeSig true "resolveGraph" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ResolvedProgram"))))
(DFunDef false "resolveGraph" () (EApp (EApp (EVar "resolveGraphWithCheckedLibraries") (EListLit)) (EListLit)))
(DTypeSig true "resolveGraphWithCheckedLibraries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "ResolvedProgram"))))))
(DFunDef false "resolveGraphWithCheckedLibraries" ((PVar "libraries") (PVar "stored") (PVar "walk") (PVar "mods")) (EBlock (DoLet false false (PVar "checked") (EApp (EApp (EVar "omFromPairs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EVar "LibraryFile")))) (EVar "libraries")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mid")) (ETuple (EVar "mid") (EVar "StoredCheck")))) (EVar "stored")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EApp (EApp (EApp (EApp (EVar "resolveGraphFrom") (EVar "checked")) (EVar "walk")) (EVar "omEmpty")) (EVar "mods"))))))
(DTypeSig false "resolveGraphFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "BodyChecks")) (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "ResolvedModule")))))))
(DFunDef false "resolveGraphFrom" ((PVar "checked") (PVar "walk") (PVar "known0") (PVar "mods")) (ELetGroup ((lgb "subjectOf" (clause () (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "mods")))) (lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "known") (PCons (PTuple (PVar "mid") (PVar "prog")) (PVar "rest"))) (EBlock (DoLet false false (PVar "bodies") (EIf (EApp (EVar "isNonEmptyL") (EVar "rest")) (EApp (EApp (EVar "optionOr") (EVar "ReadBodies")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "checked"))) (EVar "ReadBodies"))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleBodies") (EVar "bodies")) (EVar "walk")) (EApp (EVar "subjectOf") (EVar "mid"))) (EVar "known")) (EVar "mid")) (EVar "prog"))) (DoExpr (EBinOp "::" (EVar "m") (EApp (EApp (EVar "go") (EApp (EApp (EVar "knownAfter") (EVar "m")) (EVar "known"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "known0")) (EVar "mods"))))
(DTypeSig true "resolveModuleIn" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule")))))))
(DFunDef false "resolveModuleIn" () (EApp (EVar "resolveGraphModule") (EVar "False")))
(DTypeSig true "resolveGraphModule" (TyFun (TyCon "Bool") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule"))))))))
(DFunDef false "resolveGraphModule" ((PVar "checked")) (EApp (EVar "resolveModuleBodies") (EIf (EVar "checked") (EVar "LibraryFile") (EVar "ReadBodies"))))
(DData Private "BodyChecks" () ((variant "ReadBodies" (ConPos)) (variant "LibraryFile" (ConPos)) (variant "StoredCheck" (ConPos))) ())
(DTypeSig false "resolveModuleBodies" (TyFun (TyCon "BodyChecks") (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedModule"))))))))
(DFunDef false "resolveModuleBodies" ((PVar "bodies") (PVar "walk") (PVar "subject") (PVar "known") (PVar "mid") (PVar "written")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "punImportedRecords") (EApp (EApp (EApp (EVar "importedRecordCtors") (EVar "known")) (EVar "subject")) (EVar "written"))) (EVar "written"))) (DoLet false false (PVar "trusted") (EApp (EApp (EApp (EVar "moduleTrusted") (EFieldAccess (EVar "walk") "rwAllowInternal")) (EFieldAccess (EVar "walk") "rwTrusted")) (EVar "mid"))) (DoLet false false (PVar "filed") (EMatch (EVar "bodies") (arm (PCon "ReadBodies") () (EVar "False")) (arm (PCon "LibraryFile") () (EVar "trusted")) (arm (PCon "StoredCheck") () (EVar "True")))) (DoLet false false (PTuple (PVar "exp") (PVar "errs") (PVar "scope")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleUnder") (EBinOp "&&" (EVar "filed") (EApp (EVar "isNone") (EVar "subject")))) (EApp (EApp (EVar "internalGuardFor") (EVar "trusted")) (EApp (EApp (EVar "moduleClass") (EFieldAccess (EVar "walk") "rwClasses")) (EVar "mid")))) (EVar "subject")) (EFieldAccess (EVar "walk") "rwPreludeKey")) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "known")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ResolvedModule") (EVar "mid")) (EVar "prog")) (EVar "errs")) (EApp (EVar "Some") (EVar "exp"))) (EVar "scope")))))
(DTypeSig false "importedRecordCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importedRecordCtors" ((PVar "known") (PVar "subject") (PVar "prog")) (EBlock (DoLet false false (PVar "imported") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "recordCtorsOf") (EVar "known"))) (EApp (EVar "useModuleIds") (EVar "prog"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasRecordCtors") (EVar "known"))) (EApp (EVar "usePathsOf") (EVar "prog"))))) (DoExpr (EMatch (EVar "subject") (arm (PCon "Some" (PTuple PWild (PVar "own"))) () (EBinOp "++" (EApp (EVar "collectRecordNames") (EVar "own")) (EVar "imported"))) (arm (PCon "None") () (EVar "imported"))))))
(DTypeSig false "recordCtorsOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "recordCtorsOf" ((PVar "known") (PVar "mid")) (EMatch (EApp (EApp (EVar "findExports") (EVar "mid")) (EVar "known")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "exportsIn") (EVar "nsFieldOwners")) (EVar "exp")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "aliasRecordCtors" (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "aliasRecordCtors" ((PVar "known") (PAs "path" (PCon "UseAlias" PWild (PVar "a")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "qualifiedLocal") (EVar "a"))) (EApp (EApp (EVar "recordCtorsOf") (EVar "known")) (EApp (EVar "useModId") (EVar "path")))))
(DFunDef false "aliasRecordCtors" (PWild PWild) (EListLit))
(DTypeSig true "resolveLastAgain" (TyFun (TyCon "ResolveWalk") (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "ResolvedProgram")))))
(DFunDef false "resolveLastAgain" ((PVar "walk") (PCon "ResolvedProgram" PWild PWild PWild (PVar "mods")) (PVar "decls")) (EMatch (EApp (EVar "reverseL") (EVar "mods")) (arm (PList) () (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EListLit))) (arm (PCons (PVar "lastM") (PVar "earlierRev")) () (EBlock (DoLet false false (PVar "earlier") (EApp (EVar "reverseL") (EVar "earlierRev"))) (DoLet false false (PVar "mid") (EApp (EVar "resolvedModuleId") (EVar "lastM"))) (DoLet false false (PVar "known") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "knownAfter"))) (EVar "omEmpty")) (EVar "earlier"))) (DoLet false false (PVar "pairs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedDecls") (EVar "m"))))) (EVar "earlier")) (EListLit (ETuple (EVar "mid") (EVar "decls"))))) (DoExpr (EApp (EApp (EVar "assembleResolved") (EVar "walk")) (EBinOp "++" (EVar "earlier") (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "resolveModuleIn") (EVar "walk")) (EApp (EApp (EApp (EVar "importerSubject") (EFieldAccess (EVar "walk") "rwSibling")) (EVar "pairs")) (EVar "mid"))) (EVar "known")) (EVar "mid")) (EVar "decls"))))))))))
(DTypeSig true "assembleResolved" (TyFun (TyCon "ResolveWalk") (TyFun (TyApp (TyCon "List") (TyCon "ResolvedModule")) (TyCon "ResolvedProgram"))))
(DFunDef false "assembleResolved" ((PVar "walk") (PVar "mods")) (EApp (EApp (EApp (EApp (EVar "ResolvedProgram") (EFieldAccess (EVar "walk") "rwPreludeKey")) (EFieldAccess (EVar "walk") "rwRuntime")) (EFieldAccess (EVar "walk") "rwPrelude")) (EVar "mods")))
(DTypeSig true "restrictResolved" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ResolvedProgram") (TyCon "ResolvedProgram"))))
(DFunDef false "restrictResolved" ((PVar "keep") (PCon "ResolvedProgram" (PVar "key") (PVar "rt") (PVar "core") (PVar "mods"))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EVar "keep")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ResolvedProgram") (EVar "key")) (EVar "rt")) (EVar "core")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "resolvedModuleId") (EVar "m"))) (EVar "kept")))) (EVar "mods"))))))
(DTypeSig false "knownAfter" (TyFun (TyCon "ResolvedModule") (TyFun (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")) (TyApp (TyCon "OrdMap") (TyCon "ModuleExports")))))
(DFunDef false "knownAfter" ((PVar "m") (PVar "known")) (EMatch (EApp (EVar "resolvedExports") (EVar "m")) (arm (PCon "Some" (PVar "exp")) () (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "exp") "modId")) (EVar "exp")) (EVar "known"))) (arm (PCon "None") () (EVar "known"))))
(DTypeSig true "resolvedExportTable" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "OrdMap") (TyCon "ModuleExports"))))
(DFunDef false "resolvedExportTable" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "flip") (EVar "knownAfter"))) (EVar "omEmpty")) (EVar "mods")))
(DTypeSig true "resolvedPreludeKey" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "resolvedPreludeKey" ((PCon "ResolvedProgram" (PVar "key") PWild PWild PWild)) (EVar "key"))
(DTypeSig true "resolvedRuntime" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedRuntime" ((PCon "ResolvedProgram" PWild (PVar "rt") PWild PWild)) (EVar "rt"))
(DTypeSig true "resolvedCore" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedCore" ((PCon "ResolvedProgram" PWild PWild (PVar "core") PWild)) (EVar "core"))
(DTypeSig true "resolvedModules" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "resolvedModules" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedDecls") (EVar "m"))))) (EVar "mods")))
(DTypeSig true "resolvedErrors" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "resolvedErrors" ((PVar "r")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "resolvedErrorsByModule") (EVar "r"))))
(DTypeSig true "resolvedErrorsByModule" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError"))))))
(DFunDef false "resolvedErrorsByModule" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EMethodRef "map") (EVar "moduleErrorPair")) (EVar "mods")))
(DTypeSig true "resolvedRejectedModules" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "resolvedRejectedModules" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (ELetGroup ((lgb "go" (clause ((PVar "acc") PWild (PList)) (EVar "acc")) (clause ((PVar "acc") (PVar "seen") (PCons (PVar "m") (PVar "rest"))) (EIf (EApp (EApp (EVar "rejected") (EVar "seen")) (EVar "m")) (EApp (EApp (EApp (EVar "go") (EBinOp "::" (EApp (EVar "resolvedModuleId") (EVar "m")) (EVar "acc"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "resolvedModuleId") (EVar "m"))) (ELit LUnit)) (EVar "seen"))) (EVar "rest")) (EApp (EApp (EApp (EVar "go") (EVar "acc")) (EVar "seen")) (EVar "rest"))))) (lgb "rejected" (clause ((PVar "seen") (PVar "m")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "resolvedModuleErrors") (EVar "m"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "useModId") (EVar "p"))) (EVar "seen")))) (EApp (EVar "usePathsOf") (EApp (EVar "resolvedDecls") (EVar "m")))))))) (EApp (EApp (EApp (EVar "go") (EListLit)) (EVar "omEmpty")) (EVar "mods"))))
(DTypeSig true "resolvedErrorsByFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))))
(DFunDef false "resolvedErrorsByFile" ((PVar "modPaths") (PVar "r")) (EApp (EApp (EMethodRef "map") (EApp (EVar "fileOfModuleErrors") (EVar "modPaths"))) (EApp (EVar "resolvedErrorsByModule") (EVar "r"))))
(DTypeSig false "moduleErrorPair" (TyFun (TyCon "ResolvedModule") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "ResError")))))
(DFunDef false "moduleErrorPair" ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedModuleErrors") (EVar "m"))))
(DTypeSig false "resolvedModuleId" (TyFun (TyCon "ResolvedModule") (TyCon "String")))
(DFunDef false "resolvedModuleId" ((PCon "ResolvedModule" (PVar "mid") PWild PWild PWild PWild)) (EVar "mid"))
(DTypeSig false "resolvedDecls" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "resolvedDecls" ((PCon "ResolvedModule" PWild (PVar "prog") PWild PWild PWild)) (EVar "prog"))
(DTypeSig true "resolvedModuleErrors" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "List") (TyCon "ResError"))))
(DFunDef false "resolvedModuleErrors" ((PCon "ResolvedModule" PWild PWild (PVar "errs") PWild PWild)) (EVar "errs"))
(DTypeSig true "resolvedExports" (TyFun (TyCon "ResolvedModule") (TyApp (TyCon "Option") (TyCon "ModuleExports"))))
(DFunDef false "resolvedExports" ((PCon "ResolvedModule" PWild PWild PWild (PVar "exp") PWild)) (EVar "exp"))
(DTypeSig true "resolvedScopes" (TyFun (TyCon "ResolvedProgram") (TyApp (TyCon "OrdMap") (TyCon "NameScope"))))
(DFunDef false "resolvedScopes" ((PCon "ResolvedProgram" PWild PWild PWild (PVar "mods"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "resolvedModuleId") (EVar "m")) (EApp (EVar "resolvedScope") (EVar "m"))))) (EVar "mods"))) (EVar "omEmpty")))
(DTypeSig false "resolvedScope" (TyFun (TyCon "ResolvedModule") (TyCon "NameScope")))
(DFunDef false "resolvedScope" ((PCon "ResolvedModule" PWild PWild PWild PWild (PVar "scope"))) (EVar "scope"))
(DTypeSig true "resolvedCoreScope" (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))
(DFunDef false "resolvedCoreScope" ((PAs "rp" (PCon "ResolvedProgram" PWild PWild (PVar "core") PWild))) (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (ELit (LString "core"))) (EApp (EVar "programPreludeNames") (EVar "rp"))) (EVar "core")) (EListLit)))
(DTypeSig true "resolvedPreludeScope" (TyFun (TyCon "ResolvedProgram") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "NameScope"))))
(DFunDef false "resolvedPreludeScope" ((PAs "rp" (PCon "ResolvedProgram" PWild (PVar "rt") PWild PWild)) (PVar "prelude")) (EBlock (DoLet false false (PVar "names") (EIf (EApp (EVar "isEmptyL") (EVar "prelude")) (EFieldAccess (EApp (EApp (EVar "preludeScopeOf") (EVar "rt")) (EListLit)) "psNames") (EApp (EVar "programPreludeNames") (EVar "rp")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "nameScopeWith") (ELit (LString "runtime"))) (EVar "names")) (EListLit)) (EListLit)))))
(DTypeSig false "programPreludeNames" (TyFun (TyCon "ResolvedProgram") (TyCon "PreludeNames")))
(DFunDef false "programPreludeNames" ((PCon "ResolvedProgram" (PVar "key") (PVar "rt") (PVar "core") (PVar "mods"))) (EMatch (EVar "mods") (arm (PCons (PVar "m") PWild) () (EApp (EVar "scopePreludeNames") (EApp (EVar "resolvedScope") (EVar "m")))) (arm (PList) () (EFieldAccess (EApp (EApp (EApp (EVar "preludeScopeFor") (EVar "key")) (EVar "rt")) (EVar "core")) "psNames"))))
