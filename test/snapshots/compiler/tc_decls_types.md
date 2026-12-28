# META
source_lines=4083
stages=DESUGAR,MARK
# SOURCE
-- tc_decls_types: the written-type layer of declaration analysis: AST types to `Mono`
-- (`fromAstType`, `fromAstTypeE` and their application, alias-argument, effect-row and
-- authority-qualifier cases `qualifyByTerms`, with the signature binder sets `SigVars` they read),
-- the expansion of an applied alias, at conversion and at a written head (`aliasArgBindings`,
-- `aliasScopeE`, `expandAliasHeadTy`, `substAliasArgs`),
-- declared-kind consistency (`checkDeclaredKinds`, `checkHeadKinds`, `checkIfaceHeadKinds`,
-- `checkSuperKinds`), effect domains (`registerEffectDomain`, `populateEffectDomainsGraph`,
-- `checkDomainAxes`, `checkWrittenElementCap`), authority terms and binders (`authArgOf`,
-- `checkDeclAuthorityUses`, `checkBinderDomain`, `checkPhantomAuthorityExport`,
-- `reportUnboundAuthorityNamesIn`, `authorityBinderBound`) and written effect-parameter checks
-- (`checkEffectParams`), with the message builders those checks use.
--
-- Spec: DICT section 1 (the type and predicate forms the conversion lowers); EFFECTS section 2.1
-- (the domain family a label declares: `Unit`, `Prefix`, `Set`, `Product`), section 4.1 (named
-- authorities and scoped constraints), section 6.1-section 6.5 (kinds, declaration sites, partial
-- annotations, kind consistency, requires chains), including section 6.4 (alias expansion invents
-- no qualifier); SYNTAX Declared parameter kinds.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_decls`, `tc_foreign`,
-- `tc_solve_givens`, `tc_solve_entail`, `tc_solve`, `tc_solve_check`, `tc_shadow`, `tc_grants`,
-- `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`,
-- `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import support.diag_codes.{DiagCode(..)}
import types.tc_types.{
  AliasTable(..),
  ImplEnv,
  ImplRow,
  Kind(..),
  SigVars(..),
  AliasUse(..),
  GraphCtx,
  ModuleCtx,
}
import types.tc_mono.{
  implDeclsWithReqs,
  joinCellOf,
  newEffvarId,
  tconBuiltin,
  tconFrom,
  tupleMono,
  tyAppSpine,
  tyVarNames,
}
import types.type_spelling.{writtenHeads}
import types.tc_diag_text.{
  orphanImplMsg,
  aliasArityMsg,
  authorityAsTypeMsg,
  authorityParamAsRowMsg,
  authorityParamAsTypeMsg,
  authorityTermAsTypeMsg,
  binderDomainMsg,
  hostLabelHiddenHelp,
  binderOrderMsg,
  binderDomainTypeMsg,
  boundOffTextHelp,
  boundOffTextMsg,
  binderNoDomainMsg,
  binderTypeMsg,
  effectArrowOnDataHeadMsg,
  effectParamAsTypeMsg,
  exactInPatternSlotMsg,
  ifaceParamAuthorityKindMsg,
  ifaceParamEffectKindMsg,
  ifaceSlotDeclaredTypeMsg,
  joinDomainMsg,
  mixedVariableMsg,
  fieldBinderMsg,
  nameNotAuthorityMsg,
  unplacedParam,
  unplacedParamProblem,
  nestedBinderMsg,
  ordinaryInPatternSlotMsg,
  patternDomainMsg,
  phantomExportMsg,
  qualifierLabelOrderMsg,
  headRowMsg,
  qualifierShapeMsg,
  qualifierBinderTypeMsg,
  renderKindArrow,
  requiresKindMsg,
  rowKindMismatchMsg,
  rowUnderRowMsg,
  ShownRow(..),
  strayRowMsg,
  typeAsAuthorityMsg,
  typeInRowSlotMsg,
  typeParamAsRowMsg,
  typeVarAsAuthorityMsg,
  unannotatedGradedParamMsg,
  unannotatedRowParamMsg,
  writtenKindArityMsg,
  writtenKindMismatchMsg,
}
import types.tc_state.{emptySigVars, mctxAtIfSome}
import types.tc_env.{
  aliasRow,
  ieRowLoc,
  ieRowTriple,
  ieRowsOwnedBy,
  kindClashes,
  openedHead,
  appliedKinds,
  tabNameLookup,
  KindReads(..),
  ceParamKindsAt,
  kindEq,
  kindOfParams,
  kindParams,
  kindTypeOnly,
  headKindsIn,
  varKindsOf,
  anyKRow,
  ceLookupAt,
  ceRowParamKinds,
  declEnvsOrdOf,
  domainHasPatterns,
  dtopFor,
  effTailNames,
  ifaceParamKindsOf,
  ifaceTabKey,
  kindAnnSlots,
  padAnns,
  removeAllS,
  tyTabKey,
}
import types.tc_diag.{
  pushTypeError,
  pushTypeErrorAt,
  pushTypeErrorOnce,
  pushTypeErrorOnceAt,
  pushTypeErrorHelpOncePerSite,
  pushTypeErrorOncePerSite,
  typeErrorsArmed,
  leavingSaidErrors,
}
import types.tc_unify.{
  atomBindersIn, authSlotNamesIn, freshAuthBinderRanged, freshAuthvarRanged,
  freshEffMap, freshTvMap, freshVar, namedArgDomains, refusedTvMap
}
import types.tc_decls_variance.{payloadAstTypes, variantPayload}
import types.effect_authority.{
  Authority(..),
  Authvar(..),
  authDomainTop,
  authJoinAll,
  authPatternClose,
  authTop,
  authvarDomain,
  authvarIsPattern,
  boundWithin,
  plainBinder,
  isPatternParam,
  linkAuthvar,
}
import types.effect_rows.{
  Atom(..),
  EffLabel(..),
  EffRow(..),
  Effvar(..),
  atomsNorm,
  atomWith,
  effLabelName,
  labelKey,
  pureRow,
}
import frontend.ast.{
  Require(..),
  ConPayload(..),
  Constraint(..),
  DataVis(..),
  Decl(..),
  EffAtomTy(..),
  EffParamTy(..),
  ExternDecl(..),
  Field(..),
  IfaceMethod(..),
  implIfaceLoc,
  KindAnn(..),
  Loc(..),
  Super(..),
  TabKey(..),
  Ty(..),
  TyConOrigin(..),
  Variant(..),
  authTermNames,
  authTermsSurface,
  firstTyLoc,
  firstTyLocList,
  lookupTab,
  locateTyAt,
  mapTyFull,
  orElseLoc,
  patternMark,
  qualifierSource,
  unlabelledTerm,
  tabKeyEq,
  variantName,
}
import types.repr.{
  noTypeNames, IfaceRef(..), Mono(..), isTextType, normalize, ppAuthArg,
  ppConName, ppTy, ppTyAtom
}
import types.impl_orphan.{ImplOwner(..), ImplPlacement(..), implPlacementAmong}
import support.ordmap.{omEmpty, omFromPairs, omHasKey, omInsert}
import types.effect_domain.{
  Param(..),
  canonParam,
  domainKey,
  orderKey,
  extendParam,
  lookupAxis,
  subTopOf,
  writtenSetProblem,
}
import support.util.{
  allList,
  anyList,
  contains,
  dedup,
  escStr,
  filterList,
  isEmptyL,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  reverseL,
  zipL,
  preludeModuleId,
}
import list.{drop, filterMap, findMap, get, mapWithIndex, take, zipWith}
import string.{join}
import types.effect_param_decode.{
  atomicLabelParamText,
  axisNamesArgument,
  isEPName,
  isEPProduct,
  namesNoArgument,
  qualifierDomainTop,
  shapeOf,
  unlabelledBeside,
  wrongShape,
  authorityAtomicLabelMsg,
  effectParamFault,
  effectParamMsg,
  hostNamesakeClause,
  standsForHostLabel,
  effectParamProblems,
  repeatedNames,
  writtenAxis,
  wildcardProblems,
  writtenParam,
}
import types.registry.{regKeyOfTab}
export import types.tc_env.{kindsEq}

-- The effect-label domain registry maps a label's identity key (`labelKey`) to the
-- top param of its declared domain.  A `PPrefix None` entry means "Prefix domain
-- (carries a pattern)"; a `PPath None` entry is a Prefix domain whose elements are
-- file-system paths, so its order compares lexically normalized paths: `FileRead` and
-- `FileWrite`, whose externs also take a grant the runtime checks against the
-- canonical path.  `PProgram None` is the same for `Exec`, whose element names a
-- program: a name looked up in `PATH`, or a path.  Absence means atomic (Unit).
-- Seeded with the builtin labels and extended per program from `effect Net Prefix`
-- decls, each under its declaration's own identity, so two modules' same-spelled
-- labels own separate schemas.  `effectDomainIndex` holds the same entries by label for
-- `dtopFor`, the latest declaration of a label answering.
seedEffectDomains : GraphCtx -> Unit -> Unit
seedEffectDomains gctx _ =
  let builtins = [
    ("Net", PPrefix None),
    ("FileRead", PPath None),
    ("FileWrite", PPath None),
    ("Env", PSet None),
    ("Exec", PProgram None),
    ("FFI", PPrefix None),
  ]
  gctx.effectDomains := builtins
  gctx.effectDomainIndex := omFromPairs builtins omEmpty

-- register a label's domain from its `effect` decl: Some "Prefix" ⇒ Prefix;
-- None ⇒ atomic.
-- A Product label registers its declared axis schema as its top (each axis
-- at the top of its own domain, in declaration order); the schema is what
-- names the primary axis a bare literal lifts into and the axes a written
-- product may name.  A Product without axes, or axes on any other domain, is
-- refused at the declaration (`T-EFFECT-PARAM`).
registerEffectDomain : GraphCtx ->
  EffLabel ->
  Option String ->
  List (String, String) ->
  Unit
registerEffectDomain gctx label domain axes =
  let entry = (labelKey label, domainParamWith domain axes)
  gctx.effectDomains := entry :: gctx.effectDomains.value
  gctx.effectDomainIndex :=
    omInsert (fst entry) (snd entry) gctx.effectDomainIndex.value

-- Located at the declaration's own span: nothing else in an `effect`
-- declaration has one, and a declaration-level check is outside every
-- construct.
checkDomainAxes : ModuleCtx ->
  Option Loc ->
  String ->
  Option String ->
  List (String, String) ->
  Unit
checkDomainAxes mctx loc l (Some "Product") [] =
  pushTypeErrorAt
    mctx
    TEffectParam
    loc
    (effectParamFault
      l
      "a Product label declares its axes; write `effect \{l} Product (Host : Prefix, Method : Set)`")
checkDomainAxes mctx loc l (Some "Product") axes =
  fold
    (_ name =>
      pushTypeErrorAt
        mctx
        TEffectParam
        loc
        (effectParamFault l "axis `\{name}` of `\{l}` is declared twice"))
    ()
    (repeatedNames (map fst axes) [])
  fold
    (_ a => match snd a
      "Prefix" => ()
      "Set" => ()
      other =>
        pushTypeErrorAt
          mctx
          TEffectParam
          loc
          (effectParamFault
            l
            "axis `\{fst a}` of `\{l}` names the domain `\{other}`; an axis is `Prefix` or `Set`"))
    ()
    axes
checkDomainAxes _mctx _ _ _ [] = ()
checkDomainAxes mctx loc l _ _ =
  pushTypeErrorAt
    mctx
    TEffectParam
    loc
    (effectParamFault l "only a `Product` label declares axes")

-- the ⊤-param a declared label carries: atomic ⇒ PUnit; Prefix ⇒ PPrefix None.
domainParam : Option String -> Param
domainParam (Some "Prefix") = PPrefix None
domainParam (Some "Set") = PSet None
domainParam (Some "Product") = PProduct []
domainParam _ = PUnit

domainParamWith : Option String -> List (String, String) -> Param
domainParamWith (Some "Product") axes =
  PProduct (map (a => (fst a, domainParam (Some (snd a)))) axes)
domainParamWith domain _ = domainParam domain

-- The same thing over a module GRAPH, in `deAllDecls` order (prelude first, then
-- the loader's dependency-first modules) but without flattening it: the Module-mode
-- drivers must populate the table BEFORE they build the declaration envelope (the
-- envelope's atom seed reads it -- see `declEnvRowAtomsEntries`), and at that point
-- `deAllDecls` does not exist yet.  Registering unit by unit is the same sequence of
-- `registerEffectDomain` calls the flattened list produces, so the resulting table is
-- the same value; spelling it this way is what keeps the concatenation from being
-- built twice per analyze.
export
populateEffectDomainsGraph : GraphCtx ->
  List Decl ->
  List (String, List Decl) ->
  Unit
populateEffectDomainsGraph gctx coreDecls modules =
  seedEffectDomains gctx ()
  populateGo gctx coreDecls
  populateUnitsGo gctx modules

populateUnitsGo : GraphCtx -> List (String, List Decl) -> Unit
populateUnitsGo _gctx [] = ()
populateUnitsGo gctx ((_, prog) :: rest) =
  populateGo gctx prog
  populateUnitsGo gctx rest

populateGo : GraphCtx -> List Decl -> Unit
populateGo _gctx [] = ()
populateGo gctx ((DEffect _ name domain axes origin _) :: rest) =
  registerEffectDomain gctx (EffLabel name origin) domain axes
  populateGo gctx rest
populateGo gctx (_ :: rest) = populateGo gctx rest

-- build an atom from a WRITTEN annotation atom.  A bare label takes the
-- domain's top; a written parameter becomes the element of the label's domain
-- it spells; a parameter of the wrong shape for the domain is diagnosed by
-- `checkOneEffectParam` and takes the top here.  Pure: validation is a
-- separate pass.  A named parameter is a binder-bound authority; until the
-- authority representation lands it elaborates as the top.
-- A named parameter is the binder's authority variable, shared with every
-- other occurrence in the same signature.  A name no binder in the signature
-- introduces is a resolve error already, and a binder of another domain is
-- `reportBinderDomains`'s; either takes the domain's top here, so the body is
-- not held to a bound the signature could not state.
atomOfWrittenIn : GraphCtx -> SigVars -> EffAtomTy -> Atom
atomOfWrittenIn gctx sv a =
  let l = EffLabel a.eatLabel a.eatOrigin
  match (a.eatParam, dtopFor gctx l)
    (EPName n, top) => match binderAtDomain top n sv
      Some cell => Atom l (AVar cell)
      None => atomWith l top
    (EPProduct axes, PProduct schema) if axisNamesArgument axes =>
      Atom l (AProduct (map (writtenAxisTerm sv axes) schema))
    (p, top) => atomWith l (writtenParam top p)

-- The authority variable of the binder [n], where its domain is the one [top] is
-- the top of.  A cell of no domain (`PUnit`) stands for a binder of any.
binderAtDomain : Param -> String -> SigVars -> Option (Ref Authvar)
binderAtDomain top n sv = do
  cell <- lookupAssoc n sv.svAuths
  match authvarDomain cell
    PUnit => Some cell
    domain => if sameDomainTop top domain then Some cell else None

-- One axis of a product that names an argument: the named argument's
-- variable, whose domain is that axis's; a written value; or the axis's top
-- where the atom leaves it out.
writtenAxisTerm : SigVars ->
  List (String, EffParamTy) ->
  (String, Param) ->
  (String, Authority)
writtenAxisTerm sv written (name, top) = match lookupAssoc name written
  Some (EPName n) => match binderAtDomain top n sv
    Some cell => (name, AVar cell)
    None => (name, authTop top)
  Some p => match writtenAxis (name, p)
    (_, PUnit) => (name, authTop top)
    (_, v) => (name, AConst (canonParam v))
  None => (name, authTop top)

export
atomsOfWritten : GraphCtx -> List EffAtomTy -> List Atom
atomsOfWritten gctx ls = atomsOfWrittenIn gctx emptySigVars ls

export
atomsOfWrittenIn : GraphCtx -> SigVars -> List EffAtomTy -> List Atom
atomsOfWrittenIn gctx sv ls = atomsNorm (flatMap (writtenAtoms gctx sv) ls)

-- `IO` is shorthand: written in a row it stands for the host labels the drive's
-- target grants, each over its whole domain (`tcIoJoin`), so no row the checker
-- holds has an atom named `IO` (EFFECTS-SEMANTICS §7).
writtenAtoms : GraphCtx -> SigVars -> EffAtomTy -> List Atom
writtenAtoms gctx sv a =
  if writesIo a then gctx.config.value.tcIoJoin else [atomOfWrittenIn gctx sv a]

-- validate every written effect param in a program's type annotations against
-- the registry: a Prefix label's pattern must pass prefixPatternOk; an atomic
-- label rejects a param outright.  Runs as a side-effecting pass (errors via
-- pushTypeError) — the OCaml side does this inline in atom_of_written.
export
checkEffectParams : ModuleCtx -> List Decl -> Unit
checkEffectParams _mctx [] = ()
checkEffectParams mctx (d :: rest) =
  checkEffectParamsDecl mctx d
  checkEffectParams mctx rest

checkEffectParamsDecl : ModuleCtx -> Decl -> Unit
checkEffectParamsDecl mctx (DTypeSig _ _ t _) = checkEffectParamsTy mctx t
checkEffectParamsDecl mctx (DExtern (ExternDecl { edTy = t, ... })) =
  checkEffectParamsTy mctx t
  each (checkExternAtom mctx) (writtenAtomsOf t)
checkEffectParamsDecl mctx (DAttrib _ d) = checkEffectParamsDecl mctx d
checkEffectParamsDecl mctx (DData { dataCtors = ctors }) =
  fold
    (_ v => match v
      Variant _ payload => checkEffectParamsTys mctx (payloadAstTypes payload))
    ()
    ctors
checkEffectParamsDecl mctx (DTypeAlias { tyAliasRhs = rhs }) =
  checkEffectParamsTy mctx rhs
checkEffectParamsDecl mctx (DNewtype { newtypeFieldTy = t }) =
  checkEffectParamsTy mctx t
checkEffectParamsDecl mctx (DInterface { methods = ms }) =
  fold
    (_ m => match m
      IfaceMethod _ t _ _ =>
        checkEffectParamsTy mctx t
        each
          (refuseUnplacedParams mctx)
          (flatMap (c => c.constraintArgs) (sigConstraintsOf t)))
    ()
    ms
checkEffectParamsDecl mctx (DImpl { tys = tys, reqs = reqs, implSource = source }) =
  each (refuseUnplacedParams mctx) tys
  refuseImplHeadRows mctx (implIfaceLoc source) tys
  each
    (r => match r
      Require { requireArgs = args, requireLoc = at } =>
        each (refuseUnplacedParams mctx) args
        each (refuseHeadRow mctx "an argument of a `requires` clause" at) args)
    reqs
checkEffectParamsDecl _mctx _ = ()

-- An impl's head, a `requires` and a method's own context are read with
-- their aliases expanded, and a parameter of an alias the expansion could not
-- place (`aliasExpansion`) is refused here, where the alias is written,
-- wherever in the type it was left: a head is matched by its shape and a
-- context is discharged at a use, so neither elaborates the name where it
-- stands.  The rest of a method's type does, and refuses it there.
refuseUnplacedParams : ModuleCtx -> Ty -> Unit
refuseUnplacedParams mctx ty =
  each
    ((n, loc) =>
      pushTypeErrorOncePerSite
        mctx
        TAuthorityKind
        (orElseLoc loc (firstTyLoc ty))
        (nameNotAuthorityMsg n))
    (unplacedIn None ty)

-- Each such parameter [ty] names, with the nearest span around it: an atom
-- keeps the alias declaration's span, so one in a row is placed at the type
-- the row is on.
unplacedIn : Option Loc -> Ty -> List (String, Option Loc)
unplacedIn at (TyVar n) = unplacedName at n
unplacedIn _ (TyCon {}) = []
unplacedIn at (TyApp a b) =
  let here = orElseLoc (firstTyLoc a) at
  unplacedIn here a ++ unplacedIn here b
unplacedIn at (TyFun a b) = unplacedIn at a ++ unplacedIn at b
unplacedIn at (TyTuple ts) = flatMap (unplacedIn at) ts
unplacedIn at (TyEffect atoms _ t) =
  flatMap (unplacedAtom (orElseLoc (firstTyLoc t) at)) atoms ++ unplacedIn at t
unplacedIn at (TyRow atoms _ l) = flatMap (unplacedAtom (orElseLoc l at)) atoms
unplacedIn at (TyAuth terms l) = flatMap (unplacedTerm (orElseLoc l at)) terms
unplacedIn at (TyQual t terms l) =
  flatMap (unplacedTerm (orElseLoc l at)) terms ++ unplacedIn at t
unplacedIn at (TyNamed _ t _) = unplacedIn at t
unplacedIn at (TyConstrained cs t) =
  flatMap
      (c => match c
        Constraint { constraintArgs = args } => flatMap (unplacedIn at) args)
      cs
    ++ unplacedIn at t

unplacedAtom : Option Loc -> EffAtomTy -> List (String, Option Loc)
unplacedAtom at atom = unplacedTerm at atom.eatParam

unplacedTerm : Option Loc -> EffParamTy -> List (String, Option Loc)
unplacedTerm at (EPName n) = unplacedName at n
unplacedTerm at (EPProduct axes) = flatMap (snd >> unplacedTerm at) axes
unplacedTerm _ (EPTop | EPLit _ | EPSet _ | EPIn _ _ _) = []

unplacedName : Option Loc -> String -> List (String, Option Loc)
unplacedName at n = if isSome (unplacedParamProblem n) then [(n, at)] else []

-- A declaration's `Authority L` parameter, or a constructor's existential
-- `(q : Authority L)` binder, has L's domain, so each use of it in the
-- declaration, at an atom or an index slot, must be of that domain, as a
-- signature's binder must (`reportBinderDomains`). Runs after
-- `registerAllData`: an index slot's domain is read from the kind table.
export
checkDeclAuthorityUses : ModuleCtx -> List Decl -> Unit
checkDeclAuthorityUses mctx ds = each (checkDeclAuthorityUsesDecl mctx) ds

-- An extern's row written through a type alias, held to `checkExternAtom` as a
-- row written in place is.  Runs after the module's aliases are registered.
export
checkExternAliases : ModuleCtx -> List Decl -> Unit
checkExternAliases mctx ds = each (checkExternAliasesDecl mctx) ds

checkExternAliasesDecl : ModuleCtx -> Decl -> Unit
checkExternAliasesDecl mctx (DAttrib _ d) = checkExternAliasesDecl mctx d
checkExternAliasesDecl mctx (DExtern (ExternDecl { edTy = t, ... })) =
  each
    (a => checkExternAtom mctx { a | eatLoc = firstTyLoc t })
    (flatMap (aliasedAtomsOf mctx) (typeHeadsOf t))
checkExternAliasesDecl _ _ = ()

checkDeclAuthorityUsesDecl : ModuleCtx -> Decl -> Unit
checkDeclAuthorityUsesDecl mctx (DAttrib _ d) =
  checkDeclAuthorityUsesDecl mctx d
checkDeclAuthorityUsesDecl mctx (DData { dataParams = ps, dataParamKinds = ks, dataCtors = ctors, dataCtorBinders = bss }) =
  let heads = flatMap (declaredAuthority mctx.mcGraph) (zipParamKinds ps ks)
  fold
    (_ cb => match cb
      (Variant _ payload, bs) =>
        checkDeclAuthorityDomains mctx heads bs (payloadAstTypes payload))
    ()
    (zipCtorBinders ctors bss)
-- An alias's right-hand side elaborates only where the alias is used, so its
-- qualifiers are judged here too, as a signature's are.
checkDeclAuthorityUsesDecl mctx (DTypeAlias { tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs }) =
  let heads = flatMap (declaredAuthority mctx.mcGraph) (zipParamKinds ps ks)
  checkDeclAuthorityDomains mctx heads [] [rhs]
  let named = namedArgTypes rhs
  let slots = map fst (authArgBindersIn mctx [] rhs)
  let uses = authorityUsesOf mctx rhs
  let domainOf n = match lookupAssoc n heads
    Some top => Some top
    None if authorityBinderBound named slots n => lookupAssoc n uses
    None => None
  let written =
    flatMap
      (q => map (n => (n, snd q)) (authTermNames (fst q)))
      (writtenQualifiers rhs)
  reportUnboundAuthorityNamesAs binderNoDomainMsg mctx rhs domainOf written
  each
    ((terms, loc) =>
      each
        (pushTypeErrorOncePerSite mctx TEffectParam loc)
        (qualifierLiteralProblems mctx domainOf terms))
    (writtenQualifiers rhs)
checkDeclAuthorityUsesDecl mctx (DNewtype { newtypeParams = ps, newtypeParamKinds = ks, newtypeCtorBinders = bs, newtypeFieldTy = t }) = checkDeclAuthorityDomains
  mctx
  (flatMap (declaredAuthority mctx.mcGraph) (zipParamKinds ps ks))
  bs
  [t]
-- No other declaration declares an `Authority` parameter: a signature's
-- binders are checked with the signature (`reportBinderDomains`), and an
-- interface parameter cannot be an authority.
checkDeclAuthorityUsesDecl _mctx _ = ()

-- The head's authorities and a constructor's own binders, then each use in
-- [fields] against them. A binder never repeats a head parameter's name:
-- resolve refuses that (`duplicateCtorBinders`).
checkDeclAuthorityDomains : ModuleCtx ->
  List (String, Param) ->
  List (String, KindAnn) ->
  List Ty ->
  Unit
checkDeclAuthorityDomains _mctx _ _ [] = ()
checkDeclAuthorityDomains mctx heads bs (t :: ts) =
  let declared =
    heads
      ++ flatMap (b => declaredAuthority mctx.mcGraph (fst b, Some (snd b))) bs
  let names = map fst declared
  let uses =
    filterList
      (u => contains (fst u) names)
      (flatMap (authorityUsesOf mctx) (t :: ts))
  if isEmptyL uses then () else reportBinderDomains mctx t (declared ++ uses)

declaredAuthority : GraphCtx -> (String, Option KindAnn) -> List (String, Param)
declaredAuthority gctx (p, Some (KindAuthority l o _ _)) =
  [(p, dtopFor gctx (EffLabel l o))]
declaredAuthority _gctx _ = []

-- Each constructor with its existential binders; a declaration without the
-- binder list (every constructor binds none) pairs each with none.
zipCtorBinders : List Variant ->
  List (List (String, KindAnn)) ->
  List (Variant, List (String, KindAnn))
zipCtorBinders [] _ = []
zipCtorBinders (v :: vs) (b :: bs) = (v, b) :: zipCtorBinders vs bs
zipCtorBinders (v :: vs) [] = (v, []) :: zipCtorBinders vs []

zipParamKinds : List String ->
  List (Option KindAnn) ->
  List (String, Option KindAnn)
zipParamKinds (p :: ps) (k :: ks) = (p, k) :: zipParamKinds ps ks
zipParamKinds _ _ = []

-- ── Declared-kind consistency (EFFECTS-SEMANTICS §6.4, §6.5) ──────────────
-- Declaring a kind creates an obligation between the head and the body.  Runs
-- AFTER `registerAllData` (like `checkUndeterminedRetEffVars`), because the
-- "is this slot Effect-kinded" reads (`rowArgNames`) consult the kind table.
--
-- (a) declared kind CONTRADICTED by usage: `data Async (e : Type) a = Mk (Unit
--     -> <e> a)` — or, the compulsory-migration case, an UNANNOTATED `e` in an
--     effect-tail / Effect-slot position, which §6.3 says can never be
--     `Effect`-kinded by inference.  Both are `T-EFFECT-KIND-MISMATCH`, at the
--     field whose position demands the kind.
-- (b) declared `Effect` but used as an ordinary type (`data Box (e : Effect) a
--     = Mk e`): the same code.  A phantom `Effect` parameter — declared and
--     never used — is LEGAL (§6.4 (b)).
-- (c) an interface parameter: an unannotated parameter whose methods put it
--     at a slot that co-occurs with an effect tail (the retired inference rule)
--     needs `(f : Effect -> Type -> Type)`; a declared arrow kind whose slots
--     disagree with that evidence is reported the same way.
-- (d) `requires`-chain agreement (§6.5), for a superinterface declared in the
--     SAME module: the parameter's resolved kinds must equal the super's.
-- (e) every written type the declaration holds (a signature, a field, an alias
--     right-hand side, a method, an extern) agrees with the kinds of what it
--     applies (`reportWrittenKinds`), and gives each variable one kind
--     (`reportMixedVariables`), [sc] the module's.  An annotation in a
--     body is judged where it converts (`astTypeFreshTbl`).
export
checkDeclaredKinds : ModuleCtx -> KindScope -> List Decl -> Unit
checkDeclaredKinds mctx sc prog = checkDeclaredKindsGo mctx sc prog prog

checkDeclaredKindsGo : ModuleCtx -> KindScope -> List Decl -> List Decl -> Unit
checkDeclaredKindsGo mctx sc prog xs0 = go xs0
  where
    go [] = ()
    go (d :: rest) =
      checkDeclaredKindsDecl mctx sc prog d
      go rest

checkDeclaredKindsDecl : ModuleCtx -> KindScope -> List Decl -> Decl -> Unit
checkDeclaredKindsDecl mctx sc prog x0 = go x0
  where
    go (DAttrib _ d) = go d
    -- An effect label's domain schema is declared on its head as a data type's
    -- kinds are: a Product declares its axes, nothing else does.
    go (DEffect _ name domain axes _ loc) =
      checkDomainAxes mctx loc name domain axes
    go (DData { dataVis = vis, dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataCtorBinders = bs, dataOrigin = o, dataNameLoc = nloc, dataCtorLocs = clocs }) =
      let fieldTys = flatMap (v => payloadAstTypes (variantPayload v)) vs
      checkAuthorityKindLabels
        mctx
        (ks ++ flatMap (b => map (x => Some (snd x)) b) bs)
      checkHeadKinds mctx n nloc ps ks fieldTys
      checkPhantomAuthorityExport
        mctx
        vis
        n
        (authorityParamNames ps ks)
        (ctorsAt nloc clocs vs)
      reportWrittenKinds
        mctx
        sc
        (headParamKinds sc o n ps)
        nloc
        (map (t => (Some KType, t)) fieldTys)
    go (DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeFieldTy = fty, newtypeCtorBinders = bs, newtypeOrigin = o, newtypeNameLoc = nloc }) =
      checkAuthorityKindLabels mctx (ks ++ map (b => Some (snd b)) bs)
      checkHeadKinds mctx n nloc ps ks [fty]
      reportWrittenKinds mctx sc (headParamKinds sc o n ps) nloc [
        (Some KType, fty),
      ]
    go (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs, tyAliasOrigin = o, tyAliasNameLoc = nloc }) =
      checkAuthorityKindLabels mctx ks
      checkAliasPatternSlots mctx (zipParamKinds ps ks) rhs
      checkHeadKinds mctx n nloc ps ks [rhs]
      reportWrittenKinds mctx sc (headParamKinds sc o n ps) nloc [
        (Some KType, rhs),
      ]
    go (DInterface { name, typarams, typaramKinds, supers, methods, ifaceOrigin = o, ... }) =
      checkIfaceHeadKinds
        mctx
        name
        typarams
        (padAnns typarams typaramKinds)
        methods
      let declared = zipL typarams (optionOr [] (sc.ksIfaces o name))
      checkSuperKinds mctx sc prog name declared methods supers
      each
        ((IfaceMethod _ mty _ mloc) =>
          reportMixedVariables mctx declared mloc [mty]
          reportWrittenKinds mctx sc declared mloc [(Some KType, mty)])
        methods
    go (DTypeSig _ _ ty loc) =
      reportMixedVariables mctx [] (Some loc) [ty]
      reportWrittenKinds mctx sc [] (Some loc) [(Some KType, ty)]
    go (DExtern (ExternDecl { edTy = ty, edLoc = loc })) =
      reportMixedVariables mctx [] (Some loc) [ty]
      reportWrittenKinds mctx sc [] (Some loc) [(Some KType, ty)]
    go _ = ()

-- An alias parameter of an ordinary `Authority L` kind admits an exact
-- element, which an `Authority L*` slot of the right-hand side refuses, so
-- the declaration is refused where it is written rather than at whichever
-- use passes one.
checkAliasPatternSlots : ModuleCtx ->
  List (String, Option KindAnn) ->
  Ty ->
  Unit
checkAliasPatternSlots mctx params rhs =
  let slots = patternSlotNamesIn mctx [] rhs
  fold
    (_ pk => match pk
      (p, Some (KindAuthority l _ False loc)) =>
        if contains p slots then
          pushTypeErrorOncePerSite
            mctx
            TAuthorityPattern
            loc
            (ordinaryInPatternSlotMsg p l)
      _ => ())
    ()
    params

-- `Authority L` ranges over the domain `L` declares (§6.1); a label that
-- declares none — an atomic one, `IO` included — has no authorities to range
-- over, so the kind is refused at the label rather than admitted as a slot
-- every index trivially fills.
checkAuthorityKindLabels : ModuleCtx -> List (Option KindAnn) -> Unit
checkAuthorityKindLabels mctx anns =
  fold
    (_ a => match a
      Some k => checkAuthorityKindLabel mctx k
      None => ())
    ()
    anns

checkAuthorityKindLabel : ModuleCtx -> KindAnn -> Unit
checkAuthorityKindLabel mctx (KindAuthority l o pat loc) =
  match dtopFor mctx.mcGraph (EffLabel l o)
    PUnit =>
      pushTypeErrorOncePerSite
        mctx
        TAuthorityKind
        loc
        (authorityAtomicLabelMsg
          mctx.mcCells.currentModuleRef.value
          (EffLabel l o))
    top =>
      if pat && not (domainHasPatterns top) then
        pushTypeErrorOncePerSite
          mctx
          TAuthorityPattern
          loc
          (patternDomainMsg ("Authority " ++ l ++ "*") l)
checkAuthorityKindLabel mctx (KindArrow a b) =
  checkAuthorityKindLabel mctx a
  checkAuthorityKindLabel mctx b
checkAuthorityKindLabel _mctx _ = ()

-- A constructor CARRYING an `Authority` parameter in no field is a phantom
-- index: applying it proves nothing, so it may invent any authority.  Its
-- declaring module is trusted with that (an `export data` handle's raw
-- descriptor), exactly as it is trusted with an extern's row; a module that
-- exports the constructor itself hands that trust to every importer, which
-- §4.1 forbids.  Every constructor of a `public export data` with an
-- `Authority` parameter must therefore carry it, and carrying is decided by
-- `tyCarries`, not by mention: `List (Handle p)` mentions `p` and carries
-- nothing, since `[]` inhabits it at every index.
checkPhantomAuthorityExport : ModuleCtx ->
  DataVis ->
  String ->
  List String ->
  List (Variant, Option Loc) ->
  Unit
checkPhantomAuthorityExport mctx x0 tyName xs0 variants = go x0 xs0
  where
    go VisPublic (p :: ps) =
      fold
        (_ (v, loc) =>
          let tys = payloadAstTypes (variantPayload v)
          if anyList (tyCarries mctx [] p) tys then
            ()
          else
            pushTypeErrorOnceAt
              mctx
              TAuthorityPhantomExport
              loc
              (phantomExportMsg
                tyName
                (variantName v)
                p
                (anyList (joinsAuthority p) (flatMap writtenQualifiers tys))))
        ()
        variants
      go VisPublic ps
    go _ _ = ()

-- Does a qualifier write [p] as one term among others?
joinsAuthority : String -> (List EffParamTy, Option Loc) -> Bool
joinsAuthority p (terms, _) =
  listLen terms > 1 && contains p (authTermNames terms)

-- Each constructor with the span of its name, or [tyLoc], the type's own, where the
-- declaration records none.
ctorsAt : Option Loc ->
  List (Option Loc) ->
  List Variant ->
  List (Variant, Option Loc)
ctorsAt _ _ [] = []
ctorsAt tyLoc (loc :: locs) (v :: vs) =
  (v, orElseLoc loc tyLoc) :: ctorsAt tyLoc locs vs
ctorsAt tyLoc [] (v :: vs) = (v, tyLoc) :: ctorsAt tyLoc [] vs

-- The head's `Authority`-kinded parameter names, positional with the kinds.
authorityParamNames : List String -> List (Option KindAnn) -> List String
authorityParamNames params anns =
  flatMap
    (pk => match snd pk
      Some (KindAuthority _ _ _ _) => [fst pk]
      _ => [])
    (zipL params (padAnns params anns))

-- A field CARRIES the parameter [p] when every value of the field's type
-- holds a value at [p]'s authority: a qualifier (`String @p`), the
-- parameter itself, a tuple with a carrying component, or an index `H … p …`
-- of a head whose every constructor carries that parameter (`Handle p`, by
-- the head's own constructors) — not `List (Handle p)`, whose `[]` carries
-- nothing, and not an arrow, which an idle closure inhabits.  A head whose
-- constructors an importer cannot apply (`export data`, a private head) is
-- trusted: only its declaring module builds a value of it, so holding one is
-- holding that module's word.  A builtin container (`List`, `Array`) has no
-- registered constructors and carries nothing.  Recursion through a head
-- assumes the head carries (the greatest fixpoint): a finite value bottoms
-- out in a carrying constructor, or the type is empty.
-- An alias is its expansion (§6.4), so `Q p` over `type Q (p : Authority L) = String @p`
-- carries, and an alias that leaves its parameter unused does not.
tyCarries : ModuleCtx -> List TabKey -> String -> Ty -> Bool
tyCarries mctx seen p x0 = go x0
  where
    go (TyVar n) = n == p
    go (TyQual t ps _) =
      isNonEmptyL ps && allList (q => authTermNames [q] == [p]) ps || go t
    go (TyTuple ts) = anyList (tyCarries mctx seen p) ts
    go (TyConstrained _ t) = go t
    go (TyNamed _ t _) = go t
    go (t@(TyApp _ _)) = match expandAliasHeadTy mctx t
      e@(TyApp _ _) => match tyAppSpine e
        (TyCon { tyConName = n, tyConOrigin = o }, args) =>
          argsCarry mctx seen p (tyTabKey o n) 0 args
        _ => False
      expanded => go expanded
    go (TyCon {} | TyFun _ _ | TyEffect _ _ _ | TyRow _ _ _ | TyAuth _ _) =
      False

-- Argument [i] of head [key] carries [p] when the head's parameter [i]
-- carries and the argument is [p] itself or carries it.
argsCarry : ModuleCtx ->
  List TabKey ->
  String ->
  TabKey ->
  Int ->
  List Ty ->
  Bool
argsCarry mctx seen p key i0 xs0 = go i0 xs0
  where
    go _ [] = False
    go i (arg :: rest) =
      paramCarries mctx seen key i && tyCarries mctx seen p arg
        || go (i + 1) rest

paramCarries : ModuleCtx -> List TabKey -> TabKey -> Int -> Bool
paramCarries mctx seen key i
  | anyList (k => tabKeyEq k key) seen = True
  | otherwise =
    match lookupTab key mctx.mcGraph.crossRun.universeDataCtors.value
      None => False
      Some (VisPublic, params, variants) => match get i params
        None => False
        Some q =>
          allList
            (v =>
              anyList
                (tyCarries mctx (key :: seen) q)
                (payloadAstTypes (variantPayload v)))
            variants
      Some _ => True

-- data / newtype / alias heads: [fieldTys] are every type the declaration's
-- body mentions.  A report is placed at the first of them that carries a
-- location, and at the declaration's name [nameLoc] when none does, as a
-- field that applies one variable to others does not.
checkHeadKinds : ModuleCtx ->
  String ->
  Option Loc ->
  List String ->
  List (Option KindAnn) ->
  List Ty ->
  Unit
checkHeadKinds mctx name nameLoc params anns fieldTys =
  let rowNames =
    dedup (flatMap effTailNames fieldTys ++ flatMap (rowArgNames mctx) fieldTys)
  checkHeadKindsGo
    mctx
    name
    (orElseLoc (firstTyLocList fieldTys) nameLoc)
    rowNames
    fieldTys
    params
    (padAnns params anns)

checkHeadKindsGo : ModuleCtx ->
  String ->
  Option Loc ->
  List String ->
  List Ty ->
  List String ->
  List (Option KindAnn) ->
  Unit
checkHeadKindsGo mctx name loc rowNames fieldTys xs0 xs1 = go xs0 xs1
  where
    go [] _ = ()
    go (p :: ps) (a :: anns) =
      match a
        None =>
          if contains p rowNames then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (unannotatedRowParamMsg name p)
        Some KindEffect =>
          if anyList (tyVarTypeOcc mctx [] p) fieldTys then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (effectParamAsTypeMsg name p)
        Some (k@(KindArrow _ _)) =>
          if kindAnnHasEffect k then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (effectArrowOnDataHeadMsg name p k)
        Some KindType =>
          if contains p rowNames then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (typeParamAsRowMsg name p)
        Some (KindAuthority _ _ _ _) =>
          if contains p rowNames then
            pushTypeErrorOnceAt
              mctx
              TAuthorityKind
              loc
              (authorityParamAsRowMsg name p)
          else if anyList (tyVarTypeOcc mctx [] p) fieldTys then
            pushTypeErrorOnceAt
              mctx
              TAuthorityKind
              loc
              (authorityParamAsTypeMsg name p)
      go ps anns
    go _ [] = ()

-- does the type variable [p] occur in a TYPE position of [t] — anywhere but an
-- effect tail or an `Effect`-kinded argument slot of a head whose kinds are known:
-- a registered one, or a variable of [scope]?
tyVarTypeOcc : ModuleCtx -> List (String, List Kind) -> String -> Ty -> Bool
tyVarTypeOcc mctx scope p x0 = go x0
  where
    go (TyVar n) = n == p
    go (TyEffect _ _ t) = go t
    go (TyRow _ _ _) = False
    go (TyNamed _ t _) = go t
    go (TyQual t _ _) = go t
    go (TyFun a b) = go a || go b
    go (TyTuple ts) = anyList (tyVarTypeOcc mctx scope p) ts
    go (TyConstrained _ t) = go t
    go (TyApp a b) = match tyAppSpine (TyApp a b)
      (TyCon { tyConName = n, tyConOrigin = o }, args) =>
        occursIn
          (tabNameLookup
            mctx.mcCells.dataParamNameIndexRef.value
            (tyTabKey o n))
          args
      (TyVar h, args) => h == p || occursIn (lookupAssoc h scope) args
      (hd, args) => go hd || occursIn None args
    go (TyCon {} | TyAuth _ _) = False
    occursIn kinds args = match kinds
      Some ks if listLen args <= listLen ks =>
        tyVarTypeOccSlots mctx scope p ks args
      _ => anyList (tyVarTypeOcc mctx scope p) args

-- per slot: a bare `p` at a KRow slot is a ROW occurrence (skipped); anything
-- else is walked as a type.
tyVarTypeOccSlots : ModuleCtx ->
  List (String, List Kind) ->
  String ->
  List Kind ->
  List Ty ->
  Bool
tyVarTypeOccSlots mctx scope p xs0 xs1 = go xs0 xs1
  where
    go (KRow :: ks) ((TyVar _) :: ts) = go ks ts
    go ((KAuth _ _) :: ks) ((TyVar _) :: ts) = go ks ts
    go (_ :: ks) (t :: ts) = tyVarTypeOcc mctx scope p t || go ks ts
    go _ _ = False

-- A variable has one kind (EFFECTS-SEMANTICS §6.2), so a name written as an
-- effect row and as a type is refused, in the types [tys] of one signature,
-- annotation or impl head.  [declared] are the kinds of an interface's parameters
-- around a method: one of kind `Type` is a type wherever the method writes it.
-- A data type's or an alias's own parameters are `checkHeadKinds`'s.
export
reportMixedVariables : ModuleCtx ->
  List (String, Kind) ->
  Option Loc ->
  List Ty ->
  Unit
reportMixedVariables mctx declared site tys =
  let scope =
    fold
      (qualifiedKindScope mctx)
      (map ((n, k) => (n, kindParams k)) declared)
      tys
  let written =
    tys ++ flatMap (c => c.constraintArgs) (flatMap sigConstraintsOf tys)
  let isType n = match lookupAssoc n declared
    Some KType => True
    _ => anyList (tyVarTypeOcc mctx scope n) written
  each
    (n =>
      pushTypeErrorOncePerSite
        mctx
        TEffectKindMismatch
        (orElseLoc (findMap (writtenTypeSpan site) tys) mctx.mcLoc)
        (mixedVariableMsg n))
    (filterList
      isType
      (dedup (flatMap (t => effTailNames t ++ rowArgNamesIn mctx scope t) tys)))

-- interface heads (c): the retired co-occurrence inference is the EVIDENCE.
checkIfaceHeadKinds : ModuleCtx ->
  String ->
  List String ->
  List (Option KindAnn) ->
  List IfaceMethod ->
  Unit
checkIfaceHeadKinds mctx name xs0 xs1 methods = go xs0 xs1
  where
    go [] _ = ()
    go (p :: ps) (a :: anns) =
      let inferred = ifaceParamKindsOf p methods
      let loc = firstIfaceMethodLoc methods
      match a
        Some (k@(KindArrow _ _)) =>
          let want = kindAnnSlots mctx.mcGraph k
          if isNonEmptyL inferred
            && listLen inferred == listLen want
            && anyRowDeclaredType inferred want then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (ifaceSlotDeclaredTypeMsg name p k)
        Some KindEffect =>
          pushTypeErrorOnceAt
            mctx
            TEffectKindMismatch
            loc
            (ifaceParamEffectKindMsg name p)
        Some (KindAuthority _ _ _ _) =>
          pushTypeErrorOnceAt
            mctx
            TAuthorityKind
            loc
            (ifaceParamAuthorityKindMsg name p)
        _ =>
          if anyKRow inferred then
            pushTypeErrorOnceAt
              mctx
              TEffectKindMismatch
              loc
              (unannotatedGradedParamMsg name p inferred)
      go ps anns
    go _ [] = ()

-- a slot the methods use as an effect row that the annotation declares `Type`
anyRowDeclaredType : List Kind -> List Kind -> Bool
anyRowDeclaredType (KRow :: _) (KType :: _) = True
anyRowDeclaredType (_ :: gs) (_ :: ws) = anyRowDeclaredType gs ws
anyRowDeclaredType _ _ = False

firstIfaceMethodLoc : List IfaceMethod -> Option Loc
firstIfaceMethodLoc [] = None
firstIfaceMethodLoc ((IfaceMethod _ mty _ nameLoc) :: _) =
  orElseLoc (firstTyLoc mty) nameLoc

-- (d) `requires` chain, same module only: the sub's resolved kinds for the
-- parameters it applies the super to (its [own] kinds, by parameter) must
-- equal the super's own resolved kinds at those positions.
checkSuperKinds : ModuleCtx ->
  KindScope ->
  List Decl ->
  String ->
  List (String, Kind) ->
  List IfaceMethod ->
  List Super ->
  Unit
checkSuperKinds mctx sc prog name own methods xs0 = go xs0
  where
    go [] = ()
    go ((Super { superHead = sh, superParams = sps, superOrigin = so, superLoc = loc }) :: rest) =
      -- The scan of [prog] is last: only a mismatch needs it.
      if not (reportIfaceArity mctx sc so sh loc (listLen sps))
        && not (kindsAgree so sh sps)
        && declaresIface prog sh then
        pushTypeErrorOnceAt
          mctx
          TEffectKindMismatch
          (firstIfaceMethodLoc methods)
          (requiresKindMsg name sh)
      go rest
    kindsAgree so sh sps =
      let subKinds = map (p => optionOr KType (lookupAssoc p own)) sps
      let superKinds = optionOr [] (sc.ksIfaces so sh)
      allList (pair => kindEq (fst pair) (snd pair)) (zipL subKinds superKinds)

declaresIface : List Decl -> String -> Bool
declaresIface [] _ = False
declaresIface ((DAttrib _ d) :: rest) n = declaresIface (d :: rest) n
declaresIface ((DInterface { name, ... }) :: rest) n =
  name == n || declaresIface rest n
declaresIface (_ :: rest) n = declaresIface rest n

checkEffectParamsTy : ModuleCtx -> Ty -> Unit
checkEffectParamsTy mctx (TyFun (TyNamed n a d) b) =
  checkAuthorityBinder (mctxAtIfSome (firstTyLoc a) mctx) n a b
  checkBinderDomain mctx n a d
  checkEffectParamsTy mctx a
  checkEffectParamsTy mctx b
checkEffectParamsTy mctx (TyFun a b) =
  checkEffectParamsTy mctx a
  checkEffectParamsTy mctx b
-- An index literal (`Handle "config/*"`) is validated where the index is
-- elaborated (`authArgOf`), which knows the slot's declared domain.
checkEffectParamsTy mctx (TyApp a b) =
  checkEffectParamsTy mctx a
  checkEffectParamsTy mctx b
checkEffectParamsTy _mctx (TyAuth _ _) = ()
checkEffectParamsTy mctx (TyTuple ts) = checkEffectParamsTys mctx ts
checkEffectParamsTy mctx (TyEffect labels _ t) =
  checkEffectAtoms mctx labels
  checkEffectParamsTy mctx t
-- A bare row atom (#997) carries written effect params exactly like
-- `TyEffect` above (`Async <Net "example.com"> Unit` must be domain-checked
-- the same as the degenerate `Async (<Net "example.com"> Unit) Unit`) —
-- without this arm the bare spelling silently skipped `T-EFFECT-PARAM`
-- domain validation entirely (S1: a way to mint an invalid `Net` capability
-- no other spelling admits).
checkEffectParamsTy mctx (TyRow labels _ _) = checkEffectAtoms mctx labels
checkEffectParamsTy mctx (TyConstrained _ t) = checkEffectParamsTy mctx t
checkEffectParamsTy mctx (TyNamed _ t _) = checkEffectParamsTy mctx t
checkEffectParamsTy mctx (TyQual t _ _) = checkEffectParamsTy mctx t
checkEffectParamsTy _mctx (TyCon {} | TyVar _) = ()

-- An extern's row states what its host function performs, on every target.
-- `IO` is shorthand for the labels a target grants, so it would state a
-- different row per target, and none where a target grants no host label.
checkExternAtom : ModuleCtx -> EffAtomTy -> Unit
checkExternAtom mctx a =
  if writesIo a then
    pushTypeErrorOnceAt
      mctx
      TFfiIoRow
      (orElseLoc a.eatLoc mctx.mcLoc)
      "an `extern` may not write `IO` in its type: `IO` is shorthand for the labels the target grants, and an extern's row states what its host function performs; write those labels"

-- Is this written atom the shorthand `IO`, and not a label a module declares
-- under that name?
writesIo : EffAtomTy -> Bool
writesIo a = labelKey (EffLabel a.eatLabel a.eatOrigin) == "IO"

-- The effect atoms the type constructor [head] stands for, when it is an alias.
aliasedAtomsOf : ModuleCtx -> TabKey -> List EffAtomTy
aliasedAtomsOf mctx head = match aliasRow mctx.mcCells.aliasTableRef.value head
  Some (_, rhs) =>
    writtenAtomsOf rhs ++ flatMap (aliasedAtomsOf mctx) (typeHeadsOf rhs)
  None => []

-- Every type constructor a type names.
export
typeHeadsOf : Ty -> List TabKey
typeHeadsOf t = map ((n, o) => tyTabKey o n) (writtenHeads t)

-- Every effect atom a type writes, in any row of it.
writtenAtomsOf : Ty -> List EffAtomTy
writtenAtomsOf (TyFun a b) = writtenAtomsOf a ++ writtenAtomsOf b
writtenAtomsOf (TyApp a b) = writtenAtomsOf a ++ writtenAtomsOf b
writtenAtomsOf (TyTuple ts) = flatMap writtenAtomsOf ts
writtenAtomsOf (TyEffect atoms _ t) = atoms ++ writtenAtomsOf t
writtenAtomsOf (TyRow atoms _ _) = atoms
writtenAtomsOf (TyConstrained _ t) = writtenAtomsOf t
writtenAtomsOf (TyNamed _ t _) = writtenAtomsOf t
writtenAtomsOf (TyQual t _ _) = writtenAtomsOf t
writtenAtomsOf (TyAuth _ _ | TyCon {} | TyVar _) = []

checkEffectParamsTys : ModuleCtx -> List Ty -> Unit
checkEffectParamsTys _mctx [] = ()
checkEffectParamsTys mctx (t :: ts) =
  checkEffectParamsTy mctx t
  checkEffectParamsTys mctx ts

checkEffectAtoms : ModuleCtx -> List EffAtomTy -> Unit
checkEffectAtoms mctx atoms =
  if any writesParam atoms then
    checkEachEffectAtom mctx atoms
    checkWrittenElementCap mctx atoms

writesParam : EffAtomTy -> Bool
writesParam a = match a.eatParam
  EPTop => False
  _ => True

-- A row written in a type, its parameters checked wherever the type stands: a
-- malformed one takes its domain's top (`atomOfWrittenIn`), which says more than
-- was written.  A declaration's type is read more than once, so each report
-- folds at its site.
writtenRowE : ModuleCtx -> SigVars -> List EffAtomTy -> List String -> EffRow
writtenRowE mctx etbl labels tail =
  checkEffectAtoms mctx labels
  EffRow
    (atomsOfWrittenIn mctx.mcGraph etbl labels)
    (tailCell mctx.mcGraph etbl tail)

checkEachEffectAtom : ModuleCtx -> List EffAtomTy -> Unit
checkEachEffectAtom _mctx [] = ()
checkEachEffectAtom mctx (a :: rest) =
  match a.eatParam
    EPTop => ()
    p =>
      let l = EffLabel a.eatLabel a.eatOrigin
      checkOneEffectParam
        (mctxAtIfSome a.eatLoc mctx)
        l
        (dtopFor mctx.mcGraph l)
        p
  checkEachEffectAtom mctx rest

-- A row keeps the elements it writes for one label as a set, at most
-- `setCardCap` of them once covered ones are dropped, with no merged Set past
-- that size. Past either, inference would fold them into one wider element,
-- so a written bound would admit more than it says; it is refused at the
-- label's first atom instead (`writtenSetProblem`).
checkWrittenElementCap : ModuleCtx -> List EffAtomTy -> Unit
checkWrittenElementCap _mctx [] = ()
checkWrittenElementCap mctx (a :: rest) =
  let l = EffLabel a.eatLabel a.eatOrigin
  let onLabel b = labelKey (EffLabel b.eatLabel b.eatOrigin) == labelKey l
  let same = filterList onLabel rest
  let others = filterList (b => not (onLabel b)) rest
  let top = dtopFor mctx.mcGraph l
  match writtenSetProblem (flatMap (writtenElement top) (a :: same))
    Some why => pushEffectParamError mctx a.eatLoc l why
    None => ()
  checkWrittenElementCap mctx others

writtenElement : Param -> EffAtomTy -> List Param
writtenElement top a = match a.eatParam
  EPName _ => []
  EPProduct axes if axisNamesArgument axes => [
    writtenParam
      top
      (EPProduct (filterList (ax => not (isEPName (snd ax))) axes)),
  ]
  p => [writtenParam top p]

-- A written parameter must be an element of its label's domain: a Prefix
-- label takes one non-empty pattern or exact element, a Set label takes a
-- set or a single member, a Product label takes its axes or a bare host
-- pattern, and an atomic label takes nothing.  A named authority is checked at its binder.
-- The rule is `effectParamProblems`; this reports each problem at the atom.
checkOneEffectParam : ModuleCtx -> EffLabel -> Param -> EffParamTy -> Unit
checkOneEffectParam mctx l top p =
  fold
    (_ why => pushEffectParamError mctx None l why)
    ()
    (effectParamProblems l top p ++ wildcardProblems top p)

pushEffectParamError : ModuleCtx -> Option Loc -> EffLabel -> String -> Unit
pushEffectParamError mctx loc label why =
  let help =
    if standsForHostLabel label then
      hostLabelHiddenHelp (effLabelName label)
    else
      ""
  pushTypeErrorHelpOncePerSite
    mctx
    TEffectParam
    loc
    (effectParamMsg mctx.mcCells.currentModuleRef.value label why)
    help

-- A binder an effect atom names must have a type the domain can abstract
-- (a `String`, in this increment), and every label naming it must draw
-- from one domain: an authority has exactly one domain.
checkAuthorityBinder : ModuleCtx -> String -> Ty -> Ty -> Unit
checkAuthorityBinder mctx n a rest =
  match filterList (u => fst u == n) (authorityUsesOf mctx rest)
    [] => ()
    (_, top) :: others =>
      if isBinderTy a then
        ()
      else
        pushTypeError mctx TAuthorityBinder (binderTypeMsg n (ppTy a))

-- A written binder domain, `(n : String @L)`, names a label whose domain has
-- elements, for a binder of a type the domain can abstract.
checkBinderDomain : ModuleCtx -> String -> Ty -> Option EffAtomTy -> Unit
checkBinderDomain _mctx _ _ None = ()
checkBinderDomain outer n a (Some l) =
  let mctx = mctxAtIfSome l.eatLoc outer
  let label = EffLabel l.eatLabel l.eatOrigin
  if isBinderTy a then match dtopFor mctx.mcGraph label
    PUnit =>
      pushTypeError
        mctx
        TEffectParam
        (effectParamMsg
          mctx.mcCells.currentModuleRef.value
          label
          (atomicLabelParamText label))
    top =>
      if l.eatPattern && not (domainHasPatterns top) then
        pushTypeError
          mctx
          TAuthorityPattern
          (patternDomainMsg ("@" ++ l.eatLabel ++ "*") l.eatLabel)
  else
    pushTypeError mctx TAuthorityBinder (binderDomainTypeMsg n (ppTy a))

-- The same for every argument of a type written where no declaration is, whose atoms
-- the conversion checks.
export
checkBinderDomains : ModuleCtx -> Ty -> Unit
checkBinderDomains mctx ty =
  let domains = namedArgDomains ty
  each
    ((n, a) =>
      checkBinderDomain mctx n a (optionOr None (lookupAssoc n domains)))
    (namedArgTypes ty)

isStringTy : Ty -> Bool
isStringTy (TyCon { tyConName = n }) = n == "String"
isStringTy _ = False

-- The bound a named argument's type writes for its binder,
-- `(p : String @FileRead "cfg/*")`: a qualifier of literals alone on `String`.
-- A qualifier that names another argument is not one.
binderBoundOf : Ty -> Option (List EffParamTy)
binderBoundOf (TyQual t ps _)
  | isStringTy t && isNonEmptyL ps && allList namesNoArgument ps = Some ps
binderBoundOf _ = None

-- Whether a named argument of this type can be an authority binder: a `String`,
-- with or without a bound written on it.
isBinderTy : Ty -> Bool
isBinderTy a = isStringTy a || isSome (binderBoundOf a)

-- The named arguments of [spine] that write a bound and that [named] names as
-- an authority, each with the domain the bound is read in and the bound.  One
-- that nothing names binds no authority, and its type is the bounded text.
export
writtenBinderBounds : GraphCtx ->
  Ty ->
  List String ->
  List (String, (Param, Authority))
writtenBinderBounds gctx spine named =
  filterMap
    ((n, a) => match binderBoundOf a
      Some lits if contains n named => Some (n, literalsAuthority gctx lits)
      _ => None)
    (namedArgTypes spine)

-- The authority a qualifier of literals alone writes, with the domain it is read
-- in: its labels', or without one the domain the literals' shape gives.
literalsAuthority : GraphCtx -> List EffParamTy -> (Param, Authority)
literalsAuthority gctx lits =
  let top = qualifierDomainTop (labelledTops gctx lits) lits
  (top, authJoinAll (heldLiterals top lits))

-- Each of [lits] as an element of the domain whose top is [top].
heldLiterals : Param -> List EffParamTy -> List Authority
heldLiterals top lits =
  map (p => AConst (writtenParam top (unlabelledTerm p))) lits

-- Two Products are one domain only when their schemas agree, and two Prefix
-- labels only when they compare elements in one order.
sameDomainTop : Param -> Param -> Bool
sameDomainTop p q = domainKey p == domainKey q && orderKey p == orderKey q

sigVarsWithRows : List (String, Ref Effvar) -> SigVars -> SigVars
sigVarsWithRows rows sv = SigVars { sv | svRows = rows ++ sv.svRows }

export
sigVarsWithAuths : List (String, Ref Authvar) -> SigVars -> SigVars
sigVarsWithAuths auths sv = SigVars { sv | svAuths = auths ++ sv.svAuths }

-- [inner]'s binders shadow [outer]'s of the same name.  An alias's right-hand side
-- does not see the signature's constructor variables, so their kinds stay outside.
sigVarsUnion : SigVars -> SigVars -> SigVars
sigVarsUnion inner outer = SigVars {
  svRows = inner.svRows ++ outer.svRows,
  svAuths = inner.svAuths ++ outer.svAuths,
  svKinds = inner.svKinds,
  svAlias = inner.svAlias,
}

-- An authority has exactly one domain: a name the signature uses at two
-- labels of different domains — as its binder's written domain, an atom's
-- parameter or an index slot, in any pair — is reported once, whatever binds it.
export
reportBinderDomains : ModuleCtx -> Ty -> List (String, Param) -> Unit
reportBinderDomains mctx ty uses =
  each
    (u =>
      let clashes =
        filter (v => fst v == fst u && not (sameDomainTop (snd u) (snd v))) uses
      match clashes
        v :: _ =>
          pushTypeErrorAt
            mctx
            TAuthorityDomain
            (firstTyLoc ty)
            (domainClashMsg (fst u) (snd u) (snd v))
        [] => ())
    uses

-- Two labels of one shape that compare in different orders are named by their
-- orders; the message is the same whichever of the two uses is met first.
domainClashMsg : String -> Param -> Param -> String
domainClashMsg n p q
  | domainKey p /= domainKey q = binderDomainMsg n
  | orderKey p < orderKey q = binderOrderMsg n (orderKey p, orderKey q)
  | otherwise = binderOrderMsg n (orderKey q, orderKey p)

-- A name is an authority binder of the signature only where something binds
-- it: a named argument (of type `String`, else `checkAuthorityBinder` reports
-- it and it binds nothing) or an `Authority`-kinded index slot.  An atom or a
-- qualifier that names it is a USE; a use of a name nothing binds is a type
-- variable used as an authority, reported by `reportUnboundAuthorityNames`.
export
authorityBinderBound : List (String, Ty) -> List String -> String -> Bool
authorityBinderBound named authNames n = match lookupAssoc n named
  Some a => isBinderTy a
  None => contains n authNames

-- Every authority name the signature writes (`<L n>`, `String @n`) must be
-- one of its binders.  Resolve admits any name written to the left; here the
-- kind is known, so a type variable used as an authority is reported, once at
-- each atom or qualifier that writes it.
--
-- A qualifier naming a `String` named argument that no atom or index slot of
-- the signature names reads an authority with no domain: an authority is an
-- element of one label's domain (§4.1), and nothing here says which, so the
-- qualifier could bound nothing.  That is `T-AUTHORITY-DOMAIN`, the report
-- for a binder at two domains, since one domain is exactly one.  A qualifier
-- naming a named argument of another type is `T-AUTHORITY-BINDER` here (an
-- atom naming one is reported by `checkAuthorityBinder`).  The names a joined
-- qualifier writes must likewise share one domain.
-- Only a signature's own arguments bind an authority: a field's type and a function
-- type inside a signature name theirs for the reader, so the repair for those is a
-- parameter.  [unboundArgument] is that message for the arguments of [ty] itself.
-- A binder whose written domain is not one is `checkBinderDomain`'s report.
export
reportUnboundAuthorityNames : ModuleCtx -> Ty -> SigVars -> Unit
reportUnboundAuthorityNames mctx ty sv =
  reportUnboundAuthorityNamesAs
    binderNoDomainMsg
    mctx
    ty
    (authBinderDomain sv)
    (authorityNamesWritten mctx.mcGraph ty)

-- The domain of the authority [sv] binds [n] to.
authBinderDomain : SigVars -> String -> Option Param
authBinderDomain sv n =
  map (cell => authvarDomain cell) (lookupAssoc n sv.svAuths)

-- [domainOf] is the domain of a name bound as an authority, and [written] the names
-- judged, each with the span of the atom or qualifier that writes it.
reportUnboundAuthorityNamesAs : (String -> String) ->
  ModuleCtx ->
  Ty ->
  (String -> Option Param) ->
  List (String, Option Loc) ->
  Unit
reportUnboundAuthorityNamesAs unboundArgument mctx ty domainOf written =
  let named = namedArgTypes ty
  let domains = namedArgDomains ty
  let nested = argumentNamesWithin ty
  fold
    (_ use =>
      let n = fst use
      let loc = orElseLoc (snd use) (firstTyLoc ty)
      if isSome (domainOf n) then
        ()
      else match lookupAssoc n named
        Some a =>
          if isBinderTy a && not (namesAtomicDomain mctx.mcGraph domains n) then
            pushTypeErrorAt mctx TAuthorityDomain loc (unboundArgument n)
        None => pushTypeErrorAt mctx TAuthorityKind loc (if contains
          n
          nested then
          nestedBinderMsg n
        else
          nameNotAuthorityMsg n))
    ()
    (dedupLocated written [])
  let qualifiers =
    map (q => (authTermNames (fst q), snd q)) (writtenQualifiers ty)
  fold
    (_ q =>
      fold
        (_ n => match lookupAssoc n named
          Some a =>
            if isBinderTy a then
              ()
            else
              pushTypeErrorAt
                mctx
                TAuthorityBinder
                (orElseLoc (snd q) (firstTyLoc ty))
                (qualifierBinderTypeMsg n (ppTy a))
          None => ())
        ()
        (fst q))
    ()
    qualifiers
  each
    ((loc, why) => pushTypeErrorAt mctx TAuthorityDomain loc why)
    (joinDomainProblems domainOf ty)

-- The names a joined qualifier of [t] writes share one domain; [domainOf] gives a
-- name's.  Each qualifier that does not, at its span.
joinDomainProblems : (String -> Option Param) -> Ty -> List (Option Loc, String)
joinDomainProblems domainOf t =
  filterMap
    (q =>
      let names = authTermNames (fst q)
      match filterMap domainOf names
        top :: rest if not (allList (sameDomainTop top) rest) =>
          Some (orElseLoc (snd q) (firstTyLoc t), joinDomainMsg names)
        _ => None)
    (writtenQualifiers t)

-- First occurrence of each name, keeping its span.
dedupLocated : List (String, Option Loc) ->
  List (String, Option Loc) ->
  List (String, Option Loc)
dedupLocated [] acc = reverseL acc
dedupLocated ((n, l) :: rest) acc =
  -- Bound: the input is the authority names one written type contains.
  -- lint-disable-next-line rule-list-as-set
  if isSome (lookupAssoc n acc) then
    dedupLocated rest acc
  else
    dedupLocated rest ((n, l) :: acc)

-- Every qualifier the type writes, its terms with its span.
writtenQualifiers : Ty -> List (List EffParamTy, Option Loc)
writtenQualifiers (TyQual t ps l) = (ps, l) :: writtenQualifiers t
writtenQualifiers (TyEffect _ _ t) = writtenQualifiers t
writtenQualifiers (TyApp a b) = writtenQualifiers a ++ writtenQualifiers b
writtenQualifiers (TyFun a b) = writtenQualifiers a ++ writtenQualifiers b
writtenQualifiers (TyTuple ts) = flatMap writtenQualifiers ts
writtenQualifiers (TyConstrained _ t) = writtenQualifiers t
writtenQualifiers (TyNamed _ t _) = writtenQualifiers t
writtenQualifiers (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

-- The names written in authority position, atom parameters and qualifiers,
-- each with the span of the atom or qualifier that writes it.
export
authorityNamesWritten : GraphCtx -> Ty -> List (String, Option Loc)
authorityNamesWritten gctx (TyQual t ps l) =
  map (n => (n, l)) (authTermNames ps) ++ authorityNamesWritten gctx t
authorityNamesWritten gctx (TyEffect atoms _ t) =
  flatMap (atomAuthorityName gctx) atoms ++ authorityNamesWritten gctx t
authorityNamesWritten gctx (TyRow atoms _ _) =
  flatMap (atomAuthorityName gctx) atoms
authorityNamesWritten gctx (TyApp a b) =
  authorityNamesWritten gctx a ++ authorityNamesWritten gctx b
authorityNamesWritten gctx (TyFun a b) =
  authorityNamesWritten gctx a ++ authorityNamesWritten gctx b
authorityNamesWritten gctx (TyTuple ts) =
  flatMap (authorityNamesWritten gctx) ts
authorityNamesWritten gctx (TyConstrained _ t) = authorityNamesWritten gctx t
authorityNamesWritten gctx (TyNamed _ t _) = authorityNamesWritten gctx t
authorityNamesWritten _gctx (TyCon {} | TyVar _ | TyAuth _ _) = []

atomAuthorityName : GraphCtx -> EffAtomTy -> List (String, Option Loc)
atomAuthorityName gctx a = map (b => (fst b, a.eatLoc)) (namedAtomBinder gctx a)

-- Does the argument [n] write a domain on a label that has none?
namesAtomicDomain : GraphCtx ->
  List (String, Option EffAtomTy) ->
  String ->
  Bool
namesAtomicDomain gctx domains n = match lookupAssoc n domains
  Some (Some l) => match dtopFor gctx (EffLabel l.eatLabel l.eatOrigin)
    PUnit => True
    _ => False
  _ => False

-- The arguments named anywhere in a type, those of the function types inside it too.
argumentNamesWithin : Ty -> List String
argumentNamesWithin (TyNamed n t _) = n :: argumentNamesWithin t
argumentNamesWithin (TyFun a b) = argumentNamesWithin a ++ argumentNamesWithin b
argumentNamesWithin (TyApp a b) = argumentNamesWithin a ++ argumentNamesWithin b
argumentNamesWithin (TyTuple ts) = flatMap argumentNamesWithin ts
argumentNamesWithin (TyEffect _ _ t) = argumentNamesWithin t
argumentNamesWithin (TyConstrained _ t) = argumentNamesWithin t
argumentNamesWithin (TyQual t _ _) = argumentNamesWithin t
argumentNamesWithin (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

export
namedArgTypes : Ty -> List (String, Ty)
namedArgTypes (TyFun (TyNamed n a _) b) = (n, a) :: namedArgTypes b
namedArgTypes (TyFun _ b) = namedArgTypes b
namedArgTypes (TyConstrained _ t) = namedArgTypes t
namedArgTypes _ = []

-- Every authority use a signature writes: a binder an atom names, each with
-- the domain top of its label, and a bare name in an `Authority`-kinded
-- index slot, with the slot's declared label's.  A name used at two domains
-- is diagnosed by `checkAuthorityBinder`; the first use decides here.
authorityUsesOf : ModuleCtx -> Ty -> List (String, Param)
authorityUsesOf mctx ty =
  let stated =
    binderDomainsIn mctx.mcGraph ty
      ++ namedAtomBinders mctx.mcGraph ty
      ++ authArgBindersIn mctx [] ty
  let named = map fst stated ++ map fst (authorityNamesWritten mctx.mcGraph ty)
  stated
    ++ map
      ((n, (top, _)) => (n, top))
      (writtenBinderBounds mctx.mcGraph ty named)

-- The binders a signature writes a domain for, `(n : String @L)`, each with
-- the domain its authority is drawn from: the label's, or for a Product label
-- its primary axis's, the axis a string lifts into.  An atomic label has no
-- domain and gives none (`checkBinderDomain` reports it).
export
binderDomainsIn : GraphCtx -> Ty -> List (String, Param)
binderDomainsIn gctx (TyNamed n t (Some l)) =
  let own = match dtopFor gctx (EffLabel l.eatLabel l.eatOrigin)
    PUnit => []
    PProduct ((_, axis) :: _) => [(n, subTopOf axis)]
    top => [(n, top)]
  own ++ binderDomainsIn gctx t
binderDomainsIn gctx (TyNamed _ t None) = binderDomainsIn gctx t
binderDomainsIn gctx (TyFun a b) =
  binderDomainsIn gctx a ++ binderDomainsIn gctx b
binderDomainsIn gctx (TyApp a b) =
  binderDomainsIn gctx a ++ binderDomainsIn gctx b
binderDomainsIn gctx (TyTuple ts) = flatMap (binderDomainsIn gctx) ts
binderDomainsIn gctx (TyEffect _ _ t) = binderDomainsIn gctx t
binderDomainsIn gctx (TyConstrained _ t) = binderDomainsIn gctx t
binderDomainsIn gctx (TyQual t _ _) = binderDomainsIn gctx t
binderDomainsIn _gctx (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

-- The bare names sitting in `Authority`-kinded argument slots of registered
-- heads and of the abstract heads [scope] gives kinds to, with the slot's domain:
-- the twin of `rowArgNamesIn` for authorities.
export
authArgBindersIn : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List (String, Param)
authArgBindersIn mctx scope ty =
  authSlotNamesIn mctx scope (kauthArgVarNames mctx.mcGraph) ty

-- The names sitting in pattern-ranging `Authority L*` slots, the slots a
-- bare name inherits its range from (`binderIsPattern`).
export
patternSlotNamesIn : ModuleCtx -> List (String, List Kind) -> Ty -> List String
patternSlotNamesIn mctx scope ty =
  authSlotNamesIn mctx scope patternArgVarNames ty

patternArgVarNames : List Kind -> List Ty -> List String
patternArgVarNames ((KAuth _ True) :: ks) ((TyVar n) :: as2) =
  n :: patternArgVarNames ks as2
patternArgVarNames ((KAuth _ True) :: ks) ((TyAuth ps _) :: as2) =
  authTermNames ps ++ patternArgVarNames ks as2
patternArgVarNames (_ :: ks) (_ :: as2) = patternArgVarNames ks as2
patternArgVarNames _ _ = []

kauthArgVarNames : GraphCtx -> List Kind -> List Ty -> List (String, Param)
kauthArgVarNames gctx ((KAuth l _) :: ks) ((TyVar n) :: as2) =
  (n, dtopFor gctx l) :: kauthArgVarNames gctx ks as2
kauthArgVarNames gctx ((KAuth l _) :: ks) ((TyAuth ps _) :: as2) =
  map (n => (n, dtopFor gctx l)) (authTermNames ps)
    ++ kauthArgVarNames gctx ks as2
-- A join of names only parses as a row (`authArgOf` refuses it there); its
-- names are still authorities the slot's label ranges over.
kauthArgVarNames gctx ((KAuth l _) :: ks) ((TyRow [] names _) :: as2) =
  map (n => (n, dtopFor gctx l)) names ++ kauthArgVarNames gctx ks as2
kauthArgVarNames gctx (_ :: ks) (_ :: as2) = kauthArgVarNames gctx ks as2
kauthArgVarNames _gctx _ _ = []

export
namedAtomBinders : GraphCtx -> Ty -> List (String, Param)
namedAtomBinders gctx ty = atomBindersIn (namedAtomBinder gctx) ty

-- The names an atom's parameter binds, each with its domain: the label's for
-- the whole parameter, and for a product's axis that axis's own. An axis the
-- schema does not declare binds nothing; it is reported as unknown.
namedAtomBinder : GraphCtx -> EffAtomTy -> List (String, Param)
namedAtomBinder gctx a = match a.eatParam
  EPName n => [(n, dtopFor gctx (EffLabel a.eatLabel a.eatOrigin))]
  _ => axisAtomBinders gctx a

axisAtomBinders : GraphCtx -> EffAtomTy -> List (String, Param)
axisAtomBinders gctx a = match (
  a.eatParam,
  dtopFor gctx (EffLabel a.eatLabel a.eatOrigin),
)
  (EPProduct axes, PProduct schema) =>
    flatMap
      (ax => match (snd ax, lookupAxis (fst ax) schema)
        (EPName n, Some top) => [(n, subTopOf top)]
        _ => [])
      axes
  _ => []

-- Only a leading row describes forcing a binding. Rows reached through an
-- arrow remain that arrow's latent effects, even for a function-valued binding.
export
bindingForceFromAst : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  EffRow
bindingForceFromAst mctx etbl tvs ty =
  optionOr pureRow (writtenBindingForce mctx etbl tvs ty)

-- The leading row of a binding's written type.  An alias means its expansion
-- here as everywhere a type is written: `v : SS` with `type SS = <Sign> Int`
-- is bounded by `<Sign>` exactly as `v : <Sign> Int` is.
export
writtenBindingForce : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  Option EffRow
writtenBindingForce mctx etbl tvs ty =
  map
    ((labels, tail, etbl2, _, _) => writtenRowE mctx etbl2 labels tail)
    (leadingRowE mctx etbl tvs (underContext ty))

-- A written type without the context it is written under.
underContext : Ty -> Ty
underContext (TyConstrained _ ty) = underContext ty
underContext ty = ty

-- The row an arrow's written result performs, and what stands under it in the
-- scope it is written in: the `<…>` the result leads with, seen through
-- aliases, so `Int -> SS` elaborates as `Int -> <Sign> Int`.  An alias whose
-- expansion is an arrow or any other unwrapped type adds no row, as the
-- written-out type would not, and is itself what stands there.
returnRowE : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  (EffRow, SigVars, List (String, Mono), Ty)
returnRowE mctx etbl tvs ty = match leadingRowE mctx etbl tvs ty
  Some (labels, tail, etbl2, tvs2, inner) =>
    let row = writtenRowE mctx etbl2 labels tail
    let (etbl3, tvs3, under) = underRowsE mctx labels tail etbl2 tvs2 inner
    (row, etbl3, tvs3, under)
  None => (pureRow, etbl, tvs, ty)

-- A written row is read in two places: before an arrow's result
-- (`returnRowE`) and at the head of a type handed to `fromAstTypeE`, where a
-- binding's signature keeps it (`writtenBindingForce`).  This is the row [ty]
-- leads with there, its atoms and tail names, with what stands under it and
-- the scope both are written in.  An alias is entered only when its
-- right-hand side leads with a row, so its arguments are bound once, by
-- whichever reader expands it.
leadingRowE : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  Option (List EffAtomTy, List String, SigVars, List (String, Mono), Ty)
leadingRowE _ etbl tvs (TyEffect labels tail inner) =
  Some (labels, tail, etbl, tvs, inner)
leadingRowE mctx etbl tvs ty =
  if leadsWithRow
    mctx.mcCells.aliasTableRef.value
    ty then match aliasScopeE mctx etbl tvs ty
    Some (etbl2, tvs2, rhs) => leadingRowE mctx etbl2 tvs2 rhs
    None => None
  else
    None

-- Whether [ty] leads with a row once its aliases are expanded: the question
-- `leadingRowE` answers, asked of the text alone.  PERF: the question is asked at every
-- link of a chain of aliases, so a table with no such right-hand side answers at once.
leadsWithRow : AliasTable -> Ty -> Bool
leadsWithRow _ (TyEffect _ _ _) = True
leadsWithRow aliases ty =
  if not aliases.atRowLed then
    False
  else match tyAppSpine ty
    (TyCon { tyConName = n, tyConOrigin = o }, args) =>
      match aliasRow aliases (tyTabKey o n)
        Some (params, rhs) if listLen params == listLen args =>
          leadsWithRow aliases rhs
        _ => False
    _ => False

-- What stands under the row a reader took, [outer] with the tail names
-- [outerTail].  One row leads a result, so a second row under it
-- (`<A> (<B> T)`, or `<A> N T` for an alias `N a = <B> a`) is on no arrow: its
-- atoms would reach no scheme and no manifest while a reader of the source
-- sees them.  It is refused, and the type under it is what is elaborated.  A
-- row that writes nothing (`<>`) loses nothing and is passed over.
underRowsE : ModuleCtx ->
  List EffAtomTy ->
  List String ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  (SigVars, List (String, Mono), Ty)
underRowsE mctx outer outerTail etbl0 tvs0 ty0 = go etbl0 tvs0 ty0
  where
    go etbl tvs ty = match leadingRowE mctx etbl tvs ty
      Some (labels, tail, etbl2, tvs2, inner) =>
        if not (isEmptyL labels && isEmptyL tail) then
          let place = rowPlaceOf etbl ty
          pushTypeErrorOncePerSite
            mctx
            TEffectKindMismatch
            (orElseLoc place.rpLoc mctx.mcLoc)
            (rowUnderRowMsg
              (shownRow place.rpScope etbl0 outer outerTail)
              (shownRow place.rpScope etbl2 labels tail))
        go etbl2 tvs2 inner
      None => (etbl, tvs, ty)

-- A row written where neither reader stands: a type argument, a tuple's
-- component, an arrow's domain, a field.  Nothing would carry its atoms, so it
-- is refused at [place] and not dropped.  A row that writes nothing is passed
-- over.  [etbl] is the scope the row is written in.
refuseStrayRow : ModuleCtx ->
  RowPlace ->
  SigVars ->
  List EffAtomTy ->
  List String ->
  Unit
refuseStrayRow mctx place etbl labels tail =
  if not (isEmptyL labels && isEmptyL tail) then
    pushTypeErrorOncePerSite
      mctx
      TEffectKindMismatch
      (orElseLoc place.rpLoc mctx.mcLoc)
      (strayRowMsg (shownRow place.rpScope etbl labels tail))

-- Where a row is reported: the place, and the alias whose right-hand side the text
-- there is of.
data RowPlace = RowPlace { rpLoc : Option Loc, rpScope : Option AliasUse }

-- The place of the row that [ty], a type of the scope [etbl], leads with.  A row of
-- tail names alone has none of its own, so one in an alias is reported where the
-- alias is used.
rowPlaceOf : SigVars -> Ty -> RowPlace
rowPlaceOf etbl ty = match (rowSiteOf ty, etbl.svAlias)
  (None, Some use) => aliasPlace use
  (loc, scope) => RowPlace { rpLoc = loc, rpScope = scope }

aliasPlace : AliasUse -> RowPlace
aliasPlace use = RowPlace { rpLoc = use.auLoc, rpScope = use.auWithin }

-- A row written in the scope [etbl] as the text of the alias [at], the signature's own
-- where there is none, writes it: with the arguments of each alias between the two in
-- place of its parameters, under the name of the outermost.
shownRow : Option AliasUse ->
  SigVars ->
  List EffAtomTy ->
  List String ->
  ShownRow
shownRow at etbl labels0 tail0 = go None etbl.svAlias labels0 tail0
  where
    depth = aliasDepth at
    go _ (scope@(Some use)) labels tail
      | aliasDepth scope
        > depth =
        match (fst
          (substRowTailsAt use.auLabels use.auGiven (TyRow labels tail None)))
          TyRow given names _ => go (Some use.auName) use.auWithin given names
          _ => ShownRow labels tail (Some use.auName)
    go brought _ labels tail = ShownRow labels tail brought

aliasDepth : Option AliasUse -> Int
aliasDepth None = 0
aliasDepth (Some use) = 1 + aliasDepth use.auWithin

-- Where a type that leads with a row writes it: the row's first atom, and
-- for a row of tail names alone, or one an alias brings, the type itself.
-- Every reader of one text reports a row at one place, so one row is one
-- report.
rowSiteOf : Ty -> Option Loc
rowSiteOf (ty@(TyEffect atoms _ _)) =
  orElseLoc (findMap (atom => atom.eatLoc) atoms) (firstTyLoc ty)
rowSiteOf ty = firstTyLoc ty

-- A binder's type (`prop "p" (x : T)`) is no binding's signature and no
-- arrow's result, so a row it leads with is refused.
export
refuseBinderRow : ModuleCtx -> Ty -> Unit
refuseBinderRow mctx ty =
  match leadingRowE mctx emptySigVars [] (underContext ty)
    Some (labels, tail, etbl, _, _) =>
      refuseStrayRow mctx (rowPlaceOf emptySigVars ty) etbl labels tail
    None => ()

-- An impl's head and a predicate's argument are no binding's signature and no
-- arrow's result either, so a row one leads with is refused: it would give no
-- method a row to perform, and the instance is the one at the type under it.
-- A head and an interface's contexts arrive with their aliases expanded, the
-- atoms keeping the span of the alias declaration, which may be another
-- module's.  So a row that stands in [written] is reported at the type it is
-- on, or at [near], the predicate or head that writes it, when that type has
-- no span; and one an alias leads with at the alias.  The row is the one the
-- alias's arguments give, so `Q <> a` for `type Q (e : Effect) a = <e> a`
-- writes nothing.
refuseHeadRow : ModuleCtx -> String -> Option Loc -> Ty -> Unit
refuseHeadRow mctx place near written =
  let ty = underContext written
  match leadingRowE mctx emptySigVars [] ty
    Some (labels, tail, etbl, _, inner) => match shownRow None etbl labels tail
      ShownRow [] [] _ => ()
      shown =>
        let at = match ty
          TyEffect _ _ _ =>
            orElseLoc (firstTyLoc inner) (orElseLoc near (rowSiteOf ty))
          _ => firstTyLoc ty
        pushTypeErrorOncePerSite
          mctx
          TEffectKindMismatch
          (orElseLoc at mctx.mcLoc)
          (headRowMsg place shown)
    None => ()

export
refuseImplHeadRows : ModuleCtx -> Option Loc -> List Ty -> Unit
refuseImplHeadRows mctx near tys =
  each (refuseHeadRow mctx "an impl's head" near) tys

-- The same for each predicate of a context, and of the contexts a type is
-- written under.  A predicate's argument is a type that is written, so the
-- rest of it is read as any is ([read], `readForReports` in the scope of the
-- type the context is on): a row under its head, in an alias's argument or a
-- type's, is refused there.
refusePredicateRows : ModuleCtx -> (Ty -> Unit) -> List Constraint -> Unit
refusePredicateRows mctx read cs = each (c => each (refuseArg c.constraintLoc) c.constraintArgs) cs
  where
    refuseArg near arg =
      refuseHeadRow mctx "a constraint's argument" near arg
      read arg

-- A written type read for its reports alone.  What a predicate asks for is
-- read where its context is discharged, and an expression's annotation
-- discharges none.
-- PERF: nearly every predicate is over a bare variable, which reports nothing.
readForReports : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Unit
readForReports _ _ _ (TyVar _) = ()
readForReports mctx etbl tvs arg = reported (fromAstTypeE mctx etbl tvs arg)

reported : Mono -> Unit
reported _ = ()

-- PERF: every written type passes here and few have a context, so the reader
-- is built only under one.
-- lint-disable-next-line rule-threaded-invariant
refuseContextRows : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Unit
refuseContextRows mctx etbl tvs (TyConstrained cs under) =
  refusePredicateRows mctx (readForReports mctx etbl tvs) cs
  refuseContextRows mctx etbl tvs under
refuseContextRows _ _ _ _ = ()

-- The tail cell of a written row.  No names is a closed row; one name is that
-- var's shared cell; several (#821) is their JOIN, so `<Stdout | e | e2>`
-- elaborates to the row performing Stdout plus whatever either var does.  A
-- name the table does not know contributes nothing, which is what the
-- single-name case has always done by yielding `None`.
tailCell : GraphCtx -> SigVars -> List String -> Option (Ref Effvar)
tailCell _gctx _ [] = None
tailCell _gctx etbl [n] = lookupAssoc n etbl.svRows
tailCell gctx etbl ns = match tailCellsOf etbl ns
  [] => None
  [cell] => Some cell
  cells => Some (joinCellOf gctx cells)

tailCellsOf : SigVars -> List String -> List (Ref Effvar)
tailCellsOf _ [] = []
tailCellsOf etbl (n :: ns) = match lookupAssoc n etbl.svRows
  Some cell => cell :: tailCellsOf etbl ns
  None => tailCellsOf etbl ns

export
fromAstType : ModuleCtx -> List (String, Mono) -> Ty -> Mono
fromAstType mctx tvs ty = fromAstTypeE mctx emptySigVars tvs ty

-- The type [ty] writes, read from its head: a row it leads with is the
-- caller's to keep (`writtenBindingForce`) and is not part of the type, and a
-- row anywhere under the head is read by the arrow whose result it leads or
-- is refused (`fromAstPartE`).  An impl's head and a predicate's argument are
-- read from the head as well, after `refuseHeadRow` refused a row one leads
-- with: the type under the row is what is read, so the refusal is the one
-- report.
export
fromAstTypeE : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Mono
fromAstTypeE mctx etbl tvs written =
  refuseContextRows mctx etbl tvs written
  let ty = underContext written
  match leadingRowE mctx etbl tvs ty
    Some (labels, tail, etbl2, tvs2, inner) =>
      checkEffectAtoms mctx labels
      let (etbl3, tvs3, under) = underRowsE mctx labels tail etbl2 tvs2 inner
      fromAstPartE mctx etbl3 tvs3 under
    None => fromAstPartE mctx etbl tvs ty

-- A type in a place where no reader takes a row: everything under a type's
-- head but an arrow's result.
fromAstPartE : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Mono
-- OCCURRENCE MINT (#1110): the head Mono's identity is the identity resolve
-- stamped on the `Ty.TyCon` this conversion is reading, and the record pattern
-- puts it in scope for free — there is nowhere else it could come from and no
-- ambient module id to get it wrong from.
-- Bound: recurses once per level of a type on a path Wasm runs, where a where-local go can cost a stack frame per level.
-- lint-disable-next-line rule-threaded-invariant
fromAstPartE mctx etbl tvs (TyCon { tyConName = n, tyConLoc = loc, tyConOrigin = o }) =
  match aliasRow mctx.mcCells.aliasTableRef.value (tyTabKey o n)
    -- Transparent non-parameterized alias (`type Foo = Int`): expand to its RHS,
    -- recursively so alias-of-alias (`type A = Int; type B = A`) flattens.  Cycle
    -- rejection is deferred (stage 4); the non-cyclic corpus terminates.
    Some (params, rhs) if listLen params == 0 =>
      let use = aliasUseOf mctx etbl (tyTabKey o n) n loc [] []
      aliasPartE mctx SigVars { etbl | svAlias = Some use } tvs use rhs
    -- A parameterized alias used UNAPPLIED (`x : Pair`): a type alias is not a
    -- first-class type constructor (DESIGN §3/§9 fork 2), so it must be saturated.
    -- Reject with an arity error and keep the bare TCon so inference continues.
    Some (params, _) =>
      pushTypeErrorOnce mctx TAliasArity (aliasArityMsg n (listLen params) 0)
      tconFrom o n
    _ => tconFrom o n
-- RIGID PRODUCER 1 of 2 (#1110).  A `TyVar` bound by the enclosing scheme
-- resolves to its mono; the FALLBACK — an unbound type-parameter name — is a
-- rigid variable, not a type constructor.  See `Mono.TRigid`.
fromAstPartE mctx etbl tvs (TyVar n) = match lookupAssoc n tvs
  Some t => t
  None =>
    -- An authority binder written where a TYPE goes (`List p` for an
    -- `Authority` binder `p`): a kind error, recovered as a rigid.
    if isSome (lookupAssoc n etbl.svAuths) then
      pushTypeErrorOnceAt mctx TAuthorityKind None (authorityAsTypeMsg n)
    TRigid n
-- A written authority term reached an ordinary (`Type`) slot: only an
-- `Authority`-kinded argument slot consumes one (`kindArgMono`).
fromAstPartE mctx _ _ (TyAuth p loc) =
  pushTypeErrorOncePerSite mctx TAuthorityKind loc (authorityTermAsTypeMsg p)
  tconBuiltin "Unit"
fromAstPartE mctx etbl tvs (TyApp a b) = match tyAppSpine (TyApp a b)
  (TyCon { tyConName = n, tyConLoc = loc, tyConOrigin = o }, args) =>
    fromAstTypeApp mctx etbl tvs o loc n args
  -- #822: an ABSTRACT head with known kinds — an interface typaram of graded kind
  -- (`f e a`, `f : Row -> Type -> Type`).  Anything else stays opaque.
  (TyVar h, args) => fromAstTypeVarApp mctx etbl tvs h args a b
  _ => TApp (fromAstPartE mctx etbl tvs a) (fromAstPartE mctx etbl tvs b)
fromAstPartE mctx etbl tvs (TyFun a b) =
  let domain = fromAstDomainE mctx etbl tvs a
  let (row, etbl2, tvs2, under) = returnRowE mctx etbl tvs b
  TFun domain row (fromAstPartE mctx etbl2 tvs2 under)
fromAstPartE mctx etbl tvs (TyTuple ts) =
  tupleMono (map (fromAstPartE mctx etbl tvs) ts)
fromAstPartE mctx etbl tvs (ty@(TyEffect labels tail t)) =
  checkEffectAtoms mctx labels
  refuseStrayRow mctx (rowPlaceOf etbl ty) etbl labels tail
  fromAstPartE mctx etbl tvs t
fromAstPartE mctx etbl tvs (TyConstrained cs t) =
  refusePredicateRows mctx (readForReports mctx etbl tvs) cs
  fromAstPartE mctx etbl tvs t
-- A binder reached outside an arrow domain is a resolve error already; its
-- type still elaborates so inference can continue.
fromAstPartE mctx etbl tvs (TyNamed _ t _) = fromAstPartE mctx etbl tvs t
fromAstPartE mctx etbl tvs (TyQual t ps loc) =
  let inner = fromAstPartE mctx etbl tvs t
  refuseBoundOffText mctx t ps loc inner
  qualifyByTerms mctx etbl ps loc inner

-- A bare row atom (#997) reached here means it landed in an ordinary
-- (non-KRow) type slot — `kindArgMono`'s KRow branch (below) is what
-- normally consumes a `TyRow`, routing it through `rowArgOf` instead. Unlike
-- a misplaced `TyEffect` (which unwraps to a REAL user-written type and can
-- keep inferring silently), a `TyRow` has no wrapped type at all — inventing
-- one from nothing would turn a misplaced row (`List <Stdout>`,
-- `data Holder = Holder <Stdout>`) into a silent mistype (`List Unit`).  Push
-- a real diagnostic; `TCon "Unit"` is POST-error recovery only, so inference
-- can keep going, not a value anything should rely on.
fromAstPartE mctx _etbl _tvs (TyRow labels tail loc) =
  pushTypeErrorOncePerSite
    mctx
    TEffectKindMismatch
    loc
    (rowKindMismatchMsg labels tail)
  tconBuiltin "Unit"

-- An arrow's domain: a named argument whose name an effect atom refers to is
-- qualified by that binder's authority; an unreferenced name binds nothing.
fromAstDomainE : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Mono
-- A binder that writes a bound is qualified by its own authority alone: the
-- bound is the variable's (`writtenBinderBounds`), not a second qualifier.
-- Another argument of that name keeps the qualifier it writes beside the
-- binder's, unless the variable's bound lies within it already.
fromAstDomainE mctx etbl tvs (TyNamed n t _) =
  let written = fromAstPartE mctx etbl tvs t
  let own lits = snd (literalsAuthority mctx.mcGraph lits)
  match (lookupAssoc n etbl.svAuths, binderBoundOf t, written)
    (Some cell, Some lits, TQual inner _) if boundWithin cell (own lits) =>
      TQual inner (AVar cell)
    _ => qualifyBy etbl n written
fromAstDomainE mctx etbl tvs t = fromAstPartE mctx etbl tvs t

-- A bound is an authority over a text, so the type a qualifier is written on is
-- `String` (`T-AUTHORITY-BINDER`): no value of another type lies within one, and
-- `List String @p` bounds the list, not its texts.  A type variable takes one too:
-- a use gives it `String`, and any other type is refused at that use.
refuseBoundOffText : ModuleCtx ->
  Ty ->
  List EffParamTy ->
  Option Loc ->
  Mono ->
  Unit
refuseBoundOffText mctx written ps loc inner =
  if isTextType inner || isTypeVariable inner then
    ()
  else
    pushTypeErrorHelpOncePerSite
      mctx
      TAuthorityBinder
      loc
      (boundOffTextMsg written ps)
      (boundOffTextHelp (boundOnLastText written ps))

isTypeVariable : Mono -> Bool
isTypeVariable ty = match normalize ty
  TVar _ => True
  _ => False

-- [ty] with the qualifier [ps] on the `String` that is its last argument.
boundOnLastText : Ty -> List EffParamTy -> Option Ty
boundOnLastText (TyApp f x) ps =
  if isStringTy x then
    Some (TyApp f (TyQual x ps None))
  else
    map (TyApp f) (boundOnLastText x ps)
boundOnLastText _ _ = None

qualifyBy : SigVars -> String -> Mono -> Mono
qualifyBy etbl n t = qualifyByAll etbl [n] t

-- A written qualifier's terms: its names are bounded as `qualifyByAll` bounds
-- them, and a literal term is an element of the names' domain, or of the
-- Prefix domain (a string's own) when the qualifier names none, so
-- `String @("a.com/*" | "b.com/*")` is bounded by the set of both.
qualifyByTerms : ModuleCtx ->
  SigVars ->
  List EffParamTy ->
  Option Loc ->
  Mono ->
  Mono
qualifyByTerms mctx etbl ps loc t =
  let names = authTermNames ps
  let lits = filterList (p => not (isEPName p)) ps
  match lits
    [] => qualifyByAll etbl names t
    _ =>
      let cells = filterMap (n => lookupAssoc n etbl.svAuths) names
      if listLen cells /= listLen names then
        t
      else
        let problems = qualifierLiteralProblems mctx (authBinderDomain etbl) ps
        each (pushTypeErrorOncePerSite mctx TEffectParam loc) problems
        let top =
          qualifierDomainTop
            (map (cell => authvarDomain cell) cells
              ++ labelledTops mctx.mcGraph lits)
            lits
        -- a refused term is left out where a name stands beside it, so a body
        -- held to the name is not refused over the term too
        let held =
          if isNonEmptyL problems && isNonEmptyL cells then
            []
          else
            heldLiterals top lits
        TQual t (authJoinAll (map AVar cells ++ held))

-- A qualifier's literals as elements of its names' domain.  The qualifier writes
-- no label, so a literal of the wrong shape is told what the names range over.
qualifierTermProblems : List String -> Param -> List EffParamTy -> List String
qualifierTermProblems (n :: _) top lits
  | anyList (wrongShape top) lits = [qualifierShapeMsg n (shapeOf top)]
qualifierTermProblems _ top lits =
  writtenTermProblems (EffLabel "qualifier" OriginUnresolved) top lits

-- Each literal term of a written qualifier is an element of the qualifier's domain.
-- A name [domainOf] knows no domain for is reported where names are.
qualifierLiteralProblems : ModuleCtx ->
  (String -> Option Param) ->
  List EffParamTy ->
  List String
qualifierLiteralProblems mctx domainOf ps =
  let gctx = mctx.mcGraph
  let here = mctx.mcCells.currentModuleRef.value
  let names = authTermNames ps
  let named = filterMap domainOf names
  let lits = filterList (p => not (isEPName p)) ps
  if isEmptyL lits || listLen named /= listLen names then
    []
  else
    let tops = named ++ labelledTops gctx lits
    let problems =
      if isEmptyL tops && anyList isEPProduct lits then
        [
          "a qualifier written as axes needs a binder that names its label; write `(p : String) -> <Web p> ... String @(p | Host=\"...\")`",
        ]
      else
        let top = qualifierDomainTop tops lits
        match (unlabelledBeside named top lits
          ++ flatMap (labelledProblems gctx here top) lits)
          [] => qualifierTermProblems names top (map unlabelledTerm lits)
          labelled => labelled
    let src = qualifierSource escStr ps
    map (why => "invalid authority in the qualifier `\{src}`: \{why}") problems

-- The domain of each labelled literal, `@FileRead "a/*"`, whose label takes a
-- parameter.
labelledTops : GraphCtx -> List EffParamTy -> List Param
labelledTops gctx lits =
  filterMap
    (p => match p
      EPIn l o _ => match dtopFor gctx (EffLabel l o)
        PUnit => None
        own => Some own
      _ => None)
    lits

-- A labelled literal is read as its label's atom parameter is, and a
-- qualifier's terms are of one domain, [top].
labelledProblems : GraphCtx -> String -> Param -> EffParamTy -> List String
labelledProblems gctx here top (EPIn l o s) =
  let label = EffLabel l o
  let whose = map (++ hostNamesakeClause here label)
  match dtopFor gctx label
    PUnit => whose [atomicLabelParamText label]
    own => match effectParamProblems label own (EPLit s)
      [] =>
        if sameDomainTop own top then [] else [qualifierLabelOrderMsg l own top]
      problems => whose problems
labelledProblems _ _ _ _ = []

-- The problems of a written authority term's literals, as elements of the
-- domain whose top is [top]: each literal as an atom's parameter is checked,
-- and all of them together as a bound (`writtenSetProblem`). A term with a
-- problem must never be read as the whole domain.
writtenTermProblems : EffLabel -> Param -> List EffParamTy -> List String
writtenTermProblems l top lits =
  let each =
    flatMap (p => effectParamProblems l top p ++ wildcardProblems top p) lits
  match each
    [] => match writtenSetProblem (map (writtenParam top) lits)
      Some why => [why]
      None => []
    _ => each

-- A qualifier's names are bounded by the join of their authorities.  A name
-- that is not an authority binder here is reported by
-- `reportUnboundAuthorityNames`, and the qualifier then bounds nothing.
qualifyByAll : SigVars -> List String -> Mono -> Mono
qualifyByAll etbl ns t =
  let cells =
    flatMap
      (n => match lookupAssoc n etbl.svAuths
        Some cell => [AVar cell]
        None => [])
      ns
  if isNonEmptyL cells && listLen cells == listLen ns then
    TQual t (authJoinAll cells)
  else
    t

-- the opaque fall-through for a TyCon-headed spine: keep the head as a bare
-- `TCon n` and apply the (alias-expanded) argument Monos left-nested.  This is
-- byte-identical to the legacy `TApp (fromAstTypeE a) (fromAstTypeE b)` recursion
-- for a non-alias head, but it does NOT re-dispatch the head through
-- `fromAstTypeE` — critical now that the head being an *alias* has side-effects
-- (the unapplied-alias arity error), and Medaka is strict so a pre-built fallback
-- would fire that error even on the expansion path.
--
-- The `TyConOrigin` parameter (#1110) is the head's ACQUIRED identity, carried
-- from the `Ty.TyCon` `fromAstTypeE`/`fromAstTypeApp` destructured — it is not a
-- new fact and nothing here decides it.  It sits beside the head NAME because
-- that is the one argument it must never drift away from; the spine head is the
-- only `TCon` this function mints.
appFallback : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  TyConOrigin ->
  String ->
  List Ty ->
  Mono
appFallback _mctx _ _ o n [] = tconFrom o n
appFallback mctx etbl tvs o n (a :: as2) =
  foldAppFallback
    mctx
    etbl
    tvs
    (TApp (tconFrom o n) (fromAstPartE mctx etbl tvs a))
    as2

foldAppFallback : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Mono ->
  List Ty ->
  Mono
foldAppFallback mctx etbl tvs acc0 xs0 = go acc0 xs0
  where
    go acc [] = acc
    go acc (a :: as2) = go (TApp acc (fromAstPartE mctx etbl tvs a)) as2

-- a TyCon-headed type-app: a parameterized type-ALIAS head is expanded by binding
-- its params to the supplied argument Monos and recursing on the RHS (transparent,
-- transitive — an alias RHS that names another alias re-expands).  Otherwise: when
-- the head is a data type with a KRow param, refold the spine kind-directed (KRow
-- arg → TEff row); else the opaque `appFallback`.
-- (`o` is the head's acquired identity — see `appFallback`'s note.)
-- `key` is minted ONCE and shared by both lookups below:
-- `tyTabKey` → `mkIdent` → `identOriginOf` allocates on the way (an `Ident`, an
-- `Option`, the `TkIdent`/`TkBare` wrapper), so minting it twice per call — once
-- for `aliasTableRef`, again for `dataParamKindsRef` in the `_ =>` arm below —
-- doubled the allocation on the COMMON path (every non-alias type application)
-- for no reason: the alias arms above the `_ =>` arm never reach the second
-- lookup at all, so they pay for the hoisted `let` exactly what they always
-- paid for the first one. This is a redundant-allocation removal, not a
-- measured perf win — `test/bench.sh` does not run on this box (#1187) and
-- `diff_compiler_perf_scaling` grades a growth ratio, which cannot see a
-- constant factor either way.
fromAstTypeApp : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  TyConOrigin ->
  Option Loc ->
  String ->
  List Ty ->
  Mono
fromAstTypeApp mctx etbl tvs o loc n args =
  let key = tyTabKey o n
  match aliasRow mctx.mcCells.aliasTableRef.value key
    -- Saturated parameterized alias: bind params → arg Monos (alias params shadow
    -- outer tvs of the same name) and expand the RHS through the same seam.
    -- #2121 / §6.2: each argument elaborates at the alias parameter's DECLARED
    -- kind — an `Effect` parameter binds a row cell in the effect table so the
    -- RHS's own occurrence of it (`Later e Int`) reads the written row.
    Some (params, rhs) if listLen params == listLen args =>
      let use = aliasUseOf mctx etbl key n loc params args
      let (etbl2, tvs2) = aliasArgScope mctx etbl tvs key use params args
      aliasPartE mctx etbl2 tvs2 use rhs
    -- Alias applied to the wrong arity: reject, keep the opaque fallback.
    Some (params, _) =>
      pushTypeErrorOnce
        mctx
        TAliasArity
        (aliasArityMsg n (listLen params) (listLen args))
      appFallback mctx etbl tvs o n args
    _ => match appliedKinds mctx.mcCells.dataParamNameIndexRef.value key args
      Some kinds => foldAppKinds mctx etbl tvs (tconFrom o n) kinds args
      _ => appFallback mctx etbl tvs o n args

-- An alias's right-hand side, in its scope, where no reader takes a row: a
-- row it leads with is refused where the alias is used ([use]), and the type
-- under it is what the alias means there.  A part with no span is placed at
-- the use: one of another module's alias has none, its own being a place in
-- that module's file.
aliasPartE : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  AliasUse ->
  Ty ->
  Mono
aliasPartE mctx etbl tvs use written =
  let rhs = locateTyAt use.auLoc written
  match leadingRowE mctx etbl tvs rhs
    Some (labels, tail, etbl2, tvs2, inner) =>
      checkEffectAtoms mctx labels
      refuseStrayRow mctx (aliasPlace use) etbl2 labels tail
      let (etbl3, tvs3, under) = underRowsE mctx labels tail etbl2 tvs2 inner
      fromAstPartE mctx etbl3 tvs3 under
    None => fromAstPartE mctx etbl tvs rhs

-- The scope an applied alias's right-hand side elaborates in: the caller's,
-- with the alias's parameters bound to the arguments (alias parameters shadow
-- the caller's names).
aliasArgScope : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  TabKey ->
  AliasUse ->
  List String ->
  List Ty ->
  (SigVars, List (String, Mono))
aliasArgScope mctx etbl tvs key use params args =
  let kinds =
    optionOrElse
      (_ => map (_ => KType) params)
      (tabNameLookup mctx.mcCells.dataParamNameIndexRef.value key)
  let bound = aliasArgBindings mctx etbl tvs params kinds args
  let scope = sigVarsUnion (fst bound) etbl
  (SigVars { scope | svAlias = Some use }, snd bound ++ tvs)

-- The use at [loc] of the alias [n], of key [key], in the scope [etbl].
aliasUseOf : ModuleCtx ->
  SigVars ->
  TabKey ->
  String ->
  Option Loc ->
  List String ->
  List Ty ->
  AliasUse
aliasUseOf mctx etbl key n loc params args = AliasUse {
  auName = n,
  auLoc = loc,
  auLabels = aliasParamLabels mctx key params,
  auGiven = zipL params args,
  auWithin = etbl.svAlias,
}

-- A saturated alias's right-hand side with the scope it elaborates in, or
-- `None` when the written type is not one.  The readers of a written row
-- (`writtenBindingForce`, `returnRowE`) look through an alias with this, so
-- they read the row `fromAstTypeE` elaborates.  A misapplied alias is not
-- looked through; `fromAstTypeApp` reports it.
aliasScopeE : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Ty ->
  Option (SigVars, List (String, Mono), Ty)
aliasScopeE mctx etbl tvs ty =
  if isEmptyL mctx.mcCells.aliasTableRef.value.atRows then
    None
  else match tyAppSpine ty
    (TyCon { tyConName = n, tyConLoc = loc, tyConOrigin = o }, args) =>
      let key = tyTabKey o n
      match aliasRow mctx.mcCells.aliasTableRef.value key
        Some (params, rhs) if listLen params == listLen args =>
          let use = aliasUseOf mctx etbl key n loc params args
          let (etbl2, tvs2) = aliasArgScope mctx etbl tvs key use params args
          Some (etbl2, tvs2, locateTyAt loc rhs)
        _ => None
    _ => None

-- the alias parameters bound positionally at their declared kinds: (effect
-- table additions, type table additions).  Expansion is a substitution: each
-- parameter denotes its argument, elaborated once in the caller's scope, so
-- the right-hand side reads exactly what the caller would have written in its
-- place.  A KType parameter binds the elaborated Mono; a KRow parameter binds
-- the argument row itself (`aliasRowParamCell`).  Nothing is unified, so no
-- variable the signature does not quantify can stand in for one it does.
aliasArgBindings : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  List String ->
  List Kind ->
  List Ty ->
  (SigVars, List (String, Mono))
aliasArgBindings mctx etbl tvs xs0 xs1 xs2 = go xs0 xs1 xs2
  where
    go (p :: ps) (KRow :: ks) (arg :: args) =
      let cell = aliasRowParamCell mctx.mcGraph (rowArgOf mctx etbl arg)
      let rest = go ps ks args
      (sigVarsWithRows [(p, cell)] (fst rest), snd rest)
    -- An `Authority` alias parameter stands for the written argument wherever
    -- the right-hand side names it: a cell linked to the term, so expansion is a
    -- substitution and records no obligation.
    go (p :: ps) ((KAuth l pat) :: ks) (arg :: args) =
      let cell =
        freshAuthvarRanged
          mctx
          (dtopFor mctx.mcGraph l)
          pat
          (Some (plainBinder p))
      linkAuthvar cell (authArgOf mctx etbl tvs l pat arg)
      let rest = go ps ks args
      (sigVarsWithAuths [(p, cell)] (fst rest), snd rest)
    go (p :: ps) (_ :: ks) (arg :: args) =
      let rest = go ps ks args
      (fst rest, (p, fromAstPartE mctx etbl tvs arg) :: snd rest)
    go _ _ _ = (emptySigVars, [])

-- The effect-table cell an `Effect` alias parameter reads as.  A bare row
-- variable argument (`S e Int`) is the caller's own cell for `e`, the one the
-- written-out signature reads.  Any other row (`S <Net | e> Int`, `S <> Int`)
-- is a cell already solved to that row, the indirection every solved row
-- variable already is.
aliasRowParamCell : GraphCtx -> EffRow -> Ref Effvar
aliasRowParamCell _gctx (EffRow [] (Some cell)) = cell
aliasRowParamCell gctx row = Ref (ELink (newEffvarId gctx ()) row)

-- #822: a spine headed by an interface typaram of GRADED kind — `f e b` must yield
-- the SAME Mono shape a row-indexed data head does (`Async e b` =
-- `TApp (TApp (TCon Async) (TEff row)) b`), which is exactly what lets the instance
-- head unify with the method's abstract one.  The head itself still elaborates as an
-- ordinary tyvar: the grade rides the type INDEX, never the dictionary
-- (EFFECTS-SEMANTICS §6 "Erasure and dispatch are untouched").
--
-- This reads the CALLER'S OWN CLASSIFICATION out of [etbl]/[tvs] rather than
-- re-deriving it from a kind table, and that is the point.  Every seam builds the
-- pair as `etbl = freshEffMap (effTailNames ty ++ rowArgNamesIn scope ty)` and
-- `tvs = freshTvMap (tyVarNames ty MINUS rowArgNamesIn scope ty)`, so "seeded into
-- etbl AND withheld from tvs" is precisely "this seam called it a row" — the two
-- cannot disagree, and there is no name-keyed global to leak.
--
-- It fires at seams with NO graded scope, and that is CORRECT — an earlier version
-- of this comment claimed the opposite ("an unscoped seam withholds nothing, so this
-- arm never fires there"), which was simply false.  A KROW DATA slot withholds too:
-- `rowArgNamesIn` reports the `e` of `D e f` from `dataParamKindsRef` with no interface
-- in the file at all, and `registerVariants`' payload seam withholds by construction
-- (`tvs = ktypeTvs` is KType-only, `etbl = krowEtbl` is KRow-only).  So in
-- `data D e f = MkD (Unit -> <e> Unit) (f e Int)`, the `e` of the abstract-headed
-- `f e Int` reaches this arm unscoped.
-- The result is a FIX, not a leak: pre-#822 that `e` was withheld from tvs and then
-- elaborated by `fromAstTypeE (TyVar n)`'s `optionOr (TCon n)` fallback into a
-- FABRICATED RIGID `TCon "e"` — `getInner : D e f -> f e Int` inferred as
-- `D a b -> b e Int`, an opaque constant no caller can ever satisfy.  It now infers
-- `D a b -> b a Int`.  Pinned by typecheck_error_fixtures/graded_krow_data_slot_abstract_head.mdk.
fromAstTypeVarApp : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  String ->
  List Ty ->
  Ty ->
  Ty ->
  Mono
fromAstTypeVarApp mctx etbl tvs h args a b = match lookupAssoc h etbl.svKinds
  Some kinds if listLen args <= listLen kinds =>
    foldAppKinds
      mctx
      etbl
      tvs
      (fromAstPartE mctx etbl tvs (TyVar h))
      (take (listLen args) kinds)
      args
  _ => unkindedVarApp mctx etbl tvs h args a b

-- A spine whose head nothing gives a kind: each argument is what the caller's
-- tables say it is.
unkindedVarApp : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  String ->
  List Ty ->
  Ty ->
  Ty ->
  Mono
unkindedVarApp mctx etbl tvs h args a b
  | anyRowSlotArg etbl tvs args =
    foldRowSlotArgs mctx etbl tvs (fromAstPartE mctx etbl tvs (TyVar h)) args
  | otherwise =
    TApp (fromAstPartE mctx etbl tvs a) (fromAstPartE mctx etbl tvs b)

-- A bare NAME is a row slot arg iff the caller seeded it into [etbl] and deliberately
-- kept it out of [tvs].
isRowSlotArg : SigVars -> List (String, Mono) -> Ty -> Bool
isRowSlotArg etbl tvs (TyVar n) =
  isSome (lookupAssoc n etbl.svRows) && isNone (lookupAssoc n tvs)
-- A WRITTEN row (#997) is a row, full stop — no name test, and in particular no `Some n`
-- test.  `<Stdout | e>` and `<>` are the same construct with and without a tail, and a
-- `TyRow` is only ever legal in a row-kinded position anyway (that is what
-- `fromAstTypeE`'s TyRow clause exists to say).
--
-- Requiring an open tail here was an S1: it made the SPEC'S OWN `gpure : a -> f <> a`
-- (EFFECTS-SEMANTICS §6, one of the four canonical graded signatures) unspellable — the
-- closed row fell to the opaque fallback and drew `T-EFFECT-KIND-MISMATCH`, a message
-- asserting the slot "isn't row-kinded" when slot 0 of `f` had just been INFERRED KRow
-- from a sibling method.  The same `<>` on a concrete head (`Async <> a`) was accepted,
-- so the two halves of the feature disagreed on one spelling with the abstract half
-- misdiagnosing why.  #823 cannot add the graded core interfaces without this.
isRowSlotArg _ _ (TyRow _ _ _) = True
isRowSlotArg _ _ _ = False

-- monomorphic and short-circuiting on purpose (compiler/AGENTS.md): this runs on
-- every var-headed type-application node the elaborator meets.
anyRowSlotArg : SigVars -> List (String, Mono) -> List Ty -> Bool
anyRowSlotArg etbl tvs xs0 = go xs0
  where
    go [] = False
    go (t :: rest) = isRowSlotArg etbl tvs t || go rest

foldRowSlotArgs : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Mono ->
  List Ty ->
  Mono
foldRowSlotArgs mctx etbl tvs acc0 xs0 = go acc0 xs0
  where
    go acc [] = acc
    go acc (arg :: rest) = go (TApp acc (rowSlotArgMono mctx etbl tvs arg)) rest

rowSlotArgMono : ModuleCtx -> SigVars -> List (String, Mono) -> Ty -> Mono
rowSlotArgMono mctx etbl tvs arg
  | isRowSlotArg etbl tvs arg = TEff (rowArgOf mctx etbl arg)
  | otherwise = fromAstPartE mctx etbl tvs arg

-- refold a kinded type-app spine: a KType arg recurses, a KRow arg becomes a
-- TEff row (resolved through the shared etbl, so it aliases the field/sig tail).
foldAppKinds : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Mono ->
  List Kind ->
  List Ty ->
  Mono
foldAppKinds mctx etbl tvs acc0 xs0 xs1 = go acc0 xs0 xs1
  where
    go acc [] [] = acc
    go acc (k :: ks) (a :: as2) =
      go (TApp acc (kindArgMono mctx etbl tvs k a)) ks as2
    go acc _ _ = acc

kindArgMono : ModuleCtx -> SigVars -> List (String, Mono) -> Kind -> Ty -> Mono
kindArgMono mctx etbl tvs KType arg = fromAstPartE mctx etbl tvs arg
kindArgMono mctx etbl tvs (KArrow _ _) arg = fromAstPartE mctx etbl tvs arg
kindArgMono mctx etbl _tvs KRow arg = TEff (rowArgOf mctx etbl arg)
-- A pattern slot holds a pattern whatever was written in it: a term outside
-- the range is reported (`authArgOf`) and read as the least pattern above it,
-- so the report is not repeated at every use of the type.
kindArgMono mctx etbl tvs (KAuth l pat) arg =
  let q = authArgOf mctx etbl tvs l pat arg
  TAuth (if pat then authPatternClose q else q)

-- An authority sitting in an `Authority`-kinded slot: a bare name resolves
-- through the signature's binders (a named argument, another index slot, or
-- the enclosing data declaration's parameter); a written term is the
-- element of the slot's domain it spells (`*` the top); anything else is a
-- kind error recovered as the top.
authArgOf : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  EffLabel ->
  Bool ->
  Ty ->
  Authority
authArgOf mctx etbl tvs l pat (TyVar n) = match lookupAssoc n etbl.svAuths
  -- A name in an index slot is a binder of the signature when nothing else
  -- binds it, so an alias's parameter left there is refused here.
  Some _ if isSome (unplacedParamProblem n) =>
    pushTypeErrorOnce mctx TAuthorityKind (nameNotAuthorityMsg n)
    authTop (dtopFor mctx.mcGraph l)
  Some cell =>
    if pat && not (authvarIsPattern cell) then
      pushTypeErrorOnce
        mctx
        TAuthorityPattern
        (ordinaryInPatternSlotMsg n (effLabelName l))
    AVar cell
  None =>
    pushTypeErrorOnce mctx TAuthorityKind (if isSome (lookupAssoc n tvs) then
      typeVarAsAuthorityMsg n (effLabelName l)
    else
      nameNotAuthorityMsg n)
    authTop (dtopFor mctx.mcGraph l)
authArgOf mctx etbl tvs l pat (TyAuth ps loc) =
  let top = dtopFor mctx.mcGraph l
  let lits = filterList (p => not (isEPName p)) ps
  let problems = writtenTermProblems l top lits
  fold (_ why => pushEffectParamError mctx loc l why) () problems
  if pat && isEmptyL problems then
    fold
      (_ lit =>
        let written = writtenParam top lit
        if isPatternParam written then
          ()
        else
          pushTypeErrorOncePerSite
            mctx
            TAuthorityPattern
            loc
            (exactInPatternSlotMsg
              (effLabelName l)
              (authTermsSurface escStr [lit])
              (ppAuthArg
                (Ref noTypeNames)
                (Ref 0)
                (AConst (extendParam written)))))
      ()
      lits
  authJoinAll (map (authTermOf mctx etbl tvs l pat) ps)
authArgOf mctx etbl _ l pat ty =
  match ordinaryBinderIn etbl pat ty
    Some n =>
      pushTypeErrorOncePerSite
        mctx
        TAuthorityPattern
        (firstTyLoc ty)
        (ordinaryInPatternSlotMsg n (effLabelName l))
    None =>
      pushTypeErrorOncePerSite
        mctx
        TAuthorityKind
        (firstTyLoc ty)
        (typeAsAuthorityMsg (ppTy ty) (effLabelName l ++ patternMark pat))
  authTop (dtopFor mctx.mcGraph l)

-- An ordinary authority binder a malformed argument of a pattern slot names
-- (`(p | q)`, a join of names, is read as a row): that it ranges over the
-- whole domain is the more specific report.
ordinaryBinderIn : SigVars -> Bool -> Ty -> Option String
ordinaryBinderIn etbl True (TyRow [] names _) =
  match filterList (n => isOrdinaryBinder etbl n) names
    n :: _ => Some n
    [] => None
ordinaryBinderIn _ _ _ = None

isOrdinaryBinder : SigVars -> String -> Bool
isOrdinaryBinder etbl n = match lookupAssoc n etbl.svAuths
  Some cell => not (authvarIsPattern cell)
  None => False

-- One term of a written index join: a name through the signature's binders,
-- a literal as the slot's domain element.
authTermOf : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  EffLabel ->
  Bool ->
  EffParamTy ->
  Authority
authTermOf mctx etbl tvs l pat (EPName n) =
  authArgOf mctx etbl tvs l pat (TyVar n)
authTermOf mctx _ _ l _ p = AConst (writtenParam (dtopFor mctx.mcGraph l) p)

-- a row sitting in a KRow type-app slot: a bare name resolves through the shared
-- etbl (seeded by the caller so the cell aliases the field/sig tail); an explicit
-- `<…>` builds directly; anything else is the pure closed row.
rowArgOf : ModuleCtx -> SigVars -> Ty -> EffRow
rowArgOf _mctx etbl (TyVar n) = match lookupAssoc n etbl.svRows
  Some cell => EffRow [] (Some cell)
  None => pureRow
-- The parenthesised spelling writes a type after the row, `(<Stdout> Unit)`,
-- that nothing reads.  A row in it would be dropped with it, so it is
-- refused, as written there or as an alias named there writes it.
rowArgOf mctx etbl (TyEffect labels tail carrier) =
  let written = writtenAtomsOf carrier
  refuseStrayRow
    mctx
    RowPlace {
      rpLoc =
        orElseLoc (findMap (atom => atom.eatLoc) written) (firstTyLoc carrier),
      rpScope = etbl.svAlias,
    }
    etbl
    (written ++ flatMap (aliasedAtomsOf mctx) (typeHeadsOf carrier))
    (effTailNames carrier)
  writtenRowE mctx etbl labels tail
-- The primary shape #997 exists for: `Async <Stdout> Unit`'s `<Stdout>` IS a
-- `TyRow`, not a `TyEffect` — this arm is what makes the bare row spelling
-- carry the SAME effect information as the pre-existing degenerate spelling
-- `Async (<Stdout> Unit) Unit` (a `TyEffect`, caught by the arm above).
-- Without it, a written row here would silently fall through to the
-- catch-all `pureRow` below and every bare-row-written effect would be
-- DISCARDED for dict-passing purposes.
rowArgOf mctx etbl (TyRow labels tail _) = writtenRowE mctx etbl labels tail
-- Catch-all: an ordinary type written into a row-kinded slot (`Box Int Int`) is
-- diagnosed here rather than silently coerced. Mirrors the use-site check in
-- `fromAstTypeE`'s `TyRow` arm; `pureRow` stays the inert continuation so inference
-- proceeds, exactly as `fromAstTypeE` continues with `TCon "Unit"`. See
-- compiler/TYPECHECK-TARGET-ARCHITECTURE.md, Stage D, bullet "D-1. Index invariance +
-- row-arm fixes" (§6, line 2765 -- a bolded bullet, not a heading).
rowArgOf mctx _ ty =
  pushTypeErrorOncePerSite
    mctx
    TEffectKindMismatch
    (firstTyLoc ty)
    (typeInRowSlotMsg ty)
  pureRow

-- names a type uses in a KRow type-app argument slot (so a caller can seed them
-- into an etbl with shared effvars before elaborating).  Walks the whole type.
-- General elaboration obtains abstract head kinds from this type's predicates;
-- concrete data heads additionally use their registered parameter kinds.
export
rowArgNames : ModuleCtx -> Ty -> List String
rowArgNames mctx ty = rowArgNamesIn mctx (qualifiedKindScope mctx [] ty) ty

-- This scope belongs to one signature, never to a source variable spelling across
-- declarations. Interface lookup uses both declaration identity and visibility.
export
qualifiedKindScope : ModuleCtx ->
  List (String, List Kind) ->
  Ty ->
  List (String, List Kind)
qualifiedKindScope mctx scope ty =
  qualifiedConstraintKinds mctx (firstTyLoc ty) scope (sigConstraintsOf ty)

qualifiedConstraintKinds : ModuleCtx ->
  Option Loc ->
  List (String, List Kind) ->
  List Constraint ->
  List (String, List Kind)
qualifiedConstraintKinds mctx loc scope0 xs0 = go scope0 xs0
  where
    go scope [] = scope
    go scope ((Constraint { constraintHead, constraintOrigin, constraintArgs, constraintLoc }) :: rest) =
      let envs = mctx.mcGraph.declEnvsRef.value
      let cur = declEnvsOrdOf mctx.mcCells.currentModuleRef.value envs
      let key = regKeyOfTab (ifaceTabKey constraintOrigin constraintHead)
      let next = match ceLookupAt key cur envs.deIfaces
        None => scope
        Some row =>
          qualifiedArgumentKinds
            mctx
            (orElseLoc constraintLoc loc)
            scope
            (ceRowParamKinds row)
            constraintArgs
      go next rest

qualifiedArgumentKinds : ModuleCtx ->
  Option Loc ->
  List (String, List Kind) ->
  List (List Kind) ->
  List Ty ->
  List (String, List Kind)
qualifiedArgumentKinds mctx loc scope0 xs0 xs1 = go scope0 xs0 xs1
  where
    go scope (kinds :: restKinds) ((TyVar name) :: restArgs) =
      let next = match lookupAssoc name scope
        None => (name, kinds) :: scope
        Some previous =>
          if kindsEq previous kinds then
            ()
          else
            pushTypeErrorOncePerSite
              mctx
              TEffectKindMismatch
              loc
              "signature parameter `\{name}` has incompatible required kinds `\{renderKindArrow previous}` and `\{renderKindArrow kinds}`; use separate parameters, or constraints requiring one kind"
          scope
      go next restKinds restArgs
    go scope (_ :: restKinds) (_ :: restArgs) = go scope restKinds restArgs
    go scope _ _ = scope

-- [scope] comes from the enclosing interface or the signature's own predicates.
-- Abstract heads have no ambient name-keyed kind lookup.
--
-- The split walk over [a] and [b] runs only when the head has no kinds to read.
-- Evaluated eagerly beside the kinded walk, it visits every nested argument twice
-- per level, so `Wrap^25 Int` costs 2^25 visits (#1837).
export
rowArgNamesIn : ModuleCtx -> List (String, List Kind) -> Ty -> List String
rowArgNamesIn mctx scope x0 = go x0
  where
    go (TyApp a b) =
      let kinded = match tyAppSpine (TyApp a b)
        -- OCCURRENCE MINT, same source as `fromAstTypeE`'s.
        (TyCon { tyConName = n, tyConOrigin = o }, args) =>
          rowArgNamesApp mctx scope o n args
        -- #822: the abstract-head half — an interface typaram of graded kind, in scope.
        (TyVar h, args) => rowArgNamesVarApp mctx scope h args
        _ => None
      match kinded
        Some names => names
        None => go a ++ go b
    go (TyFun a b) = go a ++ go b
    go (TyTuple ts) = flatMap (rowArgNamesIn mctx scope) ts
    go (TyEffect _ _ t) = go t
    go (TyConstrained _ t) = go t
    go (TyNamed _ t _) = go t
    go (TyQual t _ _) = go t
    go (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

rowArgNamesApp : ModuleCtx ->
  List (String, List Kind) ->
  TyConOrigin ->
  String ->
  List Ty ->
  Option (List String)
rowArgNamesApp mctx scope o n args =
  match (appliedKinds
    mctx.mcCells.dataParamNameIndexRef.value
    (tyTabKey o n)
    args)
    Some kinds =>
      Some
        (krowArgVarNames kinds args ++ flatMap (rowArgNamesIn mctx scope) args)
    _ => None

rowArgNamesVarApp : ModuleCtx ->
  List (String, List Kind) ->
  String ->
  List Ty ->
  Option (List String)
rowArgNamesVarApp mctx scope h args = match lookupAssoc h scope
  Some kinds if listLen args <= listLen kinds =>
    Some (krowArgVarNames kinds args ++ flatMap (rowArgNamesIn mctx scope) args)
  _ => None

krowArgVarNames : List Kind -> List Ty -> List String
krowArgVarNames [] _ = []
krowArgVarNames _ [] = []
krowArgVarNames (KRow :: ks) ((TyVar n) :: as2) = n :: krowArgVarNames ks as2
-- A KRow slot filled with a WRITTEN row carrying an open tail var (#997,
-- `Box <Stdout | e> Int`) pins `e` exactly like a bare `Box e Int` does —
-- same var-name contribution, just spelled with labels attached. A CLOSED
-- written row (`Box <Stdout> Int`, no tail var) pins no name and falls
-- through to the catch-all below, same as any other non-`TyVar` arg.
krowArgVarNames (KRow :: ks) ((TyRow _ tails _) :: as2) =
  tails ++ krowArgVarNames ks as2
krowArgVarNames (_ :: ks) (_ :: as2) = krowArgVarNames ks as2

-- every `=>` constraint in the signature.  Recurses the spine like constraintVarNamesTy
-- rather than matching only the top node, so an effect-annotated sig still yields them.
export
sigConstraintsOf : Ty -> List Constraint
sigConstraintsOf (TyConstrained cs t) = cs ++ sigConstraintsOf t
sigConstraintsOf (TyEffect _ _ t) = sigConstraintsOf t
sigConstraintsOf _ = []

export
recFieldMono : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  Field ->
  (String, Mono)
recFieldMono mctx etbl tvs (Field fn ty) = (fn, fromAstPartE mctx etbl tvs ty)

-- A kind that is not `Type` and must therefore be written (§6.3): `Effect`
-- or `Authority`.
kindAnnHasEffect : KindAnn -> Bool
kindAnnHasEffect KindEffect = True
kindAnnHasEffect (KindAuthority _ _ _ _) = True
kindAnnHasEffect (KindArrow a b) = kindAnnHasEffect a || kindAnnHasEffect b
kindAnnHasEffect _ = False

export
reportUnboundAuthorityNamesIn : ModuleCtx -> List Ty -> SigVars -> Unit
reportUnboundAuthorityNamesIn mctx tys sv =
  each
    (t =>
      reportUnboundAuthorityNamesAs
        fieldBinderMsg
        mctx
        t
        (authBinderDomain sv)
        (authorityNamesWritten mctx.mcGraph t))
    tys

export
payloadTypesE : ModuleCtx ->
  SigVars ->
  List (String, Mono) ->
  ConPayload ->
  List Mono
payloadTypesE mctx etbl tvs (ConPos tys) = map (fromAstPartE mctx etbl tvs) tys
payloadTypesE mctx etbl tvs (ConNamed fields _) =
  map (fieldTypeE mctx etbl tvs) fields

fieldTypeE : ModuleCtx -> SigVars -> List (String, Mono) -> Field -> Mono
fieldTypeE mctx etbl tvs (Field _ ty) = fromAstPartE mctx etbl tvs ty

-- The type an instance's own declaration writes — its head's or a `requires` clause's —
-- at [sub], what a match of the head bound its variables to.  It is read as a signature
-- reads the same text (`fromAstTypeE`), with a row or an authority the match bound in
-- scope by its name, so a written row, qualifier or index means here what it means to
-- the instance's own body.  A variable the match did not bind is fresh: nothing chose
-- it, so it must not read as a constructor or as the empty row.  The instance's own check
-- reports what is wrong with the text.
export
reqTyToMono : ModuleCtx -> List (String, Mono) -> Ty -> Mono
reqTyToMono mctx sub (TyVar n) =
  optionOrElse (_ => freshVar mctx ()) (lookupAssoc n sub)
reqTyToMono mctx sub ty =
  let isFree n = isNone (lookupAssoc n sub)
  let rows = filterList isFree (dedup (effTailNames ty ++ rowArgNames mctx ty))
  let auths = filterList (b => isFree (fst b)) (authArgBindersIn mctx [] ty)
  let pats = patternSlotNamesIn mctx [] ty
  let types =
    filterList
      isFree
      (removeAllS (map fst auths ++ rows) (dedup (tyVarNames ty)))
  let scope = SigVars {
    svRows = substRowVars mctx.mcGraph sub ++ freshEffMap mctx rows,
    svAuths =
      substAuthVars mctx.mcGraph sub
        ++ map
          (b => freshAuthBinderRanged mctx (contains (fst b) pats) b)
          auths,
    svKinds = [],
    svAlias = None,
  }
  leavingSaidErrors mctx (_ =>
    fromAstTypeE mctx scope (sub ++ freshTvMap mctx types) ty)

-- The row variables a head-match substitution binds, as the signature table a
-- written row is read through: each name stands for the row it was given.
substRowVars : GraphCtx -> List (String, Mono) -> List (String, Ref Effvar)
substRowVars gctx sub =
  flatMap
    (b => match normalize (snd b)
      TEff row => [(fst b, Ref (ELink (newEffvarId gctx ()) row))]
      _ => [])
    sub

-- The same for the authorities it binds.
substAuthVars : GraphCtx -> List (String, Mono) -> List (String, Ref Authvar)
substAuthVars gctx sub =
  flatMap
    (b => match normalize (snd b)
      TAuth q =>
        [(fst b, Ref (ALink (newEffvarId gctx ()) (authDomainTop q) q None))]
      _ => [])
    sub

-- Make an alias-NAMED arrow structurally visible, at the `Ty` (pre-`Mono`) level.
--
-- `type CFn = Int -> <> Int; extern cCall : CFn` declares the extern's `Ty` as a
-- bare `TyCon "CFn"`, so the SYNTACTIC walk over the extern's declared `Ty`
-- (`ffiDeclaredRow` today, a stamping walk when this was first written) fell
-- straight through its catch-all: the extern typed as a pure `Int -> Int` with no
-- `FFI` anywhere, and any caller could reach the foreign call invisibly.  With the
-- walk now READING rather than writing, the same blindness would silently EXEMPT
-- the declaration from the label rule — same hole, quieter.  That is not the
-- nullary residual below (there, no arrow exists at all); here the arrow exists
-- and the walk just could not see through the name.
--
-- This is a straight `Ty`-level MIRROR of `fromAstTypeE`'s `TyCon` arm and
-- `fromAstTypeApp` — same two `Some` branches, same `_ => unchanged` fallback —
-- with one deliberate difference: NO arity diagnostic.  An unapplied parameterized
-- alias or an arity mismatch falls through unchanged here, because the real
-- `T-ALIAS-ARITY` error already fires once from the `fromAstTypeE` conversion that
-- runs later on this same signature.  This helper's only job is to expose an arrow
-- that is genuinely there; duplicating error reporting is not its business.
--
-- No cycle guard: `rejectCyclicAliases` has already removed every cyclic entry
-- from `aliasTableRef` before `userExternSchemes` is ever reached, so the
-- recursion terminates on the surviving table.
export
expandAliasHeadTy : ModuleCtx -> Ty -> Ty
expandAliasHeadTy mctx ty =
  expandAliasHeadTyAt
    (aliasParamLabels mctx)
    mctx.mcCells.aliasTableRef.value
    ty

-- The label of each `Authority` parameter of the alias [key] names, from the
-- kinds its declaration gives [params].
aliasParamLabels : ModuleCtx -> TabKey -> List String -> List (String, EffLabel)
aliasParamLabels mctx key params =
  match tabNameLookup mctx.mcCells.dataParamNameIndexRef.value key
    Some kinds => flatMap authorityKindLabel (zipL params kinds)
    None => []

authorityKindLabel : (String, Kind) -> List (String, EffLabel)
authorityKindLabel (p, KAuth l False) = [(p, l)]
authorityKindLabel _ = []

-- The explicit-table form is the carrier seam for post-typecheck consumers.  The
-- live declaration checks in `tc_foreign` call `expandAliasHeadTy`, whose table is the
-- current module's `ModuleCells.mcCells.aliasTableRef`; the emitter-side FFI index calls this
-- same function body with stage K's module-scoped alias projection.  Keeping the
-- table as an argument here means lowering does not grow a second alias expander
-- (or a third alias registry) merely because it runs after the per-module Ref has
-- been reset.  It expands the head position only; an impl head's alias normal form,
-- arguments included, is `tyAliasNormalForm`'s.  A table alone names no
-- parameter's label, and these consumers read a type's heads and row, never a
-- qualifier's domain.
export
expandAliasHeadTyWith : AliasTable -> Ty -> Ty
expandAliasHeadTyWith = expandAliasHeadTyAt (_ _ => [])

-- [labelsOf] gives the label of each `Authority` parameter of an alias, by its
-- key and parameters (`substAliasArgs`).
expandAliasHeadTyAt : (TabKey -> List String -> List (String, EffLabel)) ->
  AliasTable ->
  Ty ->
  Ty
expandAliasHeadTyAt labelsOf aliases ty = go ty
  where
    go (t@(TyCon { tyConName = n, tyConOrigin = o })) =
      match aliasRow aliases (tyTabKey o n)
        Some (params, rhs) if listLen params == 0 => go rhs
        _ => t
    go (t@(TyApp _ _)) = match tyAppSpine t
      (TyCon { tyConName = n, tyConOrigin = o }, args) =>
        let key = tyTabKey o n
        match aliasRow aliases key
          Some (params, rhs) if listLen params == listLen args =>
            go (substAliasArgs (labelsOf key params) (zipL params args) rhs)
          _ => t
      _ => t
    go (t@(TyVar _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _)) =
      t

-- A written signature with its arrow spine exposed: an alias written where the
-- signature, or the result of one of its arrows, stands is replaced by its
-- expansion when that is itself an arrow, so every argument the signature
-- takes is an arrow of the type returned.  A binder is an argument's name, and
-- an alias means its expansion wherever a type is written, so the walks that
-- read a signature's binders read this form: `f : Reader` over `type Reader =
-- (path : String) -> <FileRead path> String` binds `path` as the written-out
-- signature does.  Arguments and non-arrow results stay as written; the
-- conversion expands those in their own scope.
export
signatureSpine : ModuleCtx -> Ty -> Ty
signatureSpine mctx ty =
  let aliases = mctx.mcCells.aliasTableRef.value
  if isEmptyL aliases.atRows then
    ty
  else
    signatureSpineWith (expandAliasHeadTyAt (aliasParamLabels mctx) aliases) ty

-- [expand] is the expansion of an alias at the head of a type.
signatureSpineWith : (Ty -> Ty) -> Ty -> Ty
signatureSpineWith expand (TyFun a b) = TyFun a (signatureSpineWith expand b)
signatureSpineWith expand (TyConstrained cs t) =
  TyConstrained cs (signatureSpineWith expand t)
signatureSpineWith expand (TyEffect es tails t) =
  TyEffect es tails (signatureSpineWith expand t)
signatureSpineWith expand (t@(TyCon {} | TyApp _ _)) = match expand t
  expanded@(TyFun _ _ | TyEffect _ _ _ | TyConstrained _ _) =>
    signatureSpineWith expand expanded
  _ => t
signatureSpineWith _ (t@(TyVar _ | TyTuple _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _)) =
  t

-- substitute interface-typaram NAMES → impl type PATTERNS inside a declared Ty.
--
-- The `TyCon` arm preserves the matched node and clears only the span:
-- rebuilding it from its name alone would silently destroy the `tyConOrigin`
-- identity resolve already acquired, and re-stamping here is not an option
-- because this function does not know an identity and would be guessing one.
--
-- The span clear is deliberate and must STAY: a substituted head is no longer
-- at the source position the interface's declared type named it at, and the
-- located-diagnostic paths downstream would otherwise squiggle the interface
-- declaration for an error in the impl.  Preserving `tyConLoc` here is NOT a
-- byte-identical change; preserving `tyConOrigin` is.
substTyVars : List (String, Ty) -> Ty -> Ty
substTyVars sub (TyVar n) = optionOr (TyVar n) (lookupAssoc n sub)
substTyVars _ (t@(TyCon {})) = TyCon { t | tyConLoc = None }
substTyVars sub (TyApp a b) = TyApp (substTyVars sub a) (substTyVars sub b)
substTyVars sub (TyFun a b) = TyFun (substTyVars sub a) (substTyVars sub b)
substTyVars sub (TyTuple ts) = TyTuple (map (substTyVars sub) ts)
substTyVars sub (TyEffect es eff t) = TyEffect es eff (substTyVars sub t)
substTyVars sub (TyConstrained cs t) = TyConstrained cs (substTyVars sub t)
-- No wrapped type to recurse into, and (like `TyEffect`'s `eff` above,
-- untouched by this substitution) a row's tail var is never one of `sub`'s
-- ordinary type-var names — a bare row atom substitutes to itself.
substTyVars _ (TyRow es eff l) = TyRow es eff l
substTyVars _ (TyAuth p l) = TyAuth p l
substTyVars sub (TyNamed n t d) = TyNamed n (substTyVars sub t) d
substTyVars sub (TyQual t ns l) = TyQual (substTyVars sub t) ns l

-- An alias's arguments substituted into its right-hand side.  A type parameter
-- occurs as a `TyVar` (`substTyVars`); an `Effect` parameter also occurs as a
-- row tail (`<Stdout | e>`), where the written argument row is spliced in: its
-- atoms join the row's and its tails replace the parameter's name, as
-- `fromAstTypeApp` binds it.  Tails go first, so a tail name inside an argument
-- that `substTyVars` then inserts is the caller's, never read as a parameter.
--
-- An `Authority` parameter occurs as a name in an atom (`<FileRead p>`), a
-- join (`Handle ("a/*" | p)`) or a qualifier (`String @p`).  `fromAstTypeApp`
-- binds it to a cell of its label's domain, and what is substituted here must
-- mean what that cell means, so only the parameters in [labels] are, each
-- with its label, and a parameter whose place cannot say the same keeps its
-- name, which the type's elaboration then refuses:
--   * an argument is a name of the signature's or written terms; any other
--     form is the kind error `authArgOf` reports, and is left to it;
--   * an atom and a join say which label their terms are read in.  A
--     qualifier does not: its literals are read in the domain of the cell it
--     names, so with the parameter gone each is written at the parameter's
--     label, the right-hand side's own included, and a qualifier that would
--     hold a name, a set, axes or `*` keeps the parameter.
-- A pattern parameter (`Authority L*`) is not in [labels]: its argument is
-- held to patterns where the cell is bound, which nothing here checks.
export
substAliasArgs : List (String, EffLabel) -> List (String, Ty) -> Ty -> Ty
substAliasArgs labels sub rhs =
  substTyVars sub (fst (mapTyFull (substRowTailsAt labels sub) rhs))

substRowTailsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  Ty ->
  (Ty, Bool)
substRowTailsAt labels sub (TyEffect atoms tails t) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyEffect (flatMap (atomsAt labels sub) atoms ++ extra) tails2 t, False)
substRowTailsAt labels sub (TyRow atoms tails l) =
  let (extra, tails2) = spliceRowTails sub tails
  (TyRow (flatMap (atomsAt labels sub) atoms ++ extra) tails2 l, False)
substRowTailsAt labels sub (TyQual t terms l) =
  (TyQual t (qualifierTermsAt labels sub terms) l, False)
substRowTailsAt labels sub (TyAuth terms l) =
  (TyAuth (flatMap (authorityTermsAt labels sub) terms) l, False)
substRowTailsAt _ _ t = (t, False)

-- The right-hand side [rhs] of the alias [alias] with its arguments [sub] in
-- place (`substAliasArgs`).  Each `Authority` parameter ([auths], with its
-- label and whether it is a pattern parameter) is first renamed to a name no
-- binder can have (`unplacedParam`): one the substitution does not place is
-- then refused where the type elaborates, and is never taken for a binder of
-- the signature the alias is written in.  A pattern parameter is given no
-- argument, so it is not placed anywhere, a type argument included.
export
aliasExpansion : String ->
  List (String, (EffLabel, Bool)) ->
  List (String, Ty) ->
  Ty ->
  Ty
aliasExpansion alias auths sub rhs =
  let apart = map (fst >> (p => (p, unplacedParam alias p))) auths
  let renamed p = optionOr p (lookupAssoc p apart)
  let placeable =
    flatMap ((p, (l, pat)) => if pat then [] else [(renamed p, l)]) auths
  let given =
    flatMap
      ((p, arg) => match lookupAssoc p auths
        Some (_, True) => []
        _ => [(renamed p, arg)])
      sub
  substAliasArgs placeable given (renameAuthorityNames apart rhs)

-- Whether [atom] holds a parameter of an alias the expansion did not place.
-- What is wrong with it is the argument, so it is reported where the alias is
-- used and not at the alias.
export
atomUnplaced : EffAtomTy -> Bool
atomUnplaced atom = isNonEmptyL (unplacedTerm None atom.eatParam)

-- [ty] with each authority name of [names] renamed, wherever a parameter of
-- an alias can be named: an atom, a qualifier, a join, an axis of any of
-- them, and a type argument.
renameAuthorityNames : List (String, String) -> Ty -> Ty
renameAuthorityNames names ty = fst (mapTyFull (t => (renamedAt t, False)) ty)
  where
    renamedAt (TyEffect atoms tails t) = TyEffect (map atom atoms) tails t
    renamedAt (TyRow atoms tails l) = TyRow (map atom atoms) tails l
    renamedAt (TyQual t terms l) = TyQual t (map term terms) l
    renamedAt (TyAuth terms l) = TyAuth (map term terms) l
    renamedAt (TyVar n) = TyVar (name n)
    renamedAt t = t
    atom a = { a | eatParam = term a.eatParam }
    term (EPName n) = EPName (name n)
    term (EPProduct axes) = EPProduct (map ((axis, t) => (axis, term t)) axes)
    term (t@(EPTop | EPLit _ | EPSet _ | EPIn _ _ _)) = t
    name n = optionOr n (lookupAssoc n names)

-- An atom at each term its parameter stands for: one atom, or one for each
-- term of a joined argument, which a row reads as their join.
atomsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffAtomTy ->
  List EffAtomTy
atomsAt labels sub atom =
  map
    (term => { atom | eatParam = term })
    (authorityTermsAt labels sub atom.eatParam)

-- The terms an authority term stands for once the alias's arguments are in
-- place: those of the argument a parameter of [labels] was given, else itself.
authorityTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffParamTy ->
  List EffParamTy
authorityTermsAt labels sub (EPName n) = match (
  lookupAssoc n labels,
  lookupAssoc n sub,
)
  (Some _, Some (TyAuth terms _)) => terms
  (Some _, Some (TyVar v)) => [EPName v]
  _ => [EPName n]
authorityTermsAt _ _ term = [term]

-- A qualifier's terms with its parameters' arguments in place, when every
-- term is then a literal: each at the label of the parameter it came from,
-- and the qualifier's own at the label of the first parameter it names.
qualifierTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  List EffParamTy ->
  List EffParamTy
qualifierTermsAt labels sub terms =
  let placed = flatMap (labelledTermsAt labels sub) terms
  match filterMap (parameterLabel labels) terms
    (EffLabel l o) :: _ if allList isLiteralTerm placed =>
      map (labelledAt l o) placed
    _ => terms

labelledTermsAt : List (String, EffLabel) ->
  List (String, Ty) ->
  EffParamTy ->
  List EffParamTy
labelledTermsAt labels sub term = match parameterLabel labels term
  Some (EffLabel l o) => map (labelledAt l o) (authorityTermsAt labels sub term)
  None => [term]

parameterLabel : List (String, EffLabel) -> EffParamTy -> Option EffLabel
parameterLabel labels (EPName n) = lookupAssoc n labels
parameterLabel _ _ = None

labelledAt : String -> TyConOrigin -> EffParamTy -> EffParamTy
labelledAt l o (EPLit s) = EPIn l o s
labelledAt _ _ term = term

isLiteralTerm : EffParamTy -> Bool
isLiteralTerm (EPLit _ | EPIn _ _ _) = True
isLiteralTerm _ = False

-- A row argument is written bare (`T <Net>`), in the degenerate wrapped
-- spelling (`T (<Net> Unit)`), or as a signature's own row name (`T e2`).
-- Anything else is ill-kinded, diagnosed where the signature elaborates, and
-- keeps the parameter's name.
spliceRowTails : List (String, Ty) ->
  List String ->
  (List EffAtomTy, List String)
spliceRowTails _ [] = ([], [])
spliceRowTails sub (n :: rest) =
  let (atoms, names) = spliceRowTails sub rest
  match lookupAssoc n sub
    Some (TyRow written tails _) => (written ++ atoms, tails ++ names)
    Some (TyEffect written tails _) => (written ++ atoms, tails ++ names)
    Some (TyVar v) => (atoms, v :: names)
    _ => (atoms, n :: names)

-- ── Written-type kinds (EFFECTS-SEMANTICS §6.2, §6.4) ───────────────────
-- Every written type agrees with the kinds of what it applies: a head's
-- arguments with its parameter kinds (`declKindsIn`), and a constructor
-- written where a type goes applied to every parameter.  A variable has the
-- kind its declaration gives it, or else the one its uses fix (`kindUses`).
-- A position of kind `Effect` or `Authority` is judged by the checks above, except where
-- a variable is applied, and an alias applied at the wrong arity by `T-ALIAS-ARITY`.
-- A written type reports its first error only.

-- The kinds one module's written types are judged against: a head's and an
-- interface's parameter kinds (`None` for one not known here), and whether a
-- head is an alias.  A head's kinds come from the module's name index of its
-- head table (`dataParamNameIndexRef`), so no lookup walks the table.
public export data KindScope = KindScope {
  ksHeads : TyConOrigin -> String -> Option (List Kind),
  ksIfaces : TyConOrigin -> String -> Option (List Kind),
  ksAlias : TyConOrigin -> String -> Bool,
}

-- What a judge of one type reads (`KindReads`).
kindReadsOf : KindScope -> KindReads
kindReadsOf sc = KindReads {
  krSlots = sc.ksHeads,
  krHeads = sc.ksHeads,
  krIfaces = sc.ksIfaces,
}

export
kindScopeOf : ModuleCtx -> KindScope
kindScopeOf mctx =
  let envs = mctx.mcGraph.declEnvsRef.value
  let heads = mctx.mcCells.dataParamNameIndexRef.value
  let aliases = mctx.mcCells.aliasTableRef.value
  KindScope {
    ksHeads = headKindsIn heads,
    ksIfaces =
      ceParamKindsAt
        (declEnvsOrdOf mctx.mcCells.currentModuleRef.value envs)
        envs.deIfaces,
    ksAlias = o n => isSome (aliasRow aliases (tyTabKey o n)),
  }

-- Reports the first kind error of each of [items], a written type with the
-- kind its position takes.  [declared] are the kinds of the variables a
-- declaration binds; every other variable takes the kind its uses across all
-- of [items] fix, and one used at an `Effect` or `Authority` kind is left to
-- the checks of those kinds.  [site] is where the declaration names what the
-- type is written for; an error with no span of its own, as one about a type
-- variable has, is reported at the written type's (`writtenTypeSpan`).
export
reportWrittenKinds : ModuleCtx ->
  KindScope ->
  List (String, Kind) ->
  Option Loc ->
  List (Option Kind, Ty) ->
  Unit
reportWrittenKinds mctx sc declared site items =
  let kj = kindJudgeOf sc declared items
  each
    (it => match kindErrorIn kj (fst it) (snd it)
      Some (KindError code loc msg) =>
        pushTypeErrorOncePerSite
          mctx
          code
          (orElseLoc loc (writtenTypeSpan site (snd it)))
          msg
      None => ())
    items

-- From [site], or else the first positioned part of [ty], to the end of the
-- last positioned part of [ty].  A type variable carries no position, so this
-- is the nearest span that holds one.
writtenTypeSpan : Option Loc -> Ty -> Option Loc
writtenTypeSpan site ty = match (orElseLoc site (firstTyLoc ty), lastTyLoc ty)
  (Some (Loc f sl sc el ec), Some (Loc _ _ _ el2 ec2)) =>
    if el2 > el || el2 == el && ec2 > ec then
      Some (Loc f sl sc el2 ec2)
    else
      Some (Loc f sl sc el ec)
  (start, _) => start

-- The span of the last part of [ty] that has one, in written order.
lastTyLoc : Ty -> Option Loc
lastTyLoc (TyCon { tyConLoc = loc }) = loc
lastTyLoc (TyApp f x) = orElseLoc (lastTyLoc x) (lastTyLoc f)
lastTyLoc (TyFun a b) = orElseLoc (lastTyLoc b) (lastTyLoc a)
lastTyLoc (TyTuple ts) = findMap lastTyLoc (reverseL ts)
lastTyLoc (TyEffect _ _ t) = lastTyLoc t
lastTyLoc (TyNamed _ t _) = lastTyLoc t
lastTyLoc (TyQual t _ l) = orElseLoc l (lastTyLoc t)
lastTyLoc (TyConstrained _ t) = lastTyLoc t
lastTyLoc (TyRow _ _ l) = l
lastTyLoc (TyAuth _ l) = l
lastTyLoc (TyVar _) = None

-- What the written types [items] are judged with: the module's kinds, the
-- kinds of their variables, and the names a fix may not reuse.
data KindJudge = KindJudge {
  kjScope : KindScope,
  kjVars : List (String, Kind),
  kjNames : List String,
}

kindJudgeOf : KindScope ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  KindJudge
kindJudgeOf sc declared items = KindJudge {
  kjScope = sc,
  kjVars = varKindsOf (kindReadsOf sc) declared items,
  kjNames = map fst declared ++ flatMap (it => tyVarNames (snd it)) items,
}

-- A written type's first kind error: its code, its span, if it has one, and the
-- message.  An alias at the wrong arity is `TAliasArity`, any other error
-- `TWrittenKindMismatch`.
data KindError = KindError DiagCode (Option Loc) String

-- The first kind error of [ty] at a position of kind [want] (`None` where it
-- is unknown).
kindErrorIn : KindJudge -> Option Kind -> Ty -> Option KindError
kindErrorIn kj (Some k) ty =
  if kindTypeOnly k then spineKindError kj (Some k) ty else None
kindErrorIn kj None ty = spineKindError kj None ty

spineKindError : KindJudge -> Option Kind -> Ty -> Option KindError
spineKindError kj want ty = match tyAppSpine ty
  (TyCon { tyConName = n, tyConOrigin = o, tyConLoc = loc }, args) =>
    match kj.kjScope.ksHeads o n
      Some params =>
        headKindError
          kj
          True
          want
          n
          (aliasMisapplied kj o n params args)
          loc
          params
          args
      None => argKindErrors kj [] args
  (TyVar v, args) =>
    varKindError kj want v (optionOr KType (lookupAssoc v kj.kjVars)) args
  (hd, []) => formKindError kj want hd
  (hd, args) =>
    orElseWith (formKindError kj None hd) (_ => argKindErrors kj [] args)

-- Whether the head [o]/[n] is an alias applied at other than its arity, the
-- one case where being an alias changes the judgement.
aliasMisapplied : KindJudge ->
  TyConOrigin ->
  String ->
  List Kind ->
  List Ty ->
  Bool
aliasMisapplied kj o n params args =
  listLen args /= listLen params && kj.kjScope.ksAlias o n

-- A head applied to [args]: too many arguments, an argument of the wrong
-- kind, or what is left unapplied disagreeing with [want].  An alias at the
-- wrong arity ([misapplied]) is `T-ALIAS-ARITY`'s, so only its arguments are
-- judged.  [counts] says whether a head left wanting arguments may be told to
-- supply them, which only a head's own parameter kinds justify.
headKindError : KindJudge ->
  Bool ->
  Option Kind ->
  String ->
  Bool ->
  Option Loc ->
  List Kind ->
  List Ty ->
  Option KindError
headKindError kj counts want n misapplied loc params args
  | not misapplied && listLen args > listLen params =
    appKindError kj counts want n misapplied loc params args
  | otherwise = orElseWith (argKindErrors kj params args) (_ =>
    appKindError kj counts want n misapplied loc params args)

-- The error of a head's own application, its arguments aside (`headKindError`).
appKindError : KindJudge ->
  Bool ->
  Option Kind ->
  String ->
  Bool ->
  Option Loc ->
  List Kind ->
  List Ty ->
  Option KindError
appKindError kj counts want n misapplied loc params args
  | misapplied =
    Some
      (KindError
        TAliasArity
        loc
        (aliasArityMsg n (listLen params) (listLen args)))
  | listLen args > listLen params =
    Some
      (KindError
        TWrittenKindMismatch
        loc
        (writtenKindArityMsg n (listLen params) (listLen args) kj.kjNames))
  | otherwise =
    kindAgainst
      kj
      counts
      loc
      (_ => ppConName n)
      (listLen args)
      (kindOfParams (drop (listLen args) params))
      want

-- A variable applied to [args], judged as a head of kind [k] is.  Its
-- arguments' kinds come from its own inferred kind, so a head among them is
-- not told to take more arguments.  The variable has no span, so neither has
-- its error (`writtenTypeSpan`).  A variable used at a row or an authority is
-- judged by the checks of those kinds.
varKindError : KindJudge ->
  Option Kind ->
  String ->
  Kind ->
  List Ty ->
  Option KindError
varKindError kj want v k args
  | isEmptyL (kindParams k) && not (kindTypeOnly k) = argKindErrors kj [] args
  | listLen args > listLen (kindParams k) =
    Some
      (KindError
        TWrittenKindMismatch
        None
        (writtenKindArityMsg
          v
          (listLen (kindParams k))
          (listLen args)
          kj.kjNames))
  | otherwise = orElseWith (varArgKindErrors kj (kindParams k) args) (_ =>
    kindAgainst
      kj
      True
      None
      (_ => v)
      (listLen args)
      (kindOfParams (drop (listLen args) (kindParams k)))
      want)

varArgKindErrors : KindJudge -> List Kind -> List Ty -> Option KindError
varArgKindErrors _ (KRow :: _) (a :: _)
  | isTypeNotRow a =
    Some (KindError TWrittenKindMismatch (firstTyLoc a) (typeInRowSlotMsg a))
varArgKindErrors kj (k :: ks) (a :: as2) =
  let here = match tyAppSpine a
    (TyCon { tyConName = n, tyConOrigin = o, tyConLoc = loc }, args) =>
      match kj.kjScope.ksHeads o n
        Some params =>
          headKindError
            kj
            False
            (Some k)
            n
            (aliasMisapplied kj o n params args)
            loc
            params
            args
        None => kindErrorIn kj (Some k) a
    _ => kindErrorIn kj (Some k) a
  orElseWith here (_ => varArgKindErrors kj ks as2)
varArgKindErrors kj [] args = argKindErrors kj [] args
varArgKindErrors _ _ [] = None

-- Whether [ty] is written as a type.  A bare name can be a row's.
isTypeNotRow : Ty -> Bool
isTypeNotRow (TyVar _ | TyRow _ _ _ | TyAuth _ _) = False
isTypeNotRow (TyCon { tyConName = _ } | TyApp _ _ | TyFun _ _ | TyTuple _ | TyEffect _ _ _ | TyConstrained _ _ | TyNamed _ _ _ | TyQual _ _ _) =
  True

-- The forms `tyAppSpine` leaves whole: an arrow and a tuple are of kind
-- `Type`; a row and an authority term are judged where their slots are.
formKindError : KindJudge -> Option Kind -> Ty -> Option KindError
formKindError kj want (TyFun a b) = firstKindError [
  _ => kindErrorIn kj (Some KType) a,
  _ => kindErrorIn kj (Some KType) b,
  _ => kindAgainst kj True (firstTyLoc a) (_ => ppTy (TyFun a b)) 0 KType want,
]
formKindError kj want (TyTuple ts) = firstKindError [
  _ => argKindErrors kj (map (_ => KType) ts) ts,
  _ =>
    kindAgainst
      kj
      True
      (firstTyLocList ts)
      (_ => ppTy (TyTuple ts))
      0
      KType
      want,
]
formKindError kj want (TyEffect _ _ t) = kindErrorIn kj want t
formKindError kj want (TyConstrained cs t) =
  let clashing = clashingVars kj cs
  firstKindError
    (map (c => _ => constraintKindError kj clashing c) cs
      ++ [_ => kindErrorIn kj want t])
formKindError kj want (TyNamed _ t _) = kindErrorIn kj want t
formKindError kj want (TyQual t _ _) = kindErrorIn kj want t
formKindError _ _ _ = None

-- A constraint's argument count, else its arguments at its interface's parameter
-- kinds, but for the variables [clashing].
constraintKindError : KindJudge -> List String -> Constraint -> Option KindError
constraintKindError kj clashing c =
  let judge =
    (k, arg) => match arg
      TyVar v if contains v clashing => None
      _ => kindErrorIn kj k arg
  orElseWith (ifaceArityError
    kj.kjScope
    c.constraintOrigin
    c.constraintHead
    c.constraintLoc
    (listLen c.constraintArgs)) (_ =>
    findMap judge (constraintArgKinds kj c))

-- The error of interface [o]/[n] written at [loc] with [nArgs] arguments, when
-- that is not how many parameters it declares.  An interface not known here has
-- none; resolve reports it.
ifaceArityError : KindScope ->
  TyConOrigin ->
  String ->
  Option Loc ->
  Int ->
  Option KindError
ifaceArityError sc o n loc nArgs = match sc.ksIfaces o n
  Some params if listLen params /= nArgs =>
    Some
      (KindError
        TWrittenKindMismatch
        loc
        (writtenKindArityMsg n (listLen params) nArgs []))
  _ => None

-- Whether [d] is no impl that gives its interface the wrong number of arguments.  Such
-- a head pairs no type with a parameter, so `reportIfaceArity`'s error is the only one
-- its methods and its placement have.
export
implHeadStands : KindScope -> Decl -> Bool
implHeadStands sc d =
  allList
    ((iface, tys, _) => ifaceTakes sc iface.irOrigin iface.irName (listLen tys))
    (implDeclsWithReqs [d])

ifaceTakes : KindScope -> TyConOrigin -> String -> Int -> Bool
ifaceTakes sc o n nArgs = isNone (ifaceArityError sc o n None nArgs)

-- Reports an interface named in a head or a `requires` clause with the wrong
-- number of arguments, and says whether it did.
export
reportIfaceArity : ModuleCtx ->
  KindScope ->
  TyConOrigin ->
  String ->
  Option Loc ->
  Int ->
  Bool
reportIfaceArity mctx sc o n loc nArgs = match ifaceArityError sc o n loc nArgs
  Some (KindError code at msg) =>
    pushTypeErrorOncePerSite mctx code at msg
    True
  None => False

-- The arguments of [c], each at the kind its interface's parameter has.
constraintArgKinds : KindJudge -> Constraint -> List (Option Kind, Ty)
constraintArgKinds kj (Constraint { constraintHead = n, constraintOrigin = o, constraintArgs = args }) =
  let kinds = optionOr [] (kj.kjScope.ksIfaces o n)
  mapWithIndex (i arg => (get i kinds, arg)) args

-- The variables [cs] require at two kinds, one of them over `Effect` or `Authority`:
-- such a variable has no one kind, and `qualifiedConstraintKinds` reports it.
clashingVars : KindJudge -> List Constraint -> List String
clashingVars kj cs =
  let required = flatMap (constraintVarKinds kj) cs
  filterList
    (v =>
      let kinds = filterMap ((w, k) => if w == v then Some k else None) required
      anyList (k => not (kindTypeOnly k)) kinds
        && anyList (k => anyList (j => not (kindEq j k)) kinds) kinds)
    (dedup (map fst required))

constraintVarKinds : KindJudge -> Constraint -> List (String, Kind)
constraintVarKinds kj c =
  filterMap
    (arg => match arg
      (Some k, TyVar v) => Some (v, k)
      _ => None)
    (constraintArgKinds kj c)

-- Argument i at the i-th of [kinds]; an argument past them at no known kind.
argKindErrors : KindJudge -> List Kind -> List Ty -> Option KindError
argKindErrors _ _ [] = None
argKindErrors kj (k :: ks) (a :: as2) =
  orElseWith (kindErrorIn kj (Some k) a) (_ => argKindErrors kj ks as2)
argKindErrors kj [] (a :: as2) =
  orElseWith (kindErrorIn kj None a) (_ => argKindErrors kj [] as2)

-- [written], of kind [got], where [want] is expected (`kindClashes`).  [written] renders only for a message;
-- [applied] is how many arguments it was given, so that, where [counts], a
-- head still wanting arguments reads as a count (`Option` expects 1 type
-- argument, got 0).
kindAgainst : KindJudge ->
  Bool ->
  Option Loc ->
  (Unit -> String) ->
  Int ->
  Kind ->
  Option Kind ->
  Option KindError
kindAgainst kj counts loc written applied got (Some want) =
  if kindClashes got want then
    let missing = listLen (kindParams got) - listLen (kindParams want)
    let msg =
      if counts && missing > 0 then
        writtenKindArityMsg (written ()) (applied + missing) applied kj.kjNames
      else
        writtenKindMismatchMsg (written ()) got want
    Some (KindError TWrittenKindMismatch loc msg)
  else
    None
kindAgainst _ _ _ _ _ _ None = None

firstKindError : List (Unit -> Option KindError) -> Option KindError
firstKindError checks = findMap (check => check ()) checks

-- ── Recovery from a rejected written type ──────────────────────────────────
-- A constructor whose own application the judgement above rejects reads as a
-- type variable wherever a value's written type converts, so the error reported
-- where it is written is the only one it causes.  The judgement is made on the
-- type being converted, so it is the check's for that type and depends on nothing
-- recorded about other types.  An impl's head converts through `openedHead`:
-- a variable there is an impl for every type.

-- [ty] with each rejected occurrence (`recoverIn`) replaced by a variable no
-- program can write, with those variables' names.  A rejected occurrence is
-- reported before it converts, so a drive with no error has none to replace: [ty]
-- is not judged again there, and no program is accepted with a type replaced.
recoveredWrittenType : ModuleCtx -> Ty -> (Ty, List String)
recoveredWrittenType mctx ty =
  if typeErrorsArmed mctx.mcGraph () then
    let kj = kindJudgeOf (kindScopeOf mctx) [] [(Some KType, ty)]
    let (out, n) = recoverIn mctx kj (Some KType) 0 ty
    (out, recoveredNames n)
  else
    (ty, [])

-- Whether [ty] has an occurrence `recoveredWrittenType` replaces.
export
writtenTypeRecovers : ModuleCtx -> Ty -> Bool
writtenTypeRecovers mctx ty = isNonEmptyL (snd (recoveredWrittenType mctx ty))

-- The constructors [variants] of the head [o]/[name] with the rejected types of
-- their fields replaced, and the variables that stand there.  A declaration's
-- fields elaborate ahead of `checkDeclaredKinds`, so what is asked here is that
-- check's own question.
export
recoveredVariants : ModuleCtx ->
  TyConOrigin ->
  String ->
  List String ->
  List Variant ->
  (List Variant, List String)
recoveredVariants mctx o name params variants =
  let sc = kindScopeOf mctx
  let items =
    map
      (t => (Some KType, t))
      (flatMap (v => payloadAstTypes (variantPayload v)) variants)
  let kj = kindJudgeOf sc (headParamKinds sc o name params) items
  if isSome (findMap (it => kindErrorIn kj (fst it) (snd it)) items) then
    let (out, n) = recoverVariants mctx kj 0 variants
    (out, recoveredNames n)
  else
    (variants, [])

recoverVariants : ModuleCtx ->
  KindJudge ->
  Int ->
  List Variant ->
  (List Variant, Int)
recoverVariants mctx kj n0 vs0 = go n0 vs0
  where
    go n [] = ([], n)
    go n ((Variant c payload) :: rest) =
      let (tys, n2) = recoverAll mctx kj n (payloadAstTypes payload)
      let (rest2, n3) = go n2 rest
      (Variant c (payloadWithTypes tys payload) :: rest2, n3)

payloadWithTypes : List Ty -> ConPayload -> ConPayload
payloadWithTypes tys (ConPos _) = ConPos tys
payloadWithTypes tys (ConNamed fields omitted) =
  ConNamed (zipWith fieldWithType fields tys) omitted

fieldWithType : Field -> Ty -> Field
fieldWithType (Field name _) ty = Field name ty

-- [ty] as it converts, with its rejected occurrences replaced
-- (`recoveredWrittenType`), and [tvs] with a fresh variable for each.
export
recoveredScope : ModuleCtx ->
  List (String, Mono) ->
  Ty ->
  (Ty, List (String, Mono))
recoveredScope mctx tvs ty = match recoveredWrittenType mctx ty
  (_, []) => (ty, tvs)
  (written, names) => (written, tvs ++ refusedTvMap mctx names)

recoveredName : Int -> String
recoveredName i = "$kind$\{intToString i}$"

-- The first [n] names `recoveredName` mints.
recoveredNames : Int -> List String
recoveredNames n =
  if n <= 0 then [] else recoveredNames (n - 1) ++ [recoveredName (n - 1)]

-- Whether a position of kind [want] is one this judgement covers.
judgedAt : Option Kind -> Bool
judgedAt (Some k) = kindTypeOnly k
judgedAt None = True

-- [ty] at a position of kind [want], its rejected occurrences replaced from
-- the [n]th name on, with the count of names used.  An occurrence is
-- rejected when its own application is (`appKindError`), or when it is an
-- alias whose right-hand side is.
recoverIn : ModuleCtx -> KindJudge -> Option Kind -> Int -> Ty -> (Ty, Int)
recoverIn mctx kj want n ty
  | not (judgedAt want) = (ty, n)
  | otherwise = match tyAppSpine ty
    (hd@(TyCon { tyConName = c, tyConOrigin = o, tyConLoc = loc }), args) =>
      match kj.kjScope.ksHeads o c
        Some params =>
          let misapplied = aliasMisapplied kj o c params args
          if isSome (appKindError kj True want c misapplied loc params args)
            || kj.kjScope.ksAlias o c
              && rejectedAlias mctx kj o c params args then
            (TyVar (recoveredName n), n + 1)
          else
            recoverArgs mctx kj hd (map Some params) n args
        None => recoverArgs mctx kj hd [] n args
    (hd@(TyVar v), args) =>
      let k = optionOr KType (lookupAssoc v kj.kjVars)
      let kinds = map Some (kindParams k)
      recoverArgs mctx kj hd kinds n args
    (hd, []) => recoverForm mctx kj want n hd
    (hd, args) => recoverArgs mctx kj hd [] n args

-- [hd] applied to [args], each recovered at the i-th of [kinds].
recoverArgs : ModuleCtx ->
  KindJudge ->
  Ty ->
  List (Option Kind) ->
  Int ->
  List Ty ->
  (Ty, Int)
recoverArgs mctx kj hd0 kinds0 n0 xs0 = go hd0 kinds0 n0 xs0
  where
    go hd _ n [] = (hd, n)
    go hd kinds n (a :: rest) =
      let (k, ks) = match kinds
        k1 :: more => (k1, more)
        [] => (None, [])
      let (a2, n2) = recoverIn mctx kj k n a
      go (TyApp hd a2) ks n2 rest

recoverForm : ModuleCtx -> KindJudge -> Option Kind -> Int -> Ty -> (Ty, Int)
recoverForm mctx kj _ n (TyFun a b) =
  let (a2, n2) = recoverIn mctx kj (Some KType) n a
  let (b2, n3) = recoverIn mctx kj (Some KType) n2 b
  (TyFun a2 b2, n3)
recoverForm mctx kj _ n (TyTuple ts) =
  let (ts2, n2) = recoverAll mctx kj n ts
  (TyTuple ts2, n2)
recoverForm mctx kj want n (TyEffect atoms tails t) =
  let (t2, n2) = recoverIn mctx kj want n t
  (TyEffect atoms tails t2, n2)
recoverForm mctx kj want n (TyConstrained cs t) =
  let (t2, n2) = recoverIn mctx kj want n t
  (TyConstrained cs t2, n2)
recoverForm mctx kj want n (TyNamed name t d) =
  let (t2, n2) = recoverIn mctx kj want n t
  (TyNamed name t2 d, n2)
recoverForm mctx kj want n (TyQual t ps loc) =
  let (t2, n2) = recoverIn mctx kj want n t
  (TyQual t2 ps loc, n2)
recoverForm _ _ _ n ty = (ty, n)

recoverAll : ModuleCtx -> KindJudge -> Int -> List Ty -> (List Ty, Int)
recoverAll mctx kj n0 xs0 = go n0 xs0
  where
    go n [] = ([], n)
    go n (t :: rest) =
      let (t2, n2) = recoverIn mctx kj (Some KType) n t
      let (rest2, n3) = go n2 rest
      (t2 :: rest2, n3)

-- Whether the alias [o]/[n], applied at its arity, has a right-hand side the
-- check of its declaration rejects.
rejectedAlias : ModuleCtx ->
  KindJudge ->
  TyConOrigin ->
  String ->
  List Kind ->
  List Ty ->
  Bool
rejectedAlias mctx kj o n params args =
  listLen params == listLen args
    && (match aliasRow mctx.mcCells.aliasTableRef.value (tyTabKey o n)
      Some (ps, rhs) =>
        let items = [(Some KType, rhs)]
        isSome
          (kindErrorIn
            (kindJudgeOf kj.kjScope (zipL ps params) items)
            (Some KType)
            rhs)
      None => False)

-- The kinds a head of [o]/[n] gives its parameters [ps], as registered.
headParamKinds : KindScope ->
  TyConOrigin ->
  String ->
  List String ->
  List (String, Kind)
headParamKinds sc o n ps = zipL ps (optionOr [] (sc.ksHeads o n))

-- Reject each impl this module declares that it may not declare: it declares neither the
-- interface nor a type constructor written in the head ([mid] is the module, [cur] its
-- ordinal).
export
checkImplOrphans : ModuleCtx -> String -> ImplEnv -> Int -> Unit
checkImplOrphans mctx mid env cur =
  let increments = mctx.mcGraph.config.value.tcIncrements
  let increment other = omHasKey mid increments && omHasKey other increments
  let sc = kindScopeOf mctx
  each
    (orphanRowCheck mctx increment (implOwnerOf mctx.mcGraph mid))
    (filterList
      (row =>
        let (iface, tys, _) = ieRowTriple row
        ifaceTakes sc iface.irOrigin iface.irName (listLen tys))
      (ieRowsOwnedBy cur env))

-- `"__user__"` is the entry of a single-file check, whose ownership is the drive's
-- flat-entry fact, and the prelude is the stdlib's.  Any other id is a loaded
-- module, owned by the stdlib iff the drive lists it (`driveInputsFor`).
implOwnerOf : GraphCtx -> String -> ImplOwner
implOwnerOf gctx mid =
  let config = gctx.config.value
  let owned =
    if mid == "__user__" then
      config.tcFlatEntryIsStdlib
    else
      mid == preludeModuleId || omHasKey mid config.tcStdlibOwned
  if owned then StdlibModule mid else UserModule mid

orphanRowCheck : ModuleCtx -> (String -> Bool) -> ImplOwner -> ImplRow -> Unit
orphanRowCheck mctx increment owner row =
  let (iface, tys, _) = ieRowTriple row
  match implPlacementAmong increment owner iface tys
    -- A misapplied alias in the head has its own report, and the type it was meant
    -- for may be one this module declares.
    Orphan _ if isSome (openedHead mctx iface tys) => ()
    Orphan homes =>
      pushTypeErrorAt
        mctx
        TOrphanImpl
        (ieRowLoc row)
        (orphanImplMsg iface.irName (orphanHeadText tys) homes)
    _ => ()

orphanHeadText : List Ty -> String
orphanHeadText [t] = ppTy t
orphanHeadText tys = join " " (map ppTyAtom tys)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AliasTable" true) (mem "ImplEnv" false) (mem "ImplRow" false) (mem "Kind" true) (mem "SigVars" true) (mem "AliasUse" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "implDeclsWithReqs" false) (mem "joinCellOf" false) (mem "newEffvarId" false) (mem "tconBuiltin" false) (mem "tconFrom" false) (mem "tupleMono" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "writtenHeads" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "orphanImplMsg" false) (mem "aliasArityMsg" false) (mem "authorityAsTypeMsg" false) (mem "authorityParamAsRowMsg" false) (mem "authorityParamAsTypeMsg" false) (mem "authorityTermAsTypeMsg" false) (mem "binderDomainMsg" false) (mem "hostLabelHiddenHelp" false) (mem "binderOrderMsg" false) (mem "binderDomainTypeMsg" false) (mem "boundOffTextHelp" false) (mem "boundOffTextMsg" false) (mem "binderNoDomainMsg" false) (mem "binderTypeMsg" false) (mem "effectArrowOnDataHeadMsg" false) (mem "effectParamAsTypeMsg" false) (mem "exactInPatternSlotMsg" false) (mem "ifaceParamAuthorityKindMsg" false) (mem "ifaceParamEffectKindMsg" false) (mem "ifaceSlotDeclaredTypeMsg" false) (mem "joinDomainMsg" false) (mem "mixedVariableMsg" false) (mem "fieldBinderMsg" false) (mem "nameNotAuthorityMsg" false) (mem "unplacedParam" false) (mem "unplacedParamProblem" false) (mem "nestedBinderMsg" false) (mem "ordinaryInPatternSlotMsg" false) (mem "patternDomainMsg" false) (mem "phantomExportMsg" false) (mem "qualifierLabelOrderMsg" false) (mem "headRowMsg" false) (mem "qualifierShapeMsg" false) (mem "qualifierBinderTypeMsg" false) (mem "renderKindArrow" false) (mem "requiresKindMsg" false) (mem "rowKindMismatchMsg" false) (mem "rowUnderRowMsg" false) (mem "ShownRow" true) (mem "strayRowMsg" false) (mem "typeAsAuthorityMsg" false) (mem "typeInRowSlotMsg" false) (mem "typeParamAsRowMsg" false) (mem "typeVarAsAuthorityMsg" false) (mem "unannotatedGradedParamMsg" false) (mem "unannotatedRowParamMsg" false) (mem "writtenKindArityMsg" false) (mem "writtenKindMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptySigVars" false) (mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "ieRowLoc" false) (mem "ieRowTriple" false) (mem "ieRowsOwnedBy" false) (mem "kindClashes" false) (mem "openedHead" false) (mem "appliedKinds" false) (mem "tabNameLookup" false) (mem "KindReads" true) (mem "ceParamKindsAt" false) (mem "kindEq" false) (mem "kindOfParams" false) (mem "kindParams" false) (mem "kindTypeOnly" false) (mem "headKindsIn" false) (mem "varKindsOf" false) (mem "anyKRow" false) (mem "ceLookupAt" false) (mem "ceRowParamKinds" false) (mem "declEnvsOrdOf" false) (mem "domainHasPatterns" false) (mem "dtopFor" false) (mem "effTailNames" false) (mem "ifaceParamKindsOf" false) (mem "ifaceTabKey" false) (mem "kindAnnSlots" false) (mem "padAnns" false) (mem "removeAllS" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnce" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorHelpOncePerSite" false) (mem "pushTypeErrorOncePerSite" false) (mem "typeErrorsArmed" false) (mem "leavingSaidErrors" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomBindersIn" false) (mem "authSlotNamesIn" false) (mem "freshAuthBinderRanged" false) (mem "freshAuthvarRanged" false) (mem "freshEffMap" false) (mem "freshTvMap" false) (mem "freshVar" false) (mem "namedArgDomains" false) (mem "refusedTvMap" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "payloadAstTypes" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authDomainTop" false) (mem "authJoinAll" false) (mem "authPatternClose" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarIsPattern" false) (mem "boundWithin" false) (mem "plainBinder" false) (mem "isPatternParam" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomsNorm" false) (mem "atomWith" false) (mem "effLabelName" false) (mem "labelKey" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Require" true) (mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternDecl" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "implIfaceLoc" false) (mem "KindAnn" true) (mem "Loc" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Variant" true) (mem "authTermNames" false) (mem "authTermsSurface" false) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "lookupTab" false) (mem "locateTyAt" false) (mem "mapTyFull" false) (mem "orElseLoc" false) (mem "patternMark" false) (mem "qualifierSource" false) (mem "unlabelledTerm" false) (mem "tabKeyEq" false) (mem "variantName" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "isTextType" false) (mem "normalize" false) (mem "ppAuthArg" false) (mem "ppConName" false) (mem "ppTy" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "ImplOwner" true) (mem "ImplPlacement" true) (mem "implPlacementAmong" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "domainKey" false) (mem "orderKey" false) (mem "extendParam" false) (mem "lookupAxis" false) (mem "subTopOf" false) (mem "writtenSetProblem" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "escStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "take" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomicLabelParamText" false) (mem "axisNamesArgument" false) (mem "isEPName" false) (mem "isEPProduct" false) (mem "namesNoArgument" false) (mem "qualifierDomainTop" false) (mem "shapeOf" false) (mem "unlabelledBeside" false) (mem "wrongShape" false) (mem "authorityAtomicLabelMsg" false) (mem "effectParamFault" false) (mem "effectParamMsg" false) (mem "hostNamesakeClause" false) (mem "standsForHostLabel" false) (mem "effectParamProblems" false) (mem "repeatedNames" false) (mem "writtenAxis" false) (mem "wildcardProblems" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse true (UseGroup ("types" "tc_env") ((mem "kindsEq" false))))
(DTypeSig false "seedEffectDomains" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "seedEffectDomains" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "builtins") (EListLit (ETuple (ELit (LString "Net")) (EApp (EVar "PPrefix") (EVar "None"))) (ETuple (ELit (LString "FileRead")) (EApp (EVar "PPath") (EVar "None"))) (ETuple (ELit (LString "FileWrite")) (EApp (EVar "PPath") (EVar "None"))) (ETuple (ELit (LString "Env")) (EApp (EVar "PSet") (EVar "None"))) (ETuple (ELit (LString "Exec")) (EApp (EVar "PProgram") (EVar "None"))) (ETuple (ELit (LString "FFI")) (EApp (EVar "PPrefix") (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomains")) (EVar "builtins"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomainIndex")) (EApp (EApp (EVar "omFromPairs") (EVar "builtins")) (EVar "omEmpty"))))))
(DTypeSig false "registerEffectDomain" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "registerEffectDomain" ((PVar "gctx") (PVar "label") (PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EVar "labelKey") (EVar "label")) (EApp (EApp (EVar "domainParamWith") (EVar "domain")) (EVar "axes")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomains")) (EBinOp "::" (EVar "entry") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomainIndex")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "entry"))) (EApp (EVar "snd") (EVar "entry"))) (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value"))))))
(DTypeSig false "checkDomainAxes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") (PCon "Some" (PLit (LString "Product"))) (PList)) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "a Product label declares its axes; write `effect ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " Product (Host : Prefix, Method : Set)`"))))))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") (PCon "Some" (PLit (LString "Product"))) (PVar "axes")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "name")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` is declared twice"))))))) (ELit LUnit)) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "axes"))) (EListLit)))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PLit (LString "Prefix")) () (ELit LUnit)) (arm (PLit (LString "Set")) () (ELit LUnit)) (arm (PVar "other") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` names the domain `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; an axis is `Prefix` or `Set`"))))))))) (ELit LUnit)) (EVar "axes")))))
(DFunDef false "checkDomainAxes" ((PVar "_mctx") PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") PWild PWild) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (ELit (LString "only a `Product` label declares axes")))))
(DTypeSig false "domainParam" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Param")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Prefix")))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Set")))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Product")))) (EApp (EVar "PProduct") (EListLit)))
(DFunDef false "domainParam" (PWild) (EVar "PUnit"))
(DTypeSig false "domainParamWith" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Param"))))
(DFunDef false "domainParamWith" ((PCon "Some" (PLit (LString "Product"))) (PVar "axes")) (EApp (EVar "PProduct") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "domainParam") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "a"))))))) (EVar "axes"))))
(DFunDef false "domainParamWith" ((PVar "domain") PWild) (EApp (EVar "domainParam") (EVar "domain")))
(DTypeSig true "populateEffectDomainsGraph" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit")))))
(DFunDef false "populateEffectDomainsGraph" ((PVar "gctx") (PVar "coreDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EApp (EVar "seedEffectDomains") (EVar "gctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "coreDecls"))) (DoExpr (EApp (EApp (EVar "populateUnitsGo") (EVar "gctx")) (EVar "modules")))))
(DTypeSig false "populateUnitsGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit"))))
(DFunDef false "populateUnitsGo" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "populateUnitsGo" ((PVar "gctx") (PCons (PTuple PWild (PVar "prog")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "populateUnitsGo") (EVar "gctx")) (EVar "rest")))))
(DTypeSig false "populateGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "populateGo" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "populateGo" ((PVar "gctx") (PCons (PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") (PVar "origin") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerEffectDomain") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "name")) (EVar "origin"))) (EVar "domain")) (EVar "axes"))) (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "rest")))))
(DFunDef false "populateGo" ((PVar "gctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "rest")))
(DTypeSig false "atomOfWrittenIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "EffAtomTy") (TyCon "Atom")))))
(DFunDef false "atomOfWrittenIn" ((PVar "gctx") (PVar "sv") (PVar "a")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "a") "eatParam") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))) (arm (PTuple (PCon "EPName" (PVar "n")) (PVar "top")) () (EMatch (EApp (EApp (EApp (EVar "binderAtDomain") (EVar "top")) (EVar "n")) (EVar "sv")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (EApp (EApp (EVar "atomWith") (EVar "l")) (EVar "top"))))) (arm (PTuple (PCon "EPProduct" (PVar "axes")) (PCon "PProduct" (PVar "schema"))) ((GBool (EApp (EVar "axisNamesArgument") (EVar "axes")))) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AProduct") (EApp (EApp (EVar "map") (EApp (EApp (EVar "writtenAxisTerm") (EVar "sv")) (EVar "axes"))) (EVar "schema"))))) (arm (PTuple (PVar "p") (PVar "top")) () (EApp (EApp (EVar "atomWith") (EVar "l")) (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p"))))))))
(DTypeSig false "binderAtDomain" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "SigVars") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "binderAtDomain" ((PVar "top") (PVar "n") (PVar "sv")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "sv") "svAuths"))) (ELam ((PVar "cell")) (EMatch (EApp (EVar "authvarDomain") (EVar "cell")) (arm (PCon "PUnit") () (EApp (EVar "Some") (EVar "cell"))) (arm (PVar "domain") () (EIf (EApp (EApp (EVar "sameDomainTop") (EVar "top")) (EVar "domain")) (EApp (EVar "Some") (EVar "cell")) (EVar "None")))))))
(DTypeSig false "writtenAxisTerm" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Authority"))))))
(DFunDef false "writtenAxisTerm" ((PVar "sv") (PVar "written") (PTuple (PVar "name") (PVar "top"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "written")) (arm (PCon "Some" (PCon "EPName" (PVar "n"))) () (EMatch (EApp (EApp (EApp (EVar "binderAtDomain") (EVar "top")) (EVar "n")) (EVar "sv")) (arm (PCon "Some" (PVar "cell")) () (ETuple (EVar "name") (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top")))))) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "writtenAxis") (ETuple (EVar "name") (EVar "p"))) (arm (PTuple PWild (PCon "PUnit")) () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top")))) (arm (PTuple PWild (PVar "v")) () (ETuple (EVar "name") (EApp (EVar "AConst") (EApp (EVar "canonParam") (EVar "v"))))))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top"))))))
(DTypeSig true "atomsOfWritten" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsOfWritten" ((PVar "gctx") (PVar "ls")) (EApp (EApp (EApp (EVar "atomsOfWrittenIn") (EVar "gctx")) (EVar "emptySigVars")) (EVar "ls")))
(DTypeSig true "atomsOfWrittenIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsOfWrittenIn" ((PVar "gctx") (PVar "sv") (PVar "ls")) (EApp (EVar "atomsNorm") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "writtenAtoms") (EVar "gctx")) (EVar "sv"))) (EVar "ls"))))
(DTypeSig false "writtenAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "writtenAtoms" ((PVar "gctx") (PVar "sv") (PVar "a")) (EIf (EApp (EVar "writesIo") (EVar "a")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin") (EListLit (EApp (EApp (EApp (EVar "atomOfWrittenIn") (EVar "gctx")) (EVar "sv")) (EVar "a")))))
(DTypeSig true "checkEffectParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkEffectParams" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEffectParams" ((PVar "mctx") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsDecl") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkEffectParams") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkEffectParamsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DTypeSig" PWild PWild (PVar "t") PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t"))) true))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "checkExternAtom") (EVar "mctx"))) (EApp (EVar "writtenAtomsOf") (EVar "t"))))))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkEffectParamsDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DData" ((rf "dataCtors" (PVar "ctors"))) false)) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "v")) (EMatch (EVar "v") (arm (PCon "Variant" PWild (PVar "payload")) () (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EApp (EVar "payloadAstTypes") (EVar "payload"))))))) (ELit LUnit)) (EVar "ctors")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DTypeAlias" ((rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "rhs")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DNewtype" ((rf "newtypeFieldTy" (PVar "t"))) false)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild (PVar "t") PWild PWild) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "sigConstraintsOf") (EVar "t")))))))))) (ELit LUnit)) (EVar "ms")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs")) (rf "implSource" (PVar "source"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EVar "refuseImplHeadRows") (EVar "mctx")) (EApp (EVar "implIfaceLoc") (EVar "source"))) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "r")) (EMatch (EVar "r") (arm (PRec "Require" ((rf "requireArgs" (PVar "args")) (rf "requireLoc" (PVar "at"))) false) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EVar "args"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "an argument of a `requires` clause"))) (EVar "at"))) (EVar "args")))))))) (EVar "reqs")))))
(DFunDef false "checkEffectParamsDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "refuseUnplacedParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedParams" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (EApp (EApp (EVar "unplacedIn") (EVar "None")) (EVar "ty"))))
(DTypeSig false "unplacedIn" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedIn" (PWild (PRec "TyCon" () false)) (EListLit))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "at"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "b"))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "b"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "ts")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "at")))) (EVar "atoms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyRow" (PVar "atoms") PWild (PVar "l"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "atoms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false) () (EApp (EApp (EVar "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "args")))))) (EVar "cs")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DTypeSig false "unplacedAtom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedAtom" ((PVar "at") (PVar "atom")) (EApp (EApp (EVar "unplacedTerm") (EVar "at")) (EFieldAccess (EVar "atom") "eatParam")))
(DTypeSig false "unplacedTerm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "unplacedTerm") (EVar "at")))) (EVar "axes")))
(DFunDef false "unplacedTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig false "unplacedName" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedName" ((PVar "at") (PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "at"))) (EListLit)))
(DTypeSig true "checkDeclAuthorityUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkDeclAuthorityUses" ((PVar "mctx") (PVar "ds")) (EApp (EApp (EVar "each") (EApp (EVar "checkDeclAuthorityUsesDecl") (EVar "mctx"))) (EVar "ds")))
(DTypeSig true "checkExternAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkExternAliases" ((PVar "mctx") (PVar "ds")) (EApp (EApp (EVar "each") (EApp (EVar "checkExternAliasesDecl") (EVar "mctx"))) (EVar "ds")))
(DTypeSig false "checkExternAliasesDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkExternAliasesDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkExternAliasesDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkExternAliasesDecl" ((PVar "mctx") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t"))) true))) (EApp (EApp (EVar "each") (ELam ((PVar "a")) (EApp (EApp (EVar "checkExternAtom") (EVar "mctx")) (ERecordUpdate (EVar "a") ((fa "eatLoc" (EApp (EVar "firstTyLoc") (EVar "t")))))))) (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "t")))))
(DFunDef false "checkExternAliasesDecl" (PWild PWild) (ELit LUnit))
(DTypeSig false "checkDeclAuthorityUsesDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkDeclAuthorityUsesDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DData" ((rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "ctors")) (rf "dataCtorBinders" (PVar "bss"))) false)) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cb")) (EMatch (EVar "cb") (arm (PTuple (PCon "Variant" PWild (PVar "payload")) (PVar "bs")) () (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EVar "heads")) (EVar "bs")) (EApp (EVar "payloadAstTypes") (EVar "payload"))))))) (ELit LUnit)) (EApp (EApp (EVar "zipCtorBinders") (EVar "ctors")) (EVar "bss"))))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DTypeAlias" ((rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EVar "heads")) (EListLit)) (EListLit (EVar "rhs")))) (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "rhs"))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "rhs")))) (DoLet false false (PVar "uses") (EApp (EApp (EVar "authorityUsesOf") (EVar "mctx")) (EVar "rhs"))) (DoLet false true (PVar "domainOf") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "heads")) (arm (PCon "Some" (PVar "top")) () (EApp (EVar "Some") (EVar "top"))) (arm (PCon "None") ((GBool (EApp (EApp (EApp (EVar "authorityBinderBound") (EVar "named")) (EVar "slots")) (EVar "n")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "uses"))) (arm (PCon "None") () (EVar "None"))))) (DoLet false false (PVar "written") (EApp (EApp (EVar "flatMap") (ELam ((PVar "q")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "snd") (EVar "q"))))) (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q")))))) (EApp (EVar "writtenQualifiers") (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "binderNoDomainMsg")) (EVar "mctx")) (EVar "rhs")) (EVar "domainOf")) (EVar "written"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "terms") (PVar "loc"))) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc"))) (EApp (EApp (EApp (EVar "qualifierLiteralProblems") (EVar "mctx")) (EVar "domainOf")) (EVar "terms"))))) (EApp (EVar "writtenQualifiers") (EVar "rhs"))))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DNewtype" ((rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeFieldTy" (PVar "t"))) false)) (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (EVar "bs")) (EListLit (EVar "t"))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkDeclAuthorityDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "checkDeclAuthorityDomains" ((PVar "_mctx") PWild PWild (PList)) (ELit LUnit))
(DFunDef false "checkDeclAuthorityDomains" ((PVar "mctx") (PVar "heads") (PVar "bs") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "heads") (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))))) (EVar "bs")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "declared"))) (DoLet false false (PVar "uses") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "u"))) (EVar "names")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "authorityUsesOf") (EVar "mctx"))) (EBinOp "::" (EVar "t") (EVar "ts"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "uses")) (ELit LUnit) (EApp (EApp (EApp (EVar "reportBinderDomains") (EVar "mctx")) (EVar "t")) (EBinOp "++" (EVar "declared") (EVar "uses")))))))
(DTypeSig false "declaredAuthority" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "declaredAuthority" ((PVar "gctx") (PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") (PVar "o") PWild PWild)))) (EListLit (ETuple (EVar "p") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))))))
(DFunDef false "declaredAuthority" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "zipCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))))
(DFunDef false "zipCtorBinders" ((PList) PWild) (EListLit))
(DFunDef false "zipCtorBinders" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (ETuple (EVar "v") (EVar "b")) (EApp (EApp (EVar "zipCtorBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "zipCtorBinders" ((PCons (PVar "v") (PVar "vs")) (PList)) (EBinOp "::" (ETuple (EVar "v") (EListLit)) (EApp (EApp (EVar "zipCtorBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "zipParamKinds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))))
(DFunDef false "zipParamKinds" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks"))))
(DFunDef false "zipParamKinds" (PWild PWild) (EListLit))
(DTypeSig true "checkDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "checkDeclaredKinds" ((PVar "mctx") (PVar "sc") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "checkDeclaredKindsGo") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "checkDeclaredKindsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "checkDeclaredKindsGo" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkDeclaredKindsDecl") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "d"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDeclaredKindsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "checkDeclaredKindsDecl" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") PWild (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkDomainAxes") (EVar "mctx")) (EVar "loc")) (EVar "name")) (EVar "domain")) (EVar "axes"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataCtorBinders" (PVar "bs")) (rf "dataOrigin" (PVar "o")) (rf "dataNameLoc" (PVar "nloc")) (rf "dataCtorLocs" (PVar "clocs"))) false)) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "vs"))) (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EBinOp "++" (EVar "ks") (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "x"))))) (EVar "b")))) (EVar "bs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EVar "fieldTys"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkPhantomAuthorityExport") (EVar "mctx")) (EVar "vis")) (EVar "n")) (EApp (EApp (EVar "authorityParamNames") (EVar "ps")) (EVar "ks"))) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "nloc")) (EVar "clocs")) (EVar "vs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EVar "fieldTys")))))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeNameLoc" (PVar "nloc"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EBinOp "++" (EVar "ks") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "bs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "fty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "fty"))))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o")) (rf "tyAliasNameLoc" (PVar "nloc"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EVar "ks"))) (DoExpr (EApp (EApp (EApp (EVar "checkAliasPatternSlots") (EVar "mctx")) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks"))) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs"))))))) (clause ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" (PVar "o"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkIfaceHeadKinds") (EVar "mctx")) (EVar "name")) (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperKinds") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "name")) (EVar "declared")) (EVar "methods")) (EVar "supers"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild (PVar "mloc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EVar "declared")) (EVar "mloc")) (EListLit (EVar "mty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EVar "declared")) (EVar "mloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty")))))))) (EVar "methods"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edLoc" (PVar "loc"))) false))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "checkAliasPatternSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "checkAliasPatternSlots" ((PVar "mctx") (PVar "params") (PVar "rhs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pk")) (EMatch (EVar "pk") (arm (PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") PWild (PCon "False") (PVar "loc")))) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "p")) (EVar "l"))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EVar "params")))))
(DTypeSig false "checkAuthorityKindLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "checkAuthorityKindLabels" ((PVar "mctx") (PVar "anns")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "a")) (EMatch (EVar "a") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "k"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EVar "anns")))
(DTypeSig false "checkAuthorityKindLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "mctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") (PVar "loc"))) (EMatch (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (arm (PCon "PUnit") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityAtomicLabelMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))))) (arm (PVar "top") () (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "not") (EApp (EVar "domainHasPatterns") (EVar "top")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EVar "patternDomainMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EVar "l")) (ELit (LString "*")))) (EVar "l"))) (ELit LUnit)))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "mctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkPhantomAuthorityExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))))
(DFunDef false "checkPhantomAuthorityExport" ((PVar "mctx") (PVar "x0") (PVar "tyName") (PVar "xs0") (PVar "variants")) (ELetGroup ((lgb "go" (clause ((PCon "VisPublic") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PTuple (PVar "v") (PVar "loc"))) (EBlock (DoLet false false (PVar "tys") (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "tys")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityPhantomExport")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "phantomExportMsg") (EVar "tyName")) (EApp (EVar "variantName") (EVar "v"))) (EVar "p")) (EApp (EApp (EVar "anyList") (EApp (EVar "joinsAuthority") (EVar "p"))) (EApp (EApp (EVar "flatMap") (EVar "writtenQualifiers")) (EVar "tys")))))))))) (ELit LUnit)) (EVar "variants"))) (DoExpr (EApp (EApp (EVar "go") (EVar "VisPublic")) (EVar "ps"))))) (clause (PWild PWild) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "xs0"))))
(DTypeSig false "joinsAuthority" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Bool"))))
(DFunDef false "joinsAuthority" ((PVar "p") (PTuple (PVar "terms") PWild)) (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "terms")) (ELit (LInt 1))) (EApp (EApp (EVar "contains") (EVar "p")) (EApp (EVar "authTermNames") (EVar "terms")))))
(DTypeSig false "ctorsAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "ctorsAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "ctorsAt" ((PVar "tyLoc") (PCons (PVar "loc") (PVar "locs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "tyLoc"))) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "tyLoc")) (EVar "locs")) (EVar "vs"))))
(DFunDef false "ctorsAt" ((PVar "tyLoc") (PList) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "v") (EVar "tyLoc")) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "tyLoc")) (EListLit)) (EVar "vs"))))
(DTypeSig false "authorityParamNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityParamNames" ((PVar "params") (PVar "anns")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "pk")) (EMatch (EApp (EVar "snd") (EVar "pk")) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EListLit (EApp (EVar "fst") (EVar "pk")))) (arm PWild () (EListLit))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))
(DTypeSig false "tyCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "tyCarries" ((PVar "mctx") (PVar "seen") (PVar "p") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "p"))) (clause ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "ps")) (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "authTermNames") (EListLit (EVar "q"))) (EListLit (EVar "p"))))) (EVar "ps"))) (EApp (EVar "go") (EVar "t")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EVar "seen")) (EVar "p"))) (EVar "ts"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PAs "e" (PCon "TyApp" PWild PWild)) () (EMatch (EApp (EVar "tyAppSpine") (EVar "e")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argsCarry") (EVar "mctx")) (EVar "seen")) (EVar "p")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (ELit (LInt 0))) (EVar "args"))) (arm PWild () (EVar "False")))) (arm (PVar "expanded") () (EApp (EVar "go") (EVar "expanded"))))) (clause ((POr (PRec "TyCon" () false) (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "argsCarry" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "argsCarry" ((PVar "mctx") (PVar "seen") (PVar "p") (PVar "key") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PVar "arg") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "paramCarries") (EVar "mctx")) (EVar "seen")) (EVar "key")) (EVar "i")) (EApp (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EVar "seen")) (EVar "p")) (EVar "arg"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "paramCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "paramCarries" ((PVar "mctx") (PVar "seen") (PVar "key") (PVar "i")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "seen")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupTab") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeDataCtors") "value")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PCon "VisPublic") (PVar "params") (PVar "variants"))) () (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "params")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "allList") (ELam ((PVar "v")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EBinOp "::" (EVar "key") (EVar "seen"))) (EVar "q"))) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v")))))) (EVar "variants"))))) (arm (PCon "Some" PWild) () (EVar "True"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))))
(DFunDef false "checkHeadKinds" ((PVar "mctx") (PVar "name") (PVar "nameLoc") (PVar "params") (PVar "anns") (PVar "fieldTys")) (EBlock (DoLet false false (PVar "rowNames") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "effTailNames")) (EVar "fieldTys")) (EApp (EApp (EVar "flatMap") (EApp (EVar "rowArgNames") (EVar "mctx"))) (EVar "fieldTys"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKindsGo") (EVar "mctx")) (EVar "name")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLocList") (EVar "fieldTys"))) (EVar "nameLoc"))) (EVar "rowNames")) (EVar "fieldTys")) (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))))
(DTypeSig false "checkHeadKindsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))))))
(DFunDef false "checkHeadKindsGo" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "rowNames") (PVar "fieldTys") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EBlock (DoExpr (EMatch (EVar "a") (arm (PCon "None") () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "unannotatedRowParamMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindEffect")) () (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "fieldTys")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "effectParamAsTypeMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PAs "k" (PCon "KindArrow" PWild PWild))) () (EIf (EApp (EVar "kindAnnHasEffect") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "effectArrowOnDataHeadMsg") (EVar "name")) (EVar "p")) (EVar "k"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindType")) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "typeParamAsRowMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityParamAsRowMsg") (EVar "name")) (EVar "p"))) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "fieldTys")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityParamAsTypeMsg") (EVar "name")) (EVar "p"))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns"))))) (clause (PWild (PList)) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "tyVarTypeOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "tyVarTypeOcc" ((PVar "mctx") (PVar "scope") (PVar "p") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "p"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyRow" PWild PWild PWild)) (EVar "False")) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p"))) (EVar "ts"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "occursIn") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EBinOp "||" (EBinOp "==" (EVar "h") (EVar "p")) (EApp (EApp (EVar "occursIn") (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "go") (EVar "hd")) (EApp (EApp (EVar "occursIn") (EVar "None")) (EVar "args")))))) (clause ((POr (PRec "TyCon" () false) (PCon "TyAuth" PWild PWild))) (EVar "False"))) (lgb "occursIn" (clause ((PVar "kinds") (PVar "args")) (EMatch (EVar "kinds") (arm (PCon "Some" (PVar "ks")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "ks"))))) (EApp (EApp (EApp (EApp (EApp (EVar "tyVarTypeOccSlots") (EVar "mctx")) (EVar "scope")) (EVar "p")) (EVar "ks")) (EVar "args"))) (arm PWild () (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p"))) (EVar "args"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "tyVarTypeOccSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "tyVarTypeOccSlots" ((PVar "mctx") (PVar "scope") (PVar "p") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyVar" PWild) (PVar "ts"))) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts"))) (clause ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyVar" PWild) (PVar "ts"))) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts"))) (clause ((PCons PWild (PVar "ks")) (PCons (PVar "t") (PVar "ts"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts")))) (clause (PWild PWild) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "reportMixedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "reportMixedVariables" ((PVar "mctx") (PVar "declared") (PVar "site") (PVar "tys")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "qualifiedKindScope") (EVar "mctx"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "k"))) (ETuple (EVar "n") (EApp (EVar "kindParams") (EVar "k"))))) (EVar "declared"))) (EVar "tys"))) (DoLet false false (PVar "written") (EBinOp "++" (EVar "tys") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EApp (EVar "flatMap") (EVar "sigConstraintsOf")) (EVar "tys"))))) (DoLet false true (PVar "isType") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "declared")) (arm (PCon "Some" (PCon "KType")) () (EVar "True")) (arm PWild () (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "n"))) (EVar "written")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EApp (EVar "writtenTypeSpan") (EVar "site"))) (EVar "tys"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "mixedVariableMsg") (EVar "n"))))) (EApp (EApp (EVar "filterList") (EVar "isType")) (EApp (EVar "dedup") (EApp (EApp (EVar "flatMap") (ELam ((PVar "t")) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "t")) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "t"))))) (EVar "tys"))))))))
(DTypeSig false "checkIfaceHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))))
(DFunDef false "checkIfaceHeadKinds" ((PVar "mctx") (PVar "name") (PVar "xs0") (PVar "xs1") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EBlock (DoLet false false (PVar "inferred") (EApp (EApp (EVar "ifaceParamKindsOf") (EVar "p")) (EVar "methods"))) (DoLet false false (PVar "loc") (EApp (EVar "firstIfaceMethodLoc") (EVar "methods"))) (DoExpr (EMatch (EVar "a") (arm (PCon "Some" (PAs "k" (PCon "KindArrow" PWild PWild))) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "kindAnnSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "inferred")) (EBinOp "==" (EApp (EVar "listLen") (EVar "inferred")) (EApp (EVar "listLen") (EVar "want")))) (EApp (EApp (EVar "anyRowDeclaredType") (EVar "inferred")) (EVar "want"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "ifaceSlotDeclaredTypeMsg") (EVar "name")) (EVar "p")) (EVar "k"))) (ELit LUnit))))) (arm (PCon "Some" (PCon "KindEffect")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "ifaceParamEffectKindMsg") (EVar "name")) (EVar "p")))) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "ifaceParamAuthorityKindMsg") (EVar "name")) (EVar "p")))) (arm PWild () (EIf (EApp (EVar "anyKRow") (EVar "inferred")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "unannotatedGradedParamMsg") (EVar "name")) (EVar "p")) (EVar "inferred"))) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns"))))) (clause (PWild (PList)) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "anyRowDeclaredType" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "anyRowDeclaredType" ((PCons (PCon "KRow") PWild) (PCons (PCon "KType") PWild)) (EVar "True"))
(DFunDef false "anyRowDeclaredType" ((PCons PWild (PVar "gs")) (PCons PWild (PVar "ws"))) (EApp (EApp (EVar "anyRowDeclaredType") (EVar "gs")) (EVar "ws")))
(DFunDef false "anyRowDeclaredType" (PWild PWild) (EVar "False"))
(DTypeSig false "firstIfaceMethodLoc" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstIfaceMethodLoc" ((PList)) (EVar "None"))
(DFunDef false "firstIfaceMethodLoc" ((PCons (PCon "IfaceMethod" PWild (PVar "mty") PWild (PVar "nameLoc")) PWild)) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "mty"))) (EVar "nameLoc")))
(DTypeSig false "checkSuperKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Unit")))))))))
(DFunDef false "checkSuperKinds" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "name") (PVar "own") (PVar "methods") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PRec "Super" ((rf "superHead" (PVar "sh")) (rf "superParams" (PVar "sps")) (rf "superOrigin" (PVar "so")) (rf "superLoc" (PVar "loc"))) false) (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "so")) (EVar "sh")) (EVar "loc")) (EApp (EVar "listLen") (EVar "sps")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "kindsAgree") (EVar "so")) (EVar "sh")) (EVar "sps")))) (EApp (EApp (EVar "declaresIface") (EVar "prog")) (EVar "sh"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "firstIfaceMethodLoc") (EVar "methods"))) (EApp (EApp (EVar "requiresKindMsg") (EVar "name")) (EVar "sh"))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest")))))) (lgb "kindsAgree" (clause ((PVar "so") (PVar "sh") (PVar "sps")) (EBlock (DoLet false false (PVar "subKinds") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "own"))))) (EVar "sps"))) (DoLet false false (PVar "superKinds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "so")) (EVar "sh")))) (DoExpr (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EVar "subKinds")) (EVar "superKinds")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declaresIface" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declaresIface" ((PList) PWild) (EVar "False"))
(DFunDef false "declaresIface" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "declaresIface") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "n")))
(DFunDef false "declaresIface" ((PCons (PRec "DInterface" ((rf "name" None)) true) (PVar "rest")) (PVar "n")) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EApp (EVar "declaresIface") (EVar "rest")) (EVar "n"))))
(DFunDef false "declaresIface" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "declaresIface") (EVar "rest")) (EVar "n")))
(DTypeSig false "checkEffectParamsTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") (PVar "d")) (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkAuthorityBinder") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "mctx"))) (EVar "n")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkBinderDomain") (EVar "mctx")) (EVar "n")) (EVar "a")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "_mctx") (PCon "TyAuth" PWild PWild)) (ELit LUnit))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EVar "ts")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyEffect" (PVar "labels") PWild (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyRow" (PVar "labels") PWild PWild)) (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "_mctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild))) (ELit LUnit))
(DTypeSig false "checkExternAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "checkExternAtom" ((PVar "mctx") (PVar "a")) (EIf (EApp (EVar "writesIo") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TFfiIoRow")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (ELit (LString "an `extern` may not write `IO` in its type: `IO` is shorthand for the labels the target grants, and an extern's row states what its host function performs; write those labels"))) (ELit LUnit)))
(DTypeSig false "writesIo" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "writesIo" ((PVar "a")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (ELit (LString "IO"))))
(DTypeSig false "aliasedAtomsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "aliasedAtomsOf" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "head")) (arm (PCon "Some" (PTuple PWild (PVar "rhs"))) () (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "rhs")) (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "rhs"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "typeHeadsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "typeHeadsOf" ((PVar "t")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "o"))) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EApp (EVar "writtenHeads") (EVar "t"))))
(DTypeSig false "writtenAtomsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "a")) (EApp (EVar "writtenAtomsOf") (EVar "b"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "a")) (EApp (EVar "writtenAtomsOf") (EVar "b"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "writtenAtomsOf")) (EVar "ts")))
(DFunDef false "writtenAtomsOf" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EVar "atoms") (EApp (EVar "writtenAtomsOf") (EVar "t"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyRow" (PVar "atoms") PWild PWild)) (EVar "atoms"))
(DFunDef false "writtenAtomsOf" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((POr (PCon "TyAuth" PWild PWild) (PRec "TyCon" () false) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "checkEffectParamsTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))
(DFunDef false "checkEffectParamsTys" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEffectParamsTys" ((PVar "mctx") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EVar "ts")))))
(DTypeSig false "checkEffectAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkEffectAtoms" ((PVar "mctx") (PVar "atoms")) (EIf (EApp (EApp (EVar "any") (EVar "writesParam")) (EVar "atoms")) (EBlock (DoExpr (EApp (EApp (EVar "checkEachEffectAtom") (EVar "mctx")) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "checkWrittenElementCap") (EVar "mctx")) (EVar "atoms")))) (ELit LUnit)))
(DTypeSig false "writesParam" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "writesParam" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "writtenRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "EffRow"))))))
(DFunDef false "writtenRowE" ((PVar "mctx") (PVar "etbl") (PVar "labels") (PVar "tail")) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EVar "EffRow") (EApp (EApp (EApp (EVar "atomsOfWrittenIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "etbl")) (EVar "labels"))) (EApp (EApp (EApp (EVar "tailCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "etbl")) (EVar "tail"))))))
(DTypeSig false "checkEachEffectAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkEachEffectAtom" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEachEffectAtom" ((PVar "mctx") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (ELit LUnit)) (arm (PVar "p") () (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkOneEffectParam") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "a") "eatLoc")) (EVar "mctx"))) (EVar "l")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "checkEachEffectAtom") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkWrittenElementCap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkWrittenElementCap" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkWrittenElementCap" ((PVar "mctx") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoLet false true (PVar "onLabel") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "b") "eatLabel")) (EFieldAccess (EVar "b") "eatOrigin"))) (EApp (EVar "labelKey") (EVar "l"))))) (DoLet false false (PVar "same") (EApp (EApp (EVar "filterList") (EVar "onLabel")) (EVar "rest"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "onLabel") (EVar "b"))))) (EVar "rest"))) (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (DoExpr (EMatch (EApp (EVar "writtenSetProblem") (EApp (EApp (EVar "flatMap") (EApp (EVar "writtenElement") (EVar "top"))) (EBinOp "::" (EVar "a") (EVar "same")))) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EFieldAccess (EVar "a") "eatLoc")) (EVar "l")) (EVar "why"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "checkWrittenElementCap") (EVar "mctx")) (EVar "others")))))
(DTypeSig false "writtenElement" (TyFun (TyCon "Param") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "writtenElement" ((PVar "top") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" PWild) () (EListLit)) (arm (PCon "EPProduct" (PVar "axes")) ((GBool (EApp (EVar "axisNamesArgument") (EVar "axes")))) (EListLit (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPProduct") (EApp (EApp (EVar "filterList") (ELam ((PVar "ax")) (EApp (EVar "not") (EApp (EVar "isEPName") (EApp (EVar "snd") (EVar "ax")))))) (EVar "axes")))))) (arm (PVar "p") () (EListLit (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p"))))))
(DTypeSig false "checkOneEffectParam" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))))
(DFunDef false "checkOneEffectParam" ((PVar "mctx") (PVar "l") (PVar "top") (PVar "p")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "why")) (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EVar "None")) (EVar "l")) (EVar "why")))) (ELit LUnit)) (EBinOp "++" (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "l")) (EVar "top")) (EVar "p")) (EApp (EApp (EVar "wildcardProblems") (EVar "top")) (EVar "p")))))
(DTypeSig false "pushEffectParamError" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffLabel") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushEffectParamError" ((PVar "mctx") (PVar "loc") (PVar "label") (PVar "why")) (EBlock (DoLet false false (PVar "help") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EApp (EVar "hostLabelHiddenHelp") (EApp (EVar "effLabelName") (EVar "label"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EApp (EVar "effectParamMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "label")) (EVar "why"))) (EVar "help")))))
(DTypeSig false "checkAuthorityBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "checkAuthorityBinder" ((PVar "mctx") (PVar "n") (PVar "a") (PVar "rest")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "n")))) (EApp (EApp (EVar "authorityUsesOf") (EVar "mctx")) (EVar "rest"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "top")) (PVar "others")) () (EIf (EApp (EVar "isBinderTy") (EVar "a")) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "binderTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a"))))))))
(DTypeSig false "checkBinderDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Unit"))))))
(DFunDef false "checkBinderDomain" ((PVar "_mctx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "checkBinderDomain" ((PVar "outer") (PVar "n") (PVar "a") (PCon "Some" (PVar "l"))) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "l") "eatLoc")) (EVar "outer"))) (DoLet false false (PVar "label") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (DoExpr (EIf (EApp (EVar "isBinderTy") (EVar "a")) (EMatch (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "label")) (arm (PCon "PUnit") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectParam")) (EApp (EApp (EApp (EVar "effectParamMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "label")) (EApp (EVar "atomicLabelParamText") (EVar "label"))))) (arm (PVar "top") () (EIf (EBinOp "&&" (EFieldAccess (EVar "l") "eatPattern") (EApp (EVar "not") (EApp (EVar "domainHasPatterns") (EVar "top")))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EApp (EVar "patternDomainMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EFieldAccess (EVar "l") "eatLabel")) (ELit (LString "*")))) (EFieldAccess (EVar "l") "eatLabel"))) (ELit LUnit)))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "binderDomainTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a"))))))))
(DTypeSig true "checkBinderDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkBinderDomains" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "domains") (EApp (EVar "namedArgDomains") (EVar "ty"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "n") (PVar "a"))) (EApp (EApp (EApp (EApp (EVar "checkBinderDomain") (EVar "mctx")) (EVar "n")) (EVar "a")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")))))) (EApp (EVar "namedArgTypes") (EVar "ty"))))))
(DTypeSig false "isStringTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isStringTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "==" (EVar "n") (ELit (LString "String"))))
(DFunDef false "isStringTy" (PWild) (EVar "False"))
(DTypeSig false "binderBoundOf" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "binderBoundOf" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isStringTy") (EVar "t")) (EApp (EVar "isNonEmptyL") (EVar "ps"))) (EApp (EApp (EVar "allList") (EVar "namesNoArgument")) (EVar "ps"))) (EApp (EVar "Some") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "binderBoundOf" (PWild) (EVar "None"))
(DTypeSig false "isBinderTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isBinderTy" ((PVar "a")) (EBinOp "||" (EApp (EVar "isStringTy") (EVar "a")) (EApp (EVar "isSome") (EApp (EVar "binderBoundOf") (EVar "a")))))
(DTypeSig true "writtenBinderBounds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority"))))))))
(DFunDef false "writtenBinderBounds" ((PVar "gctx") (PVar "spine") (PVar "named")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "n") (PVar "a"))) (EMatch (EApp (EVar "binderBoundOf") (EVar "a")) (arm (PCon "Some" (PVar "lits")) ((GBool (EApp (EApp (EVar "contains") (EVar "n")) (EVar "named")))) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EVar "literalsAuthority") (EVar "gctx")) (EVar "lits"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "namedArgTypes") (EVar "spine"))))
(DTypeSig false "literalsAuthority" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyTuple (TyCon "Param") (TyCon "Authority")))))
(DFunDef false "literalsAuthority" ((PVar "gctx") (PVar "lits")) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EApp (EApp (EVar "labelledTops") (EVar "gctx")) (EVar "lits"))) (EVar "lits"))) (DoExpr (ETuple (EVar "top") (EApp (EVar "authJoinAll") (EApp (EApp (EVar "heldLiterals") (EVar "top")) (EVar "lits")))))))
(DTypeSig false "heldLiterals" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "heldLiterals" ((PVar "top") (PVar "lits")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "unlabelledTerm") (EVar "p")))))) (EVar "lits")))
(DTypeSig false "sameDomainTop" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "sameDomainTop" ((PVar "p") (PVar "q")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q")))))
(DTypeSig false "sigVarsWithRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsWithRows" ((PVar "rows") (PVar "sv")) (EVariantUpdate "SigVars" (EVar "sv") ((fa "svRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "sv") "svRows"))))))
(DTypeSig true "sigVarsWithAuths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))) (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsWithAuths" ((PVar "auths") (PVar "sv")) (EVariantUpdate "SigVars" (EVar "sv") ((fa "svAuths" (EBinOp "++" (EVar "auths") (EFieldAccess (EVar "sv") "svAuths"))))))
(DTypeSig false "sigVarsUnion" (TyFun (TyCon "SigVars") (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsUnion" ((PVar "inner") (PVar "outer")) (ERecordCreate "SigVars" ((fa "svRows" (EBinOp "++" (EFieldAccess (EVar "inner") "svRows") (EFieldAccess (EVar "outer") "svRows"))) (fa "svAuths" (EBinOp "++" (EFieldAccess (EVar "inner") "svAuths") (EFieldAccess (EVar "outer") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "inner") "svKinds")) (fa "svAlias" (EFieldAccess (EVar "inner") "svAlias")))))
(DTypeSig true "reportBinderDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Unit")))))
(DFunDef false "reportBinderDomains" ((PVar "mctx") (PVar "ty") (PVar "uses")) (EApp (EApp (EVar "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "clashes") (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EApp (EVar "fst") (EVar "u"))) (EApp (EVar "not") (EApp (EApp (EVar "sameDomainTop") (EApp (EVar "snd") (EVar "u"))) (EApp (EVar "snd") (EVar "v"))))))) (EVar "uses"))) (DoExpr (EMatch (EVar "clashes") (arm (PCons (PVar "v") PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "domainClashMsg") (EApp (EVar "fst") (EVar "u"))) (EApp (EVar "snd") (EVar "u"))) (EApp (EVar "snd") (EVar "v"))))) (arm (PList) () (ELit LUnit))))))) (EVar "uses")))
(DTypeSig false "domainClashMsg" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "domainClashMsg" ((PVar "n") (PVar "p") (PVar "q")) (EIf (EBinOp "/=" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EVar "binderDomainMsg") (EVar "n")) (EIf (EBinOp "<" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q"))) (EApp (EApp (EVar "binderOrderMsg") (EVar "n")) (ETuple (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "binderOrderMsg") (EVar "n")) (ETuple (EApp (EVar "orderKey") (EVar "q")) (EApp (EVar "orderKey") (EVar "p")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "authorityBinderBound" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "authorityBinderBound" ((PVar "named") (PVar "authNames") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "isBinderTy") (EVar "a"))) (arm (PCon "None") () (EApp (EApp (EVar "contains") (EVar "n")) (EVar "authNames")))))
(DTypeSig true "reportUnboundAuthorityNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "SigVars") (TyCon "Unit")))))
(DFunDef false "reportUnboundAuthorityNames" ((PVar "mctx") (PVar "ty") (PVar "sv")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "binderNoDomainMsg")) (EVar "mctx")) (EVar "ty")) (EApp (EVar "authBinderDomain") (EVar "sv"))) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))))
(DTypeSig false "authBinderDomain" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "authBinderDomain" ((PVar "sv") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (EApp (EVar "authvarDomain") (EVar "cell")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "sv") "svAuths"))))
(DTypeSig false "reportUnboundAuthorityNamesAs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))))
(DFunDef false "reportUnboundAuthorityNamesAs" ((PVar "unboundArgument") (PVar "mctx") (PVar "ty") (PVar "domainOf") (PVar "written")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "ty"))) (DoLet false false (PVar "domains") (EApp (EVar "namedArgDomains") (EVar "ty"))) (DoLet false false (PVar "nested") (EApp (EVar "argumentNamesWithin") (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "use")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "fst") (EVar "use"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "use"))) (EApp (EVar "firstTyLoc") (EVar "ty")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EVar "domainOf") (EVar "n"))) (ELit LUnit) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EIf (EBinOp "&&" (EApp (EVar "isBinderTy") (EVar "a")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "namesAtomicDomain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "domains")) (EVar "n")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EVar "loc")) (EApp (EVar "unboundArgument") (EVar "n"))) (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "nested")) (EApp (EVar "nestedBinderMsg") (EVar "n")) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))))))))) (ELit LUnit)) (EApp (EApp (EVar "dedupLocated") (EVar "written")) (EListLit)))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EVar "map") (ELam ((PVar "q")) (ETuple (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q"))) (EApp (EVar "snd") (EVar "q"))))) (EApp (EVar "writtenQualifiers") (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EIf (EApp (EVar "isBinderTy") (EVar "a")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "q"))) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EApp (EVar "qualifierBinderTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a")))))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "fst") (EVar "q"))))) (ELit LUnit)) (EVar "qualifiers"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "loc") (PVar "why"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EVar "loc")) (EVar "why")))) (EApp (EApp (EVar "joinDomainProblems") (EVar "domainOf")) (EVar "ty"))))))
(DTypeSig false "joinDomainProblems" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))))
(DFunDef false "joinDomainProblems" ((PVar "domainOf") (PVar "t")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "q")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q")))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "domainOf")) (EVar "names")) (arm (PCons (PVar "top") (PVar "rest")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "sameDomainTop") (EVar "top"))) (EVar "rest"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "q"))) (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EVar "joinDomainMsg") (EVar "names"))))) (arm PWild () (EVar "None"))))))) (EApp (EVar "writtenQualifiers") (EVar "t"))))
(DTypeSig false "dedupLocated" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "dedupLocated" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "dedupLocated" ((PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "acc"))) (EApp (EApp (EVar "dedupLocated") (EVar "rest")) (EVar "acc")) (EApp (EApp (EVar "dedupLocated") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EVar "l")) (EVar "acc")))))
(DTypeSig false "writtenQualifiers" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "writtenQualifiers" ((PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBinOp "::" (ETuple (EVar "ps") (EVar "l")) (EApp (EVar "writtenQualifiers") (EVar "t"))))
(DFunDef false "writtenQualifiers" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenQualifiers") (EVar "a")) (EApp (EVar "writtenQualifiers") (EVar "b"))))
(DFunDef false "writtenQualifiers" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenQualifiers") (EVar "a")) (EApp (EVar "writtenQualifiers") (EVar "b"))))
(DFunDef false "writtenQualifiers" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "writtenQualifiers")) (EVar "ts")))
(DFunDef false "writtenQualifiers" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "authorityNamesWritten" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "l")))) (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "atomAuthorityName") (EVar "gctx"))) (EVar "atoms")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EVar "flatMap") (EApp (EVar "atomAuthorityName") (EVar "gctx"))) (EVar "atoms")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "b"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "b"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "authorityNamesWritten") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t")))
(DFunDef false "authorityNamesWritten" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "atomAuthorityName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "atomAuthorityName" ((PVar "gctx") (PVar "a")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "a") "eatLoc")))) (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "a"))))
(DTypeSig false "namesAtomicDomain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "namesAtomicDomain" ((PVar "gctx") (PVar "domains") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")) (arm (PCon "Some" (PCon "Some" (PVar "l"))) () (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (arm (PCon "PUnit") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentNamesWithin" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (EBinOp "::" (EVar "n") (EApp (EVar "argumentNamesWithin") (EVar "t"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "argumentNamesWithin") (EVar "a")) (EApp (EVar "argumentNamesWithin") (EVar "b"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "argumentNamesWithin") (EVar "a")) (EApp (EVar "argumentNamesWithin") (EVar "b"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "argumentNamesWithin")) (EVar "ts")))
(DFunDef false "argumentNamesWithin" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "namedArgTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "namedArgTypes" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "a")) (EApp (EVar "namedArgTypes") (EVar "b"))))
(DFunDef false "namedArgTypes" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgTypes") (EVar "b")))
(DFunDef false "namedArgTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgTypes") (EVar "t")))
(DFunDef false "namedArgTypes" (PWild) (EListLit))
(DTypeSig false "authorityUsesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "authorityUsesOf" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "stated") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty")) (EApp (EApp (EVar "namedAtomBinders") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "ty")))) (DoLet false false (PVar "named") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "stated")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))))) (DoExpr (EBinOp "++" (EVar "stated") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "top") PWild))) (ETuple (EVar "n") (EVar "top")))) (EApp (EApp (EApp (EVar "writtenBinderBounds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty")) (EVar "named")))))))
(DTypeSig true "binderDomainsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (arm (PCon "PUnit") () (EListLit)) (arm (PCon "PProduct" (PCons (PTuple PWild (PVar "axis")) PWild)) () (EListLit (ETuple (EVar "n") (EApp (EVar "subTopOf") (EVar "axis"))))) (arm (PVar "top") () (EListLit (ETuple (EVar "n") (EVar "top")))))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t"))))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") (PCon "None"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "b"))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "b"))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "binderDomainsIn") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "authArgBindersIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "authArgBindersIn" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EApp (EVar "kauthArgVarNames") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "ty")))
(DTypeSig true "patternSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patternSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "patternArgVarNames")) (EVar "ty")))
(DTypeSig false "patternArgVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patternArgVarNames" ((PCons (PCon "KAuth" PWild (PCon "True")) (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "patternArgVarNames" ((PCons (PCon "KAuth" PWild (PCon "True")) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "patternArgVarNames" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2")))
(DFunDef false "patternArgVarNames" (PWild PWild) (EListLit))
(DTypeSig false "kauthArgVarNames" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))))) (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyRow" (PList) (PVar "names") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))))) (EVar "names")) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2")))
(DFunDef false "kauthArgVarNames" ((PVar "_gctx") PWild PWild) (EListLit))
(DTypeSig true "namedAtomBinders" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "namedAtomBinders" ((PVar "gctx") (PVar "ty")) (EApp (EApp (EVar "atomBindersIn") (EApp (EVar "namedAtomBinder") (EVar "gctx"))) (EVar "ty")))
(DTypeSig false "namedAtomBinder" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "namedAtomBinder" ((PVar "gctx") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "n")) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")))))) (arm PWild () (EApp (EApp (EVar "axisAtomBinders") (EVar "gctx")) (EVar "a")))))
(DTypeSig false "axisAtomBinders" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "axisAtomBinders" ((PVar "gctx") (PVar "a")) (EMatch (ETuple (EFieldAccess (EVar "a") "eatParam") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")))) (arm (PTuple (PCon "EPProduct" (PVar "axes")) (PCon "PProduct" (PVar "schema"))) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "ax")) (EMatch (ETuple (EApp (EVar "snd") (EVar "ax")) (EApp (EApp (EVar "lookupAxis") (EApp (EVar "fst") (EVar "ax"))) (EVar "schema"))) (arm (PTuple (PCon "EPName" (PVar "n")) (PCon "Some" (PVar "top"))) () (EListLit (ETuple (EVar "n") (EApp (EVar "subTopOf") (EVar "top"))))) (arm PWild () (EListLit))))) (EVar "axes"))) (arm PWild () (EListLit))))
(DTypeSig true "bindingForceFromAst" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "EffRow"))))))
(DFunDef false "bindingForceFromAst" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EApp (EApp (EApp (EApp (EVar "writtenBindingForce") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))
(DTypeSig true "writtenBindingForce" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "EffRow")))))))
(DFunDef false "writtenBindingForce" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "labels")) (EVar "tail")))) (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "underContext") (EVar "ty")))))
(DTypeSig false "underContext" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "underContext" ((PCon "TyConstrained" PWild (PVar "ty"))) (EApp (EVar "underContext") (EVar "ty")))
(DFunDef false "underContext" ((PVar "ty")) (EVar "ty"))
(DTypeSig false "returnRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "EffRow") (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty")))))))
(DFunDef false "returnRowE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "labels")) (EVar "tail"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (ETuple (EVar "row") (EVar "etbl3") (EVar "tvs3") (EVar "under"))))) (arm (PCon "None") () (ETuple (EVar "pureRow") (EVar "etbl") (EVar "tvs") (EVar "ty")))))
(DTypeSig false "leadingRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty"))))))))
(DFunDef false "leadingRowE" (PWild (PVar "etbl") (PVar "tvs") (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "inner"))) (EApp (EVar "Some") (ETuple (EVar "labels") (EVar "tail") (EVar "etbl") (EVar "tvs") (EVar "inner"))))
(DFunDef false "leadingRowE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EIf (EApp (EApp (EVar "leadsWithRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "aliasScopeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "etbl2") (PVar "tvs2") (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "rhs"))) (arm (PCon "None") () (EVar "None"))) (EVar "None")))
(DTypeSig false "leadsWithRow" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "leadsWithRow" (PWild (PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "leadsWithRow" ((PVar "aliases") (PVar "ty")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "aliases") "atRowLed")) (EVar "False") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EVar "leadsWithRow") (EVar "aliases")) (EVar "rhs"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False")))))
(DTypeSig false "underRowsE" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty")))))))))
(DFunDef false "underRowsE" ((PVar "mctx") (PVar "outer") (PVar "outerTail") (PVar "etbl0") (PVar "tvs0") (PVar "ty0")) (ELetGroup ((lgb "go" (clause ((PVar "etbl") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "labels")) (EApp (EVar "isEmptyL") (EVar "tail")))) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EVar "rowPlaceOf") (EVar "etbl")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "place") "rpLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "rowUnderRowMsg") (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl0")) (EVar "outer")) (EVar "outerTail"))) (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl2")) (EVar "labels")) (EVar "tail")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))))) (arm (PCon "None") () (ETuple (EVar "etbl") (EVar "tvs") (EVar "ty"))))))) (EApp (EApp (EApp (EVar "go") (EVar "etbl0")) (EVar "tvs0")) (EVar "ty0"))))
(DTypeSig false "refuseStrayRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowPlace") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseStrayRow" ((PVar "mctx") (PVar "place") (PVar "etbl") (PVar "labels") (PVar "tail")) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "labels")) (EApp (EVar "isEmptyL") (EVar "tail")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "place") "rpLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "strayRowMsg") (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))) (ELit LUnit)))
(DData Private "RowPlace" () ((variant "RowPlace" (ConNamed (field "rpLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rpScope" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DTypeSig false "rowPlaceOf" (TyFun (TyCon "SigVars") (TyFun (TyCon "Ty") (TyCon "RowPlace"))))
(DFunDef false "rowPlaceOf" ((PVar "etbl") (PVar "ty")) (EMatch (ETuple (EApp (EVar "rowSiteOf") (EVar "ty")) (EFieldAccess (EVar "etbl") "svAlias")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "use"))) () (EApp (EVar "aliasPlace") (EVar "use"))) (arm (PTuple (PVar "loc") (PVar "scope")) () (ERecordCreate "RowPlace" ((fa "rpLoc" (EVar "loc")) (fa "rpScope" (EVar "scope")))))))
(DTypeSig false "aliasPlace" (TyFun (TyCon "AliasUse") (TyCon "RowPlace")))
(DFunDef false "aliasPlace" ((PVar "use")) (ERecordCreate "RowPlace" ((fa "rpLoc" (EFieldAccess (EVar "use") "auLoc")) (fa "rpScope" (EFieldAccess (EVar "use") "auWithin")))))
(DTypeSig false "shownRow" (TyFun (TyApp (TyCon "Option") (TyCon "AliasUse")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ShownRow"))))))
(DFunDef false "shownRow" ((PVar "at") (PVar "etbl") (PVar "labels0") (PVar "tail0")) (ELetGroup ((lgb "depth" (clause () (EApp (EVar "aliasDepth") (EVar "at")))) (lgb "go" (clause (PWild (PAs "scope" (PCon "Some" (PVar "use"))) (PVar "labels") (PVar "tail")) (EIf (EBinOp ">" (EApp (EVar "aliasDepth") (EVar "scope")) (EVar "depth")) (EMatch (EApp (EVar "fst") (EApp (EApp (EApp (EVar "substRowTailsAt") (EFieldAccess (EVar "use") "auLabels")) (EFieldAccess (EVar "use") "auGiven")) (EApp (EApp (EApp (EVar "TyRow") (EVar "labels")) (EVar "tail")) (EVar "None")))) (arm (PCon "TyRow" (PVar "given") (PVar "names") PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EFieldAccess (EVar "use") "auName"))) (EFieldAccess (EVar "use") "auWithin")) (EVar "given")) (EVar "names"))) (arm PWild () (EApp (EApp (EApp (EVar "ShownRow") (EVar "labels")) (EVar "tail")) (EApp (EVar "Some") (EFieldAccess (EVar "use") "auName"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "brought") PWild (PVar "labels") (PVar "tail")) (EApp (EApp (EApp (EVar "ShownRow") (EVar "labels")) (EVar "tail")) (EVar "brought"))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EFieldAccess (EVar "etbl") "svAlias")) (EVar "labels0")) (EVar "tail0"))))
(DTypeSig false "aliasDepth" (TyFun (TyApp (TyCon "Option") (TyCon "AliasUse")) (TyCon "Int")))
(DFunDef false "aliasDepth" ((PCon "None")) (ELit (LInt 0)))
(DFunDef false "aliasDepth" ((PCon "Some" (PVar "use"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "aliasDepth") (EFieldAccess (EVar "use") "auWithin"))))
(DTypeSig false "rowSiteOf" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "rowSiteOf" ((PAs "ty" (PCon "TyEffect" (PVar "atoms") PWild PWild))) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "atoms"))) (EApp (EVar "firstTyLoc") (EVar "ty"))))
(DFunDef false "rowSiteOf" ((PVar "ty")) (EApp (EVar "firstTyLoc") (EVar "ty")))
(DTypeSig true "refuseBinderRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseBinderRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "emptySigVars")) (EListLit)) (EApp (EVar "underContext") (EVar "ty"))) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl") PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EApp (EVar "rowPlaceOf") (EVar "emptySigVars")) (EVar "ty"))) (EVar "etbl")) (EVar "labels")) (EVar "tail"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "refuseHeadRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "refuseHeadRow" ((PVar "mctx") (PVar "place") (PVar "near") (PVar "written")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "underContext") (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "emptySigVars")) (EListLit)) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl") PWild (PVar "inner"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "shownRow") (EVar "None")) (EVar "etbl")) (EVar "labels")) (EVar "tail")) (arm (PCon "ShownRow" (PList) (PList) PWild) () (ELit LUnit)) (arm (PVar "shown") () (EBlock (DoLet false false (PVar "at") (EMatch (EVar "ty") (arm (PCon "TyEffect" PWild PWild PWild) () (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "inner"))) (EApp (EApp (EVar "orElseLoc") (EVar "near")) (EApp (EVar "rowSiteOf") (EVar "ty"))))) (arm PWild () (EApp (EVar "firstTyLoc") (EVar "ty"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "headRowMsg") (EVar "place")) (EVar "shown")))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "refuseImplHeadRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "refuseImplHeadRows" ((PVar "mctx") (PVar "near") (PVar "tys")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "an impl's head"))) (EVar "near"))) (EVar "tys")))
(DTypeSig false "refusePredicateRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Ty") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Unit")))))
(DFunDef false "refusePredicateRows" ((PVar "mctx") (PVar "read") (PVar "cs")) (ELetGroup ((lgb "refuseArg" (clause ((PVar "near") (PVar "arg")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "a constraint's argument"))) (EVar "near")) (EVar "arg"))) (DoExpr (EApp (EVar "read") (EVar "arg"))))))) (EApp (EApp (EVar "each") (ELam ((PVar "c")) (EApp (EApp (EVar "each") (EApp (EVar "refuseArg") (EFieldAccess (EVar "c") "constraintLoc"))) (EFieldAccess (EVar "c") "constraintArgs")))) (EVar "cs"))))
(DTypeSig false "readForReports" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "readForReports" (PWild PWild PWild (PCon "TyVar" PWild)) (ELit LUnit))
(DFunDef false "readForReports" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "arg")) (EApp (EVar "reported") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg"))))
(DTypeSig false "reported" (TyFun (TyCon "Mono") (TyCon "Unit")))
(DFunDef false "reported" (PWild) (ELit LUnit))
(DTypeSig false "refuseContextRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "refuseContextRows" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyConstrained" (PVar "cs") (PVar "under"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refusePredicateRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "readForReports") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseContextRows") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "under")))))
(DFunDef false "refuseContextRows" (PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "tailCell" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "tailCell" ((PVar "_gctx") PWild (PList)) (EVar "None"))
(DFunDef false "tailCell" ((PVar "_gctx") (PVar "etbl") (PList (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")))
(DFunDef false "tailCell" ((PVar "gctx") (PVar "etbl") (PVar "ns")) (EMatch (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")) (arm (PList) () (EVar "None")) (arm (PList (PVar "cell")) () (EApp (EVar "Some") (EVar "cell"))) (arm (PVar "cells") () (EApp (EVar "Some") (EApp (EApp (EVar "joinCellOf") (EVar "gctx")) (EVar "cells"))))))
(DTypeSig false "tailCellsOf" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "tailCellsOf" (PWild (PList)) (EListLit))
(DFunDef false "tailCellsOf" ((PVar "etbl") (PCons (PVar "n") (PVar "ns"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")) (arm (PCon "Some" (PVar "cell")) () (EBinOp "::" (EVar "cell") (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")))) (arm (PCon "None") () (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")))))
(DTypeSig true "fromAstType" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "fromAstType" ((PVar "mctx") (PVar "tvs") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "emptySigVars")) (EVar "tvs")) (EVar "ty")))
(DTypeSig true "fromAstTypeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstTypeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "written")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseContextRows") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "written"))) (DoLet false false (PVar "ty") (EApp (EVar "underContext") (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl3")) (EVar "tvs3")) (EVar "under"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")))))))
(DTypeSig false "fromAstPartE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "n")) (EVar "loc")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasPartE") (EVar "mctx")) (EVariantUpdate "SigVars" (EVar "etbl") ((fa "svAlias" (EApp (EVar "Some") (EVar "use")))))) (EVar "tvs")) (EVar "use")) (EVar "rhs"))))) (arm (PCon "Some" (PTuple (PVar "params") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAliasArity")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))))) (arm PWild () (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "None")) (EApp (EVar "authorityAsTypeMsg") (EVar "n"))) (ELit LUnit))) (DoExpr (EApp (EVar "TRigid") (EVar "n")))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") PWild PWild (PCon "TyAuth" (PVar "p") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EVar "authorityTermAsTypeMsg") (EVar "p")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromAstTypeApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "loc")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromAstTypeVarApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "h")) (EVar "args")) (EVar "a")) (EVar "b"))) (arm PWild () (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EApp (EApp (EVar "fromAstDomainE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (DoLet false false (PTuple (PVar "row") (PVar "etbl2") (PVar "tvs2") (PVar "under")) (EApp (EApp (EApp (EApp (EVar "returnRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "domain")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "under"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "tupleMono") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "ts"))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PAs "ty" (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "t")))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EApp (EVar "rowPlaceOf") (EVar "etbl")) (EVar "ty"))) (EVar "etbl")) (EVar "labels")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refusePredicateRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "readForReports") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseBoundOffText") (EVar "mctx")) (EVar "t")) (EVar "ps")) (EVar "loc")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "qualifyByTerms") (EVar "mctx")) (EVar "etbl")) (EVar "ps")) (EVar "loc")) (EVar "inner")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "_etbl") (PVar "_tvs") (PCon "TyRow" (PVar "labels") (PVar "tail") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "rowKindMismatchMsg") (EVar "labels")) (EVar "tail")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "fromAstDomainE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstDomainE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t"))) (DoLet false true (PVar "own") (ELam ((PVar "lits")) (EApp (EVar "snd") (EApp (EApp (EVar "literalsAuthority") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lits"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (EApp (EVar "binderBoundOf") (EVar "t")) (EVar "written")) (arm (PTuple (PCon "Some" (PVar "cell")) (PCon "Some" (PVar "lits")) (PCon "TQual" (PVar "inner") PWild)) ((GBool (EApp (EApp (EVar "boundWithin") (EVar "cell")) (EApp (EVar "own") (EVar "lits"))))) (EApp (EApp (EVar "TQual") (EVar "inner")) (EApp (EVar "AVar") (EVar "cell")))) (arm PWild () (EApp (EApp (EApp (EVar "qualifyBy") (EVar "etbl")) (EVar "n")) (EVar "written")))))))
(DFunDef false "fromAstDomainE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))
(DTypeSig false "refuseBoundOffText" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "refuseBoundOffText" ((PVar "mctx") (PVar "written") (PVar "ps") (PVar "loc") (PVar "inner")) (EIf (EBinOp "||" (EApp (EVar "isTextType") (EVar "inner")) (EApp (EVar "isTypeVariable") (EVar "inner"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "TAuthorityBinder")) (EVar "loc")) (EApp (EApp (EVar "boundOffTextMsg") (EVar "written")) (EVar "ps"))) (EApp (EVar "boundOffTextHelp") (EApp (EApp (EVar "boundOnLastText") (EVar "written")) (EVar "ps"))))))
(DTypeSig false "isTypeVariable" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTypeVariable" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "boundOnLastText" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Ty")))))
(DFunDef false "boundOnLastText" ((PCon "TyApp" (PVar "f") (PVar "x")) (PVar "ps")) (EIf (EApp (EVar "isStringTy") (EVar "x")) (EApp (EVar "Some") (EApp (EApp (EVar "TyApp") (EVar "f")) (EApp (EApp (EApp (EVar "TyQual") (EVar "x")) (EVar "ps")) (EVar "None")))) (EApp (EApp (EVar "map") (EApp (EVar "TyApp") (EVar "f"))) (EApp (EApp (EVar "boundOnLastText") (EVar "x")) (EVar "ps")))))
(DFunDef false "boundOnLastText" (PWild PWild) (EVar "None"))
(DTypeSig false "qualifyBy" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "qualifyBy" ((PVar "etbl") (PVar "n") (PVar "t")) (EApp (EApp (EApp (EVar "qualifyByAll") (EVar "etbl")) (EListLit (EVar "n"))) (EVar "t")))
(DTypeSig false "qualifyByTerms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "qualifyByTerms" ((PVar "mctx") (PVar "etbl") (PVar "ps") (PVar "loc") (PVar "t")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EVar "ps"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoExpr (EMatch (EVar "lits") (arm (PList) () (EApp (EApp (EApp (EVar "qualifyByAll") (EVar "etbl")) (EVar "names")) (EVar "t"))) (arm PWild () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")))) (EVar "names"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "listLen") (EVar "cells")) (EApp (EVar "listLen") (EVar "names"))) (EVar "t") (EBlock (DoLet false false (PVar "problems") (EApp (EApp (EApp (EVar "qualifierLiteralProblems") (EVar "mctx")) (EApp (EVar "authBinderDomain") (EVar "etbl"))) (EVar "ps"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc"))) (EVar "problems"))) (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (EApp (EVar "authvarDomain") (EVar "cell")))) (EVar "cells")) (EApp (EApp (EVar "labelledTops") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lits")))) (EVar "lits"))) (DoLet false false (PVar "held") (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "problems")) (EApp (EVar "isNonEmptyL") (EVar "cells"))) (EListLit) (EApp (EApp (EVar "heldLiterals") (EVar "top")) (EVar "lits")))) (DoExpr (EApp (EApp (EVar "TQual") (EVar "t")) (EApp (EVar "authJoinAll") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "AVar")) (EVar "cells")) (EVar "held"))))))))))))))
(DTypeSig false "qualifierTermProblems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "qualifierTermProblems" ((PCons (PVar "n") PWild) (PVar "top") (PVar "lits")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "wrongShape") (EVar "top"))) (EVar "lits")) (EListLit (EApp (EApp (EVar "qualifierShapeMsg") (EVar "n")) (EApp (EVar "shapeOf") (EVar "top")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "qualifierTermProblems" (PWild (PVar "top") (PVar "lits")) (EApp (EApp (EApp (EVar "writtenTermProblems") (EApp (EApp (EVar "EffLabel") (ELit (LString "qualifier"))) (EVar "OriginUnresolved"))) (EVar "top")) (EVar "lits")))
(DTypeSig false "qualifierLiteralProblems" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "qualifierLiteralProblems" ((PVar "mctx") (PVar "domainOf") (PVar "ps")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EVar "ps"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filterMap") (EVar "domainOf")) (EVar "names"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "lits")) (EBinOp "/=" (EApp (EVar "listLen") (EVar "named")) (EApp (EVar "listLen") (EVar "names")))) (EListLit) (EBlock (DoLet false false (PVar "tops") (EBinOp "++" (EVar "named") (EApp (EApp (EVar "labelledTops") (EVar "gctx")) (EVar "lits")))) (DoLet false false (PVar "problems") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "tops")) (EApp (EApp (EVar "anyList") (EVar "isEPProduct")) (EVar "lits"))) (EListLit (ELit (LString "a qualifier written as axes needs a binder that names its label; write `(p : String) -> <Web p> ... String @(p | Host=\"...\")`"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EVar "tops")) (EVar "lits"))) (DoExpr (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "unlabelledBeside") (EVar "named")) (EVar "top")) (EVar "lits")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "labelledProblems") (EVar "gctx")) (EVar "here")) (EVar "top"))) (EVar "lits"))) (arm (PList) () (EApp (EApp (EApp (EVar "qualifierTermProblems") (EVar "names")) (EVar "top")) (EApp (EApp (EVar "map") (EVar "unlabelledTerm")) (EVar "lits")))) (arm (PVar "labelled") () (EVar "labelled"))))))) (DoLet false false (PVar "src") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ps"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "invalid authority in the qualifier `")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "problems"))))))))
(DTypeSig false "labelledTops" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "labelledTops" ((PVar "gctx") (PVar "lits")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") (PVar "o") PWild) () (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (arm (PCon "PUnit") () (EVar "None")) (arm (PVar "own") () (EApp (EVar "Some") (EVar "own"))))) (arm PWild () (EVar "None"))))) (EVar "lits")))
(DTypeSig false "labelledProblems" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "labelledProblems" ((PVar "gctx") (PVar "here") (PVar "top") (PCon "EPIn" (PVar "l") (PVar "o") (PVar "s"))) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (DoLet false false (PVar "whose") (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label")))))) (DoExpr (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "label")) (arm (PCon "PUnit") () (EApp (EVar "whose") (EListLit (EApp (EVar "atomicLabelParamText") (EVar "label"))))) (arm (PVar "own") () (EMatch (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "label")) (EVar "own")) (EApp (EVar "EPLit") (EVar "s"))) (arm (PList) () (EIf (EApp (EApp (EVar "sameDomainTop") (EVar "own")) (EVar "top")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "qualifierLabelOrderMsg") (EVar "l")) (EVar "own")) (EVar "top"))))) (arm (PVar "problems") () (EApp (EVar "whose") (EVar "problems")))))))))
(DFunDef false "labelledProblems" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "writtenTermProblems" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writtenTermProblems" ((PVar "l") (PVar "top") (PVar "lits")) (EBlock (DoLet false false (PVar "each") (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EBinOp "++" (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "l")) (EVar "top")) (EVar "p")) (EApp (EApp (EVar "wildcardProblems") (EVar "top")) (EVar "p"))))) (EVar "lits"))) (DoExpr (EMatch (EVar "each") (arm (PList) () (EMatch (EApp (EVar "writtenSetProblem") (EApp (EApp (EVar "map") (EApp (EVar "writtenParam") (EVar "top"))) (EVar "lits"))) (arm (PCon "Some" (PVar "why")) () (EListLit (EVar "why"))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EVar "each"))))))
(DTypeSig false "qualifyByAll" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "qualifyByAll" ((PVar "etbl") (PVar "ns") (PVar "t")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "flatMap") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" (PVar "cell")) () (EListLit (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (EListLit))))) (EVar "ns"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "cells")) (EBinOp "==" (EApp (EVar "listLen") (EVar "cells")) (EApp (EVar "listLen") (EVar "ns")))) (EApp (EApp (EVar "TQual") (EVar "t")) (EApp (EVar "authJoinAll") (EVar "cells"))) (EVar "t")))))
(DTypeSig false "appFallback" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono"))))))))
(DFunDef false "appFallback" ((PVar "_mctx") PWild PWild (PVar "o") (PVar "n") (PList)) (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n")))
(DFunDef false "appFallback" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "o") (PVar "n") (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EApp (EApp (EApp (EVar "foldAppFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a")))) (EVar "as2")))
(DTypeSig false "foldAppFallback" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))
(DFunDef false "foldAppFallback" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a")))) (EVar "as2"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0"))))
(DTypeSig false "fromAstTypeApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))))
(DFunDef false "fromAstTypeApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "o") (PVar "loc") (PVar "n") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EVar "key")) (EVar "n")) (EVar "loc")) (EVar "params")) (EVar "args"))) (DoLet false false (PTuple (PVar "etbl2") (PVar "tvs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgScope") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "key")) (EVar "use")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasPartE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "use")) (EVar "rhs"))))) (arm (PCon "Some" (PTuple (PVar "params") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAliasArity")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "n")) (EVar "args"))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldAppKinds") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EVar "kinds")) (EVar "args"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "n")) (EVar "args")))))))))
(DTypeSig false "aliasPartE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "AliasUse") (TyFun (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "aliasPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "use") (PVar "written")) (EBlock (DoLet false false (PVar "rhs") (EApp (EApp (EVar "locateTyAt") (EFieldAccess (EVar "use") "auLoc")) (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "rhs")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EVar "aliasPlace") (EVar "use"))) (EVar "etbl2")) (EVar "labels")) (EVar "tail"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl3")) (EVar "tvs3")) (EVar "under"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "rhs")))))))
(DTypeSig false "aliasArgScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TabKey") (TyFun (TyCon "AliasUse") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))))))
(DFunDef false "aliasArgScope" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "key") (PVar "use") (PVar "params") (PVar "args")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "KType"))) (EVar "params")))) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgBindings") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "params")) (EVar "kinds")) (EVar "args"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "sigVarsUnion") (EApp (EVar "fst") (EVar "bound"))) (EVar "etbl"))) (DoExpr (ETuple (EVariantUpdate "SigVars" (EVar "scope") ((fa "svAlias" (EApp (EVar "Some") (EVar "use"))))) (EBinOp "++" (EApp (EVar "snd") (EVar "bound")) (EVar "tvs"))))))
(DTypeSig false "aliasUseOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "TabKey") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "AliasUse")))))))))
(DFunDef false "aliasUseOf" ((PVar "mctx") (PVar "etbl") (PVar "key") (PVar "n") (PVar "loc") (PVar "params") (PVar "args")) (ERecordCreate "AliasUse" ((fa "auName" (EVar "n")) (fa "auLoc" (EVar "loc")) (fa "auLabels" (EApp (EApp (EApp (EVar "aliasParamLabels") (EVar "mctx")) (EVar "key")) (EVar "params"))) (fa "auGiven" (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (fa "auWithin" (EFieldAccess (EVar "etbl") "svAlias")))))
(DTypeSig false "aliasScopeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty"))))))))
(DFunDef false "aliasScopeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows")) (EVar "None") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EVar "key")) (EVar "n")) (EVar "loc")) (EVar "params")) (EVar "args"))) (DoLet false false (PTuple (PVar "etbl2") (PVar "tvs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgScope") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "key")) (EVar "use")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "etbl2") (EVar "tvs2") (EApp (EApp (EVar "locateTyAt") (EVar "loc")) (EVar "rhs"))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))
(DTypeSig false "aliasArgBindings" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))))
(DFunDef false "aliasArgBindings" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "xs0") (PVar "xs1") (PVar "xs2")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KRow") (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "aliasRowParamCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EVar "sigVarsWithRows") (EListLit (ETuple (EVar "p") (EVar "cell")))) (EApp (EVar "fst") (EVar "rest"))) (EApp (EVar "snd") (EVar "rest")))))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "p"))))) (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EVar "arg")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EVar "sigVarsWithAuths") (EListLit (ETuple (EVar "p") (EVar "cell")))) (EApp (EVar "fst") (EVar "rest"))) (EApp (EVar "snd") (EVar "rest")))))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "rest")) (EBinOp "::" (ETuple (EVar "p") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg"))) (EApp (EVar "snd") (EVar "rest"))))))) (clause (PWild PWild PWild) (ETuple (EVar "emptySigVars") (EListLit))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1")) (EVar "xs2"))))
(DTypeSig false "aliasRowParamCell" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "aliasRowParamCell" ((PVar "_gctx") (PCon "EffRow" (PList) (PCon "Some" (PVar "cell")))) (EVar "cell"))
(DFunDef false "aliasRowParamCell" ((PVar "gctx") (PVar "row")) (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "row"))))
(DTypeSig false "fromAstTypeVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Mono")))))))))
(DFunDef false "fromAstTypeVarApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "h") (PVar "args") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EFieldAccess (EVar "etbl") "svKinds")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldAppKinds") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "TyVar") (EVar "h")))) (EApp (EApp (EVar "take") (EApp (EVar "listLen") (EVar "args"))) (EVar "kinds"))) (EVar "args"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unkindedVarApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "h")) (EVar "args")) (EVar "a")) (EVar "b")))))
(DTypeSig false "unkindedVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Mono")))))))))
(DFunDef false "unkindedVarApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "h") (PVar "args") (PVar "a") (PVar "b")) (EIf (EApp (EApp (EApp (EVar "anyRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "foldRowSlotArgs") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "TyVar") (EVar "h")))) (EVar "args")) (EIf (EVar "otherwise") (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isRowSlotArg" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "isRowSlotArg" ((PVar "etbl") (PVar "tvs") (PCon "TyVar" (PVar "n"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows"))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs")))))
(DFunDef false "isRowSlotArg" (PWild PWild (PCon "TyRow" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isRowSlotArg" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "anyRowSlotArg" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))
(DFunDef false "anyRowSlotArg" ((PVar "etbl") (PVar "tvs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "t") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "isRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "t")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "foldRowSlotArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))
(DFunDef false "foldRowSlotArgs" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "arg") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "rowSlotArgMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0"))))
(DTypeSig false "rowSlotArgMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "rowSlotArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "arg")) (EIf (EApp (EApp (EApp (EVar "isRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "arg")) (EApp (EVar "TEff") (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldAppKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono"))))))))
(DFunDef false "foldAppKinds" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList) (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "kindArgMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "k")) (EVar "a")))) (EVar "ks")) (EVar "as2"))) (clause ((PVar "acc") PWild PWild) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "kindArgMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Kind") (TyFun (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KType") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KArrow" PWild PWild) (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "_tvs") (PCon "KRow") (PVar "arg")) (EApp (EVar "TEff") (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg"))))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "arg")) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EVar "arg"))) (DoExpr (EApp (EVar "TAuth") (EIf (EVar "pat") (EApp (EVar "authPatternClose") (EVar "q")) (EVar "q"))))))
(DTypeSig false "authArgOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyCon "Authority"))))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EVar "nameNotAuthorityMsg") (EVar "n")))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l")))))) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "cell")))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l")))) (ELit LUnit))) (DoExpr (EApp (EVar "AVar") (EVar "cell"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityKind")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs"))) (EApp (EApp (EVar "typeVarAsAuthorityMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l"))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "TyAuth" (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoLet false false (PVar "problems") (EApp (EApp (EApp (EVar "writtenTermProblems") (EVar "l")) (EVar "top")) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "why")) (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EVar "loc")) (EVar "l")) (EVar "why")))) (ELit LUnit)) (EVar "problems"))) (DoExpr (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "isEmptyL") (EVar "problems"))) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "lit")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "lit"))) (DoExpr (EIf (EApp (EVar "isPatternParam") (EVar "written")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EApp (EVar "exactInPatternSlotMsg") (EApp (EVar "effLabelName") (EVar "l"))) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EListLit (EVar "lit")))) (EApp (EApp (EApp (EVar "ppAuthArg") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "AConst") (EApp (EVar "extendParam") (EVar "written"))))))))))) (ELit LUnit)) (EVar "lits")) (ELit LUnit))) (DoExpr (EApp (EVar "authJoinAll") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "authTermOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat"))) (EVar "ps"))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") PWild (PVar "l") (PVar "pat") (PVar "ty")) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "ordinaryBinderIn") (EVar "etbl")) (EVar "pat")) (EVar "ty")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "typeAsAuthorityMsg") (EApp (EVar "ppTy") (EVar "ty"))) (EBinOp "++" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EVar "patternMark") (EVar "pat")))))))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))))))
(DTypeSig false "ordinaryBinderIn" (TyFun (TyCon "SigVars") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "ordinaryBinderIn" ((PVar "etbl") (PCon "True") (PCon "TyRow" (PList) (PVar "names") PWild)) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "isOrdinaryBinder") (EVar "etbl")) (EVar "n")))) (EVar "names")) (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))
(DFunDef false "ordinaryBinderIn" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "isOrdinaryBinder" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOrdinaryBinder" ((PVar "etbl") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "cell")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "authTermOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyFun (TyCon "EffParamTy") (TyCon "Authority"))))))))
(DFunDef false "authTermOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "EPName" (PVar "n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EApp (EVar "TyVar") (EVar "n"))))
(DFunDef false "authTermOf" ((PVar "mctx") PWild PWild (PVar "l") PWild (PVar "p")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "p"))))
(DTypeSig false "rowArgOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "Ty") (TyCon "EffRow")))))
(DFunDef false "rowArgOf" ((PVar "_mctx") (PVar "etbl") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (arm (PCon "None") () (EVar "pureRow"))))
(DFunDef false "rowArgOf" ((PVar "mctx") (PVar "etbl") (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "carrier"))) (EBlock (DoLet false false (PVar "written") (EApp (EVar "writtenAtomsOf") (EVar "carrier"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (ERecordCreate "RowPlace" ((fa "rpLoc" (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "written"))) (EApp (EVar "firstTyLoc") (EVar "carrier")))) (fa "rpScope" (EFieldAccess (EVar "etbl") "svAlias"))))) (EVar "etbl")) (EBinOp "++" (EVar "written") (EApp (EApp (EVar "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "carrier"))))) (EApp (EVar "effTailNames") (EVar "carrier")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))))
(DFunDef false "rowArgOf" ((PVar "mctx") (PVar "etbl") (PCon "TyRow" (PVar "labels") (PVar "tail") PWild)) (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))
(DFunDef false "rowArgOf" ((PVar "mctx") PWild (PVar "ty")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EVar "typeInRowSlotMsg") (EVar "ty")))) (DoExpr (EVar "pureRow"))))
(DTypeSig true "rowArgNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rowArgNames" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (EVar "ty")))
(DTypeSig true "qualifiedKindScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "qualifiedKindScope" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "qualifiedConstraintKinds") (EVar "mctx")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "scope")) (EApp (EVar "sigConstraintsOf") (EVar "ty"))))
(DTypeSig false "qualifiedConstraintKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "qualifiedConstraintKinds" ((PVar "mctx") (PVar "loc") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PRec "Constraint" ((rf "constraintHead" None) (rf "constraintOrigin" None) (rf "constraintArgs" None) (rf "constraintLoc" None)) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "constraintOrigin")) (EVar "constraintHead")))) (DoLet false false (PVar "next") (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (arm (PCon "None") () (EVar "scope")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "qualifiedArgumentKinds") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "constraintLoc")) (EVar "loc"))) (EVar "scope")) (EApp (EVar "ceRowParamKinds") (EVar "row"))) (EVar "constraintArgs"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "qualifiedArgumentKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "qualifiedArgumentKinds" ((PVar "mctx") (PVar "loc") (PVar "scope0") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PCons (PVar "kinds") (PVar "restKinds")) (PCons (PCon "TyVar" (PVar "name")) (PVar "restArgs"))) (EBlock (DoLet false false (PVar "next") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "scope")) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "kinds")) (EVar "scope"))) (arm (PCon "Some" (PVar "previous")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "kindsEq") (EVar "previous")) (EVar "kinds")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "signature parameter `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has incompatible required kinds `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "previous")))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "kinds")))) (ELit (LString "`; use separate parameters, or constraints requiring one kind")))))) (DoExpr (EVar "scope")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "restKinds")) (EVar "restArgs"))))) (clause ((PVar "scope") (PCons PWild (PVar "restKinds")) (PCons PWild (PVar "restArgs"))) (EApp (EApp (EApp (EVar "go") (EVar "scope")) (EVar "restKinds")) (EVar "restArgs"))) (clause ((PVar "scope") PWild PWild) (EVar "scope")))) (EApp (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "rowArgNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowArgNamesIn" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "kinded") (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "rowArgNamesApp") (EVar "mctx")) (EVar "scope")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "rowArgNamesVarApp") (EVar "mctx")) (EVar "scope")) (EVar "h")) (EVar "args"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "kinded") (arm (PCon "Some" (PVar "names")) () (EVar "names")) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "ts"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "rowArgNamesApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "rowArgNamesApp" ((PVar "mctx") (PVar "scope") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "krowArgVarNames") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "rowArgNamesVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rowArgNamesVarApp" ((PVar "mctx") (PVar "scope") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "krowArgVarNames") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "krowArgVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "krowArgVarNames" ((PList) PWild) (EListLit))
(DFunDef false "krowArgVarNames" (PWild (PList)) (EListLit))
(DFunDef false "krowArgVarNames" ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "krowArgVarNames" ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyRow" PWild (PVar "tails") PWild) (PVar "as2"))) (EBinOp "++" (EVar "tails") (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "krowArgVarNames" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2")))
(DTypeSig true "sigConstraintsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "sigConstraintsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EVar "cs") (EApp (EVar "sigConstraintsOf") (EVar "t"))))
(DFunDef false "sigConstraintsOf" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "sigConstraintsOf") (EVar "t")))
(DFunDef false "sigConstraintsOf" (PWild) (EListLit))
(DTypeSig true "recFieldMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Field") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "recFieldMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "Field" (PVar "fn") (PVar "ty"))) (ETuple (EVar "fn") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))
(DTypeSig false "kindAnnHasEffect" (TyFun (TyCon "KindAnn") (TyCon "Bool")))
(DFunDef false "kindAnnHasEffect" ((PCon "KindEffect")) (EVar "True"))
(DFunDef false "kindAnnHasEffect" ((PCon "KindAuthority" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "kindAnnHasEffect" ((PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "kindAnnHasEffect") (EVar "a")) (EApp (EVar "kindAnnHasEffect") (EVar "b"))))
(DFunDef false "kindAnnHasEffect" (PWild) (EVar "False"))
(DTypeSig true "reportUnboundAuthorityNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "SigVars") (TyCon "Unit")))))
(DFunDef false "reportUnboundAuthorityNamesIn" ((PVar "mctx") (PVar "tys") (PVar "sv")) (EApp (EApp (EVar "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "fieldBinderMsg")) (EVar "mctx")) (EVar "t")) (EApp (EVar "authBinderDomain") (EVar "sv"))) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "t"))))) (EVar "tys")))
(DTypeSig true "payloadTypesE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "ConPayload") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "payloadTypesE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "tys")))
(DFunDef false "payloadTypesE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "fieldTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "fields")))
(DTypeSig false "fieldTypeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Field") (TyCon "Mono"))))))
(DFunDef false "fieldTypeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "Field" PWild (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")))
(DTypeSig true "reqTyToMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "reqTyToMono" ((PVar "mctx") (PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))))
(DFunDef false "reqTyToMono" ((PVar "mctx") (PVar "sub") (PVar "ty")) (EBlock (DoLet false true (PVar "isFree") (ELam ((PVar "n")) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EVar "isFree")) (EApp (EVar "dedup") (EBinOp "++" (EApp (EVar "effTailNames") (EVar "ty")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "ty")))))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "isFree") (EApp (EVar "fst") (EVar "b"))))) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "ty")))) (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "filterList") (EVar "isFree")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "auths")) (EVar "rows"))) (EApp (EVar "dedup") (EApp (EVar "tyVarNames") (EVar "ty")))))) (DoLet false false (PVar "scope") (ERecordCreate "SigVars" ((fa "svRows" (EBinOp "++" (EApp (EApp (EVar "substRowVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "sub")) (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rows")))) (fa "svAuths" (EBinOp "++" (EApp (EApp (EVar "substAuthVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "sub")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "pats"))) (EVar "b")))) (EVar "auths")))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None"))))) (DoExpr (EApp (EApp (EVar "leavingSaidErrors") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "scope")) (EBinOp "++" (EVar "sub") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "types")))) (EVar "ty")))))))
(DTypeSig false "substRowVars" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "substRowVars" ((PVar "gctx") (PVar "sub")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EMatch (EApp (EVar "normalize") (EApp (EVar "snd") (EVar "b"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "row")))))) (arm PWild () (EListLit))))) (EVar "sub")))
(DTypeSig false "substAuthVars" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "substAuthVars" ((PVar "gctx") (PVar "sub")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "b")) (EMatch (EApp (EVar "normalize") (EApp (EVar "snd") (EVar "b"))) (arm (PCon "TAuth" (PVar "q")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "q")) (EVar "None")))))) (arm PWild () (EListLit))))) (EVar "sub")))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig false "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PCon "False")))) (EListLit (ETuple (EVar "p") (EVar "l"))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "substAliasArgs") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
(DTypeSig true "signatureSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpine" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "aliases") "atRows")) (EVar "ty") (EApp (EApp (EVar "signatureSpineWith") (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EVar "aliases"))) (EVar "ty"))))))
(DTypeSig false "signatureSpineWith" (TyFun (TyFun (TyCon "Ty") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "b"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild)))) (EMatch (EApp (EVar "expand") (EVar "t")) (arm (PAs "expanded" (POr (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild))) () (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "expanded"))) (arm PWild () (EVar "t"))))
(DFunDef false "signatureSpineWith" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t"))
(DTypeSig false "substTyVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "TyVar") (EVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))))
(DFunDef false "substTyVars" (PWild (PAs "t" (PRec "TyCon" () false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EVar "None")))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EVar "map") (EApp (EVar "substTyVars") (EVar "sub"))) (EVar "ts"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyEffect" (PVar "es") (PVar "eff") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "eff")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))))
(DFunDef false "substTyVars" (PWild (PCon "TyRow" (PVar "es") (PVar "eff") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "eff")) (EVar "l")))
(DFunDef false "substTyVars" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))) (EVar "d")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EVar "t"))) (EVar "ns")) (EVar "l")))
(DTypeSig true "substAliasArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "substAliasArgs" ((PVar "labels") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EVar "sub")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "substRowTailsAt") (EVar "labels")) (EVar "sub"))) (EVar "rhs")))))
(DTypeSig false "substRowTailsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EVar "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EApp (EVar "qualifierTermsAt") (EVar "labels")) (EVar "sub")) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub"))) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))))
(DFunDef false "aliasExpansion" ((PVar "alias") (PVar "auths") (PVar "sub") (PVar "rhs")) (EBlock (DoLet false false (PVar "apart") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EVar "unplacedParam") (EVar "alias")) (EVar "p")))))) (EVar "auths"))) (DoLet false true (PVar "renamed") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "apart"))))) (DoLet false false (PVar "placeable") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "p") (PTuple (PVar "l") (PVar "pat")))) (EIf (EVar "pat") (EListLit) (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "l")))))) (EVar "auths"))) (DoLet false false (PVar "given") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "p") (PVar "arg"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "auths")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EListLit)) (arm PWild () (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "arg"))))))) (EVar "sub"))) (DoExpr (EApp (EApp (EApp (EVar "substAliasArgs") (EVar "placeable")) (EVar "given")) (EApp (EApp (EVar "renameAuthorityNames") (EVar "apart")) (EVar "rhs"))))))
(DTypeSig true "atomUnplaced" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "atomUnplaced" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "unplacedTerm") (EVar "None")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "renameAuthorityNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "renameAuthorityNames" ((PVar "names") (PVar "ty")) (ELetGroup ((lgb "renamedAt" (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EVar "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "t"))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EVar "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "l"))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EVar "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EApp (EApp (EVar "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyVar" (PVar "n"))) (EApp (EVar "TyVar") (EApp (EVar "name") (EVar "n")))) (clause ((PVar "t")) (EVar "t"))) (lgb "atom" (clause ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatParam" (EApp (EVar "term") (EFieldAccess (EVar "a") "eatParam"))))))) (lgb "term" (clause ((PCon "EPName" (PVar "n"))) (EApp (EVar "EPName") (EApp (EVar "name") (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "term") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild)))) (EVar "t"))) (lgb "name" (clause ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "names")))))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "renamedAt") (EVar "t")) (EVar "False")))) (EVar "ty")))))
(DTypeSig false "atomsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "atomsAt" ((PVar "labels") (PVar "sub") (PVar "atom")) (EApp (EApp (EVar "map") (ELam ((PVar "term")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EVar "term")))))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "authorityTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "authorityTermsAt" ((PVar "labels") (PVar "sub") (PCon "EPName" (PVar "n"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyAuth" (PVar "terms") PWild))) () (EVar "terms")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyVar" (PVar "v")))) () (EListLit (EApp (EVar "EPName") (EVar "v")))) (arm PWild () (EListLit (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "authorityTermsAt" (PWild PWild (PVar "term")) (EListLit (EVar "term")))
(DTypeSig false "qualifierTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "qualifierTermsAt" ((PVar "labels") (PVar "sub") (PVar "terms")) (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "labelledTermsAt") (EVar "labels")) (EVar "sub"))) (EVar "terms"))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EApp (EVar "parameterLabel") (EVar "labels"))) (EVar "terms")) (arm (PCons (PCon "EffLabel" (PVar "l") (PVar "o")) PWild) ((GBool (EApp (EApp (EVar "allList") (EVar "isLiteralTerm")) (EVar "placed")))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EVar "placed"))) (arm PWild () (EVar "terms"))))))
(DTypeSig false "labelledTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "labelledTermsAt" ((PVar "labels") (PVar "sub") (PVar "term")) (EMatch (EApp (EApp (EVar "parameterLabel") (EVar "labels")) (EVar "term")) (arm (PCon "Some" (PCon "EffLabel" (PVar "l") (PVar "o"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EVar "sub")) (EVar "term")))) (arm (PCon "None") () (EListLit (EVar "term")))))
(DTypeSig false "parameterLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "Option") (TyCon "EffLabel")))))
(DFunDef false "parameterLabel" ((PVar "labels") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")))
(DFunDef false "parameterLabel" (PWild PWild) (EVar "None"))
(DTypeSig false "labelledAt" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "labelledAt" ((PVar "l") (PVar "o") (PCon "EPLit" (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "o")) (EVar "s")))
(DFunDef false "labelledAt" (PWild PWild (PVar "term")) (EVar "term"))
(DTypeSig false "isLiteralTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLiteralTerm" ((POr (PCon "EPLit" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isLiteralTerm" (PWild) (EVar "False"))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EVar "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
(DData Public "KindScope" () ((variant "KindScope" (ConNamed (field "ksHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "kindReadsOf" (TyFun (TyCon "KindScope") (TyCon "KindReads")))
(DFunDef false "kindReadsOf" ((PVar "sc")) (ERecordCreate "KindReads" ((fa "krSlots" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krHeads" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krIfaces" (EFieldAccess (EVar "sc") "ksIfaces")))))
(DTypeSig true "kindScopeOf" (TyFun (TyCon "ModuleCtx") (TyCon "KindScope")))
(DFunDef false "kindScopeOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "heads") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (ERecordCreate "KindScope" ((fa "ksHeads" (EApp (EVar "headKindsIn") (EVar "heads"))) (fa "ksIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (EFieldAccess (EVar "envs") "deIfaces"))) (fa "ksAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))))
(DTypeSig true "reportWrittenKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "Unit")))))))
(DFunDef false "reportWrittenKinds" ((PVar "mctx") (PVar "sc") (PVar "declared") (PVar "site") (PVar "items")) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EVar "declared")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "it")) (EMatch (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "loc") (PVar "msg"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EApp (EVar "writtenTypeSpan") (EVar "site")) (EApp (EVar "snd") (EVar "it"))))) (EVar "msg"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "items")))))
(DTypeSig false "writtenTypeSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "writtenTypeSpan" ((PVar "site") (PVar "ty")) (EMatch (ETuple (EApp (EApp (EVar "orElseLoc") (EVar "site")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EVar "lastTyLoc") (EVar "ty"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el2") (PVar "ec2")))) () (EIf (EBinOp "||" (EBinOp ">" (EVar "el2") (EVar "el")) (EBinOp "&&" (EBinOp "==" (EVar "el2") (EVar "el")) (EBinOp ">" (EVar "ec2") (EVar "ec")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el2")) (EVar "ec2"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (arm (PTuple (PVar "start") PWild) () (EVar "start"))))
(DTypeSig false "lastTyLoc" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "lastTyLoc" ((PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false)) (EVar "loc"))
(DFunDef false "lastTyLoc" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "lastTyLoc") (EVar "x"))) (EApp (EVar "lastTyLoc") (EVar "f"))))
(DFunDef false "lastTyLoc" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "lastTyLoc") (EVar "b"))) (EApp (EVar "lastTyLoc") (EVar "a"))))
(DFunDef false "lastTyLoc" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "findMap") (EVar "lastTyLoc")) (EApp (EVar "reverseL") (EVar "ts"))))
(DFunDef false "lastTyLoc" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyQual" (PVar "t") PWild (PVar "l"))) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EApp (EVar "lastTyLoc") (EVar "t"))))
(DFunDef false "lastTyLoc" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyRow" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "lastTyLoc" ((PCon "TyAuth" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "lastTyLoc" ((PCon "TyVar" PWild)) (EVar "None"))
(DData Private "KindJudge" () ((variant "KindJudge" (ConNamed (field "kjScope" (TyCon "KindScope")) (field "kjVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))) (field "kjNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "kindJudgeOf" (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "KindJudge")))))
(DFunDef false "kindJudgeOf" ((PVar "sc") (PVar "declared") (PVar "items")) (ERecordCreate "KindJudge" ((fa "kjScope" (EVar "sc")) (fa "kjVars" (EApp (EApp (EApp (EVar "varKindsOf") (EApp (EVar "kindReadsOf") (EVar "sc"))) (EVar "declared")) (EVar "items"))) (fa "kjNames" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "declared")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "it")) (EApp (EVar "tyVarNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))))))
(DData Private "KindError" () ((variant "KindError" (ConPos (TyCon "DiagCode") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))) ())
(DTypeSig false "kindErrorIn" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "kindErrorIn" ((PVar "kj") (PCon "Some" (PVar "k")) (PVar "ty")) (EIf (EApp (EVar "kindTypeOnly") (EVar "k")) (EApp (EApp (EApp (EVar "spineKindError") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "ty")) (EVar "None")))
(DFunDef false "kindErrorIn" ((PVar "kj") (PCon "None") (PVar "ty")) (EApp (EApp (EApp (EVar "spineKindError") (EVar "kj")) (EVar "None")) (EVar "ty")))
(DTypeSig false "spineKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "spineKindError" ((PVar "kj") (PVar "want") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "params")) (EVar "args"))) (EVar "loc")) (EVar "params")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args"))))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "varKindError") (EVar "kj")) (EVar "want")) (EVar "v")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (EVar "args"))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "want")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "None")) (EVar "hd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))))))
(DTypeSig false "aliasMisapplied" (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "aliasMisapplied" ((PVar "kj") (PVar "o") (PVar "n") (PVar "params") (PVar "args")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EVar "o")) (EVar "n"))))
(DTypeSig false "headKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError")))))))))))
(DFunDef false "headKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "n") (PVar "misapplied") (PVar "loc") (PVar "params") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "misapplied")) (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "n")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args")) (EIf (EVar "otherwise") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EVar "params")) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "n")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError")))))))))))
(DFunDef false "appKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "n") (PVar "misapplied") (PVar "loc") (PVar "params") (PVar "args")) (EIf (EVar "misapplied") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TAliasArity")) (EVar "loc")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "counts")) (EVar "loc")) (ELam (PWild) (EApp (EVar "ppConName") (EVar "n")))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EVar "params")))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "varKindError" ((PVar "kj") (PVar "want") (PVar "v") (PVar "k") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "v")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EApp (EVar "kindParams") (EVar "k"))) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EVar "None")) (ELam (PWild) (EVar "v"))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindParams") (EVar "k"))))) (EVar "want")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varArgKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "varArgKindErrors" (PWild (PCons (PCon "KRow") PWild) (PCons (PVar "a") PWild)) (EIf (EApp (EVar "isTypeNotRow") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "a"))) (EApp (EVar "typeInRowSlotMsg") (EVar "a")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "tyAppSpine") (EVar "a")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "False")) (EApp (EVar "Some") (EVar "k"))) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "params")) (EVar "args"))) (EVar "loc")) (EVar "params")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (DoExpr (EApp (EApp (EVar "orElseWith") (EVar "here")) (ELam (PWild) (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PList) (PVar "args")) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))
(DFunDef false "varArgKindErrors" (PWild PWild (PList)) (EVar "None"))
(DTypeSig false "isTypeNotRow" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTypeNotRow" ((POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DFunDef false "isTypeNotRow" ((POr (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild))) (EVar "True"))
(DTypeSig false "formKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EVar "firstKindError") (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EApp (EVar "firstTyLoc") (EVar "a"))) (ELam (PWild) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b"))))) (ELit (LInt 0))) (EVar "KType")) (EVar "want"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "firstKindError") (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "KType"))) (EVar "ts"))) (EVar "ts"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EApp (EVar "firstTyLocList") (EVar "ts"))) (ELam (PWild) (EApp (EVar "ppTy") (EApp (EVar "TyTuple") (EVar "ts"))))) (ELit (LInt 0))) (EVar "KType")) (EVar "want"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "clashing") (EApp (EApp (EVar "clashingVars") (EVar "kj")) (EVar "cs"))) (DoExpr (EApp (EVar "firstKindError") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ELam (PWild) (EApp (EApp (EApp (EVar "constraintKindError") (EVar "kj")) (EVar "clashing")) (EVar "c"))))) (EVar "cs")) (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "constraintKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "constraintKindError" ((PVar "kj") (PVar "clashing") (PVar "c")) (EBlock (DoLet false false (PVar "judge") (ELam ((PTuple (PVar "k") (PVar "arg"))) (EMatch (EVar "arg") (arm (PCon "TyVar" (PVar "v")) ((GBool (EApp (EApp (EVar "contains") (EVar "v")) (EVar "clashing")))) (EVar "None")) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "k")) (EVar "arg")))))) (DoExpr (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EFieldAccess (EVar "kj") "kjScope")) (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintLoc")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "constraintArgs")))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EVar "judge")) (EApp (EApp (EVar "constraintArgKinds") (EVar "kj")) (EVar "c"))))))))
(DTypeSig false "ifaceArityError" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "ifaceArityError" ((PVar "sc") (PVar "o") (PVar "n") (PVar "loc") (PVar "nArgs")) (EMatch (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) ((GBool (EBinOp "/=" (EApp (EVar "listLen") (EVar "params")) (EVar "nArgs")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EVar "nArgs")) (EListLit))))) (arm PWild () (EVar "None"))))
(DTypeSig true "implHeadStands" (TyFun (TyCon "KindScope") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "implHeadStands" ((PVar "sc") (PVar "d")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "tys") PWild)) (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))) (EApp (EVar "implDeclsWithReqs") (EListLit (EVar "d")))))
(DTypeSig false "ifaceTakes" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "ifaceTakes" ((PVar "sc") (PVar "o") (PVar "n") (PVar "nArgs")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "None")) (EVar "nArgs"))))
(DTypeSig true "reportIfaceArity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyCon "Bool"))))))))
(DFunDef false "reportIfaceArity" ((PVar "mctx") (PVar "sc") (PVar "o") (PVar "n") (PVar "loc") (PVar "nArgs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "nArgs")) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "at") (PVar "msg"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EVar "at")) (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "constraintArgKinds" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "constraintArgKinds" ((PVar "kj") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksIfaces") (EVar "o")) (EVar "n")))) (DoExpr (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "arg")) (ETuple (EApp (EApp (EVar "get") (EVar "i")) (EVar "kinds")) (EVar "arg")))) (EVar "args")))))
(DTypeSig false "clashingVars" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clashingVars" ((PVar "kj") (PVar "cs")) (EBlock (DoLet false false (PVar "required") (EApp (EApp (EVar "flatMap") (EApp (EVar "constraintVarKinds") (EVar "kj"))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "w") (PVar "k"))) (EIf (EBinOp "==" (EVar "w") (EVar "v")) (EApp (EVar "Some") (EVar "k")) (EVar "None")))) (EVar "required"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k"))))) (EVar "kinds")) (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "anyList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "j")) (EVar "k"))))) (EVar "kinds")))) (EVar "kinds"))))))) (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "required")))))))
(DTypeSig false "constraintVarKinds" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "constraintVarKinds" ((PVar "kj") (PVar "c")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "arg")) (EMatch (EVar "arg") (arm (PTuple (PCon "Some" (PVar "k")) (PCon "TyVar" (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "v") (EVar "k")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "constraintArgKinds") (EVar "kj")) (EVar "c"))))
(DTypeSig false "argKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "argKindErrors" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "argKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))
(DFunDef false "argKindErrors" ((PVar "kj") (PList) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "None")) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "as2")))))
(DTypeSig false "kindAgainst" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyFun (TyCon "Unit") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))))
(DFunDef false "kindAgainst" ((PVar "kj") (PVar "counts") (PVar "loc") (PVar "written") (PVar "applied") (PVar "got") (PCon "Some" (PVar "want"))) (EIf (EApp (EApp (EVar "kindClashes") (EVar "got")) (EVar "want")) (EBlock (DoLet false false (PVar "missing") (EBinOp "-" (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "got"))) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "want"))))) (DoLet false false (PVar "msg") (EIf (EBinOp "&&" (EVar "counts") (EBinOp ">" (EVar "missing") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EApp (EVar "written") (ELit LUnit))) (EBinOp "+" (EVar "applied") (EVar "missing"))) (EVar "applied")) (EFieldAccess (EVar "kj") "kjNames")) (EApp (EApp (EApp (EVar "writtenKindMismatchMsg") (EApp (EVar "written") (ELit LUnit))) (EVar "got")) (EVar "want")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EVar "msg"))))) (EVar "None")))
(DFunDef false "kindAgainst" (PWild PWild PWild PWild PWild PWild (PCon "None")) (EVar "None"))
(DTypeSig false "firstKindError" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "KindError")))) (TyApp (TyCon "Option") (TyCon "KindError"))))
(DFunDef false "firstKindError" ((PVar "checks")) (EApp (EApp (EVar "findMap") (ELam ((PVar "check")) (EApp (EVar "check") (ELit LUnit)))) (EVar "checks")))
(DTypeSig false "recoveredWrittenType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recoveredWrittenType" ((PVar "mctx") (PVar "ty")) (EIf (EApp (EApp (EVar "typeErrorsArmed") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))) (DoLet false false (PTuple (PVar "out") (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (ELit (LInt 0))) (EVar "ty"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "recoveredNames") (EVar "n"))))) (ETuple (EVar "ty") (EListLit))))
(DTypeSig true "writtenTypeRecovers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "writtenTypeRecovers" ((PVar "mctx") (PVar "ty")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EApp (EApp (EVar "recoveredWrittenType") (EVar "mctx")) (EVar "ty")))))
(DTypeSig true "recoveredVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "recoveredVariants" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "params") (PVar "variants")) (EBlock (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoLet false false (PVar "items") (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants")))) (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "name")) (EVar "params"))) (EVar "items"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "findMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "n")) (EApp (EApp (EApp (EApp (EVar "recoverVariants") (EVar "mctx")) (EVar "kj")) (ELit (LInt 0))) (EVar "variants"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "recoveredNames") (EVar "n"))))) (ETuple (EVar "variants") (EListLit))))))
(DTypeSig false "recoverVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Int")))))))
(DFunDef false "recoverVariants" ((PVar "mctx") (PVar "kj") (PVar "n0") (PVar "vs0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (ETuple (EListLit) (EVar "n"))) (clause ((PVar "n") (PCons (PCon "Variant" (PVar "c") (PVar "payload")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys") (PVar "n2")) (EApp (EApp (EApp (EApp (EVar "recoverAll") (EVar "mctx")) (EVar "kj")) (EVar "n")) (EApp (EVar "payloadAstTypes") (EVar "payload")))) (DoLet false false (PTuple (PVar "rest2") (PVar "n3")) (EApp (EApp (EVar "go") (EVar "n2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "Variant") (EVar "c")) (EApp (EApp (EVar "payloadWithTypes") (EVar "tys")) (EVar "payload"))) (EVar "rest2")) (EVar "n3"))))))) (EApp (EApp (EVar "go") (EVar "n0")) (EVar "vs0"))))
(DTypeSig false "payloadWithTypes" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ConPayload") (TyCon "ConPayload"))))
(DFunDef false "payloadWithTypes" ((PVar "tys") (PCon "ConPos" PWild)) (EApp (EVar "ConPos") (EVar "tys")))
(DFunDef false "payloadWithTypes" ((PVar "tys") (PCon "ConNamed" (PVar "fields") (PVar "omitted"))) (EApp (EApp (EVar "ConNamed") (EApp (EApp (EApp (EVar "zipWith") (EVar "fieldWithType")) (EVar "fields")) (EVar "tys"))) (EVar "omitted")))
(DTypeSig false "fieldWithType" (TyFun (TyCon "Field") (TyFun (TyCon "Ty") (TyCon "Field"))))
(DFunDef false "fieldWithType" ((PCon "Field" (PVar "name") PWild) (PVar "ty")) (EApp (EApp (EVar "Field") (EVar "name")) (EVar "ty")))
(DTypeSig true "recoveredScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "recoveredScope" ((PVar "mctx") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EVar "recoveredWrittenType") (EVar "mctx")) (EVar "ty")) (arm (PTuple PWild (PList)) () (ETuple (EVar "ty") (EVar "tvs"))) (arm (PTuple (PVar "written") (PVar "names")) () (ETuple (EVar "written") (EBinOp "++" (EVar "tvs") (EApp (EApp (EVar "refusedTvMap") (EVar "mctx")) (EVar "names")))))))
(DTypeSig false "recoveredName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "recoveredName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$kind$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "$"))))
(DTypeSig false "recoveredNames" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recoveredNames" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "++" (EApp (EVar "recoveredNames") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit (EApp (EVar "recoveredName") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "judgedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "judgedAt" ((PCon "Some" (PVar "k"))) (EApp (EVar "kindTypeOnly") (EVar "k")))
(DFunDef false "judgedAt" ((PCon "None")) (EVar "True"))
(DTypeSig false "recoverIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Int"))))))))
(DFunDef false "recoverIn" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PVar "ty")) (EIf (EApp (EVar "not") (EApp (EVar "judgedAt") (EVar "want"))) (ETuple (EVar "ty") (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "c")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false)) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "c")) (arm (PCon "Some" (PVar "params")) () (EBlock (DoLet false false (PVar "misapplied") (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "params")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "c")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args"))) (EBinOp "&&" (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EVar "o")) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rejectedAlias") (EVar "mctx")) (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "params")) (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EApp (EVar "recoveredName") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EApp (EApp (EVar "map") (EVar "Some")) (EVar "params"))) (EVar "n")) (EVar "args")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args"))))) (arm (PTuple (PAs "hd" (PCon "TyVar" (PVar "v"))) (PVar "args")) () (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (DoLet false false (PVar "kinds") (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "kindParams") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EVar "kinds")) (EVar "n")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EApp (EVar "recoverForm") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recoverArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Int")))))))))
(DFunDef false "recoverArgs" ((PVar "mctx") (PVar "kj") (PVar "hd0") (PVar "kinds0") (PVar "n0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "hd") PWild (PVar "n") (PList)) (ETuple (EVar "hd") (EVar "n"))) (clause ((PVar "hd") (PVar "kinds") (PVar "n") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "k") (PVar "ks")) (EMatch (EVar "kinds") (arm (PCons (PVar "k1") (PVar "more")) () (ETuple (EVar "k1") (EVar "more"))) (arm (PList) () (ETuple (EVar "None") (EListLit))))) (DoLet false false (PTuple (PVar "a2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "k")) (EVar "n")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "TyApp") (EVar "hd")) (EVar "a2"))) (EVar "ks")) (EVar "n2")) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "hd0")) (EVar "kinds0")) (EVar "n0")) (EVar "xs0"))))
(DTypeSig false "recoverForm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Int"))))))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") PWild (PVar "n") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "n3")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n2")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "n3")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") PWild (PVar "n") (PCon "TyTuple" (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "ts2") (PVar "n2")) (EApp (EApp (EApp (EApp (EVar "recoverAll") (EVar "mctx")) (EVar "kj")) (EVar "n")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "ts2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms")) (EVar "tails")) (EVar "t2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyNamed" (PVar "name") (PVar "t") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EVar "t2")) (EVar "d")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t2")) (EVar "ps")) (EVar "loc")) (EVar "n2")))))
(DFunDef false "recoverForm" (PWild PWild PWild (PVar "n") (PVar "ty")) (ETuple (EVar "ty") (EVar "n")))
(DTypeSig false "recoverAll" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Int")))))))
(DFunDef false "recoverAll" ((PVar "mctx") (PVar "kj") (PVar "n0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (ETuple (EListLit) (EVar "n"))) (clause ((PVar "n") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "n3")) (EApp (EApp (EVar "go") (EVar "n2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "t2") (EVar "rest2")) (EVar "n3"))))))) (EApp (EApp (EVar "go") (EVar "n0")) (EVar "xs0"))))
(DTypeSig false "rejectedAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "rejectedAlias" ((PVar "mctx") (PVar "kj") (PVar "o") (PVar "n") (PVar "params") (PVar "args")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "items") (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "kindErrorIn") (EApp (EApp (EApp (EVar "kindJudgeOf") (EFieldAccess (EVar "kj") "kjScope")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "params"))) (EVar "items"))) (EApp (EVar "Some") (EVar "KType"))) (EVar "rhs")))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "headParamKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "headParamKinds" ((PVar "sc") (PVar "o") (PVar "n") (PVar "ps")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksHeads") (EVar "o")) (EVar "n")))))
(DTypeSig true "checkImplOrphans" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkImplOrphans" ((PVar "mctx") (PVar "mid") (PVar "env") (PVar "cur")) (EBlock (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "increment") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "increments"))))) (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "orphanRowCheck") (EVar "mctx")) (EVar "increment")) (EApp (EApp (EVar "implOwnerOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))))) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")))))))
(DTypeSig false "implOwnerOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ImplOwner"))))
(DFunDef false "implOwnerOf" ((PVar "gctx") (PVar "mid")) (EBlock (DoLet false false (PVar "config") (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value")) (DoLet false false (PVar "owned") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "__user__"))) (EFieldAccess (EVar "config") "tcFlatEntryIsStdlib") (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "config") "tcStdlibOwned"))))) (DoExpr (EIf (EVar "owned") (EApp (EVar "StdlibModule") (EVar "mid")) (EApp (EVar "UserModule") (EVar "mid"))))))
(DTypeSig false "orphanRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "orphanRowCheck" ((PVar "mctx") (PVar "increment") (PVar "owner") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "implPlacementAmong") (EVar "increment")) (EVar "owner")) (EVar "iface")) (EVar "tys")) (arm (PCon "Orphan" PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (ELit LUnit)) (arm (PCon "Orphan" (PVar "homes")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TOrphanImpl")) (EApp (EVar "ieRowLoc") (EVar "row"))) (EApp (EApp (EApp (EVar "orphanImplMsg") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "orphanHeadText") (EVar "tys"))) (EVar "homes")))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "orphanHeadText" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "orphanHeadText" ((PList (PVar "t"))) (EApp (EVar "ppTy") (EVar "t")))
(DFunDef false "orphanHeadText" ((PVar "tys")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "tys"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "AliasTable" true) (mem "ImplEnv" false) (mem "ImplRow" false) (mem "Kind" true) (mem "SigVars" true) (mem "AliasUse" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "implDeclsWithReqs" false) (mem "joinCellOf" false) (mem "newEffvarId" false) (mem "tconBuiltin" false) (mem "tconFrom" false) (mem "tupleMono" false) (mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "writtenHeads" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "orphanImplMsg" false) (mem "aliasArityMsg" false) (mem "authorityAsTypeMsg" false) (mem "authorityParamAsRowMsg" false) (mem "authorityParamAsTypeMsg" false) (mem "authorityTermAsTypeMsg" false) (mem "binderDomainMsg" false) (mem "hostLabelHiddenHelp" false) (mem "binderOrderMsg" false) (mem "binderDomainTypeMsg" false) (mem "boundOffTextHelp" false) (mem "boundOffTextMsg" false) (mem "binderNoDomainMsg" false) (mem "binderTypeMsg" false) (mem "effectArrowOnDataHeadMsg" false) (mem "effectParamAsTypeMsg" false) (mem "exactInPatternSlotMsg" false) (mem "ifaceParamAuthorityKindMsg" false) (mem "ifaceParamEffectKindMsg" false) (mem "ifaceSlotDeclaredTypeMsg" false) (mem "joinDomainMsg" false) (mem "mixedVariableMsg" false) (mem "fieldBinderMsg" false) (mem "nameNotAuthorityMsg" false) (mem "unplacedParam" false) (mem "unplacedParamProblem" false) (mem "nestedBinderMsg" false) (mem "ordinaryInPatternSlotMsg" false) (mem "patternDomainMsg" false) (mem "phantomExportMsg" false) (mem "qualifierLabelOrderMsg" false) (mem "headRowMsg" false) (mem "qualifierShapeMsg" false) (mem "qualifierBinderTypeMsg" false) (mem "renderKindArrow" false) (mem "requiresKindMsg" false) (mem "rowKindMismatchMsg" false) (mem "rowUnderRowMsg" false) (mem "ShownRow" true) (mem "strayRowMsg" false) (mem "typeAsAuthorityMsg" false) (mem "typeInRowSlotMsg" false) (mem "typeParamAsRowMsg" false) (mem "typeVarAsAuthorityMsg" false) (mem "unannotatedGradedParamMsg" false) (mem "unannotatedRowParamMsg" false) (mem "writtenKindArityMsg" false) (mem "writtenKindMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "emptySigVars" false) (mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "ieRowLoc" false) (mem "ieRowTriple" false) (mem "ieRowsOwnedBy" false) (mem "kindClashes" false) (mem "openedHead" false) (mem "appliedKinds" false) (mem "tabNameLookup" false) (mem "KindReads" true) (mem "ceParamKindsAt" false) (mem "kindEq" false) (mem "kindOfParams" false) (mem "kindParams" false) (mem "kindTypeOnly" false) (mem "headKindsIn" false) (mem "varKindsOf" false) (mem "anyKRow" false) (mem "ceLookupAt" false) (mem "ceRowParamKinds" false) (mem "declEnvsOrdOf" false) (mem "domainHasPatterns" false) (mem "dtopFor" false) (mem "effTailNames" false) (mem "ifaceParamKindsOf" false) (mem "ifaceTabKey" false) (mem "kindAnnSlots" false) (mem "padAnns" false) (mem "removeAllS" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorAt" false) (mem "pushTypeErrorOnce" false) (mem "pushTypeErrorOnceAt" false) (mem "pushTypeErrorHelpOncePerSite" false) (mem "pushTypeErrorOncePerSite" false) (mem "typeErrorsArmed" false) (mem "leavingSaidErrors" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomBindersIn" false) (mem "authSlotNamesIn" false) (mem "freshAuthBinderRanged" false) (mem "freshAuthvarRanged" false) (mem "freshEffMap" false) (mem "freshTvMap" false) (mem "freshVar" false) (mem "namedArgDomains" false) (mem "refusedTvMap" false))))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "payloadAstTypes" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authDomainTop" false) (mem "authJoinAll" false) (mem "authPatternClose" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarIsPattern" false) (mem "boundWithin" false) (mem "plainBinder" false) (mem "isPatternParam" false) (mem "linkAuthvar" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomsNorm" false) (mem "atomWith" false) (mem "effLabelName" false) (mem "labelKey" false) (mem "pureRow" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Require" true) (mem "ConPayload" true) (mem "Constraint" true) (mem "DataVis" true) (mem "Decl" true) (mem "EffAtomTy" true) (mem "EffParamTy" true) (mem "ExternDecl" true) (mem "Field" true) (mem "IfaceMethod" true) (mem "implIfaceLoc" false) (mem "KindAnn" true) (mem "Loc" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Variant" true) (mem "authTermNames" false) (mem "authTermsSurface" false) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "lookupTab" false) (mem "locateTyAt" false) (mem "mapTyFull" false) (mem "orElseLoc" false) (mem "patternMark" false) (mem "qualifierSource" false) (mem "unlabelledTerm" false) (mem "tabKeyEq" false) (mem "variantName" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "isTextType" false) (mem "normalize" false) (mem "ppAuthArg" false) (mem "ppConName" false) (mem "ppTy" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "impl_orphan") ((mem "ImplOwner" true) (mem "ImplPlacement" true) (mem "implPlacementAmong" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "canonParam" false) (mem "domainKey" false) (mem "orderKey" false) (mem "extendParam" false) (mem "lookupAxis" false) (mem "subTopOf" false) (mem "writtenSetProblem" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "escStr" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false) (mem "preludeModuleId" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "take" false) (mem "zipWith" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("types" "effect_param_decode") ((mem "atomicLabelParamText" false) (mem "axisNamesArgument" false) (mem "isEPName" false) (mem "isEPProduct" false) (mem "namesNoArgument" false) (mem "qualifierDomainTop" false) (mem "shapeOf" false) (mem "unlabelledBeside" false) (mem "wrongShape" false) (mem "authorityAtomicLabelMsg" false) (mem "effectParamFault" false) (mem "effectParamMsg" false) (mem "hostNamesakeClause" false) (mem "standsForHostLabel" false) (mem "effectParamProblems" false) (mem "repeatedNames" false) (mem "writtenAxis" false) (mem "wildcardProblems" false) (mem "writtenParam" false))))
(DUse false (UseGroup ("types" "registry") ((mem "regKeyOfTab" false))))
(DUse true (UseGroup ("types" "tc_env") ((mem "kindsEq" false))))
(DTypeSig false "seedEffectDomains" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "seedEffectDomains" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "builtins") (EListLit (ETuple (ELit (LString "Net")) (EApp (EVar "PPrefix") (EVar "None"))) (ETuple (ELit (LString "FileRead")) (EApp (EVar "PPath") (EVar "None"))) (ETuple (ELit (LString "FileWrite")) (EApp (EVar "PPath") (EVar "None"))) (ETuple (ELit (LString "Env")) (EApp (EVar "PSet") (EVar "None"))) (ETuple (ELit (LString "Exec")) (EApp (EVar "PProgram") (EVar "None"))) (ETuple (ELit (LString "FFI")) (EApp (EVar "PPrefix") (EVar "None"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomains")) (EVar "builtins"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomainIndex")) (EApp (EApp (EVar "omFromPairs") (EVar "builtins")) (EVar "omEmpty"))))))
(DTypeSig false "registerEffectDomain" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffLabel") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "registerEffectDomain" ((PVar "gctx") (PVar "label") (PVar "domain") (PVar "axes")) (EBlock (DoLet false false (PVar "entry") (ETuple (EApp (EVar "labelKey") (EVar "label")) (EApp (EApp (EVar "domainParamWith") (EVar "domain")) (EVar "axes")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomains")) (EBinOp "::" (EVar "entry") (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomains") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "gctx") "effectDomainIndex")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "fst") (EVar "entry"))) (EApp (EVar "snd") (EVar "entry"))) (EFieldAccess (EFieldAccess (EVar "gctx") "effectDomainIndex") "value"))))))
(DTypeSig false "checkDomainAxes" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") (PCon "Some" (PLit (LString "Product"))) (PList)) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (ELit (LString "a Product label declares its axes; write `effect ")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString " Product (Host : Prefix, Method : Set)`"))))))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") (PCon "Some" (PLit (LString "Product"))) (PVar "axes")) (EBlock (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "name")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` is declared twice"))))))) (ELit LUnit)) (EApp (EApp (EVar "repeatedNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "axes"))) (EListLit)))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "a")) (EMatch (EApp (EVar "snd") (EVar "a")) (arm (PLit (LString "Prefix")) () (ELit LUnit)) (arm (PLit (LString "Set")) () (ELit LUnit)) (arm (PVar "other") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "axis `")) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "a")))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString "` names the domain `"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "`; an axis is `Prefix` or `Set`"))))))))) (ELit LUnit)) (EVar "axes")))))
(DFunDef false "checkDomainAxes" ((PVar "_mctx") PWild PWild PWild (PList)) (ELit LUnit))
(DFunDef false "checkDomainAxes" ((PVar "mctx") (PVar "loc") (PVar "l") PWild PWild) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EVar "effectParamFault") (EVar "l")) (ELit (LString "only a `Product` label declares axes")))))
(DTypeSig false "domainParam" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Param")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Prefix")))) (EApp (EVar "PPrefix") (EVar "None")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Set")))) (EApp (EVar "PSet") (EVar "None")))
(DFunDef false "domainParam" ((PCon "Some" (PLit (LString "Product")))) (EApp (EVar "PProduct") (EListLit)))
(DFunDef false "domainParam" (PWild) (EVar "PUnit"))
(DTypeSig false "domainParamWith" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Param"))))
(DFunDef false "domainParamWith" ((PCon "Some" (PLit (LString "Product"))) (PVar "axes")) (EApp (EVar "PProduct") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "fst") (EVar "a")) (EApp (EVar "domainParam") (EApp (EVar "Some") (EApp (EVar "snd") (EVar "a"))))))) (EVar "axes"))))
(DFunDef false "domainParamWith" ((PVar "domain") PWild) (EApp (EVar "domainParam") (EVar "domain")))
(DTypeSig true "populateEffectDomainsGraph" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit")))))
(DFunDef false "populateEffectDomainsGraph" ((PVar "gctx") (PVar "coreDecls") (PVar "modules")) (EBlock (DoExpr (EApp (EApp (EVar "seedEffectDomains") (EVar "gctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "coreDecls"))) (DoExpr (EApp (EApp (EVar "populateUnitsGo") (EVar "gctx")) (EVar "modules")))))
(DTypeSig false "populateUnitsGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "Unit"))))
(DFunDef false "populateUnitsGo" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "populateUnitsGo" ((PVar "gctx") (PCons (PTuple PWild (PVar "prog")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "populateUnitsGo") (EVar "gctx")) (EVar "rest")))))
(DTypeSig false "populateGo" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "populateGo" ((PVar "_gctx") (PList)) (ELit LUnit))
(DFunDef false "populateGo" ((PVar "gctx") (PCons (PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") (PVar "origin") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerEffectDomain") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "name")) (EVar "origin"))) (EVar "domain")) (EVar "axes"))) (DoExpr (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "rest")))))
(DFunDef false "populateGo" ((PVar "gctx") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "populateGo") (EVar "gctx")) (EVar "rest")))
(DTypeSig false "atomOfWrittenIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "EffAtomTy") (TyCon "Atom")))))
(DFunDef false "atomOfWrittenIn" ((PVar "gctx") (PVar "sv") (PVar "a")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "a") "eatParam") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))) (arm (PTuple (PCon "EPName" (PVar "n")) (PVar "top")) () (EMatch (EApp (EApp (EApp (EVar "binderAtDomain") (EVar "top")) (EVar "n")) (EVar "sv")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (EApp (EApp (EVar "atomWith") (EVar "l")) (EVar "top"))))) (arm (PTuple (PCon "EPProduct" (PVar "axes")) (PCon "PProduct" (PVar "schema"))) ((GBool (EApp (EVar "axisNamesArgument") (EVar "axes")))) (EApp (EApp (EVar "Atom") (EVar "l")) (EApp (EVar "AProduct") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "writtenAxisTerm") (EVar "sv")) (EVar "axes"))) (EVar "schema"))))) (arm (PTuple (PVar "p") (PVar "top")) () (EApp (EApp (EVar "atomWith") (EVar "l")) (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p"))))))))
(DTypeSig false "binderAtDomain" (TyFun (TyCon "Param") (TyFun (TyCon "String") (TyFun (TyCon "SigVars") (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "binderAtDomain" ((PVar "top") (PVar "n") (PVar "sv")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "sv") "svAuths"))) (ELam ((PVar "cell")) (EMatch (EApp (EVar "authvarDomain") (EVar "cell")) (arm (PCon "PUnit") () (EApp (EVar "Some") (EVar "cell"))) (arm (PVar "domain") () (EIf (EApp (EApp (EVar "sameDomainTop") (EVar "top")) (EVar "domain")) (EApp (EVar "Some") (EVar "cell")) (EVar "None")))))))
(DTypeSig false "writtenAxisTerm" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyCon "Authority"))))))
(DFunDef false "writtenAxisTerm" ((PVar "sv") (PVar "written") (PTuple (PVar "name") (PVar "top"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "written")) (arm (PCon "Some" (PCon "EPName" (PVar "n"))) () (EMatch (EApp (EApp (EApp (EVar "binderAtDomain") (EVar "top")) (EVar "n")) (EVar "sv")) (arm (PCon "Some" (PVar "cell")) () (ETuple (EVar "name") (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top")))))) (arm (PCon "Some" (PVar "p")) () (EMatch (EApp (EVar "writtenAxis") (ETuple (EVar "name") (EVar "p"))) (arm (PTuple PWild (PCon "PUnit")) () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top")))) (arm (PTuple PWild (PVar "v")) () (ETuple (EVar "name") (EApp (EVar "AConst") (EApp (EVar "canonParam") (EVar "v"))))))) (arm (PCon "None") () (ETuple (EVar "name") (EApp (EVar "authTop") (EVar "top"))))))
(DTypeSig true "atomsOfWritten" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "Atom")))))
(DFunDef false "atomsOfWritten" ((PVar "gctx") (PVar "ls")) (EApp (EApp (EApp (EVar "atomsOfWrittenIn") (EVar "gctx")) (EVar "emptySigVars")) (EVar "ls")))
(DTypeSig true "atomsOfWrittenIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "atomsOfWrittenIn" ((PVar "gctx") (PVar "sv") (PVar "ls")) (EApp (EVar "atomsNorm") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "writtenAtoms") (EVar "gctx")) (EVar "sv"))) (EVar "ls"))))
(DTypeSig false "writtenAtoms" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "writtenAtoms" ((PVar "gctx") (PVar "sv") (PVar "a")) (EIf (EApp (EVar "writesIo") (EVar "a")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value") "tcIoJoin") (EListLit (EApp (EApp (EApp (EVar "atomOfWrittenIn") (EVar "gctx")) (EVar "sv")) (EVar "a")))))
(DTypeSig true "checkEffectParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkEffectParams" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEffectParams" ((PVar "mctx") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsDecl") (EVar "mctx")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkEffectParams") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkEffectParamsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DTypeSig" PWild PWild (PVar "t") PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t"))) true))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "checkExternAtom") (EVar "mctx"))) (EApp (EVar "writtenAtomsOf") (EVar "t"))))))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkEffectParamsDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DData" ((rf "dataCtors" (PVar "ctors"))) false)) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "v")) (EMatch (EVar "v") (arm (PCon "Variant" PWild (PVar "payload")) () (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EApp (EVar "payloadAstTypes") (EVar "payload"))))))) (ELit LUnit)) (EVar "ctors")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DTypeAlias" ((rf "tyAliasRhs" (PVar "rhs"))) false)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "rhs")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DNewtype" ((rf "newtypeFieldTy" (PVar "t"))) false)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DInterface" ((rf "methods" (PVar "ms"))) false)) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "m")) (EMatch (EVar "m") (arm (PCon "IfaceMethod" PWild (PVar "t") PWild PWild) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EVar "sigConstraintsOf") (EVar "t")))))))))) (ELit LUnit)) (EVar "ms")))
(DFunDef false "checkEffectParamsDecl" ((PVar "mctx") (PRec "DImpl" ((rf "tys" (PVar "tys")) (rf "reqs" (PVar "reqs")) (rf "implSource" (PVar "source"))) false)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EVar "tys"))) (DoExpr (EApp (EApp (EApp (EVar "refuseImplHeadRows") (EVar "mctx")) (EApp (EVar "implIfaceLoc") (EVar "source"))) (EVar "tys"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "r")) (EMatch (EVar "r") (arm (PRec "Require" ((rf "requireArgs" (PVar "args")) (rf "requireLoc" (PVar "at"))) false) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "refuseUnplacedParams") (EVar "mctx"))) (EVar "args"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "an argument of a `requires` clause"))) (EVar "at"))) (EVar "args")))))))) (EVar "reqs")))))
(DFunDef false "checkEffectParamsDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "refuseUnplacedParams" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedParams" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "n") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (EApp (EApp (EVar "unplacedIn") (EVar "None")) (EVar "ty"))))
(DTypeSig false "unplacedIn" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedIn" (PWild (PRec "TyCon" () false)) (EListLit))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "at"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "here")) (EVar "b"))))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "a")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "b"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "ts")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "t"))) (EVar "at")))) (EVar "atoms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyRow" (PVar "atoms") PWild (PVar "l"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedAtom") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "atoms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedTerm") (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EVar "at")))) (EVar "terms")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t")))
(DFunDef false "unplacedIn" ((PVar "at") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PRec "Constraint" ((rf "constraintArgs" (PVar "args"))) false) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "unplacedIn") (EVar "at"))) (EVar "args")))))) (EVar "cs")) (EApp (EApp (EVar "unplacedIn") (EVar "at")) (EVar "t"))))
(DTypeSig false "unplacedAtom" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedAtom" ((PVar "at") (PVar "atom")) (EApp (EApp (EVar "unplacedTerm") (EVar "at")) (EFieldAccess (EVar "atom") "eatParam")))
(DTypeSig false "unplacedTerm" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "unplacedName") (EVar "at")) (EVar "n")))
(DFunDef false "unplacedTerm" ((PVar "at") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EVar "unplacedTerm") (EVar "at")))) (EVar "axes")))
(DFunDef false "unplacedTerm" (PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig false "unplacedName" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "unplacedName" ((PVar "at") (PVar "n")) (EIf (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))) (EListLit (ETuple (EVar "n") (EVar "at"))) (EListLit)))
(DTypeSig true "checkDeclAuthorityUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkDeclAuthorityUses" ((PVar "mctx") (PVar "ds")) (EApp (EApp (EDictApp "each") (EApp (EVar "checkDeclAuthorityUsesDecl") (EVar "mctx"))) (EVar "ds")))
(DTypeSig true "checkExternAliases" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))
(DFunDef false "checkExternAliases" ((PVar "mctx") (PVar "ds")) (EApp (EApp (EDictApp "each") (EApp (EVar "checkExternAliasesDecl") (EVar "mctx"))) (EVar "ds")))
(DTypeSig false "checkExternAliasesDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkExternAliasesDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkExternAliasesDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkExternAliasesDecl" ((PVar "mctx") (PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "t"))) true))) (EApp (EApp (EDictApp "each") (ELam ((PVar "a")) (EApp (EApp (EVar "checkExternAtom") (EVar "mctx")) (ERecordUpdate (EVar "a") ((fa "eatLoc" (EApp (EVar "firstTyLoc") (EVar "t")))))))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "t")))))
(DFunDef false "checkExternAliasesDecl" (PWild PWild) (ELit LUnit))
(DTypeSig false "checkDeclAuthorityUsesDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Decl") (TyCon "Unit"))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "checkDeclAuthorityUsesDecl") (EVar "mctx")) (EVar "d")))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DData" ((rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "ctors")) (rf "dataCtorBinders" (PVar "bss"))) false)) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cb")) (EMatch (EVar "cb") (arm (PTuple (PCon "Variant" PWild (PVar "payload")) (PVar "bs")) () (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EVar "heads")) (EVar "bs")) (EApp (EVar "payloadAstTypes") (EVar "payload"))))))) (ELit LUnit)) (EApp (EApp (EVar "zipCtorBinders") (EVar "ctors")) (EVar "bss"))))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DTypeAlias" ((rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs"))) false)) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EVar "heads")) (EListLit)) (EListLit (EVar "rhs")))) (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "rhs"))) (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "rhs")))) (DoLet false false (PVar "uses") (EApp (EApp (EVar "authorityUsesOf") (EVar "mctx")) (EVar "rhs"))) (DoLet false true (PVar "domainOf") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "heads")) (arm (PCon "Some" (PVar "top")) () (EApp (EVar "Some") (EVar "top"))) (arm (PCon "None") ((GBool (EApp (EApp (EApp (EVar "authorityBinderBound") (EVar "named")) (EVar "slots")) (EVar "n")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "uses"))) (arm (PCon "None") () (EVar "None"))))) (DoLet false false (PVar "written") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "q")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "snd") (EVar "q"))))) (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q")))))) (EApp (EVar "writtenQualifiers") (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "binderNoDomainMsg")) (EVar "mctx")) (EVar "rhs")) (EVar "domainOf")) (EVar "written"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "terms") (PVar "loc"))) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc"))) (EApp (EApp (EApp (EVar "qualifierLiteralProblems") (EVar "mctx")) (EVar "domainOf")) (EVar "terms"))))) (EApp (EVar "writtenQualifiers") (EVar "rhs"))))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "mctx") (PRec "DNewtype" ((rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeFieldTy" (PVar "t"))) false)) (EApp (EApp (EApp (EApp (EVar "checkDeclAuthorityDomains") (EVar "mctx")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks")))) (EVar "bs")) (EListLit (EVar "t"))))
(DFunDef false "checkDeclAuthorityUsesDecl" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkDeclAuthorityDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "checkDeclAuthorityDomains" ((PVar "_mctx") PWild PWild (PList)) (ELit LUnit))
(DFunDef false "checkDeclAuthorityDomains" ((PVar "mctx") (PVar "heads") (PVar "bs") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoLet false false (PVar "declared") (EBinOp "++" (EVar "heads") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "declaredAuthority") (EFieldAccess (EVar "mctx") "mcGraph")) (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))))) (EVar "bs")))) (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "declared"))) (DoLet false false (PVar "uses") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "u"))) (EVar "names")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "authorityUsesOf") (EVar "mctx"))) (EBinOp "::" (EVar "t") (EVar "ts"))))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "uses")) (ELit LUnit) (EApp (EApp (EApp (EVar "reportBinderDomains") (EVar "mctx")) (EVar "t")) (EBinOp "++" (EVar "declared") (EVar "uses")))))))
(DTypeSig false "declaredAuthority" (TyFun (TyCon "GraphCtx") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "declaredAuthority" ((PVar "gctx") (PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") (PVar "o") PWild PWild)))) (EListLit (ETuple (EVar "p") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))))))
(DFunDef false "declaredAuthority" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "zipCtorBinders" (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn")))) (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "KindAnn"))))))))
(DFunDef false "zipCtorBinders" ((PList) PWild) (EListLit))
(DFunDef false "zipCtorBinders" ((PCons (PVar "v") (PVar "vs")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "::" (ETuple (EVar "v") (EVar "b")) (EApp (EApp (EVar "zipCtorBinders") (EVar "vs")) (EVar "bs"))))
(DFunDef false "zipCtorBinders" ((PCons (PVar "v") (PVar "vs")) (PList)) (EBinOp "::" (ETuple (EVar "v") (EListLit)) (EApp (EApp (EVar "zipCtorBinders") (EVar "vs")) (EListLit))))
(DTypeSig false "zipParamKinds" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))))))
(DFunDef false "zipParamKinds" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "k") (PVar "ks"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks"))))
(DFunDef false "zipParamKinds" (PWild PWild) (EListLit))
(DTypeSig true "checkDeclaredKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))))
(DFunDef false "checkDeclaredKinds" ((PVar "mctx") (PVar "sc") (PVar "prog")) (EApp (EApp (EApp (EApp (EVar "checkDeclaredKindsGo") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "prog")))
(DTypeSig false "checkDeclaredKindsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit"))))))
(DFunDef false "checkDeclaredKindsGo" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "d") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkDeclaredKindsDecl") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "d"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "checkDeclaredKindsDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "Decl") (TyCon "Unit"))))))
(DFunDef false "checkDeclaredKindsDecl" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PCon "DEffect" PWild (PVar "name") (PVar "domain") (PVar "axes") PWild (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EVar "checkDomainAxes") (EVar "mctx")) (EVar "loc")) (EVar "name")) (EVar "domain")) (EVar "axes"))) (clause ((PRec "DData" ((rf "dataVis" (PVar "vis")) (rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataCtorBinders" (PVar "bs")) (rf "dataOrigin" (PVar "o")) (rf "dataNameLoc" (PVar "nloc")) (rf "dataCtorLocs" (PVar "clocs"))) false)) (EBlock (DoLet false false (PVar "fieldTys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "vs"))) (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EBinOp "++" (EVar "ks") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "x"))))) (EVar "b")))) (EVar "bs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EVar "fieldTys"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkPhantomAuthorityExport") (EVar "mctx")) (EVar "vis")) (EVar "n")) (EApp (EApp (EVar "authorityParamNames") (EVar "ps")) (EVar "ks"))) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "nloc")) (EVar "clocs")) (EVar "vs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EVar "fieldTys")))))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeCtorBinders" (PVar "bs")) (rf "newtypeOrigin" (PVar "o")) (rf "newtypeNameLoc" (PVar "nloc"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EBinOp "++" (EVar "ks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EVar "Some") (EApp (EVar "snd") (EVar "b"))))) (EVar "bs"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "fty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "fty"))))))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o")) (rf "tyAliasNameLoc" (PVar "nloc"))) false)) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabels") (EVar "mctx")) (EVar "ks"))) (DoExpr (EApp (EApp (EApp (EVar "checkAliasPatternSlots") (EVar "mctx")) (EApp (EApp (EVar "zipParamKinds") (EVar "ps")) (EVar "ks"))) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKinds") (EVar "mctx")) (EVar "n")) (EVar "nloc")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "ps"))) (EVar "nloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs"))))))) (clause ((PRec "DInterface" ((rf "name" None) (rf "typarams" None) (rf "typaramKinds" None) (rf "supers" None) (rf "methods" None) (rf "ifaceOrigin" (PVar "o"))) true)) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "checkIfaceHeadKinds") (EVar "mctx")) (EVar "name")) (EVar "typarams")) (EApp (EApp (EVar "padAnns") (EVar "typarams")) (EVar "typaramKinds"))) (EVar "methods"))) (DoLet false false (PVar "declared") (EApp (EApp (EVar "zipL") (EVar "typarams")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkSuperKinds") (EVar "mctx")) (EVar "sc")) (EVar "prog")) (EVar "name")) (EVar "declared")) (EVar "methods")) (EVar "supers"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "IfaceMethod" PWild (PVar "mty") PWild (PVar "mloc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EVar "declared")) (EVar "mloc")) (EListLit (EVar "mty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EVar "declared")) (EVar "mloc")) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty")))))))) (EVar "methods"))))) (clause ((PCon "DTypeSig" PWild PWild (PVar "ty") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" (PVar "ty")) (rf "edLoc" (PVar "loc"))) false))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "reportMixedVariables") (EVar "mctx")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "reportWrittenKinds") (EVar "mctx")) (EVar "sc")) (EListLit)) (EApp (EVar "Some") (EVar "loc"))) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))))) (clause (PWild) (ELit LUnit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "checkAliasPatternSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "KindAnn")))) (TyFun (TyCon "Ty") (TyCon "Unit")))))
(DFunDef false "checkAliasPatternSlots" ((PVar "mctx") (PVar "params") (PVar "rhs")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pk")) (EMatch (EVar "pk") (arm (PTuple (PVar "p") (PCon "Some" (PCon "KindAuthority" (PVar "l") PWild (PCon "False") (PVar "loc")))) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "p")) (EVar "l"))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (ELit LUnit)) (EVar "params")))))
(DTypeSig false "checkAuthorityKindLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit"))))
(DFunDef false "checkAuthorityKindLabels" ((PVar "mctx") (PVar "anns")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "a")) (EMatch (EVar "a") (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "k"))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EVar "anns")))
(DTypeSig false "checkAuthorityKindLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindAnn") (TyCon "Unit"))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "mctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") (PVar "loc"))) (EMatch (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (arm (PCon "PUnit") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityAtomicLabelMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))))) (arm (PVar "top") () (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "not") (EApp (EVar "domainHasPatterns") (EVar "top")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EVar "patternDomainMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "Authority ")) (EVar "l")) (ELit (LString "*")))) (EVar "l"))) (ELit LUnit)))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "mctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkAuthorityKindLabel") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkAuthorityKindLabel" ((PVar "_mctx") PWild) (ELit LUnit))
(DTypeSig false "checkPhantomAuthorityExport" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "DataVis") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))))
(DFunDef false "checkPhantomAuthorityExport" ((PVar "mctx") (PVar "x0") (PVar "tyName") (PVar "xs0") (PVar "variants")) (ELetGroup ((lgb "go" (clause ((PCon "VisPublic") (PCons (PVar "p") (PVar "ps"))) (EBlock (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PTuple (PVar "v") (PVar "loc"))) (EBlock (DoLet false false (PVar "tys") (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "tys")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityPhantomExport")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "phantomExportMsg") (EVar "tyName")) (EApp (EVar "variantName") (EVar "v"))) (EVar "p")) (EApp (EApp (EVar "anyList") (EApp (EVar "joinsAuthority") (EVar "p"))) (EApp (EApp (EDictApp "flatMap") (EVar "writtenQualifiers")) (EVar "tys")))))))))) (ELit LUnit)) (EVar "variants"))) (DoExpr (EApp (EApp (EVar "go") (EVar "VisPublic")) (EVar "ps"))))) (clause (PWild PWild) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "x0")) (EVar "xs0"))))
(DTypeSig false "joinsAuthority" (TyFun (TyCon "String") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Bool"))))
(DFunDef false "joinsAuthority" ((PVar "p") (PTuple (PVar "terms") PWild)) (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EVar "terms")) (ELit (LInt 1))) (EApp (EApp (EVar "contains") (EVar "p")) (EApp (EVar "authTermNames") (EVar "terms")))))
(DTypeSig false "ctorsAt" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyTuple (TyCon "Variant") (TyApp (TyCon "Option") (TyCon "Loc"))))))))
(DFunDef false "ctorsAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "ctorsAt" ((PVar "tyLoc") (PCons (PVar "loc") (PVar "locs")) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "tyLoc"))) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "tyLoc")) (EVar "locs")) (EVar "vs"))))
(DFunDef false "ctorsAt" ((PVar "tyLoc") (PList) (PCons (PVar "v") (PVar "vs"))) (EBinOp "::" (ETuple (EVar "v") (EVar "tyLoc")) (EApp (EApp (EApp (EVar "ctorsAt") (EVar "tyLoc")) (EListLit)) (EVar "vs"))))
(DTypeSig false "authorityParamNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "authorityParamNames" ((PVar "params") (PVar "anns")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "pk")) (EMatch (EApp (EVar "snd") (EVar "pk")) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EListLit (EApp (EVar "fst") (EVar "pk")))) (arm PWild () (EListLit))))) (EApp (EApp (EVar "zipL") (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns")))))
(DTypeSig false "tyCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "tyCarries" ((PVar "mctx") (PVar "seen") (PVar "p") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "p"))) (clause ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EBinOp "||" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "ps")) (EApp (EApp (EVar "allList") (ELam ((PVar "q")) (EBinOp "==" (EApp (EVar "authTermNames") (EListLit (EVar "q"))) (EListLit (EVar "p"))))) (EVar "ps"))) (EApp (EVar "go") (EVar "t")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EVar "seen")) (EVar "p"))) (EVar "ts"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EApp (EVar "expandAliasHeadTy") (EVar "mctx")) (EVar "t")) (arm (PAs "e" (PCon "TyApp" PWild PWild)) () (EMatch (EApp (EVar "tyAppSpine") (EVar "e")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "argsCarry") (EVar "mctx")) (EVar "seen")) (EVar "p")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (ELit (LInt 0))) (EVar "args"))) (arm PWild () (EVar "False")))) (arm (PVar "expanded") () (EApp (EVar "go") (EVar "expanded"))))) (clause ((POr (PRec "TyCon" () false) (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "argsCarry" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "String") (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "argsCarry" ((PVar "mctx") (PVar "seen") (PVar "p") (PVar "key") (PVar "i0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "False")) (clause ((PVar "i") (PCons (PVar "arg") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "paramCarries") (EVar "mctx")) (EVar "seen")) (EVar "key")) (EVar "i")) (EApp (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EVar "seen")) (EVar "p")) (EVar "arg"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "xs0"))))
(DTypeSig false "paramCarries" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "TabKey")) (TyFun (TyCon "TabKey") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "paramCarries" ((PVar "mctx") (PVar "seen") (PVar "key") (PVar "i")) (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "tabKeyEq") (EVar "k")) (EVar "key")))) (EVar "seen")) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupTab") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "crossRun") "universeDataCtors") "value")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PTuple (PCon "VisPublic") (PVar "params") (PVar "variants"))) () (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "params")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "q")) () (EApp (EApp (EVar "allList") (ELam ((PVar "v")) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyCarries") (EVar "mctx")) (EBinOp "::" (EVar "key") (EVar "seen"))) (EVar "q"))) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v")))))) (EVar "variants"))))) (arm (PCon "Some" PWild) () (EVar "True"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "checkHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))))
(DFunDef false "checkHeadKinds" ((PVar "mctx") (PVar "name") (PVar "nameLoc") (PVar "params") (PVar "anns") (PVar "fieldTys")) (EBlock (DoLet false false (PVar "rowNames") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "effTailNames")) (EVar "fieldTys")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rowArgNames") (EVar "mctx"))) (EVar "fieldTys"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkHeadKindsGo") (EVar "mctx")) (EVar "name")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLocList") (EVar "fieldTys"))) (EVar "nameLoc"))) (EVar "rowNames")) (EVar "fieldTys")) (EVar "params")) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))))
(DTypeSig false "checkHeadKindsGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyCon "Unit")))))))))
(DFunDef false "checkHeadKindsGo" ((PVar "mctx") (PVar "name") (PVar "loc") (PVar "rowNames") (PVar "fieldTys") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EBlock (DoExpr (EMatch (EVar "a") (arm (PCon "None") () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "unannotatedRowParamMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindEffect")) () (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "fieldTys")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "effectParamAsTypeMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PAs "k" (PCon "KindArrow" PWild PWild))) () (EIf (EApp (EVar "kindAnnHasEffect") (EVar "k")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "effectArrowOnDataHeadMsg") (EVar "name")) (EVar "p")) (EVar "k"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindType")) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "typeParamAsRowMsg") (EVar "name")) (EVar "p"))) (ELit LUnit))) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EIf (EApp (EApp (EVar "contains") (EVar "p")) (EVar "rowNames")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityParamAsRowMsg") (EVar "name")) (EVar "p"))) (EIf (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EListLit)) (EVar "p"))) (EVar "fieldTys")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "authorityParamAsTypeMsg") (EVar "name")) (EVar "p"))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns"))))) (clause (PWild (PList)) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "tyVarTypeOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "tyVarTypeOcc" ((PVar "mctx") (PVar "scope") (PVar "p") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyVar" (PVar "n"))) (EBinOp "==" (EVar "n") (EVar "p"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyRow" PWild PWild PWild)) (EVar "False")) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p"))) (EVar "ts"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "occursIn") (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EBinOp "||" (EBinOp "==" (EVar "h") (EVar "p")) (EApp (EApp (EVar "occursIn") (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "go") (EVar "hd")) (EApp (EApp (EVar "occursIn") (EVar "None")) (EVar "args")))))) (clause ((POr (PRec "TyCon" () false) (PCon "TyAuth" PWild PWild))) (EVar "False"))) (lgb "occursIn" (clause ((PVar "kinds") (PVar "args")) (EMatch (EVar "kinds") (arm (PCon "Some" (PVar "ks")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "ks"))))) (EApp (EApp (EApp (EApp (EApp (EVar "tyVarTypeOccSlots") (EVar "mctx")) (EVar "scope")) (EVar "p")) (EVar "ks")) (EVar "args"))) (arm PWild () (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p"))) (EVar "args"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "tyVarTypeOccSlots" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "tyVarTypeOccSlots" ((PVar "mctx") (PVar "scope") (PVar "p") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyVar" PWild) (PVar "ts"))) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts"))) (clause ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyVar" PWild) (PVar "ts"))) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts"))) (clause ((PCons PWild (PVar "ks")) (PCons (PVar "t") (PVar "ts"))) (EBinOp "||" (EApp (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "p")) (EVar "t")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "ts")))) (clause (PWild PWild) (EVar "False")))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "reportMixedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))))
(DFunDef false "reportMixedVariables" ((PVar "mctx") (PVar "declared") (PVar "site") (PVar "tys")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "qualifiedKindScope") (EVar "mctx"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "k"))) (ETuple (EVar "n") (EApp (EVar "kindParams") (EVar "k"))))) (EVar "declared"))) (EVar "tys"))) (DoLet false false (PVar "written") (EBinOp "++" (EVar "tys") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintArgs"))) (EApp (EApp (EDictApp "flatMap") (EVar "sigConstraintsOf")) (EVar "tys"))))) (DoLet false true (PVar "isType") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "declared")) (arm (PCon "Some" (PCon "KType")) () (EVar "True")) (arm PWild () (EApp (EApp (EVar "anyList") (EApp (EApp (EApp (EVar "tyVarTypeOcc") (EVar "mctx")) (EVar "scope")) (EVar "n"))) (EVar "written")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "n")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (EApp (EVar "writtenTypeSpan") (EVar "site"))) (EVar "tys"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "mixedVariableMsg") (EVar "n"))))) (EApp (EApp (EVar "filterList") (EVar "isType")) (EApp (EVar "dedup") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "t")) (EBinOp "++" (EApp (EVar "effTailNames") (EVar "t")) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "t"))))) (EVar "tys"))))))))
(DTypeSig false "checkIfaceHeadKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyCon "Unit")))))))
(DFunDef false "checkIfaceHeadKinds" ((PVar "mctx") (PVar "name") (PVar "xs0") (PVar "xs1") (PVar "methods")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EBlock (DoLet false false (PVar "inferred") (EApp (EApp (EVar "ifaceParamKindsOf") (EVar "p")) (EVar "methods"))) (DoLet false false (PVar "loc") (EApp (EVar "firstIfaceMethodLoc") (EVar "methods"))) (DoExpr (EMatch (EVar "a") (arm (PCon "Some" (PAs "k" (PCon "KindArrow" PWild PWild))) () (EBlock (DoLet false false (PVar "want") (EApp (EApp (EVar "kindAnnSlots") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "k"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "inferred")) (EBinOp "==" (EApp (EVar "listLen") (EVar "inferred")) (EApp (EVar "listLen") (EVar "want")))) (EApp (EApp (EVar "anyRowDeclaredType") (EVar "inferred")) (EVar "want"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "ifaceSlotDeclaredTypeMsg") (EVar "name")) (EVar "p")) (EVar "k"))) (ELit LUnit))))) (arm (PCon "Some" (PCon "KindEffect")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "ifaceParamEffectKindMsg") (EVar "name")) (EVar "p")))) (arm (PCon "Some" (PCon "KindAuthority" PWild PWild PWild PWild)) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EApp (EVar "ifaceParamAuthorityKindMsg") (EVar "name")) (EVar "p")))) (arm PWild () (EIf (EApp (EVar "anyKRow") (EVar "inferred")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EVar "unannotatedGradedParamMsg") (EVar "name")) (EVar "p")) (EVar "inferred"))) (ELit LUnit))))) (DoExpr (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns"))))) (clause (PWild (PList)) (ELit LUnit)))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "anyRowDeclaredType" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "anyRowDeclaredType" ((PCons (PCon "KRow") PWild) (PCons (PCon "KType") PWild)) (EVar "True"))
(DFunDef false "anyRowDeclaredType" ((PCons PWild (PVar "gs")) (PCons PWild (PVar "ws"))) (EApp (EApp (EVar "anyRowDeclaredType") (EVar "gs")) (EVar "ws")))
(DFunDef false "anyRowDeclaredType" (PWild PWild) (EVar "False"))
(DTypeSig false "firstIfaceMethodLoc" (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "firstIfaceMethodLoc" ((PList)) (EVar "None"))
(DFunDef false "firstIfaceMethodLoc" ((PCons (PCon "IfaceMethod" PWild (PVar "mty") PWild (PVar "nameLoc")) PWild)) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "mty"))) (EVar "nameLoc")))
(DTypeSig false "checkSuperKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyCon "Unit")))))))))
(DFunDef false "checkSuperKinds" ((PVar "mctx") (PVar "sc") (PVar "prog") (PVar "name") (PVar "own") (PVar "methods") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PRec "Super" ((rf "superHead" (PVar "sh")) (rf "superParams" (PVar "sps")) (rf "superOrigin" (PVar "so")) (rf "superLoc" (PVar "loc"))) false) (PVar "rest"))) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportIfaceArity") (EVar "mctx")) (EVar "sc")) (EVar "so")) (EVar "sh")) (EVar "loc")) (EApp (EVar "listLen") (EVar "sps")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "kindsAgree") (EVar "so")) (EVar "sh")) (EVar "sps")))) (EApp (EApp (EVar "declaresIface") (EVar "prog")) (EVar "sh"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "firstIfaceMethodLoc") (EVar "methods"))) (EApp (EApp (EVar "requiresKindMsg") (EVar "name")) (EVar "sh"))) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "rest")))))) (lgb "kindsAgree" (clause ((PVar "so") (PVar "sh") (PVar "sps")) (EBlock (DoLet false false (PVar "subKinds") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "own"))))) (EVar "sps"))) (DoLet false false (PVar "superKinds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "so")) (EVar "sh")))) (DoExpr (EApp (EApp (EVar "allList") (ELam ((PVar "pair")) (EApp (EApp (EVar "kindEq") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zipL") (EVar "subKinds")) (EVar "superKinds")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "declaresIface" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "declaresIface" ((PList) PWild) (EVar "False"))
(DFunDef false "declaresIface" ((PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "declaresIface") (EBinOp "::" (EVar "d") (EVar "rest"))) (EVar "n")))
(DFunDef false "declaresIface" ((PCons (PRec "DInterface" ((rf "name" None)) true) (PVar "rest")) (PVar "n")) (EBinOp "||" (EBinOp "==" (EVar "name") (EVar "n")) (EApp (EApp (EVar "declaresIface") (EVar "rest")) (EVar "n"))))
(DFunDef false "declaresIface" ((PCons PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "declaresIface") (EVar "rest")) (EVar "n")))
(DTypeSig false "checkEffectParamsTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") (PVar "d")) (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkAuthorityBinder") (EApp (EApp (EVar "mctxAtIfSome") (EApp (EVar "firstTyLoc") (EVar "a"))) (EVar "mctx"))) (EVar "n")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkBinderDomain") (EVar "mctx")) (EVar "n")) (EVar "a")) (EVar "d"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "b")))))
(DFunDef false "checkEffectParamsTy" ((PVar "_mctx") (PCon "TyAuth" PWild PWild)) (ELit LUnit))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EVar "ts")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyEffect" (PVar "labels") PWild (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyRow" (PVar "labels") PWild PWild)) (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "mctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t")))
(DFunDef false "checkEffectParamsTy" ((PVar "_mctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild))) (ELit LUnit))
(DTypeSig false "checkExternAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffAtomTy") (TyCon "Unit"))))
(DFunDef false "checkExternAtom" ((PVar "mctx") (PVar "a")) (EIf (EApp (EVar "writesIo") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TFfiIoRow")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "a") "eatLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (ELit (LString "an `extern` may not write `IO` in its type: `IO` is shorthand for the labels the target grants, and an extern's row states what its host function performs; write those labels"))) (ELit LUnit)))
(DTypeSig false "writesIo" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "writesIo" ((PVar "a")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (ELit (LString "IO"))))
(DTypeSig false "aliasedAtomsOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "EffAtomTy")))))
(DFunDef false "aliasedAtomsOf" ((PVar "mctx") (PVar "head")) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "head")) (arm (PCon "Some" (PTuple PWild (PVar "rhs"))) () (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "rhs")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "rhs"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "typeHeadsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "TabKey"))))
(DFunDef false "typeHeadsOf" ((PVar "t")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "o"))) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))) (EApp (EVar "writtenHeads") (EVar "t"))))
(DTypeSig false "writtenAtomsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "a")) (EApp (EVar "writtenAtomsOf") (EVar "b"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenAtomsOf") (EVar "a")) (EApp (EVar "writtenAtomsOf") (EVar "b"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "writtenAtomsOf")) (EVar "ts")))
(DFunDef false "writtenAtomsOf" ((PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EVar "atoms") (EApp (EVar "writtenAtomsOf") (EVar "t"))))
(DFunDef false "writtenAtomsOf" ((PCon "TyRow" (PVar "atoms") PWild PWild)) (EVar "atoms"))
(DFunDef false "writtenAtomsOf" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "writtenAtomsOf") (EVar "t")))
(DFunDef false "writtenAtomsOf" ((POr (PCon "TyAuth" PWild PWild) (PRec "TyCon" () false) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "checkEffectParamsTys" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit"))))
(DFunDef false "checkEffectParamsTys" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEffectParamsTys" ((PVar "mctx") (PCons (PVar "t") (PVar "ts"))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectParamsTy") (EVar "mctx")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "checkEffectParamsTys") (EVar "mctx")) (EVar "ts")))))
(DTypeSig false "checkEffectAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkEffectAtoms" ((PVar "mctx") (PVar "atoms")) (EIf (EApp (EApp (EDictApp "any") (EVar "writesParam")) (EVar "atoms")) (EBlock (DoExpr (EApp (EApp (EVar "checkEachEffectAtom") (EVar "mctx")) (EVar "atoms"))) (DoExpr (EApp (EApp (EVar "checkWrittenElementCap") (EVar "mctx")) (EVar "atoms")))) (ELit LUnit)))
(DTypeSig false "writesParam" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "writesParam" ((PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "writtenRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "EffRow"))))))
(DFunDef false "writtenRowE" ((PVar "mctx") (PVar "etbl") (PVar "labels") (PVar "tail")) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EVar "EffRow") (EApp (EApp (EApp (EVar "atomsOfWrittenIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "etbl")) (EVar "labels"))) (EApp (EApp (EApp (EVar "tailCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "etbl")) (EVar "tail"))))))
(DTypeSig false "checkEachEffectAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkEachEffectAtom" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkEachEffectAtom" ((PVar "mctx") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPTop") () (ELit LUnit)) (arm (PVar "p") () (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "checkOneEffectParam") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "a") "eatLoc")) (EVar "mctx"))) (EVar "l")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "checkEachEffectAtom") (EVar "mctx")) (EVar "rest")))))
(DTypeSig false "checkWrittenElementCap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Unit"))))
(DFunDef false "checkWrittenElementCap" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "checkWrittenElementCap" ((PVar "mctx") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin"))) (DoLet false true (PVar "onLabel") (ELam ((PVar "b")) (EBinOp "==" (EApp (EVar "labelKey") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "b") "eatLabel")) (EFieldAccess (EVar "b") "eatOrigin"))) (EApp (EVar "labelKey") (EVar "l"))))) (DoLet false false (PVar "same") (EApp (EApp (EVar "filterList") (EVar "onLabel")) (EVar "rest"))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "onLabel") (EVar "b"))))) (EVar "rest"))) (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (DoExpr (EMatch (EApp (EVar "writtenSetProblem") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "writtenElement") (EVar "top"))) (EBinOp "::" (EVar "a") (EVar "same")))) (arm (PCon "Some" (PVar "why")) () (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EFieldAccess (EVar "a") "eatLoc")) (EVar "l")) (EVar "why"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "checkWrittenElementCap") (EVar "mctx")) (EVar "others")))))
(DTypeSig false "writtenElement" (TyFun (TyCon "Param") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "writtenElement" ((PVar "top") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" PWild) () (EListLit)) (arm (PCon "EPProduct" (PVar "axes")) ((GBool (EApp (EVar "axisNamesArgument") (EVar "axes")))) (EListLit (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "EPProduct") (EApp (EApp (EVar "filterList") (ELam ((PVar "ax")) (EApp (EVar "not") (EApp (EVar "isEPName") (EApp (EVar "snd") (EVar "ax")))))) (EVar "axes")))))) (arm (PVar "p") () (EListLit (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "p"))))))
(DTypeSig false "checkOneEffectParam" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyCon "Unit"))))))
(DFunDef false "checkOneEffectParam" ((PVar "mctx") (PVar "l") (PVar "top") (PVar "p")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "why")) (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EVar "None")) (EVar "l")) (EVar "why")))) (ELit LUnit)) (EBinOp "++" (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "l")) (EVar "top")) (EVar "p")) (EApp (EApp (EVar "wildcardProblems") (EVar "top")) (EVar "p")))))
(DTypeSig false "pushEffectParamError" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "EffLabel") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushEffectParamError" ((PVar "mctx") (PVar "loc") (PVar "label") (PVar "why")) (EBlock (DoLet false false (PVar "help") (EIf (EApp (EVar "standsForHostLabel") (EVar "label")) (EApp (EVar "hostLabelHiddenHelp") (EApp (EVar "effLabelName") (EVar "label"))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc")) (EApp (EApp (EApp (EVar "effectParamMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "label")) (EVar "why"))) (EVar "help")))))
(DTypeSig false "checkAuthorityBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "checkAuthorityBinder" ((PVar "mctx") (PVar "n") (PVar "a") (PVar "rest")) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "n")))) (EApp (EApp (EVar "authorityUsesOf") (EVar "mctx")) (EVar "rest"))) (arm (PList) () (ELit LUnit)) (arm (PCons (PTuple PWild (PVar "top")) (PVar "others")) () (EIf (EApp (EVar "isBinderTy") (EVar "a")) (ELit LUnit) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "binderTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a"))))))))
(DTypeSig false "checkBinderDomain" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Unit"))))))
(DFunDef false "checkBinderDomain" ((PVar "_mctx") PWild PWild (PCon "None")) (ELit LUnit))
(DFunDef false "checkBinderDomain" ((PVar "outer") (PVar "n") (PVar "a") (PCon "Some" (PVar "l"))) (EBlock (DoLet false false (PVar "mctx") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "l") "eatLoc")) (EVar "outer"))) (DoLet false false (PVar "label") (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (DoExpr (EIf (EApp (EVar "isBinderTy") (EVar "a")) (EMatch (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "label")) (arm (PCon "PUnit") () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectParam")) (EApp (EApp (EApp (EVar "effectParamMsg") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "label")) (EApp (EVar "atomicLabelParamText") (EVar "label"))))) (arm (PVar "top") () (EIf (EBinOp "&&" (EFieldAccess (EVar "l") "eatPattern") (EApp (EVar "not") (EApp (EVar "domainHasPatterns") (EVar "top")))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EApp (EVar "patternDomainMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EFieldAccess (EVar "l") "eatLabel")) (ELit (LString "*")))) (EFieldAccess (EVar "l") "eatLabel"))) (ELit LUnit)))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "binderDomainTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a"))))))))
(DTypeSig true "checkBinderDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkBinderDomains" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "domains") (EApp (EVar "namedArgDomains") (EVar "ty"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "n") (PVar "a"))) (EApp (EApp (EApp (EApp (EVar "checkBinderDomain") (EVar "mctx")) (EVar "n")) (EVar "a")) (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")))))) (EApp (EVar "namedArgTypes") (EVar "ty"))))))
(DTypeSig false "isStringTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isStringTy" ((PRec "TyCon" ((rf "tyConName" (PVar "n"))) false)) (EBinOp "==" (EVar "n") (ELit (LString "String"))))
(DFunDef false "isStringTy" (PWild) (EVar "False"))
(DTypeSig false "binderBoundOf" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "EffParamTy")))))
(DFunDef false "binderBoundOf" ((PCon "TyQual" (PVar "t") (PVar "ps") PWild)) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isStringTy") (EVar "t")) (EApp (EVar "isNonEmptyL") (EVar "ps"))) (EApp (EApp (EVar "allList") (EVar "namesNoArgument")) (EVar "ps"))) (EApp (EVar "Some") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "binderBoundOf" (PWild) (EVar "None"))
(DTypeSig false "isBinderTy" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isBinderTy" ((PVar "a")) (EBinOp "||" (EApp (EVar "isStringTy") (EVar "a")) (EApp (EVar "isSome") (EApp (EVar "binderBoundOf") (EVar "a")))))
(DTypeSig true "writtenBinderBounds" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "Param") (TyCon "Authority"))))))))
(DFunDef false "writtenBinderBounds" ((PVar "gctx") (PVar "spine") (PVar "named")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "n") (PVar "a"))) (EMatch (EApp (EVar "binderBoundOf") (EVar "a")) (arm (PCon "Some" (PVar "lits")) ((GBool (EApp (EApp (EVar "contains") (EVar "n")) (EVar "named")))) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EVar "literalsAuthority") (EVar "gctx")) (EVar "lits"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "namedArgTypes") (EVar "spine"))))
(DTypeSig false "literalsAuthority" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyTuple (TyCon "Param") (TyCon "Authority")))))
(DFunDef false "literalsAuthority" ((PVar "gctx") (PVar "lits")) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EApp (EApp (EVar "labelledTops") (EVar "gctx")) (EVar "lits"))) (EVar "lits"))) (DoExpr (ETuple (EVar "top") (EApp (EVar "authJoinAll") (EApp (EApp (EVar "heldLiterals") (EVar "top")) (EVar "lits")))))))
(DTypeSig false "heldLiterals" (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "heldLiterals" ((PVar "top") (PVar "lits")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EApp (EVar "unlabelledTerm") (EVar "p")))))) (EVar "lits")))
(DTypeSig false "sameDomainTop" (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "Bool"))))
(DFunDef false "sameDomainTop" ((PVar "p") (PVar "q")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q")))))
(DTypeSig false "sigVarsWithRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsWithRows" ((PVar "rows") (PVar "sv")) (EVariantUpdate "SigVars" (EVar "sv") ((fa "svRows" (EBinOp "++" (EVar "rows") (EFieldAccess (EVar "sv") "svRows"))))))
(DTypeSig true "sigVarsWithAuths" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))) (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsWithAuths" ((PVar "auths") (PVar "sv")) (EVariantUpdate "SigVars" (EVar "sv") ((fa "svAuths" (EBinOp "++" (EVar "auths") (EFieldAccess (EVar "sv") "svAuths"))))))
(DTypeSig false "sigVarsUnion" (TyFun (TyCon "SigVars") (TyFun (TyCon "SigVars") (TyCon "SigVars"))))
(DFunDef false "sigVarsUnion" ((PVar "inner") (PVar "outer")) (ERecordCreate "SigVars" ((fa "svRows" (EBinOp "++" (EFieldAccess (EVar "inner") "svRows") (EFieldAccess (EVar "outer") "svRows"))) (fa "svAuths" (EBinOp "++" (EFieldAccess (EVar "inner") "svAuths") (EFieldAccess (EVar "outer") "svAuths"))) (fa "svKinds" (EFieldAccess (EVar "inner") "svKinds")) (fa "svAlias" (EFieldAccess (EVar "inner") "svAlias")))))
(DTypeSig true "reportBinderDomains" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyCon "Unit")))))
(DFunDef false "reportBinderDomains" ((PVar "mctx") (PVar "ty") (PVar "uses")) (EApp (EApp (EDictApp "each") (ELam ((PVar "u")) (EBlock (DoLet false false (PVar "clashes") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EApp (EVar "fst") (EVar "u"))) (EApp (EVar "not") (EApp (EApp (EVar "sameDomainTop") (EApp (EVar "snd") (EVar "u"))) (EApp (EVar "snd") (EVar "v"))))))) (EVar "uses"))) (DoExpr (EMatch (EVar "clashes") (arm (PCons (PVar "v") PWild) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EApp (EVar "domainClashMsg") (EApp (EVar "fst") (EVar "u"))) (EApp (EVar "snd") (EVar "u"))) (EApp (EVar "snd") (EVar "v"))))) (arm (PList) () (ELit LUnit))))))) (EVar "uses")))
(DTypeSig false "domainClashMsg" (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "Param") (TyCon "String")))))
(DFunDef false "domainClashMsg" ((PVar "n") (PVar "p") (PVar "q")) (EIf (EBinOp "/=" (EApp (EVar "domainKey") (EVar "p")) (EApp (EVar "domainKey") (EVar "q"))) (EApp (EVar "binderDomainMsg") (EVar "n")) (EIf (EBinOp "<" (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q"))) (EApp (EApp (EVar "binderOrderMsg") (EVar "n")) (ETuple (EApp (EVar "orderKey") (EVar "p")) (EApp (EVar "orderKey") (EVar "q")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "binderOrderMsg") (EVar "n")) (ETuple (EApp (EVar "orderKey") (EVar "q")) (EApp (EVar "orderKey") (EVar "p")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "authorityBinderBound" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "authorityBinderBound" ((PVar "named") (PVar "authNames") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EApp (EVar "isBinderTy") (EVar "a"))) (arm (PCon "None") () (EApp (EApp (EVar "contains") (EVar "n")) (EVar "authNames")))))
(DTypeSig true "reportUnboundAuthorityNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "SigVars") (TyCon "Unit")))))
(DFunDef false "reportUnboundAuthorityNames" ((PVar "mctx") (PVar "ty") (PVar "sv")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "binderNoDomainMsg")) (EVar "mctx")) (EVar "ty")) (EApp (EVar "authBinderDomain") (EVar "sv"))) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))))
(DTypeSig false "authBinderDomain" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param")))))
(DFunDef false "authBinderDomain" ((PVar "sv") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (EApp (EVar "authvarDomain") (EVar "cell")))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "sv") "svAuths"))))
(DTypeSig false "reportUnboundAuthorityNamesAs" (TyFun (TyFun (TyCon "String") (TyCon "String")) (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit")))))))
(DFunDef false "reportUnboundAuthorityNamesAs" ((PVar "unboundArgument") (PVar "mctx") (PVar "ty") (PVar "domainOf") (PVar "written")) (EBlock (DoLet false false (PVar "named") (EApp (EVar "namedArgTypes") (EVar "ty"))) (DoLet false false (PVar "domains") (EApp (EVar "namedArgDomains") (EVar "ty"))) (DoLet false false (PVar "nested") (EApp (EVar "argumentNamesWithin") (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "use")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "fst") (EVar "use"))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "use"))) (EApp (EVar "firstTyLoc") (EVar "ty")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EVar "domainOf") (EVar "n"))) (ELit LUnit) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EIf (EBinOp "&&" (EApp (EVar "isBinderTy") (EVar "a")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "namesAtomicDomain") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "domains")) (EVar "n")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EVar "loc")) (EApp (EVar "unboundArgument") (EVar "n"))) (ELit LUnit))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EVar "nested")) (EApp (EVar "nestedBinderMsg") (EVar "n")) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))))))))) (ELit LUnit)) (EApp (EApp (EVar "dedupLocated") (EVar "written")) (EListLit)))) (DoLet false false (PVar "qualifiers") (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (ETuple (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q"))) (EApp (EVar "snd") (EVar "q"))))) (EApp (EVar "writtenQualifiers") (EVar "ty")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "q")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "named")) (arm (PCon "Some" (PVar "a")) () (EIf (EApp (EVar "isBinderTy") (EVar "a")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityBinder")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "q"))) (EApp (EVar "firstTyLoc") (EVar "ty")))) (EApp (EApp (EVar "qualifierBinderTypeMsg") (EVar "n")) (EApp (EVar "ppTy") (EVar "a")))))) (arm (PCon "None") () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "fst") (EVar "q"))))) (ELit LUnit)) (EVar "qualifiers"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "loc") (PVar "why"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityDomain")) (EVar "loc")) (EVar "why")))) (EApp (EApp (EVar "joinDomainProblems") (EVar "domainOf")) (EVar "ty"))))))
(DTypeSig false "joinDomainProblems" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String"))))))
(DFunDef false "joinDomainProblems" ((PVar "domainOf") (PVar "t")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "q")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EApp (EVar "fst") (EVar "q")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "domainOf")) (EVar "names")) (arm (PCons (PVar "top") (PVar "rest")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "allList") (EApp (EVar "sameDomainTop") (EVar "top"))) (EVar "rest"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "orElseLoc") (EApp (EVar "snd") (EVar "q"))) (EApp (EVar "firstTyLoc") (EVar "t"))) (EApp (EVar "joinDomainMsg") (EVar "names"))))) (arm PWild () (EVar "None"))))))) (EApp (EVar "writtenQualifiers") (EVar "t"))))
(DTypeSig false "dedupLocated" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "dedupLocated" ((PList) (PVar "acc")) (EApp (EVar "reverseL") (EVar "acc")))
(DFunDef false "dedupLocated" ((PCons (PTuple (PVar "n") (PVar "l")) (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "acc"))) (EApp (EApp (EVar "dedupLocated") (EVar "rest")) (EVar "acc")) (EApp (EApp (EVar "dedupLocated") (EVar "rest")) (EBinOp "::" (ETuple (EVar "n") (EVar "l")) (EVar "acc")))))
(DTypeSig false "writtenQualifiers" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "writtenQualifiers" ((PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBinOp "::" (ETuple (EVar "ps") (EVar "l")) (EApp (EVar "writtenQualifiers") (EVar "t"))))
(DFunDef false "writtenQualifiers" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenQualifiers") (EVar "a")) (EApp (EVar "writtenQualifiers") (EVar "b"))))
(DFunDef false "writtenQualifiers" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenQualifiers") (EVar "a")) (EApp (EVar "writtenQualifiers") (EVar "b"))))
(DFunDef false "writtenQualifiers" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "writtenQualifiers")) (EVar "ts")))
(DFunDef false "writtenQualifiers" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenQualifiers") (EVar "t")))
(DFunDef false "writtenQualifiers" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "authorityNamesWritten" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "l"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EVar "l")))) (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "atomAuthorityName") (EVar "gctx"))) (EVar "atoms")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "atomAuthorityName") (EVar "gctx"))) (EVar "atoms")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "b"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "b"))))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "authorityNamesWritten") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t")))
(DFunDef false "authorityNamesWritten" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "authorityNamesWritten") (EVar "gctx")) (EVar "t")))
(DFunDef false "authorityNamesWritten" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "atomAuthorityName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "atomAuthorityName" ((PVar "gctx") (PVar "a")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "b")) (EFieldAccess (EVar "a") "eatLoc")))) (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "a"))))
(DTypeSig false "namesAtomicDomain" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "namesAtomicDomain" ((PVar "gctx") (PVar "domains") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "domains")) (arm (PCon "Some" (PCon "Some" (PVar "l"))) () (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (arm (PCon "PUnit") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig false "argumentNamesWithin" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (EBinOp "::" (EVar "n") (EApp (EVar "argumentNamesWithin") (EVar "t"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "argumentNamesWithin") (EVar "a")) (EApp (EVar "argumentNamesWithin") (EVar "b"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "argumentNamesWithin") (EVar "a")) (EApp (EVar "argumentNamesWithin") (EVar "b"))))
(DFunDef false "argumentNamesWithin" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "argumentNamesWithin")) (EVar "ts")))
(DFunDef false "argumentNamesWithin" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "argumentNamesWithin") (EVar "t")))
(DFunDef false "argumentNamesWithin" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "namedArgTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty")))))
(DFunDef false "namedArgTypes" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "a")) (EApp (EVar "namedArgTypes") (EVar "b"))))
(DFunDef false "namedArgTypes" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgTypes") (EVar "b")))
(DFunDef false "namedArgTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgTypes") (EVar "t")))
(DFunDef false "namedArgTypes" (PWild) (EListLit))
(DTypeSig false "authorityUsesOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "authorityUsesOf" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "stated") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty")) (EApp (EApp (EVar "namedAtomBinders") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "ty")))) (DoLet false false (PVar "named") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "stated")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty"))))) (DoExpr (EBinOp "++" (EVar "stated") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PTuple (PVar "top") PWild))) (ETuple (EVar "n") (EVar "top")))) (EApp (EApp (EApp (EVar "writtenBinderBounds") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ty")) (EVar "named")))))))
(DTypeSig true "binderDomainsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyNamed" (PVar "n") (PVar "t") (PCon "Some" (PVar "l")))) (EBlock (DoLet false false (PVar "own") (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "l") "eatLabel")) (EFieldAccess (EVar "l") "eatOrigin"))) (arm (PCon "PUnit") () (EListLit)) (arm (PCon "PProduct" (PCons (PTuple PWild (PVar "axis")) PWild)) () (EListLit (ETuple (EVar "n") (EApp (EVar "subTopOf") (EVar "axis"))))) (arm (PVar "top") () (EListLit (ETuple (EVar "n") (EVar "top")))))) (DoExpr (EBinOp "++" (EVar "own") (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t"))))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyNamed" PWild (PVar "t") (PCon "None"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "b"))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "b"))))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "binderDomainsIn") (EVar "gctx"))) (EVar "ts")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "gctx") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "binderDomainsIn") (EVar "gctx")) (EVar "t")))
(DFunDef false "binderDomainsIn" ((PVar "_gctx") (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "authArgBindersIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "authArgBindersIn" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EApp (EVar "kauthArgVarNames") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "ty")))
(DTypeSig true "patternSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patternSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "patternArgVarNames")) (EVar "ty")))
(DTypeSig false "patternArgVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "patternArgVarNames" ((PCons (PCon "KAuth" PWild (PCon "True")) (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "patternArgVarNames" ((PCons (PCon "KAuth" PWild (PCon "True")) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EVar "authTermNames") (EVar "ps")) (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "patternArgVarNames" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "patternArgVarNames") (EVar "ks")) (EVar "as2")))
(DFunDef false "patternArgVarNames" (PWild PWild) (EListLit))
(DTypeSig false "kauthArgVarNames" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))))) (EApp (EVar "authTermNames") (EVar "ps"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyRow" (PList) (PVar "names") PWild) (PVar "as2"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "l"))))) (EVar "names")) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "kauthArgVarNames" ((PVar "gctx") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "kauthArgVarNames") (EVar "gctx")) (EVar "ks")) (EVar "as2")))
(DFunDef false "kauthArgVarNames" ((PVar "_gctx") PWild PWild) (EListLit))
(DTypeSig true "namedAtomBinders" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "namedAtomBinders" ((PVar "gctx") (PVar "ty")) (EApp (EApp (EVar "atomBindersIn") (EApp (EVar "namedAtomBinder") (EVar "gctx"))) (EVar "ty")))
(DTypeSig false "namedAtomBinder" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "namedAtomBinder" ((PVar "gctx") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "n")) () (EListLit (ETuple (EVar "n") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")))))) (arm PWild () (EApp (EApp (EVar "axisAtomBinders") (EVar "gctx")) (EVar "a")))))
(DTypeSig false "axisAtomBinders" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))))))
(DFunDef false "axisAtomBinders" ((PVar "gctx") (PVar "a")) (EMatch (ETuple (EFieldAccess (EVar "a") "eatParam") (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EFieldAccess (EVar "a") "eatLabel")) (EFieldAccess (EVar "a") "eatOrigin")))) (arm (PTuple (PCon "EPProduct" (PVar "axes")) (PCon "PProduct" (PVar "schema"))) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "ax")) (EMatch (ETuple (EApp (EVar "snd") (EVar "ax")) (EApp (EApp (EVar "lookupAxis") (EApp (EVar "fst") (EVar "ax"))) (EVar "schema"))) (arm (PTuple (PCon "EPName" (PVar "n")) (PCon "Some" (PVar "top"))) () (EListLit (ETuple (EVar "n") (EApp (EVar "subTopOf") (EVar "top"))))) (arm PWild () (EListLit))))) (EVar "axes"))) (arm PWild () (EListLit))))
(DTypeSig true "bindingForceFromAst" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "EffRow"))))))
(DFunDef false "bindingForceFromAst" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EApp (EApp (EApp (EApp (EVar "writtenBindingForce") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))
(DTypeSig true "writtenBindingForce" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "EffRow")))))))
(DFunDef false "writtenBindingForce" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "labels")) (EVar "tail")))) (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "underContext") (EVar "ty")))))
(DTypeSig false "underContext" (TyFun (TyCon "Ty") (TyCon "Ty")))
(DFunDef false "underContext" ((PCon "TyConstrained" PWild (PVar "ty"))) (EApp (EVar "underContext") (EVar "ty")))
(DFunDef false "underContext" ((PVar "ty")) (EVar "ty"))
(DTypeSig false "returnRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "EffRow") (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty")))))))
(DFunDef false "returnRowE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoLet false false (PVar "row") (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "labels")) (EVar "tail"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (ETuple (EVar "row") (EVar "etbl3") (EVar "tvs3") (EVar "under"))))) (arm (PCon "None") () (ETuple (EVar "pureRow") (EVar "etbl") (EVar "tvs") (EVar "ty")))))
(DTypeSig false "leadingRowE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String")) (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty"))))))))
(DFunDef false "leadingRowE" (PWild (PVar "etbl") (PVar "tvs") (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "inner"))) (EApp (EVar "Some") (ETuple (EVar "labels") (EVar "tail") (EVar "etbl") (EVar "tvs") (EVar "inner"))))
(DFunDef false "leadingRowE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EIf (EApp (EApp (EVar "leadsWithRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "aliasScopeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "etbl2") (PVar "tvs2") (PVar "rhs"))) () (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "rhs"))) (arm (PCon "None") () (EVar "None"))) (EVar "None")))
(DTypeSig false "leadsWithRow" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "leadsWithRow" (PWild (PCon "TyEffect" PWild PWild PWild)) (EVar "True"))
(DFunDef false "leadsWithRow" ((PVar "aliases") (PVar "ty")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "aliases") "atRowLed")) (EVar "False") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EVar "leadsWithRow") (EVar "aliases")) (EVar "rhs"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False")))))
(DTypeSig false "underRowsE" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty")))))))))
(DFunDef false "underRowsE" ((PVar "mctx") (PVar "outer") (PVar "outerTail") (PVar "etbl0") (PVar "tvs0") (PVar "ty0")) (ELetGroup ((lgb "go" (clause ((PVar "etbl") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "labels")) (EApp (EVar "isEmptyL") (EVar "tail")))) (EBlock (DoLet false false (PVar "place") (EApp (EApp (EVar "rowPlaceOf") (EVar "etbl")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "place") "rpLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "rowUnderRowMsg") (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl0")) (EVar "outer")) (EVar "outerTail"))) (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl2")) (EVar "labels")) (EVar "tail")))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))))) (arm (PCon "None") () (ETuple (EVar "etbl") (EVar "tvs") (EVar "ty"))))))) (EApp (EApp (EApp (EVar "go") (EVar "etbl0")) (EVar "tvs0")) (EVar "ty0"))))
(DTypeSig false "refuseStrayRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowPlace") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "refuseStrayRow" ((PVar "mctx") (PVar "place") (PVar "etbl") (PVar "labels") (PVar "tail")) (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "labels")) (EApp (EVar "isEmptyL") (EVar "tail")))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EFieldAccess (EVar "place") "rpLoc")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EVar "strayRowMsg") (EApp (EApp (EApp (EApp (EVar "shownRow") (EFieldAccess (EVar "place") "rpScope")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))) (ELit LUnit)))
(DData Private "RowPlace" () ((variant "RowPlace" (ConNamed (field "rpLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "rpScope" (TyApp (TyCon "Option") (TyCon "AliasUse")))))) ())
(DTypeSig false "rowPlaceOf" (TyFun (TyCon "SigVars") (TyFun (TyCon "Ty") (TyCon "RowPlace"))))
(DFunDef false "rowPlaceOf" ((PVar "etbl") (PVar "ty")) (EMatch (ETuple (EApp (EVar "rowSiteOf") (EVar "ty")) (EFieldAccess (EVar "etbl") "svAlias")) (arm (PTuple (PCon "None") (PCon "Some" (PVar "use"))) () (EApp (EVar "aliasPlace") (EVar "use"))) (arm (PTuple (PVar "loc") (PVar "scope")) () (ERecordCreate "RowPlace" ((fa "rpLoc" (EVar "loc")) (fa "rpScope" (EVar "scope")))))))
(DTypeSig false "aliasPlace" (TyFun (TyCon "AliasUse") (TyCon "RowPlace")))
(DFunDef false "aliasPlace" ((PVar "use")) (ERecordCreate "RowPlace" ((fa "rpLoc" (EFieldAccess (EVar "use") "auLoc")) (fa "rpScope" (EFieldAccess (EVar "use") "auWithin")))))
(DTypeSig false "shownRow" (TyFun (TyApp (TyCon "Option") (TyCon "AliasUse")) (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "ShownRow"))))))
(DFunDef false "shownRow" ((PVar "at") (PVar "etbl") (PVar "labels0") (PVar "tail0")) (ELetGroup ((lgb "depth" (clause () (EApp (EVar "aliasDepth") (EVar "at")))) (lgb "go" (clause (PWild (PAs "scope" (PCon "Some" (PVar "use"))) (PVar "labels") (PVar "tail")) (EIf (EBinOp ">" (EApp (EVar "aliasDepth") (EVar "scope")) (EVar "depth")) (EMatch (EApp (EVar "fst") (EApp (EApp (EApp (EVar "substRowTailsAt") (EFieldAccess (EVar "use") "auLabels")) (EFieldAccess (EVar "use") "auGiven")) (EApp (EApp (EApp (EVar "TyRow") (EVar "labels")) (EVar "tail")) (EVar "None")))) (arm (PCon "TyRow" (PVar "given") (PVar "names") PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EVar "Some") (EFieldAccess (EVar "use") "auName"))) (EFieldAccess (EVar "use") "auWithin")) (EVar "given")) (EVar "names"))) (arm PWild () (EApp (EApp (EApp (EVar "ShownRow") (EVar "labels")) (EVar "tail")) (EApp (EVar "Some") (EFieldAccess (EVar "use") "auName"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "brought") PWild (PVar "labels") (PVar "tail")) (EApp (EApp (EApp (EVar "ShownRow") (EVar "labels")) (EVar "tail")) (EVar "brought"))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (EFieldAccess (EVar "etbl") "svAlias")) (EVar "labels0")) (EVar "tail0"))))
(DTypeSig false "aliasDepth" (TyFun (TyApp (TyCon "Option") (TyCon "AliasUse")) (TyCon "Int")))
(DFunDef false "aliasDepth" ((PCon "None")) (ELit (LInt 0)))
(DFunDef false "aliasDepth" ((PCon "Some" (PVar "use"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "aliasDepth") (EFieldAccess (EVar "use") "auWithin"))))
(DTypeSig false "rowSiteOf" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "rowSiteOf" ((PAs "ty" (PCon "TyEffect" (PVar "atoms") PWild PWild))) (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "atoms"))) (EApp (EVar "firstTyLoc") (EVar "ty"))))
(DFunDef false "rowSiteOf" ((PVar "ty")) (EApp (EVar "firstTyLoc") (EVar "ty")))
(DTypeSig true "refuseBinderRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "refuseBinderRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "emptySigVars")) (EListLit)) (EApp (EVar "underContext") (EVar "ty"))) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl") PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EApp (EVar "rowPlaceOf") (EVar "emptySigVars")) (EVar "ty"))) (EVar "etbl")) (EVar "labels")) (EVar "tail"))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig false "refuseHeadRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "refuseHeadRow" ((PVar "mctx") (PVar "place") (PVar "near") (PVar "written")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "underContext") (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "emptySigVars")) (EListLit)) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl") PWild (PVar "inner"))) () (EMatch (EApp (EApp (EApp (EApp (EVar "shownRow") (EVar "None")) (EVar "etbl")) (EVar "labels")) (EVar "tail")) (arm (PCon "ShownRow" (PList) (PList) PWild) () (ELit LUnit)) (arm (PVar "shown") () (EBlock (DoLet false false (PVar "at") (EMatch (EVar "ty") (arm (PCon "TyEffect" PWild PWild PWild) () (EApp (EApp (EVar "orElseLoc") (EApp (EVar "firstTyLoc") (EVar "inner"))) (EApp (EApp (EVar "orElseLoc") (EVar "near")) (EApp (EVar "rowSiteOf") (EVar "ty"))))) (arm PWild () (EApp (EVar "firstTyLoc") (EVar "ty"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EApp (EApp (EVar "headRowMsg") (EVar "place")) (EVar "shown")))))))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "refuseImplHeadRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Unit")))))
(DFunDef false "refuseImplHeadRows" ((PVar "mctx") (PVar "near") (PVar "tys")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "an impl's head"))) (EVar "near"))) (EVar "tys")))
(DTypeSig false "refusePredicateRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "Ty") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyCon "Unit")))))
(DFunDef false "refusePredicateRows" ((PVar "mctx") (PVar "read") (PVar "cs")) (ELetGroup ((lgb "refuseArg" (clause ((PVar "near") (PVar "arg")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseHeadRow") (EVar "mctx")) (ELit (LString "a constraint's argument"))) (EVar "near")) (EVar "arg"))) (DoExpr (EApp (EVar "read") (EVar "arg"))))))) (EApp (EApp (EDictApp "each") (ELam ((PVar "c")) (EApp (EApp (EDictApp "each") (EApp (EVar "refuseArg") (EFieldAccess (EVar "c") "constraintLoc"))) (EFieldAccess (EVar "c") "constraintArgs")))) (EVar "cs"))))
(DTypeSig false "readForReports" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "readForReports" (PWild PWild PWild (PCon "TyVar" PWild)) (ELit LUnit))
(DFunDef false "readForReports" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "arg")) (EApp (EVar "reported") (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg"))))
(DTypeSig false "reported" (TyFun (TyCon "Mono") (TyCon "Unit")))
(DFunDef false "reported" (PWild) (ELit LUnit))
(DTypeSig false "refuseContextRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Unit"))))))
(DFunDef false "refuseContextRows" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyConstrained" (PVar "cs") (PVar "under"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refusePredicateRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "readForReports") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseContextRows") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "under")))))
(DFunDef false "refuseContextRows" (PWild PWild PWild PWild) (ELit LUnit))
(DTypeSig false "tailCell" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "tailCell" ((PVar "_gctx") PWild (PList)) (EVar "None"))
(DFunDef false "tailCell" ((PVar "_gctx") (PVar "etbl") (PList (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")))
(DFunDef false "tailCell" ((PVar "gctx") (PVar "etbl") (PVar "ns")) (EMatch (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")) (arm (PList) () (EVar "None")) (arm (PList (PVar "cell")) () (EApp (EVar "Some") (EVar "cell"))) (arm (PVar "cells") () (EApp (EVar "Some") (EApp (EApp (EVar "joinCellOf") (EVar "gctx")) (EVar "cells"))))))
(DTypeSig false "tailCellsOf" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "tailCellsOf" (PWild (PList)) (EListLit))
(DFunDef false "tailCellsOf" ((PVar "etbl") (PCons (PVar "n") (PVar "ns"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")) (arm (PCon "Some" (PVar "cell")) () (EBinOp "::" (EVar "cell") (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")))) (arm (PCon "None") () (EApp (EApp (EVar "tailCellsOf") (EVar "etbl")) (EVar "ns")))))
(DTypeSig true "fromAstType" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "fromAstType" ((PVar "mctx") (PVar "tvs") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "emptySigVars")) (EVar "tvs")) (EVar "ty")))
(DTypeSig true "fromAstTypeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstTypeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "written")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseContextRows") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "written"))) (DoLet false false (PVar "ty") (EApp (EVar "underContext") (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl3")) (EVar "tvs3")) (EVar "under"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")))))))
(DTypeSig false "fromAstPartE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "n")) (EVar "loc")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasPartE") (EVar "mctx")) (EVariantUpdate "SigVars" (EVar "etbl") ((fa "svAlias" (EApp (EVar "Some") (EVar "use")))))) (EVar "tvs")) (EVar "use")) (EVar "rhs"))))) (arm (PCon "Some" (PTuple (PVar "params") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAliasArity")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))))) (arm PWild () (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs")) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths"))) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOnceAt") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "None")) (EApp (EVar "authorityAsTypeMsg") (EVar "n"))) (ELit LUnit))) (DoExpr (EApp (EVar "TRigid") (EVar "n")))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") PWild PWild (PCon "TyAuth" (PVar "p") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EVar "loc")) (EApp (EVar "authorityTermAsTypeMsg") (EVar "p")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromAstTypeApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "loc")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fromAstTypeVarApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "h")) (EVar "args")) (EVar "a")) (EVar "b"))) (arm PWild () (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "domain") (EApp (EApp (EApp (EApp (EVar "fromAstDomainE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (DoLet false false (PTuple (PVar "row") (PVar "etbl2") (PVar "tvs2") (PVar "under")) (EApp (EApp (EApp (EApp (EVar "returnRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "TFun") (EVar "domain")) (EVar "row")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "under"))))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "tupleMono") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "ts"))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PAs "ty" (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "t")))) (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EApp (EVar "rowPlaceOf") (EVar "etbl")) (EVar "ty"))) (EVar "etbl")) (EVar "labels")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refusePredicateRows") (EVar "mctx")) (EApp (EApp (EApp (EVar "readForReports") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "cs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseBoundOffText") (EVar "mctx")) (EVar "t")) (EVar "ps")) (EVar "loc")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "qualifyByTerms") (EVar "mctx")) (EVar "etbl")) (EVar "ps")) (EVar "loc")) (EVar "inner")))))
(DFunDef false "fromAstPartE" ((PVar "mctx") (PVar "_etbl") (PVar "_tvs") (PCon "TyRow" (PVar "labels") (PVar "tail") (PVar "loc"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EApp (EApp (EVar "rowKindMismatchMsg") (EVar "labels")) (EVar "tail")))) (DoExpr (EApp (EVar "tconBuiltin") (ELit (LString "Unit"))))))
(DTypeSig false "fromAstDomainE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "fromAstDomainE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "TyNamed" (PVar "n") (PVar "t") PWild)) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t"))) (DoLet false true (PVar "own") (ELam ((PVar "lits")) (EApp (EVar "snd") (EApp (EApp (EVar "literalsAuthority") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lits"))))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (EApp (EVar "binderBoundOf") (EVar "t")) (EVar "written")) (arm (PTuple (PCon "Some" (PVar "cell")) (PCon "Some" (PVar "lits")) (PCon "TQual" (PVar "inner") PWild)) ((GBool (EApp (EApp (EVar "boundWithin") (EVar "cell")) (EApp (EVar "own") (EVar "lits"))))) (EApp (EApp (EVar "TQual") (EVar "inner")) (EApp (EVar "AVar") (EVar "cell")))) (arm PWild () (EApp (EApp (EApp (EVar "qualifyBy") (EVar "etbl")) (EVar "n")) (EVar "written")))))))
(DFunDef false "fromAstDomainE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "t")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "t")))
(DTypeSig false "refuseBoundOffText" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "refuseBoundOffText" ((PVar "mctx") (PVar "written") (PVar "ps") (PVar "loc") (PVar "inner")) (EIf (EBinOp "||" (EApp (EVar "isTextType") (EVar "inner")) (EApp (EVar "isTypeVariable") (EVar "inner"))) (ELit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpOncePerSite") (EVar "mctx")) (EVar "TAuthorityBinder")) (EVar "loc")) (EApp (EApp (EVar "boundOffTextMsg") (EVar "written")) (EVar "ps"))) (EApp (EVar "boundOffTextHelp") (EApp (EApp (EVar "boundOnLastText") (EVar "written")) (EVar "ps"))))))
(DTypeSig false "isTypeVariable" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "isTypeVariable" ((PVar "ty")) (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "boundOnLastText" (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "Option") (TyCon "Ty")))))
(DFunDef false "boundOnLastText" ((PCon "TyApp" (PVar "f") (PVar "x")) (PVar "ps")) (EIf (EApp (EVar "isStringTy") (EVar "x")) (EApp (EVar "Some") (EApp (EApp (EVar "TyApp") (EVar "f")) (EApp (EApp (EApp (EVar "TyQual") (EVar "x")) (EVar "ps")) (EVar "None")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "TyApp") (EVar "f"))) (EApp (EApp (EVar "boundOnLastText") (EVar "x")) (EVar "ps")))))
(DFunDef false "boundOnLastText" (PWild PWild) (EVar "None"))
(DTypeSig false "qualifyBy" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "qualifyBy" ((PVar "etbl") (PVar "n") (PVar "t")) (EApp (EApp (EApp (EVar "qualifyByAll") (EVar "etbl")) (EListLit (EVar "n"))) (EVar "t")))
(DTypeSig false "qualifyByTerms" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "qualifyByTerms" ((PVar "mctx") (PVar "etbl") (PVar "ps") (PVar "loc") (PVar "t")) (EBlock (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EVar "ps"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoExpr (EMatch (EVar "lits") (arm (PList) () (EApp (EApp (EApp (EVar "qualifyByAll") (EVar "etbl")) (EVar "names")) (EVar "t"))) (arm PWild () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")))) (EVar "names"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "listLen") (EVar "cells")) (EApp (EVar "listLen") (EVar "names"))) (EVar "t") (EBlock (DoLet false false (PVar "problems") (EApp (EApp (EApp (EVar "qualifierLiteralProblems") (EVar "mctx")) (EApp (EVar "authBinderDomain") (EVar "etbl"))) (EVar "ps"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectParam")) (EVar "loc"))) (EVar "problems"))) (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (EApp (EVar "authvarDomain") (EVar "cell")))) (EVar "cells")) (EApp (EApp (EVar "labelledTops") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "lits")))) (EVar "lits"))) (DoLet false false (PVar "held") (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "problems")) (EApp (EVar "isNonEmptyL") (EVar "cells"))) (EListLit) (EApp (EApp (EVar "heldLiterals") (EVar "top")) (EVar "lits")))) (DoExpr (EApp (EApp (EVar "TQual") (EVar "t")) (EApp (EVar "authJoinAll") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "AVar")) (EVar "cells")) (EVar "held"))))))))))))))
(DTypeSig false "qualifierTermProblems" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "qualifierTermProblems" ((PCons (PVar "n") PWild) (PVar "top") (PVar "lits")) (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "wrongShape") (EVar "top"))) (EVar "lits")) (EListLit (EApp (EApp (EVar "qualifierShapeMsg") (EVar "n")) (EApp (EVar "shapeOf") (EVar "top")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "qualifierTermProblems" (PWild (PVar "top") (PVar "lits")) (EApp (EApp (EApp (EVar "writtenTermProblems") (EApp (EApp (EVar "EffLabel") (ELit (LString "qualifier"))) (EVar "OriginUnresolved"))) (EVar "top")) (EVar "lits")))
(DTypeSig false "qualifierLiteralProblems" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "qualifierLiteralProblems" ((PVar "mctx") (PVar "domainOf") (PVar "ps")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false false (PVar "names") (EApp (EVar "authTermNames") (EVar "ps"))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filterMap") (EVar "domainOf")) (EVar "names"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "lits")) (EBinOp "/=" (EApp (EVar "listLen") (EVar "named")) (EApp (EVar "listLen") (EVar "names")))) (EListLit) (EBlock (DoLet false false (PVar "tops") (EBinOp "++" (EVar "named") (EApp (EApp (EVar "labelledTops") (EVar "gctx")) (EVar "lits")))) (DoLet false false (PVar "problems") (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "tops")) (EApp (EApp (EVar "anyList") (EVar "isEPProduct")) (EVar "lits"))) (EListLit (ELit (LString "a qualifier written as axes needs a binder that names its label; write `(p : String) -> <Web p> ... String @(p | Host=\"...\")`"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "qualifierDomainTop") (EVar "tops")) (EVar "lits"))) (DoExpr (EMatch (EBinOp "++" (EApp (EApp (EApp (EVar "unlabelledBeside") (EVar "named")) (EVar "top")) (EVar "lits")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "labelledProblems") (EVar "gctx")) (EVar "here")) (EVar "top"))) (EVar "lits"))) (arm (PList) () (EApp (EApp (EApp (EVar "qualifierTermProblems") (EVar "names")) (EVar "top")) (EApp (EApp (EMethodRef "map") (EVar "unlabelledTerm")) (EVar "lits")))) (arm (PVar "labelled") () (EVar "labelled"))))))) (DoLet false false (PVar "src") (EApp (EApp (EVar "qualifierSource") (EVar "escStr")) (EVar "ps"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "invalid authority in the qualifier `")) (EApp (EVar "$core.display") (EVar "src"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EVar "problems"))))))))
(DTypeSig false "labelledTops" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "Param")))))
(DFunDef false "labelledTops" ((PVar "gctx") (PVar "lits")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "p")) (EMatch (EVar "p") (arm (PCon "EPIn" (PVar "l") (PVar "o") PWild) () (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (arm (PCon "PUnit") () (EVar "None")) (arm (PVar "own") () (EApp (EVar "Some") (EVar "own"))))) (arm PWild () (EVar "None"))))) (EVar "lits")))
(DTypeSig false "labelledProblems" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Param") (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "labelledProblems" ((PVar "gctx") (PVar "here") (PVar "top") (PCon "EPIn" (PVar "l") (PVar "o") (PVar "s"))) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (DoLet false false (PVar "whose") (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "$sec$s") (EApp (EApp (EVar "hostNamesakeClause") (EVar "here")) (EVar "label")))))) (DoExpr (EMatch (EApp (EApp (EVar "dtopFor") (EVar "gctx")) (EVar "label")) (arm (PCon "PUnit") () (EApp (EVar "whose") (EListLit (EApp (EVar "atomicLabelParamText") (EVar "label"))))) (arm (PVar "own") () (EMatch (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "label")) (EVar "own")) (EApp (EVar "EPLit") (EVar "s"))) (arm (PList) () (EIf (EApp (EApp (EVar "sameDomainTop") (EVar "own")) (EVar "top")) (EListLit) (EListLit (EApp (EApp (EApp (EVar "qualifierLabelOrderMsg") (EVar "l")) (EVar "own")) (EVar "top"))))) (arm (PVar "problems") () (EApp (EVar "whose") (EVar "problems")))))))))
(DFunDef false "labelledProblems" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "writtenTermProblems" (TyFun (TyCon "EffLabel") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "writtenTermProblems" ((PVar "l") (PVar "top") (PVar "lits")) (EBlock (DoLet false false (PVar "each") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EBinOp "++" (EApp (EApp (EApp (EVar "effectParamProblems") (EVar "l")) (EVar "top")) (EVar "p")) (EApp (EApp (EVar "wildcardProblems") (EVar "top")) (EVar "p"))))) (EVar "lits"))) (DoExpr (EMatch (EDictApp "each") (arm (PList) () (EMatch (EApp (EVar "writtenSetProblem") (EApp (EApp (EMethodRef "map") (EApp (EVar "writtenParam") (EVar "top"))) (EVar "lits"))) (arm (PCon "Some" (PVar "why")) () (EListLit (EVar "why"))) (arm (PCon "None") () (EListLit)))) (arm PWild () (EDictApp "each"))))))
(DTypeSig false "qualifyByAll" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Mono") (TyCon "Mono")))))
(DFunDef false "qualifyByAll" ((PVar "etbl") (PVar "ns") (PVar "t")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" (PVar "cell")) () (EListLit (EApp (EVar "AVar") (EVar "cell")))) (arm (PCon "None") () (EListLit))))) (EVar "ns"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "cells")) (EBinOp "==" (EApp (EVar "listLen") (EVar "cells")) (EApp (EVar "listLen") (EVar "ns")))) (EApp (EApp (EVar "TQual") (EVar "t")) (EApp (EVar "authJoinAll") (EVar "cells"))) (EVar "t")))))
(DTypeSig false "appFallback" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono"))))))))
(DFunDef false "appFallback" ((PVar "_mctx") PWild PWild (PVar "o") (PVar "n") (PList)) (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n")))
(DFunDef false "appFallback" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "o") (PVar "n") (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EApp (EApp (EApp (EVar "foldAppFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a")))) (EVar "as2")))
(DTypeSig false "foldAppFallback" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))
(DFunDef false "foldAppFallback" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a")))) (EVar "as2"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0"))))
(DTypeSig false "fromAstTypeApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))))
(DFunDef false "fromAstTypeApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "o") (PVar "loc") (PVar "n") (PVar "args")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EVar "key")) (EVar "n")) (EVar "loc")) (EVar "params")) (EVar "args"))) (DoLet false false (PTuple (PVar "etbl2") (PVar "tvs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgScope") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "key")) (EVar "use")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "aliasPartE") (EVar "mctx")) (EVar "etbl2")) (EVar "tvs2")) (EVar "use")) (EVar "rhs"))))) (arm (PCon "Some" (PTuple (PVar "params") PWild)) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAliasArity")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "n")) (EVar "args"))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldAppKinds") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EVar "tconFrom") (EVar "o")) (EVar "n"))) (EVar "kinds")) (EVar "args"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appFallback") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "o")) (EVar "n")) (EVar "args")))))))))
(DTypeSig false "aliasPartE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "AliasUse") (TyFun (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "aliasPartE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "use") (PVar "written")) (EBlock (DoLet false false (PVar "rhs") (EApp (EApp (EVar "locateTyAt") (EFieldAccess (EVar "use") "auLoc")) (EVar "written"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "leadingRowE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "rhs")) (arm (PCon "Some" (PTuple (PVar "labels") (PVar "tail") (PVar "etbl2") (PVar "tvs2") (PVar "inner"))) () (EBlock (DoExpr (EApp (EApp (EVar "checkEffectAtoms") (EVar "mctx")) (EVar "labels"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (EApp (EVar "aliasPlace") (EVar "use"))) (EVar "etbl2")) (EVar "labels")) (EVar "tail"))) (DoLet false false (PTuple (PVar "etbl3") (PVar "tvs3") (PVar "under")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "underRowsE") (EVar "mctx")) (EVar "labels")) (EVar "tail")) (EVar "etbl2")) (EVar "tvs2")) (EVar "inner"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl3")) (EVar "tvs3")) (EVar "under"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "rhs")))))))
(DTypeSig false "aliasArgScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "TabKey") (TyFun (TyCon "AliasUse") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))))))
(DFunDef false "aliasArgScope" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "key") (PVar "use") (PVar "params") (PVar "args")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "KType"))) (EVar "params")))) (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgBindings") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "params")) (EVar "kinds")) (EVar "args"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "sigVarsUnion") (EApp (EVar "fst") (EVar "bound"))) (EVar "etbl"))) (DoExpr (ETuple (EVariantUpdate "SigVars" (EVar "scope") ((fa "svAlias" (EApp (EVar "Some") (EVar "use"))))) (EBinOp "++" (EApp (EVar "snd") (EVar "bound")) (EVar "tvs"))))))
(DTypeSig false "aliasUseOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "TabKey") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "AliasUse")))))))))
(DFunDef false "aliasUseOf" ((PVar "mctx") (PVar "etbl") (PVar "key") (PVar "n") (PVar "loc") (PVar "params") (PVar "args")) (ERecordCreate "AliasUse" ((fa "auName" (EVar "n")) (fa "auLoc" (EVar "loc")) (fa "auLabels" (EApp (EApp (EApp (EVar "aliasParamLabels") (EVar "mctx")) (EVar "key")) (EVar "params"))) (fa "auGiven" (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (fa "auWithin" (EFieldAccess (EVar "etbl") "svAlias")))))
(DTypeSig false "aliasScopeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Ty"))))))))
(DFunDef false "aliasScopeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "ty")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value") "atRows")) (EVar "None") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConLoc" (PVar "loc")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EBlock (DoLet false false (PVar "use") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasUseOf") (EVar "mctx")) (EVar "etbl")) (EVar "key")) (EVar "n")) (EVar "loc")) (EVar "params")) (EVar "args"))) (DoLet false false (PTuple (PVar "etbl2") (PVar "tvs2")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "aliasArgScope") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "key")) (EVar "use")) (EVar "params")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "etbl2") (EVar "tvs2") (EApp (EApp (EVar "locateTyAt") (EVar "loc")) (EVar "rhs"))))))) (arm PWild () (EVar "None")))))) (arm PWild () (EVar "None")))))
(DTypeSig false "aliasArgBindings" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "SigVars") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))))
(DFunDef false "aliasArgBindings" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "xs0") (PVar "xs1") (PVar "xs2")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KRow") (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "aliasRowParamCell") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EVar "sigVarsWithRows") (EListLit (ETuple (EVar "p") (EVar "cell")))) (EApp (EVar "fst") (EVar "rest"))) (EApp (EVar "snd") (EVar "rest")))))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "p"))))) (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EVar "arg")))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EApp (EVar "sigVarsWithAuths") (EListLit (ETuple (EVar "p") (EVar "cell")))) (EApp (EVar "fst") (EVar "rest"))) (EApp (EVar "snd") (EVar "rest")))))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons PWild (PVar "ks")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "go") (EVar "ps")) (EVar "ks")) (EVar "args"))) (DoExpr (ETuple (EApp (EVar "fst") (EVar "rest")) (EBinOp "::" (ETuple (EVar "p") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg"))) (EApp (EVar "snd") (EVar "rest"))))))) (clause (PWild PWild PWild) (ETuple (EVar "emptySigVars") (EListLit))))) (EApp (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1")) (EVar "xs2"))))
(DTypeSig false "aliasRowParamCell" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "aliasRowParamCell" ((PVar "_gctx") (PCon "EffRow" (PList) (PCon "Some" (PVar "cell")))) (EVar "cell"))
(DFunDef false "aliasRowParamCell" ((PVar "gctx") (PVar "row")) (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "row"))))
(DTypeSig false "fromAstTypeVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Mono")))))))))
(DFunDef false "fromAstTypeVarApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "h") (PVar "args") (PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EFieldAccess (EVar "etbl") "svKinds")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "foldAppKinds") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "TyVar") (EVar "h")))) (EApp (EApp (EVar "take") (EApp (EVar "listLen") (EVar "args"))) (EVar "kinds"))) (EVar "args"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "unkindedVarApp") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "h")) (EVar "args")) (EVar "a")) (EVar "b")))))
(DTypeSig false "unkindedVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyFun (TyCon "Ty") (TyCon "Mono")))))))))
(DFunDef false "unkindedVarApp" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "h") (PVar "args") (PVar "a") (PVar "b")) (EIf (EApp (EApp (EApp (EVar "anyRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "foldRowSlotArgs") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EApp (EVar "TyVar") (EVar "h")))) (EVar "args")) (EIf (EVar "otherwise") (EApp (EApp (EVar "TApp") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isRowSlotArg" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "isRowSlotArg" ((PVar "etbl") (PVar "tvs") (PCon "TyVar" (PVar "n"))) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows"))) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs")))))
(DFunDef false "isRowSlotArg" (PWild PWild (PCon "TyRow" PWild PWild PWild)) (EVar "True"))
(DFunDef false "isRowSlotArg" (PWild PWild PWild) (EVar "False"))
(DTypeSig false "anyRowSlotArg" (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))
(DFunDef false "anyRowSlotArg" ((PVar "etbl") (PVar "tvs") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "t") (PVar "rest"))) (EBinOp "||" (EApp (EApp (EApp (EVar "isRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "t")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "foldRowSlotArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono")))))))
(DFunDef false "foldRowSlotArgs" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "arg") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EVar "rowSlotArgMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0"))))
(DTypeSig false "rowSlotArgMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono"))))))
(DFunDef false "rowSlotArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "arg")) (EIf (EApp (EApp (EApp (EVar "isRowSlotArg") (EVar "etbl")) (EVar "tvs")) (EVar "arg")) (EApp (EVar "TEff") (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "foldAppKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Mono"))))))))
(DFunDef false "foldAppKinds" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "acc0") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList) (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "TApp") (EVar "acc")) (EApp (EApp (EApp (EApp (EApp (EVar "kindArgMono") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "k")) (EVar "a")))) (EVar "ks")) (EVar "as2"))) (clause ((PVar "acc") PWild PWild) (EVar "acc")))) (EApp (EApp (EApp (EVar "go") (EVar "acc0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig false "kindArgMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Kind") (TyFun (TyCon "Ty") (TyCon "Mono")))))))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KType") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KArrow" PWild PWild) (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "arg")))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "_tvs") (PCon "KRow") (PVar "arg")) (EApp (EVar "TEff") (EApp (EApp (EApp (EVar "rowArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "arg"))))
(DFunDef false "kindArgMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "KAuth" (PVar "l") (PVar "pat")) (PVar "arg")) (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EVar "arg"))) (DoExpr (EApp (EVar "TAuth") (EIf (EVar "pat") (EApp (EVar "authPatternClose") (EVar "q")) (EVar "q"))))))
(DTypeSig false "authArgOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyCon "Authority"))))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" PWild) ((GBool (EApp (EVar "isSome") (EApp (EVar "unplacedParamProblem") (EVar "n"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EVar "nameNotAuthorityMsg") (EVar "n")))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l")))))) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "cell")))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l")))) (ELit LUnit))) (DoExpr (EApp (EVar "AVar") (EVar "cell"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityKind")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "tvs"))) (EApp (EApp (EVar "typeVarAsAuthorityMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l"))) (EApp (EVar "nameNotAuthorityMsg") (EVar "n"))))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "TyAuth" (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (DoLet false false (PVar "lits") (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EVar "isEPName") (EVar "p"))))) (EVar "ps"))) (DoLet false false (PVar "problems") (EApp (EApp (EApp (EVar "writtenTermProblems") (EVar "l")) (EVar "top")) (EVar "lits"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "why")) (EApp (EApp (EApp (EApp (EVar "pushEffectParamError") (EVar "mctx")) (EVar "loc")) (EVar "l")) (EVar "why")))) (ELit LUnit)) (EVar "problems"))) (DoExpr (EIf (EBinOp "&&" (EVar "pat") (EApp (EVar "isEmptyL") (EVar "problems"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "lit")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "writtenParam") (EVar "top")) (EVar "lit"))) (DoExpr (EIf (EApp (EVar "isPatternParam") (EVar "written")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EVar "loc")) (EApp (EApp (EApp (EVar "exactInPatternSlotMsg") (EApp (EVar "effLabelName") (EVar "l"))) (EApp (EApp (EVar "authTermsSurface") (EVar "escStr")) (EListLit (EVar "lit")))) (EApp (EApp (EApp (EVar "ppAuthArg") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "AConst") (EApp (EVar "extendParam") (EVar "written"))))))))))) (ELit LUnit)) (EVar "lits")) (ELit LUnit))) (DoExpr (EApp (EVar "authJoinAll") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "authTermOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat"))) (EVar "ps"))))))
(DFunDef false "authArgOf" ((PVar "mctx") (PVar "etbl") PWild (PVar "l") (PVar "pat") (PVar "ty")) (EBlock (DoExpr (EMatch (EApp (EApp (EApp (EVar "ordinaryBinderIn") (EVar "etbl")) (EVar "pat")) (EVar "ty")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "ordinaryInPatternSlotMsg") (EVar "n")) (EApp (EVar "effLabelName") (EVar "l"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TAuthorityKind")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EApp (EVar "typeAsAuthorityMsg") (EApp (EVar "ppTy") (EVar "ty"))) (EBinOp "++" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EVar "patternMark") (EVar "pat")))))))) (DoExpr (EApp (EVar "authTop") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))))))
(DTypeSig false "ordinaryBinderIn" (TyFun (TyCon "SigVars") (TyFun (TyCon "Bool") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "ordinaryBinderIn" ((PVar "etbl") (PCon "True") (PCon "TyRow" (PList) (PVar "names") PWild)) (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EApp (EVar "isOrdinaryBinder") (EVar "etbl")) (EVar "n")))) (EVar "names")) (arm (PCons (PVar "n") PWild) () (EApp (EVar "Some") (EVar "n"))) (arm (PList) () (EVar "None"))))
(DFunDef false "ordinaryBinderIn" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "isOrdinaryBinder" (TyFun (TyCon "SigVars") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isOrdinaryBinder" ((PVar "etbl") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svAuths")) (arm (PCon "Some" (PVar "cell")) () (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "cell")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "authTermOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "EffLabel") (TyFun (TyCon "Bool") (TyFun (TyCon "EffParamTy") (TyCon "Authority"))))))))
(DFunDef false "authTermOf" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PVar "l") (PVar "pat") (PCon "EPName" (PVar "n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "authArgOf") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "l")) (EVar "pat")) (EApp (EVar "TyVar") (EVar "n"))))
(DFunDef false "authTermOf" ((PVar "mctx") PWild PWild (PVar "l") PWild (PVar "p")) (EApp (EVar "AConst") (EApp (EApp (EVar "writtenParam") (EApp (EApp (EVar "dtopFor") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "l"))) (EVar "p"))))
(DTypeSig false "rowArgOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyCon "Ty") (TyCon "EffRow")))))
(DFunDef false "rowArgOf" ((PVar "_mctx") (PVar "etbl") (PCon "TyVar" (PVar "n"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "etbl") "svRows")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (arm (PCon "None") () (EVar "pureRow"))))
(DFunDef false "rowArgOf" ((PVar "mctx") (PVar "etbl") (PCon "TyEffect" (PVar "labels") (PVar "tail") (PVar "carrier"))) (EBlock (DoLet false false (PVar "written") (EApp (EVar "writtenAtomsOf") (EVar "carrier"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseStrayRow") (EVar "mctx")) (ERecordCreate "RowPlace" ((fa "rpLoc" (EApp (EApp (EVar "orElseLoc") (EApp (EApp (EVar "findMap") (ELam ((PVar "atom")) (EFieldAccess (EVar "atom") "eatLoc"))) (EVar "written"))) (EApp (EVar "firstTyLoc") (EVar "carrier")))) (fa "rpScope" (EFieldAccess (EVar "etbl") "svAlias"))))) (EVar "etbl")) (EBinOp "++" (EVar "written") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "aliasedAtomsOf") (EVar "mctx"))) (EApp (EVar "typeHeadsOf") (EVar "carrier"))))) (EApp (EVar "effTailNames") (EVar "carrier")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))))
(DFunDef false "rowArgOf" ((PVar "mctx") (PVar "etbl") (PCon "TyRow" (PVar "labels") (PVar "tail") PWild)) (EApp (EApp (EApp (EApp (EVar "writtenRowE") (EVar "mctx")) (EVar "etbl")) (EVar "labels")) (EVar "tail")))
(DFunDef false "rowArgOf" ((PVar "mctx") PWild (PVar "ty")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EVar "typeInRowSlotMsg") (EVar "ty")))) (DoExpr (EVar "pureRow"))))
(DTypeSig true "rowArgNames" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "rowArgNames" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EApp (EApp (EApp (EVar "qualifiedKindScope") (EVar "mctx")) (EListLit)) (EVar "ty"))) (EVar "ty")))
(DTypeSig true "qualifiedKindScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "qualifiedKindScope" ((PVar "mctx") (PVar "scope") (PVar "ty")) (EApp (EApp (EApp (EApp (EVar "qualifiedConstraintKinds") (EVar "mctx")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EVar "scope")) (EApp (EVar "sigConstraintsOf") (EVar "ty"))))
(DTypeSig false "qualifiedConstraintKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "qualifiedConstraintKinds" ((PVar "mctx") (PVar "loc") (PVar "scope0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PList)) (EVar "scope")) (clause ((PVar "scope") (PCons (PRec "Constraint" ((rf "constraintHead" None) (rf "constraintOrigin" None) (rf "constraintArgs" None) (rf "constraintLoc" None)) false) (PVar "rest"))) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "cur") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (DoLet false false (PVar "key") (EApp (EVar "regKeyOfTab") (EApp (EApp (EVar "ifaceTabKey") (EVar "constraintOrigin")) (EVar "constraintHead")))) (DoLet false false (PVar "next") (EMatch (EApp (EApp (EApp (EVar "ceLookupAt") (EVar "key")) (EVar "cur")) (EFieldAccess (EVar "envs") "deIfaces")) (arm (PCon "None") () (EVar "scope")) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EApp (EApp (EApp (EVar "qualifiedArgumentKinds") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "constraintLoc")) (EVar "loc"))) (EVar "scope")) (EApp (EVar "ceRowParamKinds") (EVar "row"))) (EVar "constraintArgs"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0"))))
(DTypeSig false "qualifiedArgumentKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "qualifiedArgumentKinds" ((PVar "mctx") (PVar "loc") (PVar "scope0") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PCons (PVar "kinds") (PVar "restKinds")) (PCons (PCon "TyVar" (PVar "name")) (PVar "restArgs"))) (EBlock (DoLet false false (PVar "next") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "scope")) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "kinds")) (EVar "scope"))) (arm (PCon "Some" (PVar "previous")) () (EBlock (DoExpr (EIf (EApp (EApp (EVar "kindsEq") (EVar "previous")) (EVar "kinds")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "signature parameter `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` has incompatible required kinds `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "previous")))) (ELit (LString "` and `"))) (EApp (EVar "$core.display") (EApp (EVar "renderKindArrow") (EVar "kinds")))) (ELit (LString "`; use separate parameters, or constraints requiring one kind")))))) (DoExpr (EVar "scope")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "restKinds")) (EVar "restArgs"))))) (clause ((PVar "scope") (PCons PWild (PVar "restKinds")) (PCons PWild (PVar "restArgs"))) (EApp (EApp (EApp (EVar "go") (EVar "scope")) (EVar "restKinds")) (EVar "restArgs"))) (clause ((PVar "scope") PWild PWild) (EVar "scope")))) (EApp (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "rowArgNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "rowArgNamesIn" ((PVar "mctx") (PVar "scope") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "kinded") (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "rowArgNamesApp") (EVar "mctx")) (EVar "scope")) (EVar "o")) (EVar "n")) (EVar "args"))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EApp (EApp (EApp (EApp (EVar "rowArgNamesVarApp") (EVar "mctx")) (EVar "scope")) (EVar "h")) (EVar "args"))) (arm PWild () (EVar "None")))) (DoExpr (EMatch (EVar "kinded") (arm (PCon "Some" (PVar "names")) () (EVar "names")) (arm (PCon "None") () (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))))))) (clause ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "go") (EVar "a")) (EApp (EVar "go") (EVar "b")))) (clause ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "ts"))) (clause ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "go") (EVar "t"))) (clause ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit)))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "rowArgNamesApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "rowArgNamesApp" ((PVar "mctx") (PVar "scope") (PVar "o") (PVar "n") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "krowArgVarNames") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "rowArgNamesVarApp" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "rowArgNamesVarApp" ((PVar "mctx") (PVar "scope") (PVar "h") (PVar "args")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EVar "krowArgVarNames") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "rowArgNamesIn") (EVar "mctx")) (EVar "scope"))) (EVar "args"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "krowArgVarNames" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "krowArgVarNames" ((PList) PWild) (EListLit))
(DFunDef false "krowArgVarNames" (PWild (PList)) (EListLit))
(DFunDef false "krowArgVarNames" ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyVar" (PVar "n")) (PVar "as2"))) (EBinOp "::" (EVar "n") (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "krowArgVarNames" ((PCons (PCon "KRow") (PVar "ks")) (PCons (PCon "TyRow" PWild (PVar "tails") PWild) (PVar "as2"))) (EBinOp "++" (EVar "tails") (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2"))))
(DFunDef false "krowArgVarNames" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "krowArgVarNames") (EVar "ks")) (EVar "as2")))
(DTypeSig true "sigConstraintsOf" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Constraint"))))
(DFunDef false "sigConstraintsOf" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EVar "cs") (EApp (EVar "sigConstraintsOf") (EVar "t"))))
(DFunDef false "sigConstraintsOf" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "sigConstraintsOf") (EVar "t")))
(DFunDef false "sigConstraintsOf" (PWild) (EListLit))
(DTypeSig true "recFieldMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Field") (TyTuple (TyCon "String") (TyCon "Mono")))))))
(DFunDef false "recFieldMono" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "Field" (PVar "fn") (PVar "ty"))) (ETuple (EVar "fn") (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty"))))
(DTypeSig false "kindAnnHasEffect" (TyFun (TyCon "KindAnn") (TyCon "Bool")))
(DFunDef false "kindAnnHasEffect" ((PCon "KindEffect")) (EVar "True"))
(DFunDef false "kindAnnHasEffect" ((PCon "KindAuthority" PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "kindAnnHasEffect" ((PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "kindAnnHasEffect") (EVar "a")) (EApp (EVar "kindAnnHasEffect") (EVar "b"))))
(DFunDef false "kindAnnHasEffect" (PWild) (EVar "False"))
(DTypeSig true "reportUnboundAuthorityNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "SigVars") (TyCon "Unit")))))
(DFunDef false "reportUnboundAuthorityNamesIn" ((PVar "mctx") (PVar "tys") (PVar "sv")) (EApp (EApp (EDictApp "each") (ELam ((PVar "t")) (EApp (EApp (EApp (EApp (EApp (EVar "reportUnboundAuthorityNamesAs") (EVar "fieldBinderMsg")) (EVar "mctx")) (EVar "t")) (EApp (EVar "authBinderDomain") (EVar "sv"))) (EApp (EApp (EVar "authorityNamesWritten") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "t"))))) (EVar "tys")))
(DTypeSig true "payloadTypesE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "ConPayload") (TyApp (TyCon "List") (TyCon "Mono")))))))
(DFunDef false "payloadTypesE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "ConPos" (PVar "tys"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "tys")))
(DFunDef false "payloadTypesE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "ConNamed" (PVar "fields") PWild)) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "fieldTypeE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs"))) (EVar "fields")))
(DTypeSig false "fieldTypeE" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SigVars") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Field") (TyCon "Mono"))))))
(DFunDef false "fieldTypeE" ((PVar "mctx") (PVar "etbl") (PVar "tvs") (PCon "Field" PWild (PVar "ty"))) (EApp (EApp (EApp (EApp (EVar "fromAstPartE") (EVar "mctx")) (EVar "etbl")) (EVar "tvs")) (EVar "ty")))
(DTypeSig true "reqTyToMono" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyCon "Mono")))))
(DFunDef false "reqTyToMono" ((PVar "mctx") (PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))))
(DFunDef false "reqTyToMono" ((PVar "mctx") (PVar "sub") (PVar "ty")) (EBlock (DoLet false true (PVar "isFree") (ELam ((PVar "n")) (EApp (EVar "isNone") (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "filterList") (EVar "isFree")) (EApp (EVar "dedup") (EBinOp "++" (EApp (EVar "effTailNames") (EVar "ty")) (EApp (EApp (EVar "rowArgNames") (EVar "mctx")) (EVar "ty")))))) (DoLet false false (PVar "auths") (EApp (EApp (EVar "filterList") (ELam ((PVar "b")) (EApp (EVar "isFree") (EApp (EVar "fst") (EVar "b"))))) (EApp (EApp (EApp (EVar "authArgBindersIn") (EVar "mctx")) (EListLit)) (EVar "ty")))) (DoLet false false (PVar "pats") (EApp (EApp (EApp (EVar "patternSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "ty"))) (DoLet false false (PVar "types") (EApp (EApp (EVar "filterList") (EVar "isFree")) (EApp (EApp (EVar "removeAllS") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "auths")) (EVar "rows"))) (EApp (EVar "dedup") (EApp (EVar "tyVarNames") (EVar "ty")))))) (DoLet false false (PVar "scope") (ERecordCreate "SigVars" ((fa "svRows" (EBinOp "++" (EApp (EApp (EVar "substRowVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EMethodRef "sub")) (EApp (EApp (EVar "freshEffMap") (EVar "mctx")) (EVar "rows")))) (fa "svAuths" (EBinOp "++" (EApp (EApp (EVar "substAuthVars") (EFieldAccess (EVar "mctx") "mcGraph")) (EMethodRef "sub")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "freshAuthBinderRanged") (EVar "mctx")) (EApp (EApp (EVar "contains") (EApp (EVar "fst") (EVar "b"))) (EVar "pats"))) (EVar "b")))) (EVar "auths")))) (fa "svKinds" (EListLit)) (fa "svAlias" (EVar "None"))))) (DoExpr (EApp (EApp (EVar "leavingSaidErrors") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "fromAstTypeE") (EVar "mctx")) (EVar "scope")) (EBinOp "++" (EMethodRef "sub") (EApp (EApp (EVar "freshTvMap") (EVar "mctx")) (EVar "types")))) (EVar "ty")))))))
(DTypeSig false "substRowVars" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "substRowVars" ((PVar "gctx") (PVar "sub")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EMatch (EApp (EVar "normalize") (EApp (EVar "snd") (EVar "b"))) (arm (PCon "TEff" (PVar "row")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Ref") (EApp (EApp (EVar "ELink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "row")))))) (arm PWild () (EListLit))))) (EMethodRef "sub")))
(DTypeSig false "substAuthVars" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "substAuthVars" ((PVar "gctx") (PVar "sub")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "b")) (EMatch (EApp (EVar "normalize") (EApp (EVar "snd") (EVar "b"))) (arm (PCon "TAuth" (PVar "q")) () (EListLit (ETuple (EApp (EVar "fst") (EVar "b")) (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EVar "ALink") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EApp (EVar "authDomainTop") (EVar "q"))) (EVar "q")) (EVar "None")))))) (arm PWild () (EListLit))))) (EMethodRef "sub")))
(DTypeSig true "expandAliasHeadTy" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTy" ((PVar "mctx") (PVar "ty")) (EApp (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EVar "ty")))
(DTypeSig false "aliasParamLabels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))))
(DFunDef false "aliasParamLabels" ((PVar "mctx") (PVar "key") (PVar "params")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EDictApp "flatMap") (EVar "authorityKindLabel")) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "kinds")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "authorityKindLabel" (TyFun (TyTuple (TyCon "String") (TyCon "Kind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel")))))
(DFunDef false "authorityKindLabel" ((PTuple (PVar "p") (PCon "KAuth" (PVar "l") (PCon "False")))) (EListLit (ETuple (EVar "p") (EVar "l"))))
(DFunDef false "authorityKindLabel" (PWild) (EListLit))
(DTypeSig true "expandAliasHeadTyWith" (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "expandAliasHeadTyWith" () (EApp (EVar "expandAliasHeadTyAt") (ELam (PWild PWild) (EListLit))))
(DTypeSig false "expandAliasHeadTyAt" (TyFun (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))))) (TyFun (TyCon "AliasTable") (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "expandAliasHeadTyAt" ((PVar "labelsOf") (PVar "aliases") (PVar "ty")) (ELetGroup ((lgb "go" (clause ((PAs "t" (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false))) (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (ELit (LInt 0))))) (EApp (EVar "go") (EVar "rhs"))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (PCon "TyApp" PWild PWild))) (EMatch (EApp (EVar "tyAppSpine") (EVar "t")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EVar "key")) (arm (PCon "Some" (PTuple (PVar "params") (PVar "rhs"))) ((GBool (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EVar "go") (EApp (EApp (EApp (EVar "substAliasArgs") (EApp (EApp (EVar "labelsOf") (EVar "key")) (EVar "params"))) (EApp (EApp (EVar "zipL") (EVar "params")) (EVar "args"))) (EVar "rhs")))) (arm PWild () (EVar "t")))))) (arm PWild () (EVar "t")))) (clause ((PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t")))) (EApp (EVar "go") (EVar "ty"))))
(DTypeSig true "signatureSpine" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpine" ((PVar "mctx") (PVar "ty")) (EBlock (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "aliases") "atRows")) (EVar "ty") (EApp (EApp (EVar "signatureSpineWith") (EApp (EApp (EVar "expandAliasHeadTyAt") (EApp (EVar "aliasParamLabels") (EVar "mctx"))) (EVar "aliases"))) (EVar "ty"))))))
(DTypeSig false "signatureSpineWith" (TyFun (TyFun (TyCon "Ty") (TyCon "Ty")) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EVar "a")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "b"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PCon "TyEffect" (PVar "es") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "tails")) (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "t"))))
(DFunDef false "signatureSpineWith" ((PVar "expand") (PAs "t" (POr (PRec "TyCon" () false) (PCon "TyApp" PWild PWild)))) (EMatch (EApp (EVar "expand") (EVar "t")) (arm (PAs "expanded" (POr (PCon "TyFun" PWild PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild))) () (EApp (EApp (EVar "signatureSpineWith") (EVar "expand")) (EVar "expanded"))) (arm PWild () (EVar "t"))))
(DFunDef false "signatureSpineWith" (PWild (PAs "t" (POr (PCon "TyVar" PWild) (PCon "TyTuple" PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild)))) (EVar "t"))
(DTypeSig false "substTyVars" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyVar" (PVar "n"))) (EApp (EApp (EVar "optionOr") (EApp (EVar "TyVar") (EVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))))
(DFunDef false "substTyVars" (PWild (PAs "t" (PRec "TyCon" () false))) (EVariantUpdate "TyCon" (EVar "t") ((fa "tyConLoc" (EVar "None")))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyApp") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "TyFun") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "a"))) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "b"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "TyTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "substTyVars") (EMethodRef "sub"))) (EVar "ts"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyEffect" (PVar "es") (PVar "eff") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EVar "es")) (EVar "eff")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))))
(DFunDef false "substTyVars" (PWild (PCon "TyRow" (PVar "es") (PVar "eff") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EVar "es")) (EVar "eff")) (EVar "l")))
(DFunDef false "substTyVars" (PWild (PCon "TyAuth" (PVar "p") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EVar "p")) (EVar "l")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyNamed" (PVar "n") (PVar "t") (PVar "d"))) (EApp (EApp (EApp (EVar "TyNamed") (EVar "n")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))) (EVar "d")))
(DFunDef false "substTyVars" ((PVar "sub") (PCon "TyQual" (PVar "t") (PVar "ns") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EVar "t"))) (EVar "ns")) (EVar "l")))
(DTypeSig true "substAliasArgs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty")))))
(DFunDef false "substAliasArgs" ((PVar "labels") (PVar "sub") (PVar "rhs")) (EApp (EApp (EVar "substTyVars") (EMethodRef "sub")) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (EApp (EApp (EVar "substRowTailsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "rhs")))))
(DTypeSig false "substRowTailsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool"))))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "t")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EBlock (DoLet false false (PTuple (PVar "extra") (PVar "tails2")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "tails"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "atomsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "atoms")) (EVar "extra"))) (EVar "tails2")) (EVar "l")) (EVar "False")))))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EApp (EVar "qualifierTermsAt") (EVar "labels")) (EMethodRef "sub")) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" ((PVar "labels") (PVar "sub") (PCon "TyAuth" (PVar "terms") (PVar "l"))) (ETuple (EApp (EApp (EVar "TyAuth") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "terms"))) (EVar "l")) (EVar "False")))
(DFunDef false "substRowTailsAt" (PWild PWild (PVar "t")) (ETuple (EVar "t") (EVar "False")))
(DTypeSig true "aliasExpansion" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "EffLabel") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))))
(DFunDef false "aliasExpansion" ((PVar "alias") (PVar "auths") (PVar "sub") (PVar "rhs")) (EBlock (DoLet false false (PVar "apart") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EApp (EVar "unplacedParam") (EVar "alias")) (EVar "p")))))) (EVar "auths"))) (DoLet false true (PVar "renamed") (ELam ((PVar "p")) (EApp (EApp (EVar "optionOr") (EVar "p")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "apart"))))) (DoLet false false (PVar "placeable") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "p") (PTuple (PVar "l") (PVar "pat")))) (EIf (EVar "pat") (EListLit) (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "l")))))) (EVar "auths"))) (DoLet false false (PVar "given") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "p") (PVar "arg"))) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "auths")) (arm (PCon "Some" (PTuple PWild (PCon "True"))) () (EListLit)) (arm PWild () (EListLit (ETuple (EApp (EVar "renamed") (EVar "p")) (EVar "arg"))))))) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EApp (EVar "substAliasArgs") (EVar "placeable")) (EVar "given")) (EApp (EApp (EVar "renameAuthorityNames") (EVar "apart")) (EVar "rhs"))))))
(DTypeSig true "atomUnplaced" (TyFun (TyCon "EffAtomTy") (TyCon "Bool")))
(DFunDef false "atomUnplaced" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "unplacedTerm") (EVar "None")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "renameAuthorityNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Ty") (TyCon "Ty"))))
(DFunDef false "renameAuthorityNames" ((PVar "names") (PVar "ty")) (ELetGroup ((lgb "renamedAt" (clause ((PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EApp (EApp (EApp (EVar "TyEffect") (EApp (EApp (EMethodRef "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "t"))) (clause ((PCon "TyRow" (PVar "atoms") (PVar "tails") (PVar "l"))) (EApp (EApp (EApp (EVar "TyRow") (EApp (EApp (EMethodRef "map") (EVar "atom")) (EVar "atoms"))) (EVar "tails")) (EVar "l"))) (clause ((PCon "TyQual" (PVar "t") (PVar "terms") (PVar "l"))) (EApp (EApp (EApp (EVar "TyQual") (EVar "t")) (EApp (EApp (EMethodRef "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyAuth" (PVar "terms") (PVar "l"))) (EApp (EApp (EVar "TyAuth") (EApp (EApp (EMethodRef "map") (EVar "term")) (EVar "terms"))) (EVar "l"))) (clause ((PCon "TyVar" (PVar "n"))) (EApp (EVar "TyVar") (EApp (EVar "name") (EVar "n")))) (clause ((PVar "t")) (EVar "t"))) (lgb "atom" (clause ((PVar "a")) (ERecordUpdate (EVar "a") ((fa "eatParam" (EApp (EVar "term") (EFieldAccess (EVar "a") "eatParam"))))))) (lgb "term" (clause ((PCon "EPName" (PVar "n"))) (EApp (EVar "EPName") (EApp (EVar "name") (EVar "n")))) (clause ((PCon "EPProduct" (PVar "axes"))) (EApp (EVar "EPProduct") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "axis") (PVar "t"))) (ETuple (EVar "axis") (EApp (EVar "term") (EVar "t"))))) (EVar "axes")))) (clause ((PAs "t" (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild)))) (EVar "t"))) (lgb "name" (clause ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "names")))))) (EApp (EVar "fst") (EApp (EApp (EVar "mapTyFull") (ELam ((PVar "t")) (ETuple (EApp (EVar "renamedAt") (EVar "t")) (EVar "False")))) (EVar "ty")))))
(DTypeSig false "atomsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))))
(DFunDef false "atomsAt" ((PVar "labels") (PVar "sub") (PVar "atom")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "term")) (ERecordUpdate (EVar "atom") ((fa "eatParam" (EVar "term")))))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub")) (EFieldAccess (EVar "atom") "eatParam"))))
(DTypeSig false "authorityTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "authorityTermsAt" ((PVar "labels") (PVar "sub") (PCon "EPName" (PVar "n"))) (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub"))) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyAuth" (PVar "terms") PWild))) () (EVar "terms")) (arm (PTuple (PCon "Some" PWild) (PCon "Some" (PCon "TyVar" (PVar "v")))) () (EListLit (EApp (EVar "EPName") (EVar "v")))) (arm PWild () (EListLit (EApp (EVar "EPName") (EVar "n"))))))
(DFunDef false "authorityTermsAt" (PWild PWild (PVar "term")) (EListLit (EVar "term")))
(DTypeSig false "qualifierTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "EffParamTy")) (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "qualifierTermsAt" ((PVar "labels") (PVar "sub") (PVar "terms")) (EBlock (DoLet false false (PVar "placed") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "labelledTermsAt") (EVar "labels")) (EMethodRef "sub"))) (EVar "terms"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "parameterLabel") (EVar "labels"))) (EVar "terms")) (arm (PCons (PCon "EffLabel" (PVar "l") (PVar "o")) PWild) ((GBool (EApp (EApp (EVar "allList") (EVar "isLiteralTerm")) (EVar "placed")))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EVar "placed"))) (arm PWild () (EVar "terms"))))))
(DTypeSig false "labelledTermsAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyCon "EffParamTy"))))))
(DFunDef false "labelledTermsAt" ((PVar "labels") (PVar "sub") (PVar "term")) (EMatch (EApp (EApp (EVar "parameterLabel") (EVar "labels")) (EVar "term")) (arm (PCon "Some" (PCon "EffLabel" (PVar "l") (PVar "o"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "labelledAt") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "authorityTermsAt") (EVar "labels")) (EMethodRef "sub")) (EVar "term")))) (arm (PCon "None") () (EListLit (EVar "term")))))
(DTypeSig false "parameterLabel" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffLabel"))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "Option") (TyCon "EffLabel")))))
(DFunDef false "parameterLabel" ((PVar "labels") (PCon "EPName" (PVar "n"))) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "labels")))
(DFunDef false "parameterLabel" (PWild PWild) (EVar "None"))
(DTypeSig false "labelledAt" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "EffParamTy") (TyCon "EffParamTy")))))
(DFunDef false "labelledAt" ((PVar "l") (PVar "o") (PCon "EPLit" (PVar "s"))) (EApp (EApp (EApp (EVar "EPIn") (EVar "l")) (EVar "o")) (EVar "s")))
(DFunDef false "labelledAt" (PWild PWild (PVar "term")) (EVar "term"))
(DTypeSig false "isLiteralTerm" (TyFun (TyCon "EffParamTy") (TyCon "Bool")))
(DFunDef false "isLiteralTerm" ((POr (PCon "EPLit" PWild) (PCon "EPIn" PWild PWild PWild))) (EVar "True"))
(DFunDef false "isLiteralTerm" (PWild) (EVar "False"))
(DTypeSig false "spliceRowTails" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "spliceRowTails" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spliceRowTails" ((PVar "sub") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "names")) (EApp (EApp (EVar "spliceRowTails") (EMethodRef "sub")) (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EMethodRef "sub")) (arm (PCon "Some" (PCon "TyRow" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyEffect" (PVar "written") (PVar "tails") PWild)) () (ETuple (EBinOp "++" (EVar "written") (EVar "atoms")) (EBinOp "++" (EVar "tails") (EVar "names")))) (arm (PCon "Some" (PCon "TyVar" (PVar "v"))) () (ETuple (EVar "atoms") (EBinOp "::" (EVar "v") (EVar "names")))) (arm PWild () (ETuple (EVar "atoms") (EBinOp "::" (EVar "n") (EVar "names"))))))))
(DData Public "KindScope" () ((variant "KindScope" (ConNamed (field "ksHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "kindReadsOf" (TyFun (TyCon "KindScope") (TyCon "KindReads")))
(DFunDef false "kindReadsOf" ((PVar "sc")) (ERecordCreate "KindReads" ((fa "krSlots" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krHeads" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krIfaces" (EFieldAccess (EVar "sc") "ksIfaces")))))
(DTypeSig true "kindScopeOf" (TyFun (TyCon "ModuleCtx") (TyCon "KindScope")))
(DFunDef false "kindScopeOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "heads") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (ERecordCreate "KindScope" ((fa "ksHeads" (EApp (EVar "headKindsIn") (EVar "heads"))) (fa "ksIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (EFieldAccess (EVar "envs") "deIfaces"))) (fa "ksAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))))
(DTypeSig true "reportWrittenKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "Unit")))))))
(DFunDef false "reportWrittenKinds" ((PVar "mctx") (PVar "sc") (PVar "declared") (PVar "site") (PVar "items")) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EVar "declared")) (EVar "items"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "it")) (EMatch (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "loc") (PVar "msg"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EApp (EVar "writtenTypeSpan") (EVar "site")) (EApp (EVar "snd") (EVar "it"))))) (EVar "msg"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "items")))))
(DTypeSig false "writtenTypeSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "writtenTypeSpan" ((PVar "site") (PVar "ty")) (EMatch (ETuple (EApp (EApp (EVar "orElseLoc") (EVar "site")) (EApp (EVar "firstTyLoc") (EVar "ty"))) (EApp (EVar "lastTyLoc") (EVar "ty"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el2") (PVar "ec2")))) () (EIf (EBinOp "||" (EBinOp ">" (EVar "el2") (EVar "el")) (EBinOp "&&" (EBinOp "==" (EVar "el2") (EVar "el")) (EBinOp ">" (EVar "ec2") (EVar "ec")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el2")) (EVar "ec2"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))) (arm (PTuple (PVar "start") PWild) () (EVar "start"))))
(DTypeSig false "lastTyLoc" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "lastTyLoc" ((PRec "TyCon" ((rf "tyConLoc" (PVar "loc"))) false)) (EVar "loc"))
(DFunDef false "lastTyLoc" ((PCon "TyApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "lastTyLoc") (EVar "x"))) (EApp (EVar "lastTyLoc") (EVar "f"))))
(DFunDef false "lastTyLoc" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "lastTyLoc") (EVar "b"))) (EApp (EVar "lastTyLoc") (EVar "a"))))
(DFunDef false "lastTyLoc" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "findMap") (EVar "lastTyLoc")) (EApp (EVar "reverseL") (EVar "ts"))))
(DFunDef false "lastTyLoc" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyQual" (PVar "t") PWild (PVar "l"))) (EApp (EApp (EVar "orElseLoc") (EVar "l")) (EApp (EVar "lastTyLoc") (EVar "t"))))
(DFunDef false "lastTyLoc" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "lastTyLoc") (EVar "t")))
(DFunDef false "lastTyLoc" ((PCon "TyRow" PWild PWild (PVar "l"))) (EVar "l"))
(DFunDef false "lastTyLoc" ((PCon "TyAuth" PWild (PVar "l"))) (EVar "l"))
(DFunDef false "lastTyLoc" ((PCon "TyVar" PWild)) (EVar "None"))
(DData Private "KindJudge" () ((variant "KindJudge" (ConNamed (field "kjScope" (TyCon "KindScope")) (field "kjVars" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))) (field "kjNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "kindJudgeOf" (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "KindJudge")))))
(DFunDef false "kindJudgeOf" ((PVar "sc") (PVar "declared") (PVar "items")) (ERecordCreate "KindJudge" ((fa "kjScope" (EVar "sc")) (fa "kjVars" (EApp (EApp (EApp (EVar "varKindsOf") (EApp (EVar "kindReadsOf") (EVar "sc"))) (EVar "declared")) (EVar "items"))) (fa "kjNames" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "declared")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "it")) (EApp (EVar "tyVarNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))))))
(DData Private "KindError" () ((variant "KindError" (ConPos (TyCon "DiagCode") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))) ())
(DTypeSig false "kindErrorIn" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "kindErrorIn" ((PVar "kj") (PCon "Some" (PVar "k")) (PVar "ty")) (EIf (EApp (EVar "kindTypeOnly") (EVar "k")) (EApp (EApp (EApp (EVar "spineKindError") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "ty")) (EVar "None")))
(DFunDef false "kindErrorIn" ((PVar "kj") (PCon "None") (PVar "ty")) (EApp (EApp (EApp (EVar "spineKindError") (EVar "kj")) (EVar "None")) (EVar "ty")))
(DTypeSig false "spineKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "spineKindError" ((PVar "kj") (PVar "want") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "params")) (EVar "args"))) (EVar "loc")) (EVar "params")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args"))))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "varKindError") (EVar "kj")) (EVar "want")) (EVar "v")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (EVar "args"))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "want")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "None")) (EVar "hd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))))))
(DTypeSig false "aliasMisapplied" (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool")))))))
(DFunDef false "aliasMisapplied" ((PVar "kj") (PVar "o") (PVar "n") (PVar "params") (PVar "args")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EVar "o")) (EVar "n"))))
(DTypeSig false "headKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError")))))))))))
(DFunDef false "headKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "n") (PVar "misapplied") (PVar "loc") (PVar "params") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "misapplied")) (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "n")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args")) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EVar "params")) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "n")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError")))))))))))
(DFunDef false "appKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "n") (PVar "misapplied") (PVar "loc") (PVar "params") (PVar "args")) (EIf (EVar "misapplied") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TAliasArity")) (EVar "loc")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))))) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "counts")) (EVar "loc")) (ELam (PWild) (EApp (EVar "ppConName") (EVar "n")))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EVar "params")))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "varKindError" ((PVar "kj") (PVar "want") (PVar "v") (PVar "k") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "v")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EApp (EVar "kindParams") (EVar "k"))) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EVar "None")) (ELam (PWild) (EVar "v"))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindParams") (EVar "k"))))) (EVar "want")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varArgKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "varArgKindErrors" (PWild (PCons (PCon "KRow") PWild) (PCons (PVar "a") PWild)) (EIf (EApp (EVar "isTypeNotRow") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "a"))) (EApp (EVar "typeInRowSlotMsg") (EVar "a")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "tyAppSpine") (EVar "a")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "False")) (EApp (EVar "Some") (EVar "k"))) (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "params")) (EVar "args"))) (EVar "loc")) (EVar "params")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (DoExpr (EApp (EApp (EMethodRef "orElseWith") (EVar "here")) (ELam (PWild) (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PList) (PVar "args")) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))
(DFunDef false "varArgKindErrors" (PWild PWild (PList)) (EVar "None"))
(DTypeSig false "isTypeNotRow" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isTypeNotRow" ((POr (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EVar "False"))
(DFunDef false "isTypeNotRow" ((POr (PRec "TyCon" ((rf "tyConName" PWild)) false) (PCon "TyApp" PWild PWild) (PCon "TyFun" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild))) (EVar "True"))
(DTypeSig false "formKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EVar "firstKindError") (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EApp (EVar "firstTyLoc") (EVar "a"))) (ELam (PWild) (EApp (EVar "ppTy") (EApp (EApp (EVar "TyFun") (EVar "a")) (EVar "b"))))) (ELit (LInt 0))) (EVar "KType")) (EVar "want"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyTuple" (PVar "ts"))) (EApp (EVar "firstKindError") (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "KType"))) (EVar "ts"))) (EVar "ts"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EApp (EVar "firstTyLocList") (EVar "ts"))) (ELam (PWild) (EApp (EVar "ppTy") (EApp (EVar "TyTuple") (EVar "ts"))))) (ELit (LInt 0))) (EVar "KType")) (EVar "want"))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PVar "clashing") (EApp (EApp (EVar "clashingVars") (EVar "kj")) (EVar "cs"))) (DoExpr (EApp (EVar "firstKindError") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ELam (PWild) (EApp (EApp (EApp (EVar "constraintKindError") (EVar "kj")) (EVar "clashing")) (EVar "c"))))) (EVar "cs")) (EListLit (ELam (PWild) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))))))))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" ((PVar "kj") (PVar "want") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "want")) (EVar "t")))
(DFunDef false "formKindError" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "constraintKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "constraintKindError" ((PVar "kj") (PVar "clashing") (PVar "c")) (EBlock (DoLet false false (PVar "judge") (ELam ((PTuple (PVar "k") (PVar "arg"))) (EMatch (EVar "arg") (arm (PCon "TyVar" (PVar "v")) ((GBool (EApp (EApp (EVar "contains") (EVar "v")) (EVar "clashing")))) (EVar "None")) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "k")) (EVar "arg")))))) (DoExpr (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EFieldAccess (EVar "kj") "kjScope")) (EFieldAccess (EVar "c") "constraintOrigin")) (EFieldAccess (EVar "c") "constraintHead")) (EFieldAccess (EVar "c") "constraintLoc")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "constraintArgs")))) (ELam (PWild) (EApp (EApp (EVar "findMap") (EVar "judge")) (EApp (EApp (EVar "constraintArgKinds") (EVar "kj")) (EVar "c"))))))))
(DTypeSig false "ifaceArityError" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "ifaceArityError" ((PVar "sc") (PVar "o") (PVar "n") (PVar "loc") (PVar "nArgs")) (EMatch (EApp (EApp (EFieldAccess (EVar "sc") "ksIfaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "params")) ((GBool (EBinOp "/=" (EApp (EVar "listLen") (EVar "params")) (EVar "nArgs")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "n")) (EApp (EVar "listLen") (EVar "params"))) (EVar "nArgs")) (EListLit))))) (arm PWild () (EVar "None"))))
(DTypeSig true "implHeadStands" (TyFun (TyCon "KindScope") (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "implHeadStands" ((PVar "sc") (PVar "d")) (EApp (EApp (EVar "allList") (ELam ((PTuple (PVar "iface") (PVar "tys") PWild)) (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))) (EApp (EVar "implDeclsWithReqs") (EListLit (EVar "d")))))
(DTypeSig false "ifaceTakes" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "ifaceTakes" ((PVar "sc") (PVar "o") (PVar "n") (PVar "nArgs")) (EApp (EVar "isNone") (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "None")) (EVar "nArgs"))))
(DTypeSig true "reportIfaceArity" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Int") (TyCon "Bool"))))))))
(DFunDef false "reportIfaceArity" ((PVar "mctx") (PVar "sc") (PVar "o") (PVar "n") (PVar "loc") (PVar "nArgs")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "ifaceArityError") (EVar "sc")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "nArgs")) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "at") (PVar "msg"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EVar "at")) (EVar "msg"))) (DoExpr (EVar "True")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "constraintArgKinds" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))))))
(DFunDef false "constraintArgKinds" ((PVar "kj") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksIfaces") (EVar "o")) (EVar "n")))) (DoExpr (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "arg")) (ETuple (EApp (EApp (EVar "get") (EVar "i")) (EVar "kinds")) (EVar "arg")))) (EVar "args")))))
(DTypeSig false "clashingVars" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Constraint")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "clashingVars" ((PVar "kj") (PVar "cs")) (EBlock (DoLet false false (PVar "required") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "constraintVarKinds") (EVar "kj"))) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBlock (DoLet false false (PVar "kinds") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "w") (PVar "k"))) (EIf (EBinOp "==" (EVar "w") (EVar "v")) (EApp (EVar "Some") (EVar "k")) (EVar "None")))) (EVar "required"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k"))))) (EVar "kinds")) (EApp (EApp (EVar "anyList") (ELam ((PVar "k")) (EApp (EApp (EVar "anyList") (ELam ((PVar "j")) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "j")) (EVar "k"))))) (EVar "kinds")))) (EVar "kinds"))))))) (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "required")))))))
(DTypeSig false "constraintVarKinds" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "constraintVarKinds" ((PVar "kj") (PVar "c")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "arg")) (EMatch (EVar "arg") (arm (PTuple (PCon "Some" (PVar "k")) (PCon "TyVar" (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "v") (EVar "k")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "constraintArgKinds") (EVar "kj")) (EVar "c"))))
(DTypeSig false "argKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "argKindErrors" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "argKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))
(DFunDef false "argKindErrors" ((PVar "kj") (PList) (PCons (PVar "a") (PVar "as2"))) (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EVar "None")) (EVar "a"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "as2")))))
(DTypeSig false "kindAgainst" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyFun (TyCon "Unit") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))))
(DFunDef false "kindAgainst" ((PVar "kj") (PVar "counts") (PVar "loc") (PVar "written") (PVar "applied") (PVar "got") (PCon "Some" (PVar "want"))) (EIf (EApp (EApp (EVar "kindClashes") (EVar "got")) (EVar "want")) (EBlock (DoLet false false (PVar "missing") (EBinOp "-" (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "got"))) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "want"))))) (DoLet false false (PVar "msg") (EIf (EBinOp "&&" (EVar "counts") (EBinOp ">" (EVar "missing") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EApp (EVar "written") (ELit LUnit))) (EBinOp "+" (EVar "applied") (EVar "missing"))) (EVar "applied")) (EFieldAccess (EVar "kj") "kjNames")) (EApp (EApp (EApp (EVar "writtenKindMismatchMsg") (EApp (EVar "written") (ELit LUnit))) (EVar "got")) (EVar "want")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "loc")) (EVar "msg"))))) (EVar "None")))
(DFunDef false "kindAgainst" (PWild PWild PWild PWild PWild PWild (PCon "None")) (EVar "None"))
(DTypeSig false "firstKindError" (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyCon "KindError")))) (TyApp (TyCon "Option") (TyCon "KindError"))))
(DFunDef false "firstKindError" ((PVar "checks")) (EApp (EApp (EVar "findMap") (ELam ((PVar "check")) (EApp (EVar "check") (ELit LUnit)))) (EVar "checks")))
(DTypeSig false "recoveredWrittenType" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recoveredWrittenType" ((PVar "mctx") (PVar "ty")) (EIf (EApp (EApp (EVar "typeErrorsArmed") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "ty"))))) (DoLet false false (PTuple (PVar "out") (PVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (ELit (LInt 0))) (EVar "ty"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "recoveredNames") (EVar "n"))))) (ETuple (EVar "ty") (EListLit))))
(DTypeSig true "writtenTypeRecovers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Bool"))))
(DFunDef false "writtenTypeRecovers" ((PVar "mctx") (PVar "ty")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EApp (EApp (EVar "recoveredWrittenType") (EVar "mctx")) (EVar "ty")))))
(DTypeSig true "recoveredVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "recoveredVariants" ((PVar "mctx") (PVar "o") (PVar "name") (PVar "params") (PVar "variants")) (EBlock (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoLet false false (PVar "items") (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "v")) (EApp (EVar "payloadAstTypes") (EApp (EVar "variantPayload") (EVar "v"))))) (EVar "variants")))) (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EApp (EApp (EApp (EApp (EVar "headParamKinds") (EVar "sc")) (EVar "o")) (EVar "name")) (EVar "params"))) (EVar "items"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "findMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "n")) (EApp (EApp (EApp (EApp (EVar "recoverVariants") (EVar "mctx")) (EVar "kj")) (ELit (LInt 0))) (EVar "variants"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "recoveredNames") (EVar "n"))))) (ETuple (EVar "variants") (EListLit))))))
(DTypeSig false "recoverVariants" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Variant")) (TyTuple (TyApp (TyCon "List") (TyCon "Variant")) (TyCon "Int")))))))
(DFunDef false "recoverVariants" ((PVar "mctx") (PVar "kj") (PVar "n0") (PVar "vs0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (ETuple (EListLit) (EVar "n"))) (clause ((PVar "n") (PCons (PCon "Variant" (PVar "c") (PVar "payload")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "tys") (PVar "n2")) (EApp (EApp (EApp (EApp (EVar "recoverAll") (EVar "mctx")) (EVar "kj")) (EVar "n")) (EApp (EVar "payloadAstTypes") (EVar "payload")))) (DoLet false false (PTuple (PVar "rest2") (PVar "n3")) (EApp (EApp (EVar "go") (EVar "n2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "Variant") (EVar "c")) (EApp (EApp (EVar "payloadWithTypes") (EVar "tys")) (EVar "payload"))) (EVar "rest2")) (EVar "n3"))))))) (EApp (EApp (EVar "go") (EVar "n0")) (EVar "vs0"))))
(DTypeSig false "payloadWithTypes" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyFun (TyCon "ConPayload") (TyCon "ConPayload"))))
(DFunDef false "payloadWithTypes" ((PVar "tys") (PCon "ConPos" PWild)) (EApp (EVar "ConPos") (EVar "tys")))
(DFunDef false "payloadWithTypes" ((PVar "tys") (PCon "ConNamed" (PVar "fields") (PVar "omitted"))) (EApp (EApp (EVar "ConNamed") (EApp (EApp (EApp (EVar "zipWith") (EVar "fieldWithType")) (EVar "fields")) (EVar "tys"))) (EVar "omitted")))
(DTypeSig false "fieldWithType" (TyFun (TyCon "Field") (TyFun (TyCon "Ty") (TyCon "Field"))))
(DFunDef false "fieldWithType" ((PCon "Field" (PVar "name") PWild) (PVar "ty")) (EApp (EApp (EVar "Field") (EVar "name")) (EVar "ty")))
(DTypeSig true "recoveredScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))))
(DFunDef false "recoveredScope" ((PVar "mctx") (PVar "tvs") (PVar "ty")) (EMatch (EApp (EApp (EVar "recoveredWrittenType") (EVar "mctx")) (EVar "ty")) (arm (PTuple PWild (PList)) () (ETuple (EVar "ty") (EVar "tvs"))) (arm (PTuple (PVar "written") (PVar "names")) () (ETuple (EVar "written") (EBinOp "++" (EVar "tvs") (EApp (EApp (EVar "refusedTvMap") (EVar "mctx")) (EVar "names")))))))
(DTypeSig false "recoveredName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "recoveredName" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "$kind$")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "$"))))
(DTypeSig false "recoveredNames" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "recoveredNames" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "++" (EApp (EVar "recoveredNames") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit (EApp (EVar "recoveredName") (EBinOp "-" (EVar "n") (ELit (LInt 1))))))))
(DTypeSig false "judgedAt" (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "judgedAt" ((PCon "Some" (PVar "k"))) (EApp (EVar "kindTypeOnly") (EVar "k")))
(DFunDef false "judgedAt" ((PCon "None")) (EVar "True"))
(DTypeSig false "recoverIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Int"))))))))
(DFunDef false "recoverIn" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PVar "ty")) (EIf (EApp (EVar "not") (EApp (EVar "judgedAt") (EVar "want"))) (ETuple (EVar "ty") (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "c")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false)) (PVar "args")) () (EMatch (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "c")) (arm (PCon "Some" (PVar "params")) () (EBlock (DoLet false false (PVar "misapplied") (EApp (EApp (EApp (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "params")) (EVar "args"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "c")) (EVar "misapplied")) (EVar "loc")) (EVar "params")) (EVar "args"))) (EBinOp "&&" (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EVar "o")) (EVar "c")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rejectedAlias") (EVar "mctx")) (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "params")) (EVar "args")))) (ETuple (EApp (EVar "TyVar") (EApp (EVar "recoveredName") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "params"))) (EVar "n")) (EVar "args")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args"))))) (arm (PTuple (PAs "hd" (PCon "TyVar" (PVar "v"))) (PVar "args")) () (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (DoLet false false (PVar "kinds") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "kindParams") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EVar "kinds")) (EVar "n")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EApp (EVar "recoverForm") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recoverArgs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyCon "Ty") (TyCon "Int")))))))))
(DFunDef false "recoverArgs" ((PVar "mctx") (PVar "kj") (PVar "hd0") (PVar "kinds0") (PVar "n0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "hd") PWild (PVar "n") (PList)) (ETuple (EVar "hd") (EVar "n"))) (clause ((PVar "hd") (PVar "kinds") (PVar "n") (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "k") (PVar "ks")) (EMatch (EVar "kinds") (arm (PCons (PVar "k1") (PVar "more")) () (ETuple (EVar "k1") (EVar "more"))) (arm (PList) () (ETuple (EVar "None") (EListLit))))) (DoLet false false (PTuple (PVar "a2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "k")) (EVar "n")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "TyApp") (EVar "hd")) (EVar "a2"))) (EVar "ks")) (EVar "n2")) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "hd0")) (EVar "kinds0")) (EVar "n0")) (EVar "xs0"))))
(DTypeSig false "recoverForm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Int") (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Int"))))))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") PWild (PVar "n") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PTuple (PVar "a2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n")) (EVar "a"))) (DoLet false false (PTuple (PVar "b2") (PVar "n3")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n2")) (EVar "b"))) (DoExpr (ETuple (EApp (EApp (EVar "TyFun") (EVar "a2")) (EVar "b2")) (EVar "n3")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") PWild (PVar "n") (PCon "TyTuple" (PVar "ts"))) (EBlock (DoLet false false (PTuple (PVar "ts2") (PVar "n2")) (EApp (EApp (EApp (EApp (EVar "recoverAll") (EVar "mctx")) (EVar "kj")) (EVar "n")) (EVar "ts"))) (DoExpr (ETuple (EApp (EVar "TyTuple") (EVar "ts2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyEffect" (PVar "atoms") (PVar "tails") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "atoms")) (EVar "tails")) (EVar "t2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EVar "TyConstrained") (EVar "cs")) (EVar "t2")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyNamed" (PVar "name") (PVar "t") (PVar "d"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyNamed") (EVar "name")) (EVar "t2")) (EVar "d")) (EVar "n2")))))
(DFunDef false "recoverForm" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PCon "TyQual" (PVar "t") (PVar "ps") (PVar "loc"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "t"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyQual") (EVar "t2")) (EVar "ps")) (EVar "loc")) (EVar "n2")))))
(DFunDef false "recoverForm" (PWild PWild PWild (PVar "n") (PVar "ty")) (ETuple (EVar "ty") (EVar "n")))
(DTypeSig false "recoverAll" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Int")))))))
(DFunDef false "recoverAll" ((PVar "mctx") (PVar "kj") (PVar "n0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "n") (PList)) (ETuple (EListLit) (EVar "n"))) (clause ((PVar "n") (PCons (PVar "t") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "t2") (PVar "n2")) (EApp (EApp (EApp (EApp (EApp (EVar "recoverIn") (EVar "mctx")) (EVar "kj")) (EApp (EVar "Some") (EVar "KType"))) (EVar "n")) (EVar "t"))) (DoLet false false (PTuple (PVar "rest2") (PVar "n3")) (EApp (EApp (EVar "go") (EVar "n2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "t2") (EVar "rest2")) (EVar "n3"))))))) (EApp (EApp (EVar "go") (EVar "n0")) (EVar "xs0"))))
(DTypeSig false "rejectedAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "Bool"))))))))
(DFunDef false "rejectedAlias" ((PVar "mctx") (PVar "kj") (PVar "o") (PVar "n") (PVar "params") (PVar "args")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "params")) (EApp (EVar "listLen") (EVar "args"))) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "items") (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs")))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "kindErrorIn") (EApp (EApp (EApp (EVar "kindJudgeOf") (EFieldAccess (EVar "kj") "kjScope")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "params"))) (EVar "items"))) (EApp (EVar "Some") (EVar "KType"))) (EVar "rhs")))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig false "headParamKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "headParamKinds" ((PVar "sc") (PVar "o") (PVar "n") (PVar "ps")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksHeads") (EVar "o")) (EVar "n")))))
(DTypeSig true "checkImplOrphans" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "ImplEnv") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "checkImplOrphans" ((PVar "mctx") (PVar "mid") (PVar "env") (PVar "cur")) (EBlock (DoLet false false (PVar "increments") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "config") "value") "tcIncrements")) (DoLet false true (PVar "increment") (ELam ((PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "increments")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "increments"))))) (DoLet false false (PVar "sc") (EApp (EVar "kindScopeOf") (EVar "mctx"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "orphanRowCheck") (EVar "mctx")) (EVar "increment")) (EApp (EApp (EVar "implOwnerOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mid")))) (EApp (EApp (EVar "filterList") (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "listLen") (EVar "tys"))))))) (EApp (EApp (EVar "ieRowsOwnedBy") (EVar "cur")) (EVar "env")))))))
(DTypeSig false "implOwnerOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "ImplOwner"))))
(DFunDef false "implOwnerOf" ((PVar "gctx") (PVar "mid")) (EBlock (DoLet false false (PVar "config") (EFieldAccess (EFieldAccess (EVar "gctx") "config") "value")) (DoLet false false (PVar "owned") (EIf (EBinOp "==" (EVar "mid") (ELit (LString "__user__"))) (EFieldAccess (EVar "config") "tcFlatEntryIsStdlib") (EBinOp "||" (EBinOp "==" (EVar "mid") (EVar "preludeModuleId")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "config") "tcStdlibOwned"))))) (DoExpr (EIf (EVar "owned") (EApp (EVar "StdlibModule") (EVar "mid")) (EApp (EVar "UserModule") (EVar "mid"))))))
(DTypeSig false "orphanRowCheck" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "ImplOwner") (TyFun (TyCon "ImplRow") (TyCon "Unit"))))))
(DFunDef false "orphanRowCheck" ((PVar "mctx") (PVar "increment") (PVar "owner") (PVar "row")) (EBlock (DoLet false false (PTuple (PVar "iface") (PVar "tys") PWild) (EApp (EVar "ieRowTriple") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "implPlacementAmong") (EVar "increment")) (EVar "owner")) (EVar "iface")) (EVar "tys")) (arm (PCon "Orphan" PWild) ((GBool (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "openedHead") (EVar "mctx")) (EVar "iface")) (EVar "tys"))))) (ELit LUnit)) (arm (PCon "Orphan" (PVar "homes")) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TOrphanImpl")) (EApp (EVar "ieRowLoc") (EVar "row"))) (EApp (EApp (EApp (EVar "orphanImplMsg") (EFieldAccess (EVar "iface") "irName")) (EApp (EVar "orphanHeadText") (EVar "tys"))) (EVar "homes")))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "orphanHeadText" (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String")))
(DFunDef false "orphanHeadText" ((PList (PVar "t"))) (EApp (EVar "ppTy") (EVar "t")))
(DFunDef false "orphanHeadText" ((PVar "tys")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "tys"))))
