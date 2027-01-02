# META
source_lines=519
stages=DESUGAR,MARK
# SOURCE
-- tc_decl_envs: what the declarations a module sees come to: the tables of its records and
-- constructors, types and aliases, kinds and polarities, interfaces, impls and methods, with
-- the rows they hold and the variables one written signature binds.  Data only: `tc_decls`,
-- `tc_decls_types` and `tc_env` build and read them.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{
  ImplSource, Ty(..), TyConOrigin(..), Ident(..), Loc(..), Field(..),
  Variant(..), Require(..), Super(..), Decl(..), TabKey(..)
}
import types.repr.{IfaceRef(..), Mono(..), Scheme(..)}
import support.ordmap.{OrdMap}
import map.{Map}
import types.effect_rows.{EffLabel(..), Atom(..), Effvar(..)}
import types.effect_authority.{Authority(..), Authvar(..)}
import types.registry.{RegKey, Registry, MultiRegistry, SpellingPop}
import types.publish.{PubScheme(..)}

-- A record's metadata: the ids of its type parameters, the ids of its quantified
-- authorities (the head's `Authority` parameters and the constructor's existentials), its
-- type, its fields in declaration order, and the same fields by name.
--
-- Construction, exhaustiveness and owner rendering read the list.  A field access or an
-- update reads the index, and instantiates only the field it names.
-- `registerRecordInfoKeyed` builds both; where a field name is declared twice the first
-- declaration wins in the index, as it does in the list.
public export data RecordInfo =
  RecordInfo (List Int) (List Int) Mono (List (String, Mono)) (OrdMap Mono)

-- Kind of a data-type parameter (EFFECTS-SEMANTICS §6.1-§6.3): `Effect` (KRow)
-- and `Authority` (KAuth) only where the head declares them, otherwise `Type`
-- or an arrow over `Type` (`declKindEntriesIn`).  Drives kind-aware type-app
-- elaboration (a KRow arg becomes a TEff row, not a TApp tyvar) and
-- ctor-result-type construction.  Per-type, positional.
-- A `KAuth` slot's flag is the `*` of `Authority L*`: the slot takes only a
-- pattern of the label's domain (EFFECTS-SEMANTICS §4.1).
-- A `KArrow` parameter is itself a constructor (`f` in `data Wrap f a = W (f a)`
-- is `KArrow KType KType`); arrows nest to the right, as §6.1's `Kind -> Kind`
-- does, and elaborate an argument as a type, exactly as `KType` does.
public export data Kind = KType | KRow | KAuth EffLabel Bool | KArrow Kind Kind

-- The variance of a type's parameter, inferred from how it occurs in the constructors'
-- field types, as `Kind` above is, and never written; and that of an interface's, from its
-- methods' types and its superinterfaces'.  `PCo`: every occurrence is covariant.
-- `PContra`: every occurrence is contravariant.  `PInv`: both, or one reached through a slot
-- that is itself invariant.  `PPhantom`: there is none, which is also the bottom the variance
-- fixpoint starts from (`declEnvPolarityEntriesFix`).
--
-- This is not a subtyping relation.  A type's says that an effect row inside an argument
-- whose slot is `PContra` or `PInv` must be equal to the other side's rather than compatible with it
-- (`paramVarianceGuard`), so that no effect is dropped through a cell or a function's domain.
-- An interface's says at which authorities an instance's dictionary may be used beside the
-- type it was built at (`goalsAsServed`).
public export data Polarity = PCo | PContra | PInv | PPhantom

-- The declaration environments of the whole graph: one analysis of every declaration of the
-- loaded modules, built once in the driver's preamble by `buildDeclEnvs`
-- (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md` §2 K).
--
-- Every entry carries the ordinal of the module that declared it: 0 for the prelude, then
-- the loader's dependency-first order.  A reader sees the entries of its own ordinal and
-- below.  Instance candidacy is no such question: an env's `ieScope`, the import closure,
-- decides it.  A read goes through the predicate for its subject (`declEnvVisibleAt`,
-- `declEnvVisibleTo`, `scopeRows`) and never writes `<=` itself.
--
-- Each record here keeps a comment between its fields: without one `medaka fmt` prints a
-- header after which it can move a comment to the next field (#829).
public export data DeclEnvModule = DeclEnvModule {
  demOrd : Int,  -- 0 = the prelude; then the loader's dependency-first order
  demId : String,
  demDecls : List Decl,
  demPubDecls : List Decl,  -- `publicDataDecls demDecls`, computed once (`declEnvRowVisible`)
  demKindEntries : List (TabKey, List Kind),  -- the kinds that are public, computed once (`declEnvRowKindEntries`)
  demSiblingOrd : Option Int,  -- the ordinal of this row's test sibling, which sees every decl of it
}

public export data DeclEnvs = DeclEnvs {
  deModules : List DeclEnvModule,  -- ordinal order, prelude first
  deOrdIndex : OrdMap Int,
  deDefiners : OrdMap (List (String, (String, String))),  -- `graphPubDefiners`' answer, per module id — see `declEnvDefinerIndex`
  deAmbigValues : OrdMap (List (String, List String)),  -- #1675: value names a module exports under ≥2 DISTINCT definitions, with those definers — see `ambiguousExportRows`
  deAllDecls : List Decl,
  deData : DataEnv,
  deImpls : ImplEnv,
  deIfaces : ClassEnv,
  deMethods : MethodEnv,  -- #2563: the method namespace by declaration identity, read at the reader's ordinal — see `MethodEnv`
  deKindsBefore : OrdMap (List (TabKey, List Kind)),
  deNameIndexBefore : OrdMap (OrdMap (List (TabKey, List Kind))),  -- #2158: `deKindsBefore`'s BARE-NAME twin, the SAME rows bucketed by `tabKeyName` (`tabNameIndex`) — see `declEnvSeedChain`
  dePolaritiesBefore : OrdMap PolarityTable,  -- #1119 D-2: `deKindsBefore`'s VARIANCE twin — see `declEnvPolarityChain`
  deAtomsBefore : OrdMap (OrdMap (List (TabKey, List (Option (List Atom))))),  -- #2110 S2-1: `deKindsBefore`'s ATOM-GUARANTEE twin, bucketed by `tabKeyName` as `deNameIndexBefore` is — see `declEnvRowAtomsChain`
  deOwnersBefore : OrdMap (OrdMap (List String)),
  deOwnerModules : OrdMap (List String),  -- #1597: field-owner KEY → the module ids that declare it — see `declEnvOwnerModules`
  deReach : OrdMap (OrdMap Unit),  -- #1597: module id → its transitive `DUse` closure (itself + the prelude included) — see `declEnvReachIndex`
  deScopes : OrdMap ImplScope,  -- module id → the instance scope `deReach`'s row for it gives — see `ieScopedFor`
  deAliasesBefore : OrdMap AliasTable,  -- module id → the aliases of every module before it — see `aliasSeedChain`
  deAliasesByName : OrdMap (List (TabKey, AliasDecl)),  -- `deData.deAliases` by bare name (`tabNameIndex`)
  deAliasesAcyclic : Bool,  -- no alias of the graph lies on a cycle, so no module's table holds one; False also where nothing decided it
  deOverlayIdx : OrdMap (List OverlayHit),  -- a type or constructor name → the pool decls declaring it, in pool order — see `declEnvOverlayIndex`
}

-- One pool decl a type or constructor name reaches: its row, whether the row
-- publishes it (`publicDataDecl`), and the decl itself with any `DAttrib` removed.
public export data OverlayHit = OverlayHit {
  ohRow : DeclEnvModule,
  ohPublic : Bool,  -- the decl is in the row's `demPubDecls`
  ohDecl : Decl,
}

-- The state of the fold that builds `DeclEnvs`, one accumulator per table.  It is a record so
-- that the fold can be resumed: a driver with a prelude key folds the prelude's row once per
-- process (`preludePreambleFor`) and goes on from here with the user's modules.
--
-- A field may hold only what is a pure function of the prelude's declarations.
--   * It may not hold a `Decl`.  A declaration carries cells, and every analysis stamps the
--     tree into fresh declarations (`stampGraphTyOrigins`), so a kept one would be a live
--     cell of an older tree.  `deModules` and `deAllDecls` are therefore rebuilt from the
--     caller's declarations at each call.
--   * It may not be derived through a read of state outside the declarations.  Its value
--     would depend on when it was first derived, and a resumed fold would keep that first
--     reading for the life of the process.  The rows' atoms are such a read
--     (`declEnvRowAtomEntries` reads `GraphCtx.effectDomains`), so `buildDeclEnvs` derives
--     them at every call.
public export data DeclEnvAcc = DeclEnvAcc {
  daOrdIndex : OrdMap Int,
  daDefiners : OrdMap (List (String, (String, String))),
  daAmbig : OrdMap (List (String, List String)),
  daData : DataEnv,
  daImpls : ImplAcc,
  daIfaces : ClassEnv,
  daMethods : MethodEnv,
  daSeeds : DeclEnvSeedAcc,
  daPolarity : (PolarityTable, OrdMap PolarityTable),
  daOwnerModules : OrdMap (List String),
}

-- The state of the walk that gives each module its seeds: what every earlier module declares
-- of parameter kinds, field owners and type names.  [dsKAcc], [dsOAcc] and [dsNAcc]
-- accumulate the rows before the next module, in ordinal order; [dsKinds], [dsOwners] and
-- [dsNames] keep, by module id, what each accumulator held when the walk reached the module.
--
-- A module's kinds go in front of the accumulator's, so the last module declaring a key is
-- found first, as `recordParamKinds` has it.  Two entries of one key need a bare key, which
-- only a program checked without a loader has.
--
-- The names are the kinds' rows by bare type name.  They are accumulated here because a
-- table built from each module's seed would cost the square of the number of modules.
public export data DeclEnvSeedAcc = DeclEnvSeedAcc {
  dsKAcc : List (TabKey, List Kind),
  dsOAcc : OrdMap (List String),
  dsNAcc : OrdMap (List (TabKey, List Kind)),
  dsKinds : OrdMap (List (TabKey, List Kind)),
  dsOwners : OrdMap (OrdMap (List String)),
  dsNames : OrdMap (OrdMap (List (TabKey, List Kind))),
}

public export data DataTypeDecl = DataTypeDecl {
  dtKey : TabKey,
  dtName : String,  -- identity key, `tyTabKey dtOrigin dtName` — same family as `universeDataParamKinds`
  dtOrigin : TyConOrigin,
  dtParams : List String,
  dtVariants : List Variant,
}

-- One alias of the graph with the ordinal of the module declaring it, the input of
-- `declEnvVisibleAt` (`aliasUniverseAt`).
public export data AliasDecl = AliasDecl {
  adKey : TabKey,
  adName : String,  -- identity key, `tyTabKey o adName` — same family as the retired `universeAliasTable`
  adParams : List String,
  adRhs : Ty,
  adOrd : Int,
}

-- Every type, constructor, record and alias of the graph by its identity.
--
-- `deFieldOwnerIdents` gives, for a field, each constructor that declares it, in declaration
-- order.  `deOwnersBefore` gives the owners' names alone, which cannot tell two records of
-- one name in two modules from one record counted twice.
public export data DataEnv = DataEnv {
  deTypes : List (TabKey, DataTypeDecl),
  deCtorIdents : OrdMap (List (Ident, String, Variant)),
  deRecordIdents : OrdMap (List (Ident, String, List Field)),
  deFieldOwnerIdents : OrdMap (List (Ident, String)),
  deAliases : List (TabKey, AliasDecl),  -- the one cross-module source of aliases (`aliasUniverseAt`, `aliasSeedChain`)
}

-- The aliases a module's types are read through, each with its parameters and
-- right-hand side.  [atRows] are in table order and [atByName] holds the same rows by
-- bare name (`tabNameIndex`), so a lookup at a type constructor does not walk them all.
-- [atRowLed] says whether some right-hand side is written with a leading row.  Built by
-- `aliasTable`.
public export data AliasTable = AliasTable {
  atRows : List (TabKey, (List String, Ty)),
  atByName : OrdMap (List (TabKey, (List String, Ty))),
  atRowLed : Bool,
}

-- The identity of an instance: the declaring module's id, its ordinal, and the
-- instance's sequence number in the build of the whole graph.  `implRowsOf` alone mints
-- one, so two impls never share it.
--
-- It is unique within one compile and not stable across compiles: an impl added to an
-- earlier module renumbers every later one, and reordered imports move the ordinal.  A
-- name that must be stable is derived from the content (module, interface, head).
public export data InstRef = InstRef String Int Int

-- One impl: its full head, context and method table, with its identity and the ordinal
-- its visibility is judged by.
--
-- Fields, in order: the declaring module's ordinal (`demOrd`);
-- the instance identity; the interface identity; the full head, in alias normal
-- form (`stampGraphDecls` rewrote the `DImpl` before any row was built, so no
-- reader of it expands an alias); the context; and the explicit/synthesized impl
-- method table.  The table is not a selection key;
-- after exact row selection it also supplies the method route-word collision set.
-- The last field is what wrote the impl: coherence runs over rows with no construct
-- around it, so a conflict is located at the interface name a written impl holds.
public export data ImplRow =
  ImplRow Int InstRef IfaceRef (List Ty) (List Require) (List String) ImplSource

-- The registry.  `ieRows` is the POPULATION in build order (ordinal order across
-- modules, `tc_impl_env.implDeclFacts` order within one); the rest are INDEXES over it.
-- `ieConcrete`/`ieHeadless` are the obligation channel's own two,
-- with the SAME keys, minted through the SAME `oblIfaceKeys`/`dispHeadTab` calls
-- (see `ieFileRow`), so `IE` mints no parallel keying scheme; `ieByHead` is
-- keyed by the head alone (`headBucketKey`, see `ieFileRowByHead`).
public export data ImplEnv = ImplEnv {
  ieRows : List ImplRow,  -- whole-graph, build order
  -- the rows of `ieRows` with a `requires`, in the same order
  ieRequiring : List ImplRow,
  -- the rows of `ieRows` each module declares, by its ordinal, in the same order
  ieOwned : Map Int (List ImplRow),
  ieConcrete : MultiRegistry ImplRow,
  ieHeadless : MultiRegistry ImplRow,
  ieByHead : MultiRegistry ImplRow,
  -- the rows of `ieByHead` with a `requires`, in the same order
  ieRequiringByHead : MultiRegistry ImplRow,
  -- Whose reads these are.  The rows and indexes above are built once for the whole
  -- graph and shared; a module's env differs from it in this field alone, so
  -- seating a module costs one record copy and no index is rebuilt per module
  -- (a per-module rebuild is O(modules x impls), which
  -- `diff_compiler_perf_scaling.sh`'s modules shape grades).
  ieScope : ImplScope,
  -- whether some head holds an alias applied to the wrong number of arguments
  -- (`openMalformedHead`)
  ieMalformedHeads : Bool,
  -- The impls that give their interface another number of types than it has parameters,
  -- in no order.  No goal can match one, and each is refused where it is written, so
  -- `ieRows` and the indexes hold none of them.
  ieWrongCount : List ImplRow,
}

-- The impls a reader may see (DICT-SEMANTICS §8 I5).  `ScopeAll` is the whole
-- graph: the envelope's own env and the flat probes.  `ScopeReach s` admits a row
-- iff its module ordinal is in `s`, the ordinals of the reading module, the prelude
-- and the reader's transitive imports.
-- Not an `Option`: `ScopeAll` admits every row, where an absent set would admit none.
-- lint-disable-next-line rule-clone-type
public export data ImplScope = ScopeAll | ScopeReach (Map Int Unit)

-- The state of the fold that builds an `ImplEnv` over the modules in ordinal order: the
-- registry so far, and the sequence number, which runs across the whole build and so makes an
-- `InstRef` unique.  A record for the reason `DeclEnvAcc` is one.
public export data ImplAcc = ImplAcc { iaEnv : ImplEnv, iaSeq : Int }

-- ═══ THE `CE` REGISTRY ═══════════════════════════
-- §2 K: *"CE (class environment): interfaces with declared parameter kinds …,
-- method schemes, superclass predicates …"*  Built once, whole-graph, inside
-- `buildDeclEnvs`; every read filters through `declEnvVisibleAt`.  `CE` is
-- interface IDENTITY, not instance candidacy, so every `CE` read keeps its
-- ordinal filter.
--
-- The rows hold declarations as written (`Ty`, `Super`, `Kind`) and nothing elaborated: a
-- reader elaborates on demand (`ceMethodTyAt`, then `fromAstTypeE`).  Elaboration writes
-- cells of a module's context and pushes its diagnostics, and no module's context exists
-- yet when the preamble builds this.
--
-- The method-name membership that the shadow builders take is not kept here: it is
-- `methodCandsAt`, a read of `deMethods` at the reader's ordinal.
--
-- Marking the declarations changes nothing here, because it rewrites only the bodies of
-- default methods and a row keeps none.
--
-- Fields, in order: the interface's key (`regKeyOfTab` of `ifaceTabKey`); the declaring
-- module's ordinal; the interface reference; its type parameters; its methods, each with
-- its written type and its graded scope (`declGradedScope`, one for the interface); its
-- supers as written; the kinds of each type parameter (`ifaceParamKindsDecl`), in the
-- order of the parameters; and the names of its required methods (`requiredMethodNames`).
--
-- The last field is the declaration's `ifaceNameLoc`: a whole-program check over
-- the rows (an interface cycle, a phantom method) has no construct around it, so
-- it is located at the interface's name.
--
-- The kinds a `CeMethod` carries are `declGradedScope typarams methods`, shared
-- across every method of one interface. `ceMethodTyAt` consumes it
-- beside the raw Ty when checking an impl body; separating those lookups would let
-- same-named interfaces disagree on which graded scope elaborates the method.
public export data CeRow =
  CeRow RegKey Int IfaceRef (List String) (List CeMethod) (List Super) (List (List Kind)) (List String) (Option Loc)

-- One method of a `CE` row: its name, its written type and the kinds its
-- interface's parameters have where that type is read.
public export data CeMethod = CeMethod {
  cmName : String,
  cmType : Ty,
  cmScope : List (String, List Kind),
}

-- The registry.  `ceRows` is the population in build order (ordinal order
-- across modules, declaration order within one); `ceByKey` is the single
-- identity-keyed index — CE's read shape is "what does interface I mean
-- here", a single-row lookup, not IE's "every impl matching a goal"
-- candidate-set collection, so ONE `Registry` (not a `MultiRegistry`)
-- suffices: an interface identity resolves to exactly one declaration.
public export data ClassEnv = ClassEnv {
  ceRows : List CeRow,
  ceByKey : Registry CeRow,
  ceAcyclic : Bool,  -- no interface of `ceRows` lies on a superinterface cycle; False also where nothing decided it
}

-- The method namespace, keyed by declaration identity.  Which interface declaration the
-- method spelling `n` means in a module is answered by one table for every driver:
-- `deMethods`, folded with the rest of `DeclEnvs` from the stamped graph and read at the
-- module's ordinal through `declEnvVisibleAt`.
--
-- The answer for a module and a spelling is computed on first read and kept in `ModuleCells`
-- (`methodScopeHere`).  A projection of the whole table for each module would cost the
-- modules times the methods.
--
-- A row says what every reader consumes: the declaring interface, its type parameters, the
-- method's declared type, and the interface's graded scope, which is stored beside the type
-- it elaborates so that the two are never resolved apart.
public export data MethodEntry = MethodEntry {
  meIface : IfaceRef,
  meTyparams : List String,
  meType : Ty,
  meScope : List (String, List Kind),
}

-- A method's written type as its interface declares it: the interface's
-- parameters, the type and the kinds those parameters have where it is read.
public export data MethodTy = MethodTy {
  mtTyparams : List String,
  mtType : Ty,
  mtScope : List (String, List Kind),
}

-- A polarity table with its name index: the rows, newest first, and the same
-- rows bucketed by bare type name in that order.  The index of a table that
-- extends another shares the older table's buckets, so a chain of tables costs
-- its new rows and not a rebuild per table.
export type PolarityTable = (List (TabKey, List Polarity), PolarityIndex)

-- The rows of a polarity table bucketed by bare name, newest first in a bucket.
export type PolarityIndex = OrdMap (List (TabKey, List Polarity))

public export data MethodRow = MethodRow {
  mrIdent : Ident,  -- `mkIdent NsMethod ifaceOrigin mname`: the declaration itself
  mrOrd : Int,  -- the declaring module's ordinal (prelude = 0)
  mrIface : RegKey,  -- the declaring interface's `CE` key
  mrEntry : MethodEntry,
}

-- `meExports` / `meIfaceExports` are module id → what that module's row CARRIES,
-- folded dependency-first so an `export import` chain of any depth resolves.  Neither
-- holds a private interface (see `declMethodIdentsOf`), and
-- the prelude is keyed under `"core"`.  `meIfaceExports` keeps each row's method LIST
-- rather than a `CE` key because `selectIfaceRows` narrows a row to the methods a
-- member list names (S1-NS, per method), which a key cannot express; `meIfaceKeys`
-- says which declaration each interface name of the module's surface is.
-- `meSubjectExports` / `meSubjectIfaceExports` hold, for each test subject, its row
-- under `frontend.visibility.FullView`: the exported row, its private interfaces and
-- what its written plain imports carry.  Only its sibling reads them
-- (`importerMethodRows`, `importerIfaceIndex`).
public export data MethodEnv = MethodEnv {
  meByName : OrdMap (List MethodRow),  -- spelling → its declarations, in ordinal order
  meExports : OrdMap (List (String, Ident)),
  meIfaceExports : OrdMap (List (String, List String)),
  meIfaceKeys : OrdMap (List (String, RegKey)),
  meCoreIfaceSet : OrdMap Unit,  -- every method name in the `"core"` row of `meIfaceExports`
  meSubjectExports : OrdMap (List (String, Ident)),
  meSubjectIfaceExports : OrdMap (List (String, List String)),
}

-- What one spelling means in one module:
--   * `MsAbsent` — no visible declaration;
--   * `MsOne r`  — the scope decides `r` (or only `r` is visible);
--   * `MsMany ifs` — two or more declarations are admitted (`ifs`, sorted, the set
--     S2-DECL (d) decides by cardinality) and none is the answer, so every
--     single-winner reader sees no declaration.
public export data MethodScope =
  | MsAbsent
  | MsOne MethodRow
  | MsMany (List IfaceRef)

-- What `types/effect_invocation.mdk` reads of a checked program, as the check of the last
-- module left it (the entry of a single drive): every constructor the module can name, from
-- its own environment and from the graph's (so two of one spelling both count), and its
-- variance and kind tables, its own declarations over everything it imports.  A drive's
-- caller reads it through `DriveOutputs` (`lastInvocationOps`).
public export data PublishedInvocationView =
  PublishedInvocationView (List PubScheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))

public export data InvocationView =
  InvocationView (List Scheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))

-- What an `InvocationView` is read out of (`invocationViewOf`): a module's data
-- environment as its check left it, or a view a served interface recorded.  A module
-- keeps the environment, not the view, because the view lists every constructor in
-- reach and a drive reads the entry's alone.
public export data InvocationBasis =
  | CheckedBasis (SpellingPop Scheme) (List (TabKey, List Polarity)) (List (TabKey, List Kind))
  | RecordedBasis InvocationView

-- The variables one signature binds: its row tails (and row-kinded type
-- arguments) and its authority binders, each name to one fresh cell shared by
-- every occurrence in that signature.  A binder is an authority only where
-- its written domain, an effect atom or an index names it; its domain is that
-- label's.  [svKinds] are the slot kinds of the constructor variables the signature
-- applies, where its interface or its constraints declare them.  [svAlias] is the use
-- of an alias whose right-hand side the scope is of, absent where the text read is the
-- signature's own.
public export data SigVars = SigVars {
  svRows : List (String, Ref Effvar),
  svAuths : List (String, Ref Authvar),
  svKinds : List (String, List Kind),
  svAlias : Option AliasUse,
}

-- The label of each `Authority` parameter of an alias, and whether the parameter
-- ranges over patterns alone (`Authority L*`).
export type AuthorityParams = List (String, (EffLabel, Bool))

-- An alias occurrence that takes arguments and that an impl's head, a `requires` or an
-- interface method's type writes, as written.  Those are read expanded, so what is
-- wrong with an argument is judged on this, where it is given
-- (`checkAliasOccurrences`).
public export data AliasOccurrence = AliasOccurrence {
  aoWritten : Ty,
  -- whether it is a head's or a predicate's whole argument, where a row it leads with is
  -- refused once its alias is expanded (`refuseHeadRow`)
  aoWhole : Bool,
}

-- An alias where it is used: its name and identity, the place, its `Authority`
-- parameters, the type each parameter is given, and the alias whose right-hand side the
-- use is in.  Reports read it, and whether one is made; no judgment does.
public export data AliasUse = AliasUse {
  auName : String,
  auKey : TabKey,
  auLoc : Option Loc,
  auAuthorities : AuthorityParams,
  auGiven : List (String, Ty),
  auWithin : Option AliasUse,
}

-- How the constructors of one type disagree about a field: a constructor that
-- does not declare it, two that declare it at different (0-based,
-- declaration-order) positions, or two that declare it with different types.
public export data CtorFieldConflict =
  | CtorWithholds String
  | CtorSlotsDiffer String Int String Int
  | CtorTypesDiffer String Mono String Mono

-- ── the built-in classes ──────────────────────────────────────────────────
-- An operator's class, and a numeric literal's, are fixed by the language and no
-- declaration can capture them (`DICT-SEMANTICS.md` §8 I7).  Their occurrences have no
-- node to read an origin from, so the origin comes from this enumeration.
--
-- It is an enumeration and not a name because a table of interfaces by name holds a
-- program's own `interface Num` too, which would then supply the operator's class.  Its
-- only source is the prelude's declarations (`seedBuiltinClasses`).
--
-- The members are the classes that `recordIfaceObligation` is called with.  The other
-- interfaces are reached through a named method, whose occurrence carries its own origin.
public export data BuiltinClass = BNum | BEq | BOrd | BSemigroup

-- The four classes' origins, and whether the prelude declares each, read off the
-- prelude's own `DInterface` declarations.
--
-- An origin is `OriginUnresolved` when no prelude declares the class, and also when the
-- prelude's declarations are unstamped.  Impls key a `TkBare` in both cases, so the two
-- sides still meet.  The presence is a field of its own for the second case: a gate that
-- read it off the origin would switch every operator's obligation off, silently, with the
-- prelude loaded.
public export data BuiltinClasses = BuiltinClasses {
  bcNum : TyConOrigin,  -- one field per BuiltinClass constructor; keep these two comments (#829)
  bcEq : TyConOrigin,
  bcOrd : TyConOrigin,
  bcSemigroup : TyConOrigin,
  bcNumPresent : Bool,
  bcEqPresent : Bool,
  bcOrdPresent : Bool,
  bcSemigroupPresent : Bool,  -- adding a member means adding a constructor AND two fields here
  bcPreludeSeeded : Bool,
}

-- One record instantiation's substitution: its type params and its
-- authorities, applied together to any field on demand.
public export data RecordSubst =
  RecordSubst (List (Int, Mono)) (List (Int, Ref Effvar)) (List (Int, Authority))

-- The impls an obligation is checked against: the two interface-keyed buckets of an
-- `ImplEnv` under its scope, the impls of a concrete head by interface and head, and those
-- whose receiver is a variable by interface, which are matched against any receiver.  It is a
-- view of the env (`ieUniverse`) and not a second table, so the check and the selector read
-- the same rows.
--
-- The interface of a key is its identity.  An impl that has one is also filed under its bare
-- spelling, for a goal that cannot supply one (`oblIfaceKeys`).  A head's key carries the
-- declaring module wherever the origin is known and is a `TkBare` where it is not (a program
-- checked without a loader).
--
-- A bucket is a `MultiRegistry` because no impl may be lost to the order of arrival;
-- `ieIndexRows` files them so that one bucket keeps declaration order, which
-- `findMatchingImplReqsU` reads.
public export data ImplUniverse =
  ImplUniverse ImplScope (MultiRegistry ImplRow) (MultiRegistry ImplRow)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Ident" true) (mem "Loc" true) (mem "Field" true) (mem "Variant" true) (mem "Require" true) (mem "Super" true) (mem "Decl" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "registry") ((mem "RegKey" false) (mem "Registry" false) (mem "MultiRegistry" false) (mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true))))
(DData Public "RecordInfo" () ((variant "RecordInfo" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "OrdMap") (TyCon "Mono"))))) ())
(DData Public "Kind" () ((variant "KType" (ConPos)) (variant "KRow" (ConPos)) (variant "KAuth" (ConPos (TyCon "EffLabel") (TyCon "Bool"))) (variant "KArrow" (ConPos (TyCon "Kind") (TyCon "Kind")))) ())
(DData Public "Polarity" () ((variant "PCo" (ConPos)) (variant "PContra" (ConPos)) (variant "PInv" (ConPos)) (variant "PPhantom" (ConPos))) ())
(DData Public "DeclEnvModule" () ((variant "DeclEnvModule" (ConNamed (field "demOrd" (TyCon "Int")) (field "demId" (TyCon "String")) (field "demDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demPubDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demKindEntries" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "demSiblingOrd" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "DeclEnvs" () ((variant "DeclEnvs" (ConNamed (field "deModules" (TyApp (TyCon "List") (TyCon "DeclEnvModule"))) (field "deOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "deDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "deAmbigValues" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "deAllDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "deData" (TyCon "DataEnv")) (field "deImpls" (TyCon "ImplEnv")) (field "deIfaces" (TyCon "ClassEnv")) (field "deMethods" (TyCon "MethodEnv")) (field "deKindsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "deNameIndexBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dePolaritiesBefore" (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (field "deAtomsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "deOwnersBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "deOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "deReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "deScopes" (TyApp (TyCon "OrdMap") (TyCon "ImplScope"))) (field "deAliasesBefore" (TyApp (TyCon "OrdMap") (TyCon "AliasTable"))) (field "deAliasesByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))) (field "deAliasesAcyclic" (TyCon "Bool")) (field "deOverlayIdx" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))) ())
(DData Public "OverlayHit" () ((variant "OverlayHit" (ConNamed (field "ohRow" (TyCon "DeclEnvModule")) (field "ohPublic" (TyCon "Bool")) (field "ohDecl" (TyCon "Decl"))))) ())
(DData Public "DeclEnvAcc" () ((variant "DeclEnvAcc" (ConNamed (field "daOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "daDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "daAmbig" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "daData" (TyCon "DataEnv")) (field "daImpls" (TyCon "ImplAcc")) (field "daIfaces" (TyCon "ClassEnv")) (field "daMethods" (TyCon "MethodEnv")) (field "daSeeds" (TyCon "DeclEnvSeedAcc")) (field "daPolarity" (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")))) (field "daOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "DeclEnvSeedAcc" () ((variant "DeclEnvSeedAcc" (ConNamed (field "dsKAcc" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "dsOAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dsNAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsKinds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsOwners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dsNames" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))) ())
(DData Public "DataTypeDecl" () ((variant "DataTypeDecl" (ConNamed (field "dtKey" (TyCon "TabKey")) (field "dtName" (TyCon "String")) (field "dtOrigin" (TyCon "TyConOrigin")) (field "dtParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dtVariants" (TyApp (TyCon "List") (TyCon "Variant")))))) ())
(DData Public "AliasDecl" () ((variant "AliasDecl" (ConNamed (field "adKey" (TyCon "TabKey")) (field "adName" (TyCon "String")) (field "adParams" (TyApp (TyCon "List") (TyCon "String"))) (field "adRhs" (TyCon "Ty")) (field "adOrd" (TyCon "Int"))))) ())
(DData Public "DataEnv" () ((variant "DataEnv" (ConNamed (field "deTypes" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "DataTypeDecl")))) (field "deCtorIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Variant"))))) (field "deRecordIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyApp (TyCon "List") (TyCon "Field")))))) (field "deFieldOwnerIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String"))))) (field "deAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))))) ())
(DData Public "AliasTable" () ((variant "AliasTable" (ConNamed (field "atRows" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))) (field "atByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))) (field "atRowLed" (TyCon "Bool"))))) ())
(DData Public "InstRef" () ((variant "InstRef" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "ImplRow" () ((variant "ImplRow" (ConPos (TyCon "Int") (TyCon "InstRef") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))) ())
(DData Public "ImplEnv" () ((variant "ImplEnv" (ConNamed (field "ieRows" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieRequiring" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieOwned" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow")))) (field "ieConcrete" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieHeadless" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieRequiringByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieScope" (TyCon "ImplScope")) (field "ieMalformedHeads" (TyCon "Bool")) (field "ieWrongCount" (TyApp (TyCon "List") (TyCon "ImplRow")))))) ())
(DData Public "ImplScope" () ((variant "ScopeAll" (ConPos)) (variant "ScopeReach" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DData Public "ImplAcc" () ((variant "ImplAcc" (ConNamed (field "iaEnv" (TyCon "ImplEnv")) (field "iaSeq" (TyCon "Int"))))) ())
(DData Public "CeRow" () ((variant "CeRow" (ConPos (TyCon "RegKey") (TyCon "Int") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CeMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "CeMethod" () ((variant "CeMethod" (ConNamed (field "cmName" (TyCon "String")) (field "cmType" (TyCon "Ty")) (field "cmScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DData Public "ClassEnv" () ((variant "ClassEnv" (ConNamed (field "ceRows" (TyApp (TyCon "List") (TyCon "CeRow"))) (field "ceByKey" (TyApp (TyCon "Registry") (TyCon "CeRow"))) (field "ceAcyclic" (TyCon "Bool"))))) ())
(DData Public "MethodEntry" () ((variant "MethodEntry" (ConNamed (field "meIface" (TyCon "IfaceRef")) (field "meTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "meType" (TyCon "Ty")) (field "meScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DData Public "MethodTy" () ((variant "MethodTy" (ConNamed (field "mtTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mtType" (TyCon "Ty")) (field "mtScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DTypeAlias true "PolarityTable" () (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyCon "PolarityIndex")))
(DTypeAlias true "PolarityIndex" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DData Public "MethodRow" () ((variant "MethodRow" (ConNamed (field "mrIdent" (TyCon "Ident")) (field "mrOrd" (TyCon "Int")) (field "mrIface" (TyCon "RegKey")) (field "mrEntry" (TyCon "MethodEntry"))))) ())
(DData Public "MethodEnv" () ((variant "MethodEnv" (ConNamed (field "meByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))) (field "meExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "meIfaceKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))) (field "meCoreIfaceSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "meSubjectExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meSubjectIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DData Public "MethodScope" () ((variant "MsAbsent" (ConPos)) (variant "MsOne" (ConPos (TyCon "MethodRow"))) (variant "MsMany" (ConPos (TyApp (TyCon "List") (TyCon "IfaceRef"))))) ())
(DData Public "PublishedInvocationView" () ((variant "PublishedInvocationView" (ConPos (TyApp (TyCon "List") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationView" () ((variant "InvocationView" (ConPos (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationBasis" () ((variant "CheckedBasis" (ConPos (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (variant "RecordedBasis" (ConPos (TyCon "InvocationView")))) ())
(DData Public "SigVars" () ((variant "SigVars" (ConNamed (field "svRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "svAuths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "svKinds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "svAlias" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DTypeAlias true "AuthorityParams" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))))
(DData Public "AliasOccurrence" () ((variant "AliasOccurrence" (ConNamed (field "aoWritten" (TyCon "Ty")) (field "aoWhole" (TyCon "Bool"))))) ())
(DData Public "AliasUse" () ((variant "AliasUse" (ConNamed (field "auName" (TyCon "String")) (field "auKey" (TyCon "TabKey")) (field "auLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "auAuthorities" (TyCon "AuthorityParams")) (field "auGiven" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))) (field "auWithin" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "CtorFieldConflict" () ((variant "CtorWithholds" (ConPos (TyCon "String"))) (variant "CtorSlotsDiffer" (ConPos (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "Int"))) (variant "CtorTypesDiffer" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "String") (TyCon "Mono")))) ())
(DData Public "BuiltinClass" () ((variant "BNum" (ConPos)) (variant "BEq" (ConPos)) (variant "BOrd" (ConPos)) (variant "BSemigroup" (ConPos))) ())
(DData Public "BuiltinClasses" () ((variant "BuiltinClasses" (ConNamed (field "bcNum" (TyCon "TyConOrigin")) (field "bcEq" (TyCon "TyConOrigin")) (field "bcOrd" (TyCon "TyConOrigin")) (field "bcSemigroup" (TyCon "TyConOrigin")) (field "bcNumPresent" (TyCon "Bool")) (field "bcEqPresent" (TyCon "Bool")) (field "bcOrdPresent" (TyCon "Bool")) (field "bcSemigroupPresent" (TyCon "Bool")) (field "bcPreludeSeeded" (TyCon "Bool"))))) ())
(DData Public "RecordSubst" () ((variant "RecordSubst" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))) ())
(DData Public "ImplUniverse" () ((variant "ImplUniverse" (ConPos (TyCon "ImplScope") (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow")) (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))))) ())
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Ident" true) (mem "Loc" true) (mem "Field" true) (mem "Variant" true) (mem "Require" true) (mem "Super" true) (mem "Decl" true) (mem "TabKey" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "Atom" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true))))
(DUse false (UseGroup ("types" "registry") ((mem "RegKey" false) (mem "Registry" false) (mem "MultiRegistry" false) (mem "SpellingPop" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" true))))
(DData Public "RecordInfo" () ((variant "RecordInfo" (ConPos (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "OrdMap") (TyCon "Mono"))))) ())
(DData Public "Kind" () ((variant "KType" (ConPos)) (variant "KRow" (ConPos)) (variant "KAuth" (ConPos (TyCon "EffLabel") (TyCon "Bool"))) (variant "KArrow" (ConPos (TyCon "Kind") (TyCon "Kind")))) ())
(DData Public "Polarity" () ((variant "PCo" (ConPos)) (variant "PContra" (ConPos)) (variant "PInv" (ConPos)) (variant "PPhantom" (ConPos))) ())
(DData Public "DeclEnvModule" () ((variant "DeclEnvModule" (ConNamed (field "demOrd" (TyCon "Int")) (field "demId" (TyCon "String")) (field "demDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demPubDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "demKindEntries" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "demSiblingOrd" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "DeclEnvs" () ((variant "DeclEnvs" (ConNamed (field "deModules" (TyApp (TyCon "List") (TyCon "DeclEnvModule"))) (field "deOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "deDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "deAmbigValues" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "deAllDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "deData" (TyCon "DataEnv")) (field "deImpls" (TyCon "ImplEnv")) (field "deIfaces" (TyCon "ClassEnv")) (field "deMethods" (TyCon "MethodEnv")) (field "deKindsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "deNameIndexBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) (field "dePolaritiesBefore" (TyApp (TyCon "OrdMap") (TyCon "PolarityTable"))) (field "deAtomsBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Atom"))))))))) (field "deOwnersBefore" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "deOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "deReach" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "deScopes" (TyApp (TyCon "OrdMap") (TyCon "ImplScope"))) (field "deAliasesBefore" (TyApp (TyCon "OrdMap") (TyCon "AliasTable"))) (field "deAliasesByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))) (field "deAliasesAcyclic" (TyCon "Bool")) (field "deOverlayIdx" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "OverlayHit"))))))) ())
(DData Public "OverlayHit" () ((variant "OverlayHit" (ConNamed (field "ohRow" (TyCon "DeclEnvModule")) (field "ohPublic" (TyCon "Bool")) (field "ohDecl" (TyCon "Decl"))))) ())
(DData Public "DeclEnvAcc" () ((variant "DeclEnvAcc" (ConNamed (field "daOrdIndex" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "daDefiners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))) (field "daAmbig" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "daData" (TyCon "DataEnv")) (field "daImpls" (TyCon "ImplAcc")) (field "daIfaces" (TyCon "ClassEnv")) (field "daMethods" (TyCon "MethodEnv")) (field "daSeeds" (TyCon "DeclEnvSeedAcc")) (field "daPolarity" (TyTuple (TyCon "PolarityTable") (TyApp (TyCon "OrdMap") (TyCon "PolarityTable")))) (field "daOwnerModules" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "DeclEnvSeedAcc" () ((variant "DeclEnvSeedAcc" (ConNamed (field "dsKAcc" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "dsOAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "dsNAcc" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsKinds" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "dsOwners" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))) (field "dsNames" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))) ())
(DData Public "DataTypeDecl" () ((variant "DataTypeDecl" (ConNamed (field "dtKey" (TyCon "TabKey")) (field "dtName" (TyCon "String")) (field "dtOrigin" (TyCon "TyConOrigin")) (field "dtParams" (TyApp (TyCon "List") (TyCon "String"))) (field "dtVariants" (TyApp (TyCon "List") (TyCon "Variant")))))) ())
(DData Public "AliasDecl" () ((variant "AliasDecl" (ConNamed (field "adKey" (TyCon "TabKey")) (field "adName" (TyCon "String")) (field "adParams" (TyApp (TyCon "List") (TyCon "String"))) (field "adRhs" (TyCon "Ty")) (field "adOrd" (TyCon "Int"))))) ())
(DData Public "DataEnv" () ((variant "DataEnv" (ConNamed (field "deTypes" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "DataTypeDecl")))) (field "deCtorIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyCon "Variant"))))) (field "deRecordIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String") (TyApp (TyCon "List") (TyCon "Field")))))) (field "deFieldOwnerIdents" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "Ident") (TyCon "String"))))) (field "deAliases" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyCon "AliasDecl"))))))) ())
(DData Public "AliasTable" () ((variant "AliasTable" (ConNamed (field "atRows" (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty"))))) (field "atByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Ty")))))) (field "atRowLed" (TyCon "Bool"))))) ())
(DData Public "InstRef" () ((variant "InstRef" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int")))) ())
(DData Public "ImplRow" () ((variant "ImplRow" (ConPos (TyCon "Int") (TyCon "InstRef") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Require")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "ImplSource")))) ())
(DData Public "ImplEnv" () ((variant "ImplEnv" (ConNamed (field "ieRows" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieRequiring" (TyApp (TyCon "List") (TyCon "ImplRow"))) (field "ieOwned" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "ImplRow")))) (field "ieConcrete" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieHeadless" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieRequiringByHead" (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))) (field "ieScope" (TyCon "ImplScope")) (field "ieMalformedHeads" (TyCon "Bool")) (field "ieWrongCount" (TyApp (TyCon "List") (TyCon "ImplRow")))))) ())
(DData Public "ImplScope" () ((variant "ScopeAll" (ConPos)) (variant "ScopeReach" (ConPos (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) ())
(DData Public "ImplAcc" () ((variant "ImplAcc" (ConNamed (field "iaEnv" (TyCon "ImplEnv")) (field "iaSeq" (TyCon "Int"))))) ())
(DData Public "CeRow" () ((variant "CeRow" (ConPos (TyCon "RegKey") (TyCon "Int") (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "CeMethod")) (TyApp (TyCon "List") (TyCon "Super")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc"))))) ())
(DData Public "CeMethod" () ((variant "CeMethod" (ConNamed (field "cmName" (TyCon "String")) (field "cmType" (TyCon "Ty")) (field "cmScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DData Public "ClassEnv" () ((variant "ClassEnv" (ConNamed (field "ceRows" (TyApp (TyCon "List") (TyCon "CeRow"))) (field "ceByKey" (TyApp (TyCon "Registry") (TyCon "CeRow"))) (field "ceAcyclic" (TyCon "Bool"))))) ())
(DData Public "MethodEntry" () ((variant "MethodEntry" (ConNamed (field "meIface" (TyCon "IfaceRef")) (field "meTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "meType" (TyCon "Ty")) (field "meScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DData Public "MethodTy" () ((variant "MethodTy" (ConNamed (field "mtTyparams" (TyApp (TyCon "List") (TyCon "String"))) (field "mtType" (TyCon "Ty")) (field "mtScope" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))) ())
(DTypeAlias true "PolarityTable" () (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyCon "PolarityIndex")))
(DTypeAlias true "PolarityIndex" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity"))))))
(DData Public "MethodRow" () ((variant "MethodRow" (ConNamed (field "mrIdent" (TyCon "Ident")) (field "mrOrd" (TyCon "Int")) (field "mrIface" (TyCon "RegKey")) (field "mrEntry" (TyCon "MethodEntry"))))) ())
(DData Public "MethodEnv" () ((variant "MethodEnv" (ConNamed (field "meByName" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "MethodRow")))) (field "meExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "meIfaceKeys" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "RegKey"))))) (field "meCoreIfaceSet" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "meSubjectExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ident"))))) (field "meSubjectIfaceExports" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))) ())
(DData Public "MethodScope" () ((variant "MsAbsent" (ConPos)) (variant "MsOne" (ConPos (TyCon "MethodRow"))) (variant "MsMany" (ConPos (TyApp (TyCon "List") (TyCon "IfaceRef"))))) ())
(DData Public "PublishedInvocationView" () ((variant "PublishedInvocationView" (ConPos (TyApp (TyCon "List") (TyCon "PubScheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationView" () ((variant "InvocationView" (ConPos (TyApp (TyCon "List") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))) ())
(DData Public "InvocationBasis" () ((variant "CheckedBasis" (ConPos (TyApp (TyCon "SpellingPop") (TyCon "Scheme")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Polarity")))) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))) (variant "RecordedBasis" (ConPos (TyCon "InvocationView")))) ())
(DData Public "SigVars" () ((variant "SigVars" (ConNamed (field "svRows" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar"))))) (field "svAuths" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))) (field "svKinds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))) (field "svAlias" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DTypeAlias true "AuthorityParams" () (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))))
(DData Public "AliasOccurrence" () ((variant "AliasOccurrence" (ConNamed (field "aoWritten" (TyCon "Ty")) (field "aoWhole" (TyCon "Bool"))))) ())
(DData Public "AliasUse" () ((variant "AliasUse" (ConNamed (field "auName" (TyCon "String")) (field "auKey" (TyCon "TabKey")) (field "auLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "auAuthorities" (TyCon "AuthorityParams")) (field "auGiven" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))) (field "auWithin" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DData Public "CtorFieldConflict" () ((variant "CtorWithholds" (ConPos (TyCon "String"))) (variant "CtorSlotsDiffer" (ConPos (TyCon "String") (TyCon "Int") (TyCon "String") (TyCon "Int"))) (variant "CtorTypesDiffer" (ConPos (TyCon "String") (TyCon "Mono") (TyCon "String") (TyCon "Mono")))) ())
(DData Public "BuiltinClass" () ((variant "BNum" (ConPos)) (variant "BEq" (ConPos)) (variant "BOrd" (ConPos)) (variant "BSemigroup" (ConPos))) ())
(DData Public "BuiltinClasses" () ((variant "BuiltinClasses" (ConNamed (field "bcNum" (TyCon "TyConOrigin")) (field "bcEq" (TyCon "TyConOrigin")) (field "bcOrd" (TyCon "TyConOrigin")) (field "bcSemigroup" (TyCon "TyConOrigin")) (field "bcNumPresent" (TyCon "Bool")) (field "bcEqPresent" (TyCon "Bool")) (field "bcOrdPresent" (TyCon "Bool")) (field "bcSemigroupPresent" (TyCon "Bool")) (field "bcPreludeSeeded" (TyCon "Bool"))))) ())
(DData Public "RecordSubst" () ((variant "RecordSubst" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority")))))) ())
(DData Public "ImplUniverse" () ((variant "ImplUniverse" (ConPos (TyCon "ImplScope") (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow")) (TyApp (TyCon "MultiRegistry") (TyCon "ImplRow"))))) ())
