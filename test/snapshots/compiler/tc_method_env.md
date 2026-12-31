# META
source_lines=808
stages=DESUGAR,MARK
# SOURCE
-- `MethodEnv`, the interface methods of the graph: a row per method and declaring interface,
-- the rows a module exports, and the ones an import of it brings in.  Also what a method's
-- declared type says of its dispatch (`dispatchTyparams`, `methodArgs`, the variables of its
-- own constraints).
--
-- Spec: DICT section 8 (identity-keyed tables).
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{GraphCtx(..), ModuleCtx(..)}
import types.tc_slots.{MethodPredicateSlot(..), MethodSchemeRow(..)}
import types.tc_param_kinds.{declGradedScope}
import types.tc_class_env.{classEnvDeclFacts}
import types.tc_decl_envs.{
  DeclEnvModule(..), Kind(..), MethodEnv(..), MethodRow(..), MethodEntry(..)
}
import types.tc_mono.{argMentions, tyVarNames}
import types.tc_env.{ifaceTabKey, removeAllS, namesToSet, importedBindings}
import frontend.ast.{
  methodLevelConstraints, Constraint(..), Decl(..), Ident(..), IfaceMethod(..),
  Ns(..), TabKey(..), Ty(..), TyConOrigin(..), UsePath(..), identOriginFold,
  identOriginOf, mkIdent, sameTyConHead
}
import types.repr.{IfaceRef(..)}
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
  nsInterfaces,
}
import support.name_index.{niLookup}
import support.ordmap.{
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
  omSize,
  OrdMap,
}
import support.util.{
  anyList,
  contains,
  dedup,
  filterList,
  isEmptyL,
  lookupAssoc,
  preludeModuleId,
}
import types.registry.{
  regInsertK, Registry, RegKey, regKeyNTab, regKeyOfTab, regKeyRender,
  regLookupK
}

-- The graph's interface-row index (`meIfaceExports`); `omEmpty` before a driver
-- built `DeclEnvs`, which `nameableIfaceMethodSet` and its peers read as "no index".
export
ifaceExportsIndex : GraphCtx -> Unit -> OrdMap (List (String, List String))
ifaceExportsIndex gctx _ = gctx.declEnvsRef.value.deMethods.meIfaceExports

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
      |> filterList (f => omHasKey f.name shown)
      |> map (f => (f.name, regKeyOfTab (ifaceTabKey f.origin f.name)))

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
            mrEntry = MethodEntry {
              meIface = iface,
              meTyparams = typarams,
              meType = mty,
              meScope = scope,
            },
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
methodRowById ident rows = find (r => r.mrIdent == ident) rows

-- The witness predicates (`anyUsePathBinds` and below) take a declaration as an
-- `(Ident, MethodEntry)` pair.
export
methodRowCand : MethodRow -> (Ident, MethodEntry)
methodRowCand r = (r.mrIdent, r.mrEntry)

export
methodRowIface : MethodRow -> IfaceRef
methodRowIface r = r.mrEntry.meIface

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

-- [name]'s dispatch index in the declaration of the interface given, which the caller
-- reads from `methodIfaceHere`: S2-DECL (b) takes the receiver position and the
-- interface from one declaration.
--
-- `sameTyConHead`, not a bare `irName` compare: this is a lookup, where a false hit is
-- a wrong dispatch index (silent wrongness) and a false miss routes the call site to
-- the standalone.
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

-- argument types of a method (strip leading constraint/effect wrappers + arrows)
export
methodArgs : Ty -> List Ty
methodArgs (TyConstrained _ t) = methodArgs t
methodArgs (TyEffect _ _ t) = methodArgs t
methodArgs (TyFun a b) = a :: methodArgs b
methodArgs _ = []

export
anyArgMentions : List String -> List Ty -> Bool
anyArgMentions typarams tys = anyList (ty => argMentions typarams ty) tys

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

-- The method-context table's key: the declaring interface's identity and the
-- method's declared name, rendered through the method-row registry's own key.
export
methodSlotKey : IfaceRef -> String -> String
methodSlotKey iface method = regKeyRender (methodRowKey iface method)

export
ifaceMethodNames : List IfaceMethod -> List String
ifaceMethodNames [] = []
ifaceMethodNames ((IfaceMethod n _ _ _) :: rest) = n :: ifaceMethodNames rest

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
-- (`compiler/frontend/parse_imports.mdk`), so no program renames on re-export.  The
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

-- ── the interface rows a module carries (`meIfaceExports`) ──────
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

-- ── S1-NS: the rows of [src] a use-path admits ──────────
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
-- Per method and not per row: `import ifc.{tag}` leaves a sibling method unbound, so the
-- whole row would make a name dispatch on evidence that says nothing about it, and an impl's
-- body would replace a module's own `size`
-- (`test/shadow_fixtures/d23_definer_sibling_method_silent/`).
--
-- The import side and the re-export side share this selector, as S1-NS makes them symmetric:
-- `export import ifc.{size}` admits `size` one hop down exactly as `export import
-- ifc.{Sizeable}` admits the row (`i20_importer_method_reexport_chain/`).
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
-- A known deviation from S1-NS (a)(ii), which admits the name the module can call.  [named]
-- holds the member's spelling in the dependency (`map fst bs`), so `import ifc.{size as sz}`
-- admits `size`, while the module can write only `sz`.  With a standalone `size` imported
-- from `fmod`, `size` then means the method where the clause would have `fmod`'s:
-- `test/shadow_fixtures/i22_importer_member_alias_not_nameable/` pins that.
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
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateSlot" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "declGradedScope" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "classEnvDeclFacts" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "DeclEnvModule" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodRow" true) (mem "MethodEntry" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "argMentions" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "removeAllS" false) (mem "namesToSet" false) (mem "importedBindings" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Constraint" true) (mem "Decl" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "Ns" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "mkIdent" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "carriedUnder" false) (mem "directUnder" false) (mem "isWildPath" false) (mem "namesWritten" false) (mem "settledNames" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "plainUsePaths" false) (mem "subjectOf" false) (mem "viewFor" false) (mem "useModId" false) (mem "pubUsePaths" false) (mem "nsInterfaces" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regInsertK" false) (mem "Registry" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false))))
(DTypeSig true "ifaceExportsIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceExportsIndex" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meIfaceExports"))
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
(DFunDef false "ownIfaceKeys" ((PVar "decls")) (EMatch (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsInterfaces")) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "public_") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EVar "public_")) (EVar "omEmpty"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "classEnvDeclFacts") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "f") "name")) (EVar "shown"))))) (EApp (EVar "map") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "name") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "f") "origin")) (EFieldAccess (EVar "f") "name"))))))))))))
(DTypeSig false "carriedIfaceKeys" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "carriedIfaceKeys" ((PVar "keys") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "keys")))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "named")))) (EVar "src")))))))))
(DTypeSig false "ifaceRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceRowUnder" ((PVar "view") (PVar "ifaces") (PVar "decls")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))))
(DTypeSig false "methodRowsInto" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRowsInto" ((PVar "gctx") (PVar "ord") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "go") (EListLit (EVar "d"))) (EVar "acc")))) (clause ((PCons (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRowsOfIface") (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "typarams")) (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")) (EVar "acc")))) (clause ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "methodRowsOfIface" (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))))))))))
(DFunDef false "methodRowsOfIface" ((PVar "ord") (PVar "iface") (PVar "key") (PVar "typarams") (PVar "scope") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EFieldAccess (EVar "iface") "irOrigin")) (EVar "mname")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "row") (ERecordCreate "MethodRow" ((fa "mrIdent" (EVar "ident")) (fa "mrOrd" (EVar "ord")) (fa "mrIface" (EVar "key")) (fa "mrEntry" (ERecordCreate "MethodEntry" ((fa "meIface" (EVar "iface")) (fa "meTyparams" (EVar "typarams")) (fa "meType" (EVar "mty")) (fa "meScope" (EVar "scope")))))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EVar "acc")))) (EListLit (EVar "row")))) (EVar "acc"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig true "methodRowById" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodRowById" ((PVar "ident") (PVar "rows")) (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EVar "rows")))
(DTypeSig true "methodRowCand" (TyFun (TyCon "MethodRow") (TyTuple (TyCon "Ident") (TyCon "MethodEntry"))))
(DFunDef false "methodRowCand" ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "mrIdent") (EFieldAccess (EVar "r") "mrEntry")))
(DTypeSig true "methodRowIface" (TyFun (TyCon "MethodRow") (TyCon "IfaceRef")))
(DFunDef false "methodRowIface" ((PVar "r")) (EFieldAccess (EFieldAccess (EVar "r") "mrEntry") "meIface"))
(DTypeSig true "methodPreludeRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodPreludeRow" ((PVar "n") (PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (ELit (LString "core")))) (EVar "n"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "cs")))))
(DTypeSig true "dispatchTyparams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispatchTyparams" ((PList)) (EListLit))
(DFunDef false "dispatchTyparams" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig true "originMethodName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originMethodName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value"))))
(DTypeSig true "lookupIdxById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lookupIdxById" ((PVar "iface") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "ir") (PVar "mn")) (PVar "i")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mn") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodRowCanCarry" (TyFun (TyCon "MethodSchemeRow") (TyCon "Bool")))
(DFunDef false "methodRowCanCarry" ((PVar "row")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "identOriginOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin"))) (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "row") "msrTyparams"))) (EApp (EVar "methodArgs") (EFieldAccess (EVar "row") "msrType"))))))
(DTypeSig true "methodArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgs" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgs") (EVar "b"))))
(DFunDef false "methodArgs" (PWild) (EListLit))
(DTypeSig true "anyArgMentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))
(DFunDef false "anyArgMentions" ((PVar "typarams") (PVar "tys")) (EApp (EApp (EVar "anyList") (ELam ((PVar "ty")) (EApp (EApp (EVar "argMentions") (EVar "typarams")) (EVar "ty")))) (EVar "tys")))
(DTypeSig false "constraintSlotDispatchVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintSlotDispatchVar" ((PVar "typarams") (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EVar "flatMap") (EVar "tyVarNames")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "removeAllS") (EVar "typarams")) (EVar "vars")) (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EMatch (EVar "vars") (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EListLit))))))))
(DTypeSig true "methodLevelConstraintVarNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "constraintSlotDispatchVar") (EVar "typarams"))) (EVar "cs")) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t"))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t")))
(DFunDef false "methodLevelConstraintVarNames" (PWild PWild) (EListLit))
(DTypeSig true "methodSlotKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodSlotKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyRender") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "method"))))
(DTypeSig true "ifaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PList)) (EListLit))
(DFunDef false "ifaceMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "ifaceMethodNames") (EVar "rest"))))
(DTypeSig true "lookupMethodRowById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "lookupMethodRowById" ((PVar "iface") (PVar "n") (PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "n"))) (EVar "rows"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "methodRowKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "RegKey"))))
(DFunDef false "methodRowKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EVar "TkBare") (EVar "NsMethod")) (EVar "method")))))
(DTypeSig true "methodRowsByIdentity" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")))))
(DFunDef false "methodRowsByIdentity" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "methodRowsByIdentity" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EVar "methodRowCanCarry") (EVar "row"))) (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodRowKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EVar "regLookupK") (EVar "key")) (EVar "acc")) (arm (PCon "Some" PWild) () (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "regInsertK") (EVar "key")) (EVar "row")) (EVar "acc"))))) (DoExpr (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc2"))))))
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
(DTypeSig true "emptyMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "emptyMethodModulePredicateSlots" (PWild (PList)) (EListLit))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EListLit (EVar "d"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "emptyMethodModulePredicateSlot") (EVar "mid")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EVar "methods")) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest")))
(DTypeSig false "emptyMethodModulePredicateSlot" (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "emptyMethodModulePredicateSlot" ((PVar "mid") (PVar "iface") (PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "methodLevelConstraints") (EVar "ty"))) (EListLit (ETuple (ETuple (EVar "mid") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "name"))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "ModuleCtx" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodPredicateSlot" true) (mem "MethodSchemeRow" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "declGradedScope" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "classEnvDeclFacts" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "DeclEnvModule" true) (mem "Kind" true) (mem "MethodEnv" true) (mem "MethodRow" true) (mem "MethodEntry" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "argMentions" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "ifaceTabKey" false) (mem "removeAllS" false) (mem "namesToSet" false) (mem "importedBindings" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "methodLevelConstraints" false) (mem "Constraint" true) (mem "Decl" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "Ns" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "UsePath" true) (mem "identOriginFold" false) (mem "identOriginOf" false) (mem "mkIdent" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "ExportView" true) (mem "carriedPaths" false) (mem "carriedRows" false) (mem "carriedUnder" false) (mem "directUnder" false) (mem "isWildPath" false) (mem "namesWritten" false) (mem "settledNames" false) (mem "nsIfaceMethods" false) (mem "nsValues" false) (mem "plainUsePaths" false) (mem "subjectOf" false) (mem "viewFor" false) (mem "useModId" false) (mem "pubUsePaths" false) (mem "nsInterfaces" false))))
(DUse false (UseGroup ("support" "name_index") ((mem "niLookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "lookupAssoc" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regInsertK" false) (mem "Registry" false) (mem "RegKey" false) (mem "regKeyNTab" false) (mem "regKeyOfTab" false) (mem "regKeyRender" false) (mem "regLookupK" false))))
(DTypeSig true "ifaceExportsIndex" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceExportsIndex" ((PVar "gctx") PWild) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "declEnvsRef") "value") "deMethods") "meIfaceExports"))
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
(DFunDef false "ownIfaceKeys" ((PVar "decls")) (EMatch (EApp (EApp (EApp (EVar "directUnder") (EVar "ExportedView")) (EVar "nsInterfaces")) (EVar "decls")) (arm (PList) () (EListLit)) (arm (PVar "public_") () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "omFromNames") (EVar "public_")) (EVar "omEmpty"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "classEnvDeclFacts") (EVar "decls")) (EApp (EVar "filterList") (ELam ((PVar "f")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "f") "name")) (EVar "shown"))))) (EApp (EMethodRef "map") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "name") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "f") "origin")) (EFieldAccess (EVar "f") "name"))))))))))))
(DTypeSig false "carriedIfaceKeys" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey")))) (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))))
(DFunDef false "carriedIfaceKeys" ((PVar "keys") (PVar "path")) (EBlock (DoLet false false (PVar "src") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EApp (EVar "useModId") (EVar "path"))) (EVar "keys")))) (DoExpr (EMatch (EApp (EVar "importedBindings") (EVar "path")) (arm (PCon "None") () (EVar "src")) (arm (PCon "Some" (PVar "bs")) () (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "bs"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "r"))) (EVar "named")))) (EVar "src")))))))))
(DTypeSig false "ifaceRowUnder" (TyFun (TyCon "ExportView") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ifaceRowUnder" ((PVar "view") (PVar "ifaces") (PVar "decls")) (EBinOp "++" (EApp (EApp (EApp (EVar "directUnder") (EVar "view")) (EVar "nsIfaceMethods")) (EVar "decls")) (EApp (EApp (EVar "carriedIfaceRows") (EVar "ifaces")) (EApp (EApp (EVar "carriedPaths") (EVar "view")) (EVar "decls")))))
(DTypeSig false "methodRowsInto" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))))))))
(DFunDef false "methodRowsInto" ((PVar "gctx") (PVar "ord") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "go") (EListLit (EVar "d"))) (EVar "acc")))) (clause ((PCons (PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "methodRowsOfIface") (EVar "ord")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin"))))) (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "ifaceOrigin")) (EVar "name")))) (EVar "typarams")) (EApp (EApp (EApp (EVar "declGradedScope") (EVar "gctx")) (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods")) (EVar "acc")))) (clause ((PCons PWild (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc"))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "methodRowsOfIface" (TyFun (TyCon "Int") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "RegKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))))))))))
(DFunDef false "methodRowsOfIface" ((PVar "ord") (PVar "iface") (PVar "key") (PVar "typarams") (PVar "scope") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PCon "IfaceMethod" (PVar "mname") (PVar "mty") PWild PWild) (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EFieldAccess (EVar "iface") "irOrigin")) (EVar "mname")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "ident")) () (EBlock (DoLet false false (PVar "row") (ERecordCreate "MethodRow" ((fa "mrIdent" (EVar "ident")) (fa "mrOrd" (EVar "ord")) (fa "mrIface" (EVar "key")) (fa "mrEntry" (ERecordCreate "MethodEntry" ((fa "meIface" (EVar "iface")) (fa "meTyparams" (EVar "typarams")) (fa "meType" (EVar "mty")) (fa "meScope" (EVar "scope")))))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mname")) (EBinOp "++" (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EBinOp "/=" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mname")) (EVar "acc")))) (EListLit (EVar "row")))) (EVar "acc"))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EVar "acc2"))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig true "methodRowById" (TyFun (TyCon "Ident") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodRowById" ((PVar "ident") (PVar "rows")) (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "==" (EFieldAccess (EVar "r") "mrIdent") (EVar "ident")))) (EVar "rows")))
(DTypeSig true "methodRowCand" (TyFun (TyCon "MethodRow") (TyTuple (TyCon "Ident") (TyCon "MethodEntry"))))
(DFunDef false "methodRowCand" ((PVar "r")) (ETuple (EFieldAccess (EVar "r") "mrIdent") (EFieldAccess (EVar "r") "mrEntry")))
(DTypeSig true "methodRowIface" (TyFun (TyCon "MethodRow") (TyCon "IfaceRef")))
(DFunDef false "methodRowIface" ((PVar "r")) (EFieldAccess (EFieldAccess (EVar "r") "mrEntry") "meIface"))
(DTypeSig true "methodPreludeRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodRow")) (TyApp (TyCon "Option") (TyCon "MethodRow")))))
(DFunDef false "methodPreludeRow" ((PVar "n") (PVar "cs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "mkIdent") (EVar "NsMethod")) (EApp (EVar "OriginModule") (ELit (LString "core")))) (EVar "n"))) (ELam ((PVar "ident")) (EApp (EApp (EVar "methodRowById") (EVar "ident")) (EVar "cs")))))
(DTypeSig true "dispatchTyparams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dispatchTyparams" ((PList)) (EListLit))
(DFunDef false "dispatchTyparams" ((PCons (PVar "p") PWild)) (EListLit (EVar "p")))
(DTypeSig true "originMethodName" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originMethodName" ((PVar "mctx") (PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "niLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasMethodOriginsRef") "value"))))
(DTypeSig true "lookupIdxById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int"))) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "lookupIdxById" ((PVar "iface") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PTuple (PVar "ir") (PVar "mn")) (PVar "i")) (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "mn") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EVar "ir") "irName")) (EFieldAccess (EVar "ir") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin"))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "methodRowCanCarry" (TyFun (TyCon "MethodSchemeRow") (TyCon "Bool")))
(DFunDef false "methodRowCanCarry" ((PVar "row")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "identOriginOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin"))) (EApp (EVar "not") (EApp (EApp (EVar "anyArgMentions") (EApp (EVar "dispatchTyparams") (EFieldAccess (EVar "row") "msrTyparams"))) (EApp (EVar "methodArgs") (EFieldAccess (EVar "row") "msrType"))))))
(DTypeSig true "methodArgs" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "methodArgs" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "methodArgs") (EVar "t")))
(DFunDef false "methodArgs" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "methodArgs") (EVar "b"))))
(DFunDef false "methodArgs" (PWild) (EListLit))
(DTypeSig true "anyArgMentions" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))
(DFunDef false "anyArgMentions" ((PVar "typarams") (PVar "tys")) (EApp (EApp (EVar "anyList") (ELam ((PVar "ty")) (EApp (EApp (EVar "argMentions") (EVar "typarams")) (EVar "ty")))) (EVar "tys")))
(DTypeSig false "constraintSlotDispatchVar" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "constraintSlotDispatchVar" ((PVar "typarams") (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "vars") (EApp (EApp (EDictApp "flatMap") (EVar "tyVarNames")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "removeAllS") (EVar "typarams")) (EVar "vars")) (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EMatch (EVar "vars") (arm (PCons (PVar "n") PWild) () (EListLit (EVar "n"))) (arm (PList) () (EListLit))))))))
(DTypeSig true "methodLevelConstraintVarNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "constraintSlotDispatchVar") (EVar "typarams"))) (EVar "cs")) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t"))))
(DFunDef false "methodLevelConstraintVarNames" ((PVar "typarams") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "methodLevelConstraintVarNames") (EVar "typarams")) (EVar "t")))
(DFunDef false "methodLevelConstraintVarNames" (PWild PWild) (EListLit))
(DTypeSig true "methodSlotKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "methodSlotKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyRender") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "method"))))
(DTypeSig true "ifaceMethodNames" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ifaceMethodNames" ((PList)) (EListLit))
(DFunDef false "ifaceMethodNames" ((PCons (PCon "IfaceMethod" (PVar "n") PWild PWild PWild) (PVar "rest"))) (EBinOp "::" (EVar "n") (EApp (EVar "ifaceMethodNames") (EVar "rest"))))
(DTypeSig true "lookupMethodRowById" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Option") (TyCon "MethodSchemeRow"))))))
(DFunDef false "lookupMethodRowById" ((PVar "iface") (PVar "n") (PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "regLookupK") (EApp (EApp (EVar "methodRowKey") (EVar "iface")) (EVar "n"))) (EVar "rows"))) (ELam ((PVar "row")) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EFieldAccess (EVar "iface") "irOrigin")) (EApp (EVar "Some") (EVar "row")) (EVar "None")))))
(DTypeSig false "methodRowKey" (TyFun (TyCon "IfaceRef") (TyFun (TyCon "String") (TyCon "RegKey"))))
(DFunDef false "methodRowKey" ((PVar "iface") (PVar "method")) (EApp (EVar "regKeyNTab") (EListLit (EApp (EApp (EVar "ifaceTabKey") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EApp (EVar "TkBare") (EVar "NsMethod")) (EVar "method")))))
(DTypeSig true "methodRowsByIdentity" (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyFun (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")) (TyApp (TyCon "Registry") (TyCon "MethodSchemeRow")))))
(DFunDef false "methodRowsByIdentity" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "methodRowsByIdentity" ((PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EVar "methodRowCanCarry") (EVar "row"))) (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodRowKey") (EFieldAccess (EVar "row") "msrIface")) (EFieldAccess (EVar "row") "msrName"))) (DoLet false false (PVar "acc2") (EMatch (EApp (EApp (EVar "regLookupK") (EVar "key")) (EVar "acc")) (arm (PCon "Some" PWild) () (EVar "acc")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "regInsertK") (EVar "key")) (EVar "row")) (EVar "acc"))))) (DoExpr (EApp (EApp (EVar "methodRowsByIdentity") (EVar "rest")) (EVar "acc2"))))))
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
(DTypeSig true "emptyMethodModulePredicateSlots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot")))))))
(DFunDef false "emptyMethodModulePredicateSlots" (PWild (PList)) (EListLit))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EListLit (EVar "d"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons (PRec "DInterface" ((rf "name" None) (rf "methods" None) (rf "ifaceOrigin" None)) true) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "emptyMethodModulePredicateSlot") (EVar "mid")) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "ifaceOrigin")))))) (EVar "methods")) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest"))))
(DFunDef false "emptyMethodModulePredicateSlots" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "emptyMethodModulePredicateSlots") (EVar "mid")) (EVar "rest")))
(DTypeSig false "emptyMethodModulePredicateSlot" (TyFun (TyCon "String") (TyFun (TyCon "IfaceRef") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyCon "MethodPredicateSlot"))))))))
(DFunDef false "emptyMethodModulePredicateSlot" ((PVar "mid") (PVar "iface") (PCon "IfaceMethod" (PVar "name") (PVar "ty") PWild PWild)) (EIf (EApp (EVar "isEmptyL") (EApp (EVar "methodLevelConstraints") (EVar "ty"))) (EListLit (ETuple (ETuple (EVar "mid") (EApp (EApp (EVar "methodSlotKey") (EVar "iface")) (EVar "name"))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
