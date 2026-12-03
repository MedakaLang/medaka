# META
source_lines=1303
stages=DESUGAR,MARK
# SOURCE
-- tc_mark: the mark pass: rewrite a binding group's method references into marked occurrences
-- before inference. It holds the marker over expressions (`rewriteArgScoped` and its arms), the mark
-- sets and their derivation (`markSetsOf`, `markDictNames`, `methodMarkCtx`, `moduleMarkCtx`), the
-- group and tail-declaration entries (`markGroupClauses`, `markTailDecls`,
-- `markRecursiveOccurrences`), the module's begin and finish rows (`beginModuleMarking`,
-- `finishModuleMarking`), and the write-back of marked clauses over the declarations
-- (`rebuildGroupDecls`).
--
-- Spec: DICT section 4 (occurrence half), section 5, section 8 I7; SHADOW-SEMANTICS S1-NS, S2-DECL.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_groups`, `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_types.{
  GraphCtx(..),
  MarkSets(..),
  SiteCell(..),
  ArgRw(..),
  MarkCtx(..),
  ModuleCtx(..),
  ModuleMarking(..),
  PreludeMarkFacts,
  RecDictApp(..),
  ScopedMember(..),
  TcEnv(..),
  ModuleSeed(..),
  ScopeClass(..),
  ScopeAnswers(..),
  AliasKeyBinding(..),
  driveScopeAnswers,
}
import types.tc_mono.{
  patVarsListTc,
  patVarsTc,
  propParamNamesTc,
}
import types.tc_env.{
  declTopFnNames,
  funDefs,
  ifaceExportsIndex,
  namesToSet,
  allIfaceMethodNames,
}
import types.tc_scope.{
  aliasMethodSpellings,
  nameableIfaceMethodSet,
  withAliasMethodNames,
}
import types.tc_solve.{
  isLocalAbsName,
  returnPosMethodNames,
}
import types.tc_grants.{clausesOf, evOrdinal, grantNameIn}
import frontend.ast.{
  NameRef(..),
  Section(..),
  Arm(..),
  Decl(..),
  DoStmt(..),
  EvId(..),
  Expr(..),
  FieldAssign(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  Ident(..),
  IfaceMethod(..),
  ImplMethod(..),
  InterpPart(..),
  LetBind(..),
  MethodDefault(..),
  Pat(..),
  Route(..),
  isUnminted,
  UsePath(..),
  Ns(..),
  identModule,
  identOriginBuiltin,
}
import types.repr.{
  Mono(..),
  Scheme(..),
}
import support.ordmap.{
  omDelete,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omMapValues,
  OrdMap,
  omSize,
}
import support.util.{
  allList,
  anyList,
  contains,
  dedup,
  filterList,
  listLen,
  lookupAssoc,
}
import types.chain_key.{
  constrainedSigName,
}
import list.{
  reverse,
}
import map as IdMap
import frontend.resolve.{
  ResolvedProgram,
  primitiveConstructors,
  resolvedCore,
  resolvedCoreScope,
  resolvedPreludeScope,
  resolvedRuntime,
  resolvedScopes,
}
import frontend.name_scope.{
  NameBinding(..),
  NameScope,
  bareBinding,
  declaredNames,
  declaredValueSets,
  namespaceBinding,
  occurrenceBinding,
  recordHeadBinding,
  spellingNs,
}
import types.tc_foreign.{
  declExternNames,
}
import types.tc_occurrence.{
  argDispatchIndicesById,
  argDispatchIndices,
  ctorHeadShaped,
  freshEvId,
  indexWithSlot,
  isGrantOnlyEv,
  methodConstraintNames,
  mintMethodCellRaw,
  pushRecDictAppGoal,
}

-- Mint the cells for one `EMethodAt` node and return the id the node carries.
mintMethodCell : ModuleCtx -> EvId
mintMethodCell mctx = mintMethodCellRaw mctx "" None RNone []

-- Mint the cell for one operator site, starting unrouted, and return its id.
mintOpSite : ModuleCtx -> Unit -> EvId
mintOpSite mctx _ = mintSite mctx (OpSite (Ref RNone))

-- Mint the cells for one numeric literal site: an unset float and an unrouted
-- `fromInt` route.
mintLitSite : ModuleCtx -> Unit -> EvId
mintLitSite mctx _ = mintSite mctx (LitSite (Ref None) (Ref RNone))

-- Mint the cell for one field access or record update, starting with the unknown
-- head "".
mintHeadSite : ModuleCtx -> Unit -> EvId
mintHeadSite mctx _ = mintSite mctx (HeadSite (Ref ""))

-- [ev] if it already has a site, else a freshly minted one: a body re-marked after
-- inference keeps the ids inference wrote through.
mintedOr : (Unit -> EvId) -> EvId -> EvId
mintedOr mint ev = if isUnminted ev then mint () else ev

mintSite : ModuleCtx -> SiteCell -> EvId
mintSite mctx cell =
  let ev = freshEvId mctx ()
  let g = mctx.mcGraph.graphRun
  let i = evOrdinal ev - g.evBase
  let arr = indexWithSlot g.siteCells i
  match arrayGetUnsafe i arr
    None => arraySetUnsafe i (Some (ev, cell)) arr
    Some _ => panic "site cell #\{intToString (evOrdinal ev)} minted twice"
  ev

freshLocalAbsName : GraphCtx -> String -> String
freshLocalAbsName gctx x =
  let st = gctx.graphRun.localAbs
  let (mid, k) = st.lasNext.value
  let name = "\{x}$\{mid}$\{intToString k}$lb"
  st.lasNext := (mid, k + 1)
  st.lasMinted := name :: st.lasMinted.value
  name

-- Mint a use node for a name that takes no dictionary, so its grants have an
-- identity to be recorded under.
mintGrantOnly : ModuleCtx -> String -> NameRef -> Expr
mintGrantOnly mctx n r =
  let ev = freshEvId mctx ()
  let st = mctx.mcGraph.graphRun.grants
  st.gsGrantOnly := IdMap.set (evOrdinal ev) () st.gsGrantOnly.value
  EDictAt n r ev

-- A grant-only use that became a dictionary application (a recursive use of a
-- member its group just promoted).
unmarkGrantOnly : GraphCtx -> EvId -> Unit
unmarkGrantOnly gctx ev =
  let st = gctx.graphRun.grants
  st.gsGrantOnly := IdMap.delete (evOrdinal ev) st.gsGrantOnly.value

-- the user program's top-level functions carrying a `=>` constraint in their
-- signature — the set the graph driver dictionary-passes
export
constrainedSigNames : List Decl -> List String
constrainedSigNames prog = flatMap constrainedSigName prog

-- The `ArgRw` hook that records nothing: every marker but the group-recursive one
-- (`markRecursiveOccurrences`) reads the dict application's route out of the goal
-- inference pushes for it, so it has nothing to do at mark time.
noDictHook : String -> EvId -> Unit
noDictHook _ _ = ()

-- Mint one dict-application node and tell the hook about it.
mintDictAt : ModuleCtx -> (String -> EvId -> Unit) -> String -> NameRef -> Expr
mintDictAt mctx onDict n r =
  let ev = freshEvId mctx ()
  onDict n ev
  EDictAt n r ev

-- rewrite a decl body with its own parameters seeded into the bound set.  Mirrors
-- desugar's mapDecl coverage exactly (DFunDef / DInterface / DImpl / DProp /
-- DTest / DAttrib; everything else — incl. DLetGroup — left unchanged),
-- so with the emit path off this would degenerate to the same node set mapProg
-- visits.
prePassDeclScoped : ModuleCtx -> ArgRw -> Decl -> Decl
prePassDeclScoped mctx rw x20 = go x20
  where
    go (DFunDef pub n ps e site bid) =
      DFunDef
        pub
        n
        ps
        (rewriteArgScoped mctx rw (boundOfList (patVarsListTc ps)) e)
        site
        bid
    go (d@(DInterface { methods, ... })) = DInterface { d |
      methods = map (prePassIfaceMethodScoped mctx rw) methods,
    }
    go (d@(DImpl { methods, ... })) =
      DImpl { d | methods = map (prePassImplMethodScoped mctx rw) methods }
    go (DProp pub name params body) =
      DProp
        pub
        name
        params
        (rewriteArgScoped mctx rw (boundOfList (propParamNamesTc params)) body)
    go (DTest pub name body) =
      DTest pub name (rewriteArgScoped mctx rw omEmpty body)
    go (DAttrib attrs d) = DAttrib attrs (go d)
    -- Top-level `let rec … with …` (DLetGroup): mapDecl/the catch-all skip its bodies,
    -- so a constrained-fn occurrence inside a group body would never be rewritten to
    -- EDictAt/EMethodAt → its call site gets no dict route → the dict-passed callee is
    -- under-applied at eval.  Rewrite each clause body with that clause's params scoped
    -- in, exactly like the DFunDef arm.
    go (DLetGroup pub binds) =
      DLetGroup pub (map (prePassLetBindScoped mctx rw) binds)
    go (d@(DTypeSig _ _ _ _ | DExtern _ | DData {} | DUse _ _ _ | DEffect _ _ _ _ _ _ | DTypeAlias {} | DNewtype {})) =
      d

prePassLetBindScoped : ModuleCtx -> ArgRw -> LetBind -> LetBind
prePassLetBindScoped mctx rw (LetBind n clauses site bid) =
  LetBind n (map (prePassFunClauseScoped mctx rw) clauses) site bid

prePassFunClauseScoped : ModuleCtx -> ArgRw -> FunClause -> FunClause
prePassFunClauseScoped mctx rw (FunClause ps e) =
  FunClause ps (rewriteArgScoped mctx rw (boundOfList (patVarsListTc ps)) e)

prePassIfaceMethodScoped : ModuleCtx -> ArgRw -> IfaceMethod -> IfaceMethod
prePassIfaceMethodScoped _mctx _ (IfaceMethod n ty None mloc) =
  IfaceMethod n ty None mloc
prePassIfaceMethodScoped mctx rw (IfaceMethod n ty (Some (MethodDefault clauses)) mloc) =
  IfaceMethod
    n
    ty
    (Some (MethodDefault (map (prePassFunClauseScoped mctx rw) clauses)))
    mloc

prePassImplMethodScoped : ModuleCtx -> ArgRw -> ImplMethod -> ImplMethod
prePassImplMethodScoped mctx rw (ImplMethod n ps e) =
  ImplMethod n ps (rewriteArgScoped mctx rw (boundOfList (patVarsListTc ps)) e)

-- `bound` is an OrdMap keyed by name; membership is `omHasKey`, not a `List String`
-- scanned by `contains` — a deep local nesting (N sequential lets, a reference
-- to an outer binding) made `contains n bound` an O(depth) scan per EVar,
-- O(depth²) over the body (the scope-refs shape).  `boundInsert`/`boundOfList`
-- extend it.  A name maps to "" for an ordinary binder
-- and to the renamed binder for a candidate let binder (`letPatRename`).
boundInsert : List String -> OrdMap String -> OrdMap String
boundInsert [] b = b
boundInsert (n :: rest) b = boundInsert rest (omInsert n "" b)

-- A let binder that `isNonexpansive` may generalize: every such binder must be able
-- to take dictionary parameters, since generalizing one over a class predicate without
-- abstracting it would share one dictionary between uses at different types.  This
-- runs before inference, without the constructor table, so it over-approximates
-- `isCtorAppSpine` by the head's spelling alone.  A candidate that does not generalize
-- with predicates abstracts nothing and its uses stay plain variables.
localAbsCandidate : Expr -> Bool
localAbsCandidate (ELoc _ e) = localAbsCandidate e
localAbsCandidate (EDoOrigin _ e) = localAbsCandidate e
localAbsCandidate (EAnnot e _) = localAbsCandidate e
localAbsCandidate (EHeadAnnot e _) = localAbsCandidate e
localAbsCandidate (ELit _) = True
localAbsCandidate (EVar _) = True
localAbsCandidate (ERef _ _) = True
localAbsCandidate (EMethodAt _ _ _) = True
localAbsCandidate (EDictAt _ _ _) = True
localAbsCandidate (EMethodRef _) = True
localAbsCandidate (ELam _ _) = True
localAbsCandidate (ETuple es) = allList localAbsCandidate es
localAbsCandidate (EListLit es) = allList localAbsCandidate es
localAbsCandidate (app@(EApp _ _)) = localAbsCtorSpine app
localAbsCandidate (ERecordCreate _ _ fs) =
  allList
    (fa => match fa
      FieldAssign _ e => localAbsCandidate e)
    fs
localAbsCandidate (ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EDictApp _ | EVarAt _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  False

localAbsCtorSpine : Expr -> Bool
localAbsCtorSpine (ELoc _ e) = localAbsCtorSpine e
localAbsCtorSpine (EDoOrigin _ e) = localAbsCtorSpine e
localAbsCtorSpine (EApp f x) = localAbsCtorSpine f && localAbsCandidate x
localAbsCtorSpine (EVar name) = ctorHeadShaped name
localAbsCtorSpine (ERef name _) = ctorHeadShaped name
localAbsCtorSpine (ELit _ | ELam _ _ | ELet _ _ _ _ _ | EMatch _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | EFieldAccess _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ELetGroup _ _ | ESection _ | EIndex _ _ | EAnnot _ _ | EHeadAnnot _ _ | EBlock _ | EDo _ _ | EStringInterp _ | EGuards _ | ERecordCreate _ _ _ | ERecordUpdate _ _ _ | EVariantUpdate _ _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  False

localAbsCandidateBind : LetBind -> Bool
localAbsCandidateBind (LetBind _ clauses _ _) =
  anyList localAbsCandidateClause clauses

localAbsCandidateClause : FunClause -> Bool
localAbsCandidateClause (FunClause [] body) = localAbsCandidate body
localAbsCandidateClause (FunClause _ _) = True

-- A candidate let binder is renamed to a name no other binder carries, so the
-- binder and every occurrence of it name ONE binding for the rest of the pipeline;
-- the bound map sends the source name to the new one, and its occurrences are
-- marked `EDictAt` so a use can carry the dictionaries the binder abstracts.  A
-- name that is already one (a tree marked a second time) is an ordinary binder.
letPatRename : GraphCtx -> Pat -> Expr -> OrdMap String -> (Pat, OrdMap String)
letPatRename gctx (PVar x l bid) e1 b
  | localAbsCandidate e1 && not (isLocalAbsName x) =
    let fresh = freshLocalAbsName gctx x
    (PVar fresh l bid, omInsert x fresh b)
letPatRename _gctx p _ b = (p, boundInsert (patVarsTc p) b)

bindsRename : GraphCtx ->
  List LetBind ->
  OrdMap String ->
  (List LetBind, OrdMap String)
bindsRename _gctx [] b = ([], b)
bindsRename gctx ((bind@(LetBind n clauses site bid)) :: rest) b =
  let (n2, b1) =
    if localAbsCandidateBind bind && not (isLocalAbsName n) then
      let fresh = freshLocalAbsName gctx n
      (fresh, omInsert n fresh b)
    else
      (n, boundInsert [n] b)
  let (rest2, b2) = bindsRename gctx rest b1
  (LetBind n2 clauses site bid :: rest2, b2)

boundOfList : List String -> OrdMap String
boundOfList ns = boundInsert ns omEmpty

-- the core scope-threaded rewrite.  `bound` is the set of names in scope as
-- locals at this node.  An `ERef n r` (the module is stamped before it is marked) is
-- marked, and the mark carries `r`.  At that occurrence: the rp arm is scope-blind; the
-- arg-position (`an`) and constrained-fn (`dn`) arms fire only when the name is
-- NOT shadowed by a local.  Binders
-- (ELam/ELet/ELetGroup/EMatch arms/EBlock/EDo + the where/do/guard
-- binders) extend `bound`; every other node recurses into its children with the
-- same `bound`.
rewriteArgScoped : ModuleCtx -> ArgRw -> OrdMap String -> Expr -> Expr
-- Bound: hot compiler path: the core pass lifts a where-go only when every call is a full
-- application, and this function visits children through `map (rewriteArgScoped mctx rw bound)`,
-- so the where-go form allocates a closure over `mctx` and `rw` on every entry.
-- lint-disable-next-line rule-threaded-invariant
rewriteArgScoped mctx (ArgRw rp dn an onDict granted) bound (e@(ERef n r))
  | omHasKey n bound = match omLookup n bound
    Some "" => e
    Some renamed => EDictAt renamed r (freshEvId mctx ())
    None => e
  | omHasKey n rp || omHasKey n an = EMethodAt n r (mintMethodCell mctx)
  | omHasKey n dn = mintDictAt mctx onDict n r
  | granted n = mintGrantOnly mctx n r
  | otherwise = e
-- A plain `EVar` is a name resolve left unresolved, which only a module it rejected
-- keeps; it carries no reference to mark, so it stays as written.
rewriteArgScoped _mctx _ _ (e@(EVar _)) = e
-- A grant-only use of a member its group has just promoted becomes that member's
-- dictionary application, under the same id.
rewriteArgScoped mctx (ArgRw _ dn _ onDict _) _ (EDictAt n r ev)
  | isGrantOnlyEv mctx.mcGraph ev && omHasKey n dn =
    unmarkGrantOnly mctx.mcGraph ev
    onDict n ev
    EDictAt n r ev
  | otherwise = EDictAt n r ev
-- binders
rewriteArgScoped mctx rw bound (ELam ps body) =
  ELam ps (rewriteArgScoped mctx rw (boundInsert (patVarsListTc ps) bound) body)
rewriteArgScoped mctx rw bound (ELet m r p e1 e2) =
  let (p2, after) = letPatRename mctx.mcGraph p e1 bound
  let b1 = if r then after else bound
  ELet
    m
    r
    p2
    (rewriteArgScoped mctx rw b1 e1)
    (rewriteArgScoped mctx rw after e2)
rewriteArgScoped mctx rw bound (ELetGroup binds e2) =
  let (binds2, bnd) = bindsRename mctx.mcGraph binds bound
  ELetGroup
    (map (rewriteArgLetBind mctx rw bnd) binds2)
    (rewriteArgScoped mctx rw bnd e2)
rewriteArgScoped mctx rw bound (EMatch e0 arms) =
  EMatch
    (rewriteArgScoped mctx rw bound e0)
    (map (rewriteArgArm mctx rw bound) arms)
rewriteArgScoped mctx rw bound (EBlock stmts) =
  EBlock (rewriteArgStmts mctx rw bound stmts)
rewriteArgScoped mctx rw bound (EDo d stmts) =
  EDo d (rewriteArgStmts mctx rw bound stmts)
-- non-binder composites: recurse children with the same bound
rewriteArgScoped mctx rw bound (ELoc l e) =
  ELoc l (rewriteArgScoped mctx rw bound e)
rewriteArgScoped mctx rw bound (EDoOrigin l e) =
  EDoOrigin l (rewriteArgScoped mctx rw bound e)
rewriteArgScoped mctx rw bound (EApp f x) =
  EApp (rewriteArgScoped mctx rw bound f) (rewriteArgScoped mctx rw bound x)
rewriteArgScoped mctx rw bound (EIf c t e) =
  EIf
    (rewriteArgScoped mctx rw bound c)
    (rewriteArgScoped mctx rw bound t)
    (rewriteArgScoped mctx rw bound e)
-- An operator site is minted once: `markRecursiveOccurrences` re-marks bodies
-- inference already wrote through these ids, so a minted id passes through.
rewriteArgScoped mctx rw bound (EBinOp op l r ev) =
  let l2 = rewriteArgScoped mctx rw bound l
  let r2 = rewriteArgScoped mctx rw bound r
  EBinOp op l2 r2 (mintedOr (mintOpSite mctx) ev)
rewriteArgScoped mctx rw bound (EUnOp op x ev) =
  let x2 = rewriteArgScoped mctx rw bound x
  EUnOp op x2 (mintedOr (mintOpSite mctx) ev)
rewriteArgScoped mctx rw bound (EInfix op l r) =
  EInfix
    op
    (rewriteArgScoped mctx rw bound l)
    (rewriteArgScoped mctx rw bound r)
rewriteArgScoped mctx rw bound (EFieldAccess e0 n ev) =
  EFieldAccess
    (rewriteArgScoped mctx rw bound e0)
    n
    (mintedOr (mintHeadSite mctx) ev)
rewriteArgScoped mctx rw bound (ETuple es) =
  ETuple (map (rewriteArgScoped mctx rw bound) es)
rewriteArgScoped mctx rw bound (EListLit es) =
  EListLit (map (rewriteArgScoped mctx rw bound) es)
rewriteArgScoped mctx rw bound (EArrayLit es) =
  EArrayLit (map (rewriteArgScoped mctx rw bound) es)
rewriteArgScoped mctx rw bound (ERangeList lo hi i) =
  ERangeList
    (rewriteArgScoped mctx rw bound lo)
    (rewriteArgScoped mctx rw bound hi)
    i
rewriteArgScoped mctx rw bound (ERangeArray lo hi i) =
  ERangeArray
    (rewriteArgScoped mctx rw bound lo)
    (rewriteArgScoped mctx rw bound hi)
    i
rewriteArgScoped mctx rw bound (ESlice e0 lo hi i) =
  ESlice
    (rewriteArgScoped mctx rw bound e0)
    (rewriteArgScoped mctx rw bound lo)
    (rewriteArgScoped mctx rw bound hi)
    i
rewriteArgScoped mctx rw bound (EIndex e0 i) =
  EIndex (rewriteArgScoped mctx rw bound e0) (rewriteArgScoped mctx rw bound i)
rewriteArgScoped mctx rw bound (EAnnot e0 t) =
  EAnnot (rewriteArgScoped mctx rw bound e0) t
rewriteArgScoped mctx rw bound (EHeadAnnot e0 t) =
  EHeadAnnot (rewriteArgScoped mctx rw bound e0) t
rewriteArgScoped mctx rw bound (ERecordCreate n org fs) =
  ERecordCreate n org (map (rewriteArgField mctx rw bound) fs)
rewriteArgScoped mctx rw bound (ERecordUpdate e0 fs ev) =
  ERecordUpdate
    (rewriteArgScoped mctx rw bound e0)
    (map (rewriteArgField mctx rw bound) fs)
    (mintedOr (mintHeadSite mctx) ev)
rewriteArgScoped mctx rw bound (EVariantUpdate c o e0 fs) =
  EVariantUpdate
    c
    o
    (rewriteArgScoped mctx rw bound e0)
    (map (rewriteArgField mctx rw bound) fs)
rewriteArgScoped mctx rw bound (EStringInterp parts) =
  EStringInterp (map (rewriteArgInterp mctx rw bound) parts)
rewriteArgScoped mctx rw bound (EGuards arms) =
  EGuards (map (rewriteArgGuardArm mctx rw bound) arms)
rewriteArgScoped mctx rw bound (ESection (SecRight op e0)) =
  ESection (SecRight op (rewriteArgScoped mctx rw bound e0))
rewriteArgScoped mctx rw bound (ESection (SecLeft e0 op)) =
  ESection (SecLeft (rewriteArgScoped mctx rw bound e0) op)
rewriteArgScoped mctx rw bound (EMapLit n kvs) =
  EMapLit n (map (rewriteArgKv mctx rw bound) kvs)
rewriteArgScoped mctx rw bound (ESetLit n es) =
  ESetLit n (map (rewriteArgScoped mctx rw bound) es)
rewriteArgScoped mctx rw bound (EAsPat x sub) =
  EAsPat x (rewriteArgScoped mctx rw bound sub)
rewriteArgScoped mctx rw bound (EOrPat es) =
  EOrPat (map (rewriteArgScoped mctx rw bound) es)
-- Numeric literals carry a site id that is minted here, like operators.
rewriteArgScoped mctx _ _ (ENumLit n ev lx) =
  ENumLit n (mintedOr (mintLitSite mctx) ev) lx
rewriteArgScoped mctx _ _ (EWideLit hi lo ev lx) =
  EWideLit hi lo (mintedOr (mintOpSite mctx) ev) lx
-- leaves (ELit / EMethodRef / EDictApp / EVarAt / EMethodAt / EDictAt / SecBare)
rewriteArgScoped _mctx _ _ (e@(ESection _ | ELit _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | EMethodAt _ _ _)) =
  e

rewriteArgField : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  FieldAssign ->
  FieldAssign
rewriteArgField mctx rw bound (FieldAssign n e) =
  FieldAssign n (rewriteArgScoped mctx rw bound e)

rewriteArgKv : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  (Expr, Expr) ->
  (Expr, Expr)
rewriteArgKv mctx rw bound (k, v) =
  (rewriteArgScoped mctx rw bound k, rewriteArgScoped mctx rw bound v)

rewriteArgInterp : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  InterpPart ->
  InterpPart
rewriteArgInterp _mctx _ _ (InterpStr s) = InterpStr s
rewriteArgInterp mctx rw bound (InterpExpr e) =
  InterpExpr (rewriteArgScoped mctx rw bound e)

rewriteArgLetBind : ModuleCtx -> ArgRw -> OrdMap String -> LetBind -> LetBind
rewriteArgLetBind mctx rw bound (LetBind n clauses site bid) =
  LetBind n (map (rewriteArgFunClause mctx rw bound) clauses) site bid

rewriteArgFunClause : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  FunClause ->
  FunClause
rewriteArgFunClause mctx rw bound (FunClause ps body) =
  FunClause
    ps
    (rewriteArgScoped mctx rw (boundInsert (patVarsListTc ps) bound) body)

-- a match/function arm: the pattern binds for the guards + body; a `| p <- e`
-- guard binds for later guards + the body (threaded left-to-right).
rewriteArgArm : ModuleCtx -> ArgRw -> OrdMap String -> Arm -> Arm
rewriteArgArm mctx rw bound (Arm p gs body) =
  let b0 = boundInsert (patVarsTc p) bound
  let (gs2, bnd) = rewriteArgGuards mctx rw b0 gs
  Arm p gs2 (rewriteArgScoped mctx rw bnd body)

rewriteArgGuardArm : ModuleCtx -> ArgRw -> OrdMap String -> GuardArm -> GuardArm
rewriteArgGuardArm mctx rw bound (GuardArm gs body) =
  let (gs2, bnd) = rewriteArgGuards mctx rw bound gs
  GuardArm gs2 (rewriteArgScoped mctx rw bnd body)

rewriteArgGuards : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  List Guard ->
  (List Guard, OrdMap String)
rewriteArgGuards mctx rw bound0 xs0 = go bound0 xs0
  where
    go bound [] = ([], bound)
    go bound ((GBool e) :: rest) =
      let e2 = rewriteArgScoped mctx rw bound e
      let (rest2, bnd) = go bound rest
      (GBool e2 :: rest2, bnd)
    go bound ((GBind p e) :: rest) =
      let e2 = rewriteArgScoped mctx rw bound e
      let (rest2, bnd) = go (boundInsert (patVarsTc p) bound) rest
      (GBind p e2 :: rest2, bnd)

-- do/block statements: a DoBind/DoLet pattern binds for SUBSEQUENT
-- statements (a recursive DoLet also for its own RHS).
rewriteArgStmts : ModuleCtx ->
  ArgRw ->
  OrdMap String ->
  List DoStmt ->
  List DoStmt
rewriteArgStmts mctx rw bound0 stmts0 = go bound0 stmts0
  where
    go _ [] = []
    go bound ((DoExpr e) :: rest) =
      DoExpr (rewriteArgScoped mctx rw bound e) :: go bound rest
    go bound ((DoBind p e) :: rest) =
      DoBind p (rewriteArgScoped mctx rw bound e)
        :: go (boundInsert (patVarsTc p) bound) rest
    go bound ((DoLet m r p e site) :: rest) =
      let (p2, after) = letPatRename mctx.mcGraph p e bound
      let b1 = if r then after else bound
      DoLet m r p2 (rewriteArgScoped mctx rw b1 e) site :: go after rest
    go bound ((DoAssign x e) :: rest) =
      DoAssign x (rewriteArgScoped mctx rw bound e) :: go bound rest
    go bound ((DoFieldAssign x fs e) :: rest) =
      DoFieldAssign x fs (rewriteArgScoped mctx rw bound e) :: go bound rest

argRwOf : MarkCtx ->
  OrdMap Unit ->
  (String -> EvId -> Unit) ->
  (String -> Bool) ->
  ArgRw
argRwOf mc dn onDict granted = ArgRw mc.mcRp dn mc.mcAn onDict granted

-- Mark the declarations of one module that are not binding groups (impl, default,
-- prop and test bodies) with the module's final dict-name set.  Binding
-- groups were marked on the schedule (`markGroupClauses`) and are left alone.
export
markTailDecls : ModuleCtx ->
  MarkCtx ->
  OrdMap Unit ->
  (String -> Bool) ->
  List Decl ->
  List Decl
markTailDecls mctx mc dn granted decls =
  map (markTailDecl mctx (argRwOf mc dn noDictHook granted)) decls

markTailDecl : ModuleCtx -> ArgRw -> Decl -> Decl
markTailDecl mctx rw x20 = go x20
  where
    go (d@(DFunDef _ _ _ _ _ _)) = d
    go (d@(DLetGroup _ _)) = d
    go (DAttrib attrs d) = DAttrib attrs (go d)
    go d = prePassDeclScoped mctx rw d

markClauseWith : ModuleCtx -> ArgRw -> (List Pat, Expr) -> (List Pat, Expr)
markClauseWith mctx rw (ps, e) =
  (ps, rewriteArgScoped mctx rw (boundOfList (patVarsListTc ps)) e)

-- `allDecls` IS `coreDecls ++ flatMap snd modules` -- the envelope's
-- `deAllDecls`, see `declEnvDeclsOf` -- and every list split on that seam here is
-- a `flatMap` over decls (`returnPosMethodNames`, `methodConstraintNames`,
-- `argDispatchIndices`, `argDispatchIndicesById`), so `f (xs ++ ys)` is
-- `f xs ++ f ys` for each.  That is what makes the prelude half separable WITHOUT
-- changing the order any of them produces, and the order is observable: `dedup`
-- keeps the first occurrence.  [answers] is what the program's module scopes
-- answer (`DriveInputs.diScopeAnswers`); a drive that never filled it is refused.
export
markSetsOf : GraphCtx ->
  PreludeMarkFacts ->
  List Decl ->
  List (String, List Decl) ->
  List Decl ->
  Option ScopeAnswers ->
  MarkSets
markSetsOf gctx pmf coreDecls modules allDecls answers =
  let scopes = driveScopeAnswers answers
  let units = ("core", coreDecls) :: modules
  let userDecls = flatMap snd modules
  gctx.argDispatchIdxByIdRef :=
    pmf.pmfArgDispatchById ++ argDispatchIndicesById userDecls
  let rpNames = pmf.pmfReturnPos ++ returnPosMethodNames userDecls
  let markSharedNames =
    dedup
      (rpNames ++ pmf.pmfMethodConstraints ++ methodConstraintNames userDecls)
  let graphShadowNames = buildStandaloneShadowsGraph allDecls userDecls
  let ms = MarkSets {
    msMarkRpNames = dedup (markSharedNames ++ graphShadowNames),
    msMarkSharedNames = markSharedNames,
    msGraphShadowNames = graphShadowNames,
    msArgNames = map fst (pmf.pmfArgDispatch ++ argDispatchIndices userDecls),
    msPreludeDictNames = omFromNames pmf.pmfConstrainedNames omEmpty,
    msScopeClass = scopes.saScopeClass,
    msAliasKey = scopes.saAliasKey,
    msReference = scopes.saReference,
    msHeadReference = scopes.saHeadReference,
    msDeclared = declaredIn (("runtime", scopes.saRuntime) :: units),
  }
  gctx.markSetsRef := Some ms
  ms

-- The declarations of each unit by module, private ones included, in the three
-- namespaces a stamped `Global` names.
data UnitDecls = UnitDecls {
  udValues : OrdMap Unit,
  udMethods : OrdMap Unit,
  udCtors : OrdMap Unit,
}

unitDeclsOf : List Decl -> UnitDecls
unitDeclsOf prog =
  let (values, methods) = declaredValueSets prog
  UnitDecls {
    udValues = values,
    udMethods = methods,
    udCtors = omFromNames (declaredNames NsCtor prog) omEmpty,
  }

-- [prog] added to the declarations the units of one module id already hold: the prelude
-- and a program module that carries the id `core` declare the one module's names.
unitInto : OrdMap (List Decl) -> (String, List Decl) -> OrdMap (List Decl)
unitInto m (k, prog) =
  let combined = match omLookup k m
    None => prog
    Some earlier => prog ++ earlier
  omInsert k combined m

-- Installing the index releases the raw declarations held by this lookup.
-- lint-disable-next-line rule-clone-type
data UnitIndex = Unindexed (List Decl) | Indexed UnitDecls

indexedUnit : Ref UnitIndex -> UnitDecls
indexedUnit cell = match !cell
  Indexed table => table
  Unindexed decls =>
    let table = unitDeclsOf decls
    cell := Indexed table
    table

-- Only units named by a stamped reference need a declaration index. A builtin
-- constructor belongs to no unit.
declaredIn : List (String, List Decl) -> Ident -> Bool
declaredIn units =
  let tables =
    omMapValues (ds => Ref (Unindexed ds)) (fold unitInto omEmpty units)
  (i@(Ident ns o n)) =>
    if ns == NsCtor && o == identOriginBuiltin then
      contains n primitiveConstructors
    else match omLookup (identModule i) tables
      None => False
      Some cell => match ns
        NsValue => omHasKey n (indexedUnit cell).udValues
        NsMethod => omHasKey n (indexedUnit cell).udMethods
        NsCtor => omHasKey n (indexedUnit cell).udCtors
        _ => False

-- What the program's module scopes answer, from the scope resolve built for each
-- module (`frontend.resolve.resolvedScopes`), and the runtime catalog those scopes'
-- prelude rung answers from.  Core marks its own names without a scope class,
-- whichever module resolve scoped as `core`; its occurrences are stamped from
-- core's scope under both ids a drive checks core by: `""`, the prelude pass,
-- and `core`, core's text as the program's module.  A type, interface or label
-- of core's text is answered by the program's prelude rung, which binds core's
-- EXPORTED types, interfaces and labels only (`preludeNsBindings` over
-- `expTypeOrigins`, `expIfaceOrigins` and `expEffectOrigins`), not every
-- declaration core's own scope binds: `coreSpacesIn` answers `""` and `core` from
-- that rung.  A private type, interface or label of core would therefore stamp
-- unresolved on a drive that builds the prelude from source, so core must declare
-- none.
export
scopeAnswersOf : ResolvedProgram -> ScopeAnswers
scopeAnswersOf rp =
  let scopes = resolvedScopes rp
  let userScopes = omDelete "core" scopes
  let built = Ref None
  let rung = Ref None
  ScopeAnswers {
    saScopeClass = scopeClassFrom userScopes,
    saAliasKey = aliasKeyFrom userScopes,
    saReference =
      mid =>
        if mid == "" || mid == "core" then
          n => referenceIn (coreScopeIn built scopes rp) n
        else
          referenceFrom userScopes mid,
    saHeadReference = headReferenceOf built scopes rp,
    saNamespace = namespaceReferenceOf rung scopes rp,
    saPrelude =
      core =>
        let scope = resolvedPreludeScope rp core
        ns n => referenceOf (namespaceBinding scope ns n),
    saRuntime = resolvedRuntime rp,
  }

-- What module [mid]'s scope binds a spelling to in a namespace
-- (`namespaceBinding`): core's text under test by its own scope, the prelude's
-- by the program's prelude rung, kept in [rung] for the drive.
namespaceReferenceOf : Ref (Option NameScope) ->
  OrdMap NameScope ->
  ResolvedProgram ->
  String ->
  Ns ->
  String ->
  Option NameRef
namespaceReferenceOf rung scopes rp mid =
  if mid == "" || mid == "core" then
    ns n => referenceOf (namespaceBinding (coreSpacesIn rung scopes rp) ns n)
  else match omLookup mid scopes
    Some scope => ns n => referenceOf (namespaceBinding scope ns n)
    None => _ _ => None

-- What module [mid]'s scope binds a constructor or record head to
-- (`recordHeadBinding`), from the scope `saReference` reads for the same id.
headReferenceOf : Ref (Option NameScope) ->
  OrdMap NameScope ->
  ResolvedProgram ->
  String ->
  String ->
  Option NameRef
headReferenceOf built scopes rp mid =
  if mid == "" || mid == "core" then
    n => referenceOf (recordHeadBinding (coreScopeIn built scopes rp) n)
  else match omLookup mid scopes
    Some scope => n => referenceOf (recordHeadBinding scope n)
    None => _ => None

-- Core's scope, built on the first question and kept in [built] for the drive:
-- the program's own `core` module when it has one (core's text under test,
-- resolved against no prelude), else the scope of the program's prelude, which
-- a prelude-free resolve answers too, with no declaration of core's.  A drive
-- that takes core from its interface stamps none of core's text and never asks.
-- A single file whose text is core's is scoped as `__user__`; that row is never
-- read here, because its own rung names core's constructors and methods as the
-- module's.
coreScopeIn : Ref (Option NameScope) ->
  OrdMap NameScope ->
  ResolvedProgram ->
  NameScope
coreScopeIn built scopes rp = match !built
  Some scope => scope
  None =>
    let scope = match omLookup "core" scopes
      Some own => own
      None => resolvedCoreScope rp
    built := Some scope
    scope

-- The scope core's types, interfaces and labels are answered from: the program's
-- own `core` module when it has one, else the prelude rung over the program's
-- prelude, built on the first question.
coreSpacesIn : Ref (Option NameScope) ->
  OrdMap NameScope ->
  ResolvedProgram ->
  NameScope
coreSpacesIn rung scopes rp = match omLookup "core" scopes
  Some own => own
  None => preludeRungIn rung rp

-- The prelude rung over the program's prelude, kept in [rung] once built.
preludeRungIn : Ref (Option NameScope) -> ResolvedProgram -> NameScope
preludeRungIn rung rp = match !rung
  Some scope => scope
  None =>
    let scope = resolvedPreludeScope rp (resolvedCore rp)
    rung := Some scope
    scope

-- What module [mid]'s scope binds bare [n] to at rungs 2 to 5.
scopeClassFrom : OrdMap NameScope -> String -> String -> ScopeClass
scopeClassFrom scopes mid n = match omLookup mid scopes
  Some scope => scopeClassOf (bareBinding scope n)
  None => ScopeOther

-- What module [mid]'s scope binds alias key [k] to: a member alias's local is a
-- bare name (rung 3), and a dotted spelling is answered by the surfaces of the
-- imports under its alias (L10).  The two never share a key.
aliasKeyFrom : OrdMap NameScope -> String -> String -> AliasKeyBinding
aliasKeyFrom scopes mid k = match omLookup mid scopes
  Some scope => aliasKeyOf (occurrenceBinding scope k)
  None => AliasKeyUnknown

-- The declaration module [mid]'s scope binds [n], bare or dotted, to, in the
-- namespace its spelling names (`spellingNs`): none when the scope binds nothing
-- there or two declarations (a reported resolve error).
referenceFrom : OrdMap NameScope -> String -> String -> Option NameRef
referenceFrom scopes mid n = do
  scope <- omLookup mid scopes
  referenceIn scope n

-- The declaration [scope] binds [n] to, as `referenceFrom` reads it.
referenceIn : NameScope -> String -> Option NameRef
referenceIn scope n = referenceOf (namespaceBinding scope (spellingNs n) n)

referenceOf : Option NameBinding -> Option NameRef
referenceOf (Some (Bound _ i)) = Some (Global i)
referenceOf _ = None

-- A method answers as its own identity, the module's own methods included; a
-- value answers as a value.
aliasKeyOf : Option NameBinding -> AliasKeyBinding
aliasKeyOf (Some (Bound _ (i@(Ident NsMethod _ _)))) = AliasKeyMethod i
aliasKeyOf (Some (Bound _ _)) = AliasKeyValue
aliasKeyOf (Some (Ambiguous _ ids)) =
  let methods = filterMap methodIdentOf ids
  let values = filterMap valueModuleOf ids
  if listLen methods + listLen values == listLen ids then
    AliasKeyAmbiguous methods values
  else
    AliasKeyUnknown
aliasKeyOf None = AliasKeyUnknown

methodIdentOf : Ident -> Option Ident
methodIdentOf (i@(Ident NsMethod _ _)) = Some i
methodIdentOf _ = None

valueModuleOf : Ident -> Option String
valueModuleOf (Ident NsMethod _ _) = None
valueModuleOf i = Some (identModule i)

scopeClassOf : Option NameBinding -> ScopeClass
scopeClassOf (Some (Bound _ (Ident NsMethod _ _))) = ScopeMethod
scopeClassOf (Some (Bound _ _)) = ScopeValue
scopeClassOf _ = ScopeOther

-- What module [mid]'s scope binds bare [n] to at rungs 2 to 5, once the drive's
-- mark sets exist.
export
scopeClassIn : GraphCtx -> String -> String -> ScopeClass
scopeClassIn gctx mid n = match gctx.markSetsRef.value
  Some ms => ms.msScopeClass mid n
  None => ScopeOther

-- Dictionary parameters belong to definitions in this module. An alias is a
-- spelling at a call site and cannot contribute a parameter to another definition.
export
markDictNames : GraphCtx -> String -> List Decl -> List String
markDictNames gctx mid prog =
  constrainedSigNames prog
    ++ optionOr [] (omLookup mid gctx.promotionHarvestRef.value)

-- Mark one binding group's clauses (in the stored, newest-first order the map keeps)
-- with the dict-name set as it stands when the schedule reaches the group.  A use
-- of a member, or of a name whose scheme in [env] quantifies an authority, is
-- given a grant identity: a member's scheme is not known until the group closes.
export
markGroupClauses : ModuleMarking ->
  TcEnv ->
  List String ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
markGroupClauses mm env members grouped =
  let own = omFromNames members omEmpty
  mapGroupClauses
    (markClauseWith
      env.teDyn.dcModule
      (argRwOf mm.mmCtx mm.mmDictSet.value noDictHook (n =>
        omHasKey n own || grantNameIn env n)))
    members
    grouped

export
mapGroupClauses : ((List Pat, Expr) -> (List Pat, Expr)) ->
  List String ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
-- The map keeps a name's clauses newest-first (`groupClausesGo`); `f` is applied in
-- SOURCE order (`clausesOf`) so the evidence ids it mints follow the source, and the
-- result is stored back in the map's own order.
mapGroupClauses _ [] grouped = grouped
mapGroupClauses f (m :: rest) grouped =
  mapGroupClauses
    f
    rest
    (omInsert m (reverse (map f (clausesOf m grouped))) grouped)

-- At group close: the members this group promoted join the dict-name set, and the
-- group's own occurrences of them — the recursive calls, which were still `EVar`
-- when the group was marked because their callee had not generalized — become
-- dict applications.  Each carries the goal `inferDictAtFound`'s recursive arm
-- pushes for a callee that is a placeholder of the current group (`RecDictApp`,
-- realized at the graph-end drain against the callee's now-registered slots): the
-- callee's placeholder mono is the occurrence's instantiated type, the enclosing
-- member is the clause's own.  That arm is the ONLY effect the recursive arm has
-- beyond returning the instantiated type, which the `EVar` path returned too, so
-- rewriting after inference leaves the group's inference unchanged.
export
markRecursiveOccurrences : ModuleCtx ->
  ModuleMarking ->
  List (String, Mono) ->
  List ScopedMember ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
markRecursiveOccurrences mctx mm placeholders scopedMembers grouped =
  -- The promotion list accumulates across groups. Only newly promoted members
  -- need their recursive uses rewritten.
  let promoted = omFromNames mctx.mcCells.promotedRef.value omEmpty
  let fresh =
    filterList
      (m => omHasKey m promoted && not (omHasKey m mm.mmDictSet.value))
      (map (member => member.smName) scopedMembers)
  match fresh
    [] => grouped
    _ =>
      mm.mmDictSet := omFromNames fresh mm.mmDictSet.value
      recMarkMembers
        mctx
        (omFromNames fresh omEmpty)
        placeholders
        scopedMembers
        grouped

recMarkMembers : ModuleCtx ->
  OrdMap Unit ->
  List (String, Mono) ->
  List ScopedMember ->
  OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr))
recMarkMembers mctx dn placeholders xs0 grouped0 = go xs0 grouped0
  where
    go [] grouped = grouped
    go (member :: rest) grouped =
      let m = member.smName
      let onDict =
        callee ev =>
          pushRecDictAppGoal
            mctx.mcGraph
            (RecDictApp
              (Ref [])
              callee
              m
              (placeholderMonoOf callee placeholders)
              member.smScope
              ev)
      let rw = ArgRw omEmpty dn omEmpty onDict (_ => False)
      go rest (mapGroupClauses (markClauseWith mctx rw) [m] grouped)

placeholderMonoOf : String -> List (String, Mono) -> Mono
placeholderMonoOf callee placeholders = match lookupAssoc callee placeholders
  Some v => v
  None =>
    panic "markRecursiveOccurrences: \{callee} is not a member of the group"

-- Write each group's marked clauses back over the declarations that produced them.
-- `funDefs` flattens `DFunDef` clauses and `DLetGroup` bindings in declaration
-- order and `clausesOf` returns a name's clauses in that order, so consuming them
-- head-first as the declarations are walked restores every clause to its own slot.
-- The arms below are `funDefs`' arms, and must stay that set: a declaration shape
-- `funDefs` collects clauses from but this walk passes through would drop those
-- clauses' marks from the returned tree without a panic (the reverse direction
-- panics in `popMarkedClause`).
export
rebuildGroupDecls : OrdMap (List (List Pat, Expr)) -> List Decl -> List Decl
rebuildGroupDecls grouped prog = fst (rebuildGroupDeclsGo grouped omEmpty prog)

rebuildGroupDeclsGo : OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr)) ->
  List Decl ->
  (List Decl, OrdMap (List (List Pat, Expr)))
rebuildGroupDeclsGo _ pending [] = ([], pending)
rebuildGroupDeclsGo grouped pending ((DFunDef pub n _ _ site bid) :: rest) =
  let ((ps, e), pending2) = popMarkedClause grouped pending n
  let (ds, pending3) = rebuildGroupDeclsGo grouped pending2 rest
  (DFunDef pub n ps e site bid :: ds, pending3)
rebuildGroupDeclsGo grouped pending ((DLetGroup pub binds) :: rest) =
  let (binds2, pending2) = rebuildLetBinds grouped pending binds
  let (ds, pending3) = rebuildGroupDeclsGo grouped pending2 rest
  (DLetGroup pub binds2 :: ds, pending3)
rebuildGroupDeclsGo grouped pending ((DAttrib attrs d) :: rest) =
  let (inner, pending2) = rebuildGroupDeclsGo grouped pending [d]
  let (ds, pending3) = rebuildGroupDeclsGo grouped pending2 rest
  (map (d2 => DAttrib attrs d2) inner ++ ds, pending3)
rebuildGroupDeclsGo grouped pending (d :: rest) =
  let (ds, pending2) = rebuildGroupDeclsGo grouped pending rest
  (d :: ds, pending2)

rebuildLetBinds : OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr)) ->
  List LetBind ->
  (List LetBind, OrdMap (List (List Pat, Expr)))
rebuildLetBinds _ pending [] = ([], pending)
rebuildLetBinds grouped pending ((LetBind n clauses site bid) :: rest) =
  let (clauses2, pending2) = rebuildFunClauses grouped pending n clauses
  let (binds, pending3) = rebuildLetBinds grouped pending2 rest
  (LetBind n clauses2 site bid :: binds, pending3)

rebuildFunClauses : OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr)) ->
  String ->
  List FunClause ->
  (List FunClause, OrdMap (List (List Pat, Expr)))
rebuildFunClauses grouped pending0 n xs0 = go pending0 xs0
  where
    go pending [] = ([], pending)
    go pending (_ :: rest) =
      let ((ps, e), pending2) = popMarkedClause grouped pending n
      let (cs, pending3) = go pending2 rest
      (FunClause ps e :: cs, pending3)

-- The next unconsumed marked clause of [n]: `pending` holds the clauses not yet
-- written back, in source order, minted from `clausesOf` on first use.
popMarkedClause : OrdMap (List (List Pat, Expr)) ->
  OrdMap (List (List Pat, Expr)) ->
  String ->
  ((List Pat, Expr), OrdMap (List (List Pat, Expr)))
popMarkedClause grouped pending n =
  let remaining = match omLookup n pending
    Some cs => cs
    None => clausesOf n grouped
  match remaining
    c :: cs => (c, omInsert n cs pending)
    [] => panic "rebuildGroupDecls: no marked clause left for \{n}"

-- Graph-wide standalone-shadow names: every top-level funDef name in [userDecls] (the user
-- modules, NOT core) that is also an interface method name anywhere in [allDecls].
buildStandaloneShadowsGraph : List Decl -> List Decl -> List String
buildStandaloneShadowsGraph allDecls userDecls =
  -- INDEX, not a list: this probes once per user funDef, so a `contains` over the
  -- interface-method names is O(funDefs x methods) -- quadratic on a program whose
  -- interface count and top-level binding count grow together.
  let methodNames = omFromNames (allIfaceMethodNames allDecls) omEmpty
  dedup (filter (n => omHasKey n methodNames) (map fst (funDefs userDecls)))

-- Method nameability and standalone availability are independent. The wrapper
-- admits standalone routes only for this module's definitions or actual imported
-- standalone descriptors, never for private functions elsewhere in the graph.
methodMarkCtx : GraphCtx -> MarkSets -> String -> List Decl -> MarkCtx
methodMarkCtx gctx ms "" coreProg
  | omSize (ifaceExportsIndex gctx ()) == 0 = MarkCtx {
    mcRp = omFromNames ms.msMarkRpNames omEmpty,
    mcAn = omFromNames ms.msArgNames omEmpty,
  }
  | otherwise =
    let nameable = nameableIfaceMethodSet gctx "" coreProg
    let keep = n => omHasKey n nameable
    MarkCtx {
      mcRp = omFromNames (filterList keep ms.msMarkRpNames) omEmpty,
      mcAn = omFromNames (filterList keep ms.msArgNames) omEmpty,
    }
methodMarkCtx gctx ms mid prog
  -- fail OPEN when the graph index is absent: an unscoped mark set is today's behaviour,
  -- an empty one filters out every imported shadow name, and `build` ships a binary
  -- that segfaults on a NULL element-dict route.
  -- Guard the index this arm actually reads: the body reads `meIfaceExports`, so the
  -- guard tests that and not its sibling `meExports` — testing one while reading the
  -- other is an implicit conjunction of exactly the kind the registry keying ratchet
  -- exists to forbid.  Run with an empty iface index, the other arm would filter out
  -- every imported and prelude shadow name, failing closed into that empty-set failure.
  | omSize (ifaceExportsIndex gctx ()) == 0 =
    let aliasRows = aliasMethodSpellings gctx mid prog
    MarkCtx {
      mcRp =
        withAliasMethodNames
          aliasRows
          (omFromNames
            (dedup (ms.msMarkSharedNames ++ ms.msGraphShadowNames))
            omEmpty),
      mcAn = withAliasMethodNames aliasRows (omFromNames ms.msArgNames omEmpty),
    }
  | otherwise =
    -- S1-NS (b), the closure invariant.  The spec requires the predicate deciding
    -- SHADOW-HOOD to be a SUPERSET of the one deciding DISPATCH ELIGIBILITY, and rules two
    -- different predicates at the two sites non-conformant whichever way they differ.
    --
    -- The invariant is about inputs to dispatch, not about sets or selectors.
    -- `rewriteArgScoped` dispatches on `rp` and `an`, so each of those
    -- inputs must be filtered, `rpNames` included: an unfiltered `rpNames` makes
    -- dispatch-eligibility a strict superset of shadow-hood, and a return-position
    -- method of a non-nameable interface then runs with no diagnostic (`run` gave 777
    -- against a built binary of 42, both exit 0).
    --
    -- THE ENUMERATION, so the next reader checks the SET rather than trusting a sentence.
    -- Every input `rewriteArgScoped` can turn into an `EMethodAt` is filtered here:
    --   * `rpNames`   — return-position method names AND method-level-constraint method
    --                   names (`markSharedNames` concatenates both).  BOTH are interface
    --                   METHOD names — each walks `DInterface`'s `methods` — so both are the
    --                   same kind of set as `argNames` and both are filtered.
    --   * `argNames`  — arg-position dispatch indices.
    -- The dict-name set is the ONE input deliberately NOT filtered, and it is not an input to
    -- dispatch at all: it produces `EDictAt`, a dict application of a `=>`-constrained
    -- FUNCTION, which selects no impl from a receiver.  Filtering it would drop a dict
    -- argument and UNDER-APPLY the callee (`unbound identifier: $dict_…`, the Phase-134
    -- shape) — so it is disjoint by node kind, not by name, and that is probed rather than
    -- argued (see `test/shadow_fixtures/`'s return-position cells and the PR body).
    --
    -- The nameable-interface filter decides only the names the module's scope
    -- leaves unbound or ambiguous, an interface in the graph that no import
    -- reached; a name the scope binds is decided by its binding in
    -- `ladderMarkCtx`.
    let nameable = nameableIfaceMethodSet gctx mid prog
    let keep n = match ms.msScopeClass mid n
      ScopeOther => omHasKey n nameable
      _ => True
    let aliasRows = aliasMethodSpellings gctx mid prog
    MarkCtx {
      mcRp =
        withAliasMethodNames
          aliasRows
          (omFromNames
            (dedup
              (filterList keep ms.msMarkSharedNames
                ++ filterList keep ms.msGraphShadowNames))
            omEmpty),
      mcAn =
        withAliasMethodNames
          aliasRows
          (omFromNames (filterList keep ms.msArgNames) omEmpty),
    }

-- `moduleMarkCtx ms mid prog`: core (`mid == ""`) is marked with the unsplit set and
-- the core-scoped shadow map.  A user module gets the split set, scoped by the
-- filter below.
--
-- CORE'S rp/arg SETS ARE S1-FILTERED TOO, and the argument that they need not be is
-- retired.  It read: "core's references to its own standalones are all mangled
-- `core__<n>` by the time this runs, so neither set can match one."  Mangling now
-- runs AFTER elaboration, so core's references carry the names its author
-- wrote and a USER interface method spelled like a core standalone matches them.
-- MEASURED on `test/prelude_shadow_census.ledger`'s own probe shape — `interface Ifc c
-- where identity : c -> Int` beside `impl Ifc Int`, in a module that defines no
-- `identity` — `check` and `run` accept and print 1 while `build` died `E-PANIC: no
-- impl of method 'identity' for type 'List'`: core's own `identity` call, on a `List`,
-- had been rewritten to a dispatch on the USER's interface.  Four ledger rows
-- (`identity`, `otherwise`, `arbitraryList`, `arbitraryString`) moved PASS -> FAIL_BUILD
-- that way.  The rule applied: an interface declared in a USER module is not
-- nameable in `core`, so no `core.mdk` occurrence is one of its method occurrences.
-- Same fail-OPEN guard as `methodMarkCtx`: an absent graph index leaves the sets
-- unfiltered rather than emptying them.
export
moduleMarkCtx : GraphCtx -> MarkSets -> String -> List Decl -> MarkCtx
moduleMarkCtx gctx ms mid prog =
  let candidates = methodMarkCtx gctx ms mid prog
  -- A module's own extern denotes itself wherever the module spells it, as its
  -- own function named like an interface method does (SHADOW-SEMANTICS S2's
  -- definer arm), so its occurrences are never method occurrences.
  let externs = namesToSet (declExternNames prog) omEmpty
  MarkCtx {
    mcRp = IdMap.difference candidates.mcRp externs,
    mcAn = IdMap.difference candidates.mcAn externs,
  }

-- [mc] without the names the module's scope binds to a value at rungs 2 to 5,
-- the prelude's values included.  Such a name is an ordinary reference wherever
-- it is written (docs/spec/SHADOW-SEMANTICS.md L5), so no occurrence of it
-- becomes a method occurrence; a name bound to a method keeps its marking.
ladderMarkCtx : (String -> ScopeClass) -> MarkCtx -> MarkCtx
ladderMarkCtx scopeOf mc =
  let marked n = scopeOf n /= ScopeValue
  MarkCtx {
    mcRp = IdMap.filterWithKey (n _ => marked n) mc.mcRp,
    mcAn = IdMap.filterWithKey (n _ => marked n) mc.mcAn,
  }

-- Install the module's marking state at module start.  Reads the graph's mark sets
-- off the driver preamble; a Module arm reached without one is a driver bug, and
-- fails loud rather than marking nothing.
export
beginModuleMarking : ModuleCtx ->
  String ->
  List Decl ->
  OrdMap NameRef ->
  ModuleSeed ->
  Unit
beginModuleMarking mctx mid prog top seed =
  let ms =
    optionOrPanic
      "checkBodyImpl: Module arm entered with no mark sets (no driver preamble ran)"
      mctx.mcGraph.markSetsRef.value
  -- A name in the module's own top scope shadows every imported spelling. Its
  -- signature can require dictionaries now, or its group can infer them later.
  let inherited = match mid
    "" => []
    _ =>
      let prelude =
        filterList
          (n => not (omHasKey n seed.msImportedNames))
          (omKeys ms.msPreludeDictNames)
      filterList
        (n => not (omHasKey n top))
        (prelude ++ seed.msImportedDictNames)
  mctx.mcGraph.graphRun.localAbs.lasNext := (mid, 0)
  mctx.mcGraph.graphRun.localAbs.lasMinted := []
  let candidates = moduleMarkCtx mctx.mcGraph ms mid prog
  mctx.mcCells.markingRef := Some ModuleMarking {
    mmCtx = ladderMarkCtx (ms.msScopeClass mid) candidates,
    mmTop = top,
    mmDictSet =
      Ref (omFromNames (constrainedSigNames prog ++ inherited) omEmpty),
    mmUserNames = omFromNames (declTopFnNames prog) seed.msImportedNames,
    mmExterns = omFromNames (declExternNames prog) seed.msImportedExterns,
  }

-- The module's marked tree: its binding groups' marked clauses written back into the
-- declarations in source order, then the remaining bodies (impl, default, prop,
-- test) marked with the module's final dict-name set — they are inferred
-- after every group, so every promotion the module made is in the set by then.
export
finishModuleMarking : ModuleMarking ->
  TcEnv ->
  OrdMap (List (List Pat, Expr)) ->
  List Decl ->
  List Decl
finishModuleMarking mm env grouped prog =
  markTailDecls
    env.teDyn.dcModule
    mm.mmCtx
    mm.mmDictSet.value
    (grantNameIn env)
    (rebuildGroupDecls grouped prog)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "MarkSets" true) (mem "SiteCell" true) (mem "ArgRw" true) (mem "MarkCtx" true) (mem "ModuleCtx" true) (mem "ModuleMarking" true) (mem "PreludeMarkFacts" false) (mem "RecDictApp" true) (mem "ScopedMember" true) (mem "TcEnv" true) (mem "ModuleSeed" true) (mem "ScopeClass" true) (mem "ScopeAnswers" true) (mem "AliasKeyBinding" true) (mem "driveScopeAnswers" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declTopFnNames" false) (mem "funDefs" false) (mem "ifaceExportsIndex" false) (mem "namesToSet" false) (mem "allIfaceMethodNames" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "aliasMethodSpellings" false) (mem "nameableIfaceMethodSet" false) (mem "withAliasMethodNames" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false) (mem "returnPosMethodNames" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesOf" false) (mem "evOrdinal" false) (mem "grantNameIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Section" true) (mem "Arm" true) (mem "Decl" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Route" true) (mem "isUnminted" false) (mem "UsePath" true) (mem "Ns" true) (mem "identModule" false) (mem "identOriginBuiltin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "OrdMap" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "constrainedSigName" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "primitiveConstructors" false) (mem "resolvedCore" false) (mem "resolvedCoreScope" false) (mem "resolvedPreludeScope" false) (mem "resolvedRuntime" false) (mem "resolvedScopes" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameScope" false) (mem "bareBinding" false) (mem "declaredNames" false) (mem "declaredValueSets" false) (mem "namespaceBinding" false) (mem "occurrenceBinding" false) (mem "recordHeadBinding" false) (mem "spellingNs" false))))
(DUse false (UseGroup ("types" "tc_foreign") ((mem "declExternNames" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "argDispatchIndicesById" false) (mem "argDispatchIndices" false) (mem "ctorHeadShaped" false) (mem "freshEvId" false) (mem "indexWithSlot" false) (mem "isGrantOnlyEv" false) (mem "methodConstraintNames" false) (mem "mintMethodCellRaw" false) (mem "pushRecDictAppGoal" false))))
(DTypeSig false "mintMethodCell" (TyFun (TyCon "ModuleCtx") (TyCon "EvId")))
(DFunDef false "mintMethodCell" ((PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "mintMethodCellRaw") (EVar "mctx")) (ELit (LString ""))) (EVar "None")) (EVar "RNone")) (EListLit)))
(DTypeSig false "mintOpSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintOpSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EVar "OpSite") (EApp (EVar "Ref") (EVar "RNone")))))
(DTypeSig false "mintLitSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintLitSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EApp (EVar "LitSite") (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "RNone")))))
(DTypeSig false "mintHeadSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintHeadSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EVar "HeadSite") (EApp (EVar "Ref") (ELit (LString ""))))))
(DTypeSig false "mintedOr" (TyFun (TyFun (TyCon "Unit") (TyCon "EvId")) (TyFun (TyCon "EvId") (TyCon "EvId"))))
(DFunDef false "mintedOr" ((PVar "mint") (PVar "ev")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EApp (EVar "mint") (ELit LUnit)) (EVar "ev")))
(DTypeSig false "mintSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SiteCell") (TyCon "EvId"))))
(DFunDef false "mintSite" ((PVar "mctx") (PVar "cell")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "i") (EBinOp "-" (EApp (EVar "evOrdinal") (EVar "ev")) (EFieldAccess (EVar "g") "evBase"))) (DoLet false false (PVar "arr") (EApp (EApp (EVar "indexWithSlot") (EFieldAccess (EVar "g") "siteCells")) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "ev") (EVar "cell")))) (EVar "arr"))) (arm (PCon "Some" PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "site cell #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "evOrdinal") (EVar "ev"))))) (ELit (LString " minted twice"))))))) (DoExpr (EVar "ev"))))
(DTypeSig false "freshLocalAbsName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshLocalAbsName" ((PVar "gctx") (PVar "x")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (DoLet false false (PTuple (PVar "mid") (PVar "k")) (EFieldAccess (EFieldAccess (EVar "st") "lasNext") "value")) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "$lb")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasNext")) (ETuple (EVar "mid") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasMinted")) (EBinOp "::" (EVar "name") (EFieldAccess (EFieldAccess (EVar "st") "lasMinted") "value")))) (DoExpr (EVar "name"))))
(DTypeSig false "mintGrantOnly" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Expr")))))
(DFunDef false "mintGrantOnly" ((PVar "mctx") (PVar "n") (PVar "r")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "gsGrantOnly")) (EApp (EApp (EApp (EVar "IdMap.set") (EApp (EVar "evOrdinal") (EVar "ev"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "st") "gsGrantOnly") "value")))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))))
(DTypeSig false "unmarkGrantOnly" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyCon "Unit"))))
(DFunDef false "unmarkGrantOnly" ((PVar "gctx") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "gsGrantOnly")) (EApp (EApp (EVar "IdMap.delete") (EApp (EVar "evOrdinal") (EVar "ev"))) (EFieldAccess (EFieldAccess (EVar "st") "gsGrantOnly") "value"))))))
(DTypeSig true "constrainedSigNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedSigNames" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "constrainedSigName")) (EVar "prog")))
(DTypeSig false "noDictHook" (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))))
(DFunDef false "noDictHook" (PWild PWild) (ELit LUnit))
(DTypeSig false "mintDictAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Expr"))))))
(DFunDef false "mintDictAt" ((PVar "mctx") (PVar "onDict") (PVar "n") (PVar "r")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "onDict") (EVar "n")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))))
(DTypeSig false "prePassDeclScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "prePassDeclScoped" ((PVar "mctx") (PVar "rw") (PVar "x20")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))) (EVar "site")) (EVar "bid"))) (clause ((PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EApp (EVar "prePassIfaceMethodScoped") (EVar "mctx")) (EVar "rw"))) (EVar "methods")))))) (clause ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EVar "map") (EApp (EApp (EVar "prePassImplMethodScoped") (EVar "mctx")) (EVar "rw"))) (EVar "methods")))))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "propParamNamesTc") (EVar "params")))) (EVar "body")))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "body"))) (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "omEmpty")) (EVar "body")))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "d")))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "prePassLetBindScoped") (EVar "mctx")) (EVar "rw"))) (EVar "binds")))) (clause ((PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d")))) (EApp (EVar "go") (EVar "x20"))))
(DTypeSig false "prePassLetBindScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "LetBind") (TyCon "LetBind")))))
(DFunDef false "prePassLetBindScoped" ((PVar "mctx") (PVar "rw") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "prePassFunClauseScoped") (EVar "mctx")) (EVar "rw"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "prePassFunClauseScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "FunClause") (TyCon "FunClause")))))
(DFunDef false "prePassFunClauseScoped" ((PVar "mctx") (PVar "rw") (PCon "FunClause" (PVar "ps") (PVar "e"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig false "prePassIfaceMethodScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod")))))
(DFunDef false "prePassIfaceMethodScoped" ((PVar "_mctx") PWild (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "prePassIfaceMethodScoped" ((PVar "mctx") (PVar "rw") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EVar "map") (EApp (EApp (EVar "prePassFunClauseScoped") (EVar "mctx")) (EVar "rw"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "prePassImplMethodScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))))
(DFunDef false "prePassImplMethodScoped" ((PVar "mctx") (PVar "rw") (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig false "boundInsert" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "boundInsert" ((PList) (PVar "b")) (EVar "b"))
(DFunDef false "boundInsert" ((PCons (PVar "n") (PVar "rest")) (PVar "b")) (EApp (EApp (EVar "boundInsert") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit (LString ""))) (EVar "b"))))
(DTypeSig false "localAbsCandidate" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "localAbsCandidate" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "ELit" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EMethodRef" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "allList") (EVar "localAbsCandidate")) (EVar "es")))
(DFunDef false "localAbsCandidate" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "allList") (EVar "localAbsCandidate")) (EVar "es")))
(DFunDef false "localAbsCandidate" ((PAs "app" (PCon "EApp" PWild PWild))) (EApp (EVar "localAbsCtorSpine") (EVar "app")))
(DFunDef false "localAbsCandidate" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "allList") (ELam ((PVar "fa")) (EMatch (EVar "fa") (arm (PCon "FieldAssign" PWild (PVar "e")) () (EApp (EVar "localAbsCandidate") (EVar "e")))))) (EVar "fs")))
(DFunDef false "localAbsCandidate" ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "localAbsCtorSpine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "localAbsCtorSpine" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localAbsCtorSpine") (EVar "e")))
(DFunDef false "localAbsCtorSpine" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localAbsCtorSpine") (EVar "e")))
(DFunDef false "localAbsCtorSpine" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "&&" (EApp (EVar "localAbsCtorSpine") (EVar "f")) (EApp (EVar "localAbsCandidate") (EVar "x"))))
(DFunDef false "localAbsCtorSpine" ((PCon "EVar" (PVar "name"))) (EApp (EVar "ctorHeadShaped") (EVar "name")))
(DFunDef false "localAbsCtorSpine" ((PCon "ERef" (PVar "name") PWild)) (EApp (EVar "ctorHeadShaped") (EVar "name")))
(DFunDef false "localAbsCtorSpine" ((POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "localAbsCandidateBind" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "localAbsCandidateBind" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "localAbsCandidateClause")) (EVar "clauses")))
(DTypeSig false "localAbsCandidateClause" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "localAbsCandidateClause" ((PCon "FunClause" (PList) (PVar "body"))) (EApp (EVar "localAbsCandidate") (EVar "body")))
(DFunDef false "localAbsCandidateClause" ((PCon "FunClause" PWild PWild)) (EVar "True"))
(DTypeSig false "letPatRename" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyTuple (TyCon "Pat") (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "letPatRename" ((PVar "gctx") (PCon "PVar" (PVar "x") (PVar "l") (PVar "bid")) (PVar "e1") (PVar "b")) (EIf (EBinOp "&&" (EApp (EVar "localAbsCandidate") (EVar "e1")) (EApp (EVar "not") (EApp (EVar "isLocalAbsName") (EVar "x")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "freshLocalAbsName") (EVar "gctx")) (EVar "x"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "fresh")) (EVar "l")) (EVar "bid")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "fresh")) (EVar "b"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "letPatRename" ((PVar "_gctx") (PVar "p") PWild (PVar "b")) (ETuple (EVar "p") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "b"))))
(DTypeSig false "bindsRename" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "bindsRename" ((PVar "_gctx") (PList) (PVar "b")) (ETuple (EListLit) (EVar "b")))
(DFunDef false "bindsRename" ((PVar "gctx") (PCons (PAs "bind" (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (PVar "rest")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n2") (PVar "b1")) (EIf (EBinOp "&&" (EApp (EVar "localAbsCandidateBind") (EVar "bind")) (EApp (EVar "not") (EApp (EVar "isLocalAbsName") (EVar "n")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "freshLocalAbsName") (EVar "gctx")) (EVar "n"))) (DoExpr (ETuple (EVar "fresh") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "fresh")) (EVar "b"))))) (ETuple (EVar "n") (EApp (EApp (EVar "boundInsert") (EListLit (EVar "n"))) (EVar "b"))))) (DoLet false false (PTuple (PVar "rest2") (PVar "b2")) (EApp (EApp (EApp (EVar "bindsRename") (EVar "gctx")) (EVar "rest")) (EVar "b1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n2")) (EVar "clauses")) (EVar "site")) (EVar "bid")) (EVar "rest2")) (EVar "b2")))))
(DTypeSig false "boundOfList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "boundOfList" ((PVar "ns")) (EApp (EApp (EVar "boundInsert") (EVar "ns")) (EVar "omEmpty")))
(DTypeSig false "rewriteArgScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PCon "ArgRw" (PVar "rp") (PVar "dn") (PVar "an") (PVar "onDict") (PVar "granted")) (PVar "bound") (PAs "e" (PCon "ERef" (PVar "n") (PVar "r")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "bound")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "e")) (arm (PCon "Some" (PVar "renamed")) () (EApp (EApp (EApp (EVar "EDictAt") (EVar "renamed")) (EVar "r")) (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit)))) (arm (PCon "None") () (EVar "e"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "rp")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "an"))) (EApp (EApp (EApp (EVar "EMethodAt") (EVar "n")) (EVar "r")) (EApp (EVar "mintMethodCell") (EVar "mctx"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "dn")) (EApp (EApp (EApp (EApp (EVar "mintDictAt") (EVar "mctx")) (EVar "onDict")) (EVar "n")) (EVar "r")) (EIf (EApp (EVar "granted") (EVar "n")) (EApp (EApp (EApp (EVar "mintGrantOnly") (EVar "mctx")) (EVar "n")) (EVar "r")) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DFunDef false "rewriteArgScoped" ((PVar "_mctx") PWild PWild (PAs "e" (PCon "EVar" PWild))) (EVar "e"))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PCon "ArgRw" PWild (PVar "dn") PWild (PVar "onDict") PWild) PWild (PCon "EDictAt" (PVar "n") (PVar "r") (PVar "ev"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "dn"))) (EBlock (DoExpr (EApp (EApp (EVar "unmarkGrantOnly") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev"))) (DoExpr (EApp (EApp (EVar "onDict") (EVar "n")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELam" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "ELam") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "after")) (EApp (EApp (EApp (EApp (EVar "letPatRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "p")) (EVar "e1")) (EVar "bound"))) (DoLet false false (PVar "b1") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EVar "p2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "b1")) (EVar "e1"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "after")) (EVar "e2"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "binds2") (PVar "bnd")) (EApp (EApp (EApp (EVar "bindsRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "binds")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgLetBind") (EVar "mctx")) (EVar "rw")) (EVar "bnd"))) (EVar "binds2"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "e2"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgArm") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "arms"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EApp (EApp (EVar "rewriteArgStmts") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "stmts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EApp (EApp (EVar "rewriteArgStmts") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "stmts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "f"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "x"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "c"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "t"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "ev"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "l"))) (DoLet false false (PVar "r2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") (PVar "ev"))) (EBlock (DoLet false false (PVar "x2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EVar "x2")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "l"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "r"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EFieldAccess" (PVar "e0") (PVar "n") (PVar "ev"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "n")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintHeadSite") (EVar "mctx"))) (EVar "ev"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "i"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "t")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "t")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERecordCreate" (PVar "n") (PVar "org") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev"))) (EApp (EApp (EApp (EVar "ERecordUpdate") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintHeadSite") (EVar "mctx"))) (EVar "ev"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EVariantUpdate" (PVar "c") (PVar "o") (PVar "e0") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "c")) (EVar "o")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgInterp") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "parts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgGuardArm") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "arms"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e0")))) (EApp (EVar "ESection") (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0")))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e0") (PVar "op")))) (EApp (EVar "ESection") (EApp (EApp (EVar "SecLeft") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "op"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgKv") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "kvs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EAsPat" (PVar "x") (PVar "sub"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "sub"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") PWild PWild (PCon "ENumLit" (PVar "n") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintLitSite") (EVar "mctx"))) (EVar "ev"))) (EVar "lx")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") PWild PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))) (EVar "lx")))
(DFunDef false "rewriteArgScoped" ((PVar "_mctx") PWild PWild (PAs "e" (POr (PCon "ESection" PWild) (PCon "ELit" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild)))) (EVar "e"))
(DTypeSig false "rewriteArgField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))))
(DFunDef false "rewriteArgField" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DTypeSig false "rewriteArgKv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "rewriteArgKv" ((PVar "mctx") (PVar "rw") (PVar "bound") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "k")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "v"))))
(DTypeSig false "rewriteArgInterp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))))
(DFunDef false "rewriteArgInterp" ((PVar "_mctx") PWild PWild (PCon "InterpStr" (PVar "s"))) (EApp (EVar "InterpStr") (EVar "s")))
(DFunDef false "rewriteArgInterp" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DTypeSig false "rewriteArgLetBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "LetBind") (TyCon "LetBind"))))))
(DFunDef false "rewriteArgLetBind" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "rewriteArgFunClause") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "rewriteArgFunClause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "FunClause") (TyCon "FunClause"))))))
(DFunDef false "rewriteArgFunClause" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "rewriteArgArm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Arm") (TyCon "Arm"))))))
(DFunDef false "rewriteArgArm" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoLet false false (PTuple (PVar "gs2") (PVar "bnd")) (EApp (EApp (EApp (EApp (EVar "rewriteArgGuards") (EVar "mctx")) (EVar "rw")) (EVar "b0")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "gs2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "body"))))))
(DTypeSig false "rewriteArgGuardArm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))))
(DFunDef false "rewriteArgGuardArm" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "bnd")) (EApp (EApp (EApp (EApp (EVar "rewriteArgGuards") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "gs"))) (DoExpr (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "body"))))))
(DTypeSig false "rewriteArgGuards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "rewriteArgGuards" ((PVar "mctx") (PVar "rw") (PVar "bound0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (ETuple (EListLit) (EVar "bound"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "bnd")) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EVar "e2")) (EVar "rest2")) (EVar "bnd"))))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "bnd")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "e2")) (EVar "rest2")) (EVar "bnd"))))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0"))))
(DTypeSig false "rewriteArgStmts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "rewriteArgStmts" ((PVar "mctx") (PVar "rw") (PVar "bound0") (PVar "stmts0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoBind") (EVar "p")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "after")) (EApp (EApp (EApp (EApp (EVar "letPatRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "p")) (EVar "e")) (EVar "bound"))) (DoLet false false (PVar "b1") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "b1")) (EVar "e"))) (EVar "site")) (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoFieldAssign" (PVar "x") (PVar "fs") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "DoFieldAssign") (EVar "x")) (EVar "fs")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "stmts0"))))
(DTypeSig false "argRwOf" (TyFun (TyCon "MarkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "ArgRw"))))))
(DFunDef false "argRwOf" ((PVar "mc") (PVar "dn") (PVar "onDict") (PVar "granted")) (EApp (EApp (EApp (EApp (EApp (EVar "ArgRw") (EFieldAccess (EVar "mc") "mcRp")) (EVar "dn")) (EFieldAccess (EVar "mc") "mcAn")) (EVar "onDict")) (EVar "granted")))
(DTypeSig true "markTailDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MarkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "markTailDecls" ((PVar "mctx") (PVar "mc") (PVar "dn") (PVar "granted") (PVar "decls")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "markTailDecl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "argRwOf") (EVar "mc")) (EVar "dn")) (EVar "noDictHook")) (EVar "granted")))) (EVar "decls")))
(DTypeSig false "markTailDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "markTailDecl" ((PVar "mctx") (PVar "rw") (PVar "x20")) (ELetGroup ((lgb "go" (clause ((PAs "d" (PCon "DFunDef" PWild PWild PWild PWild PWild PWild))) (EVar "d")) (clause ((PAs "d" (PCon "DLetGroup" PWild PWild))) (EVar "d")) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "d")))) (clause ((PVar "d")) (EApp (EApp (EApp (EVar "prePassDeclScoped") (EVar "mctx")) (EVar "rw")) (EVar "d"))))) (EApp (EVar "go") (EVar "x20"))))
(DTypeSig false "markClauseWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "markClauseWith" ((PVar "mctx") (PVar "rw") (PTuple (PVar "ps") (PVar "e"))) (ETuple (EVar "ps") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig true "markSetsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PreludeMarkFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "MarkSets"))))))))
(DFunDef false "markSetsOf" ((PVar "gctx") (PVar "pmf") (PVar "coreDecls") (PVar "modules") (PVar "allDecls") (PVar "answers")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "driveScopeAnswers") (EVar "answers"))) (DoLet false false (PVar "units") (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreDecls")) (EVar "modules"))) (DoLet false false (PVar "userDecls") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "modules"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "gctx") "argDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfArgDispatchById") (EApp (EVar "argDispatchIndicesById") (EVar "userDecls"))))) (DoLet false false (PVar "rpNames") (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfReturnPos") (EApp (EVar "returnPosMethodNames") (EVar "userDecls")))) (DoLet false false (PVar "markSharedNames") (EApp (EVar "dedup") (EBinOp "++" (EBinOp "++" (EVar "rpNames") (EFieldAccess (EVar "pmf") "pmfMethodConstraints")) (EApp (EVar "methodConstraintNames") (EVar "userDecls"))))) (DoLet false false (PVar "graphShadowNames") (EApp (EApp (EVar "buildStandaloneShadowsGraph") (EVar "allDecls")) (EVar "userDecls"))) (DoLet false false (PVar "ms") (ERecordCreate "MarkSets" ((fa "msMarkRpNames" (EApp (EVar "dedup") (EBinOp "++" (EVar "markSharedNames") (EVar "graphShadowNames")))) (fa "msMarkSharedNames" (EVar "markSharedNames")) (fa "msGraphShadowNames" (EVar "graphShadowNames")) (fa "msArgNames" (EApp (EApp (EVar "map") (EVar "fst")) (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfArgDispatch") (EApp (EVar "argDispatchIndices") (EVar "userDecls"))))) (fa "msPreludeDictNames" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "pmf") "pmfConstrainedNames")) (EVar "omEmpty"))) (fa "msScopeClass" (EFieldAccess (EVar "scopes") "saScopeClass")) (fa "msAliasKey" (EFieldAccess (EVar "scopes") "saAliasKey")) (fa "msReference" (EFieldAccess (EVar "scopes") "saReference")) (fa "msHeadReference" (EFieldAccess (EVar "scopes") "saHeadReference")) (fa "msDeclared" (EApp (EVar "declaredIn") (EBinOp "::" (ETuple (ELit (LString "runtime")) (EFieldAccess (EVar "scopes") "saRuntime")) (EVar "units"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "gctx") "markSetsRef")) (EApp (EVar "Some") (EVar "ms")))) (DoExpr (EVar "ms"))))
(DData Private "UnitDecls" () ((variant "UnitDecls" (ConNamed (field "udValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "udMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "udCtors" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "unitDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "UnitDecls")))
(DFunDef false "unitDeclsOf" ((PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "prog"))) (DoExpr (ERecordCreate "UnitDecls" ((fa "udValues" (EVar "values")) (fa "udMethods" (EVar "methods")) (fa "udCtors" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "declaredNames") (EVar "NsCtor")) (EVar "prog"))) (EVar "omEmpty"))))))))
(DTypeSig false "unitInto" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "unitInto" ((PVar "m") (PTuple (PVar "k") (PVar "prog"))) (EBlock (DoLet false false (PVar "combined") (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "earlier")) () (EBinOp "++" (EVar "prog") (EVar "earlier"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "combined")) (EVar "m")))))
(DData Private "UnitIndex" () ((variant "Unindexed" (ConPos (TyApp (TyCon "List") (TyCon "Decl")))) (variant "Indexed" (ConPos (TyCon "UnitDecls")))) ())
(DTypeSig false "indexedUnit" (TyFun (TyApp (TyCon "Ref") (TyCon "UnitIndex")) (TyCon "UnitDecls")))
(DFunDef false "indexedUnit" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Indexed" (PVar "table")) () (EVar "table")) (arm (PCon "Unindexed" (PVar "decls")) () (EBlock (DoLet false false (PVar "table") (EApp (EVar "unitDeclsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "cell")) (EApp (EVar "Indexed") (EVar "table")))) (DoExpr (EVar "table"))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Ident") (TyCon "Bool"))))
(DFunDef false "declaredIn" ((PVar "units")) (EBlock (DoLet false false (PVar "tables") (EApp (EApp (EVar "omMapValues") (ELam ((PVar "ds")) (EApp (EVar "Ref") (EApp (EVar "Unindexed") (EVar "ds"))))) (EApp (EApp (EApp (EVar "fold") (EVar "unitInto")) (EVar "omEmpty")) (EVar "units")))) (DoExpr (ELam ((PAs "i" (PCon "Ident" (PVar "ns") (PVar "o") (PVar "n")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EBinOp "==" (EVar "o") (EVar "identOriginBuiltin"))) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "primitiveConstructors")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "identModule") (EVar "i"))) (EVar "tables")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "cell")) () (EMatch (EVar "ns") (arm (PCon "NsValue") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udValues"))) (arm (PCon "NsMethod") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udMethods"))) (arm (PCon "NsCtor") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udCtors"))) (arm PWild () (EVar "False"))))))))))
(DTypeSig true "scopeAnswersOf" (TyFun (TyCon "ResolvedProgram") (TyCon "ScopeAnswers")))
(DFunDef false "scopeAnswersOf" ((PVar "rp")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "resolvedScopes") (EVar "rp"))) (DoLet false false (PVar "userScopes") (EApp (EApp (EVar "omDelete") (ELit (LString "core"))) (EVar "scopes"))) (DoLet false false (PVar "built") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "rung") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ERecordCreate "ScopeAnswers" ((fa "saScopeClass" (EApp (EVar "scopeClassFrom") (EVar "userScopes"))) (fa "saAliasKey" (EApp (EVar "aliasKeyFrom") (EVar "userScopes"))) (fa "saReference" (ELam ((PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "n")) (EApp (EApp (EVar "referenceIn") (EApp (EApp (EApp (EVar "coreScopeIn") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (EVar "n"))) (EApp (EApp (EVar "referenceFrom") (EVar "userScopes")) (EVar "mid"))))) (fa "saHeadReference" (EApp (EApp (EApp (EVar "headReferenceOf") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (fa "saNamespace" (EApp (EApp (EApp (EVar "namespaceReferenceOf") (EVar "rung")) (EVar "scopes")) (EVar "rp"))) (fa "saPrelude" (ELam ((PVar "core")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "resolvedPreludeScope") (EVar "rp")) (EVar "core"))) (DoExpr (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EVar "ns")) (EVar "n")))))))) (fa "saRuntime" (EApp (EVar "resolvedRuntime") (EVar "rp"))))))))
(DTypeSig false "namespaceReferenceOf" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))))))
(DFunDef false "namespaceReferenceOf" ((PVar "rung") (PVar "scopes") (PVar "rp") (PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EApp (EApp (EApp (EVar "coreSpacesIn") (EVar "rung")) (EVar "scopes")) (EVar "rp"))) (EVar "ns")) (EVar "n")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EVar "ns")) (EVar "n"))))) (arm (PCon "None") () (ELam (PWild PWild) (EVar "None"))))))
(DTypeSig false "headReferenceOf" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))))
(DFunDef false "headReferenceOf" ((PVar "built") (PVar "scopes") (PVar "rp") (PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EVar "recordHeadBinding") (EApp (EApp (EApp (EVar "coreScopeIn") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (EVar "n")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (ELam ((PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EVar "recordHeadBinding") (EVar "scope")) (EVar "n"))))) (arm (PCon "None") () (ELam (PWild) (EVar "None"))))))
(DTypeSig false "coreScopeIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))))
(DFunDef false "coreScopeIn" ((PVar "built") (PVar "scopes") (PVar "rp")) (EMatch (EUnOp "!" (EVar "built")) (arm (PCon "Some" (PVar "scope")) () (EVar "scope")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "scope") (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "scopes")) (arm (PCon "Some" (PVar "own")) () (EVar "own")) (arm (PCon "None") () (EApp (EVar "resolvedCoreScope") (EVar "rp"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "built")) (EApp (EVar "Some") (EVar "scope")))) (DoExpr (EVar "scope"))))))
(DTypeSig false "coreSpacesIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))))
(DFunDef false "coreSpacesIn" ((PVar "rung") (PVar "scopes") (PVar "rp")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "scopes")) (arm (PCon "Some" (PVar "own")) () (EVar "own")) (arm (PCon "None") () (EApp (EApp (EVar "preludeRungIn") (EVar "rung")) (EVar "rp")))))
(DTypeSig false "preludeRungIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope"))))
(DFunDef false "preludeRungIn" ((PVar "rung") (PVar "rp")) (EMatch (EUnOp "!" (EVar "rung")) (arm (PCon "Some" (PVar "scope")) () (EVar "scope")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "resolvedPreludeScope") (EVar "rp")) (EApp (EVar "resolvedCore") (EVar "rp")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "rung")) (EApp (EVar "Some") (EVar "scope")))) (DoExpr (EVar "scope"))))))
(DTypeSig false "scopeClassFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))))
(DFunDef false "scopeClassFrom" ((PVar "scopes") (PVar "mid") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (EApp (EVar "scopeClassOf") (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "n")))) (arm (PCon "None") () (EVar "ScopeOther"))))
(DTypeSig false "aliasKeyFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))))
(DFunDef false "aliasKeyFrom" ((PVar "scopes") (PVar "mid") (PVar "k")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (EApp (EVar "aliasKeyOf") (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "k")))) (arm (PCon "None") () (EVar "AliasKeyUnknown"))))
(DTypeSig false "referenceFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))
(DFunDef false "referenceFrom" ((PVar "scopes") (PVar "mid") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes"))) (ELam ((PVar "scope")) (EApp (EApp (EVar "referenceIn") (EVar "scope")) (EVar "n")))))
(DTypeSig false "referenceIn" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DFunDef false "referenceIn" ((PVar "scope") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EApp (EVar "spellingNs") (EVar "n"))) (EVar "n"))))
(DTypeSig false "referenceOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyApp (TyCon "Option") (TyCon "NameRef"))))
(DFunDef false "referenceOf" ((PCon "Some" (PCon "Bound" PWild (PVar "i")))) (EApp (EVar "Some") (EApp (EVar "Global") (EVar "i"))))
(DFunDef false "referenceOf" (PWild) (EVar "None"))
(DTypeSig false "aliasKeyOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyCon "AliasKeyBinding")))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Bound" PWild (PAs "i" (PCon "Ident" (PCon "NsMethod") PWild PWild))))) (EApp (EVar "AliasKeyMethod") (EVar "i")))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Bound" PWild PWild))) (EVar "AliasKeyValue"))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Ambiguous" PWild (PVar "ids")))) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EVar "filterMap") (EVar "methodIdentOf")) (EVar "ids"))) (DoLet false false (PVar "values") (EApp (EApp (EVar "filterMap") (EVar "valueModuleOf")) (EVar "ids"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "methods")) (EApp (EVar "listLen") (EVar "values"))) (EApp (EVar "listLen") (EVar "ids"))) (EApp (EApp (EVar "AliasKeyAmbiguous") (EVar "methods")) (EVar "values")) (EVar "AliasKeyUnknown")))))
(DFunDef false "aliasKeyOf" ((PCon "None")) (EVar "AliasKeyUnknown"))
(DTypeSig false "methodIdentOf" (TyFun (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "methodIdentOf" ((PAs "i" (PCon "Ident" (PCon "NsMethod") PWild PWild))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "methodIdentOf" (PWild) (EVar "None"))
(DTypeSig false "valueModuleOf" (TyFun (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "valueModuleOf" ((PCon "Ident" (PCon "NsMethod") PWild PWild)) (EVar "None"))
(DFunDef false "valueModuleOf" ((PVar "i")) (EApp (EVar "Some") (EApp (EVar "identModule") (EVar "i"))))
(DTypeSig false "scopeClassOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyCon "ScopeClass")))
(DFunDef false "scopeClassOf" ((PCon "Some" (PCon "Bound" PWild (PCon "Ident" (PCon "NsMethod") PWild PWild)))) (EVar "ScopeMethod"))
(DFunDef false "scopeClassOf" ((PCon "Some" (PCon "Bound" PWild PWild))) (EVar "ScopeValue"))
(DFunDef false "scopeClassOf" (PWild) (EVar "ScopeOther"))
(DTypeSig true "scopeClassIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))))
(DFunDef false "scopeClassIn" ((PVar "gctx") (PVar "mid") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid")) (EVar "n"))) (arm (PCon "None") () (EVar "ScopeOther"))))
(DTypeSig true "markDictNames" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "markDictNames" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EBinOp "++" (EApp (EVar "constrainedSigNames") (EVar "prog")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "promotionHarvestRef") "value")))))
(DTypeSig true "markGroupClauses" (TyFun (TyCon "ModuleMarking") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "markGroupClauses" ((PVar "mm") (PVar "env") (PVar "members") (PVar "grouped")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EVar "members")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "mapGroupClauses") (EApp (EApp (EVar "markClauseWith") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "argRwOf") (EFieldAccess (EVar "mm") "mmCtx")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")) (EVar "noDictHook")) (ELam ((PVar "n")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own")) (EApp (EApp (EVar "grantNameIn") (EVar "env")) (EVar "n"))))))) (EVar "members")) (EVar "grouped")))))
(DTypeSig true "mapGroupClauses" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))
(DFunDef false "mapGroupClauses" (PWild (PList) (PVar "grouped")) (EVar "grouped"))
(DFunDef false "mapGroupClauses" ((PVar "f") (PCons (PVar "m") (PVar "rest")) (PVar "grouped")) (EApp (EApp (EApp (EVar "mapGroupClauses") (EVar "f")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EApp (EVar "reverse") (EApp (EApp (EVar "map") (EVar "f")) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "grouped"))))
(DTypeSig true "markRecursiveOccurrences" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleMarking") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "markRecursiveOccurrences" ((PVar "mctx") (PVar "mm") (PVar "placeholders") (PVar "scopedMembers") (PVar "grouped")) (EBlock (DoLet false false (PVar "promoted") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")) (EVar "omEmpty"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "promoted")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")))))) (EApp (EApp (EVar "map") (ELam ((PVar "member")) (EFieldAccess (EVar "member") "smName"))) (EVar "scopedMembers")))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "grouped")) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "mm") "mmDictSet")) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recMarkMembers") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EVar "omEmpty"))) (EVar "placeholders")) (EVar "scopedMembers")) (EVar "grouped")))))))))
(DTypeSig false "recMarkMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "recMarkMembers" ((PVar "mctx") (PVar "dn") (PVar "placeholders") (PVar "xs0") (PVar "grouped0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grouped")) (EVar "grouped")) (clause ((PCons (PVar "member") (PVar "rest")) (PVar "grouped")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "onDict") (ELam ((PVar "callee") (PVar "ev")) (EApp (EApp (EVar "pushRecDictAppGoal") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "RecDictApp") (EApp (EVar "Ref") (EListLit))) (EVar "callee")) (EVar "m")) (EApp (EApp (EVar "placeholderMonoOf") (EVar "callee")) (EVar "placeholders"))) (EFieldAccess (EVar "member") "smScope")) (EVar "ev"))))) (DoLet false false (PVar "rw") (EApp (EApp (EApp (EApp (EApp (EVar "ArgRw") (EVar "omEmpty")) (EVar "dn")) (EVar "omEmpty")) (EVar "onDict")) (ELam (PWild) (EVar "False")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "mapGroupClauses") (EApp (EApp (EVar "markClauseWith") (EVar "mctx")) (EVar "rw"))) (EListLit (EVar "m"))) (EVar "grouped")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "grouped0"))))
(DTypeSig false "placeholderMonoOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Mono"))))
(DFunDef false "placeholderMonoOf" ((PVar "callee") (PVar "placeholders")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "callee")) (EVar "placeholders")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "markRecursiveOccurrences: ")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString " is not a member of the group")))))))
(DTypeSig true "rebuildGroupDecls" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rebuildGroupDecls" ((PVar "grouped") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "omEmpty")) (EVar "prog"))))
(DTypeSig false "rebuildGroupDeclsGo" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "rebuildGroupDeclsGo" (PWild (PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending")))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PTuple (PVar "ps") (PVar "e")) (PVar "pending2")) (EApp (EApp (EApp (EVar "popMarkedClause") (EVar "grouped")) (EVar "pending")) (EVar "n"))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e")) (EVar "site")) (EVar "bid")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DLetGroup" (PVar "pub") (PVar "binds")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "binds2") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildLetBinds") (EVar "grouped")) (EVar "pending")) (EVar "binds"))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EVar "binds2")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "inner") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending")) (EListLit (EVar "d")))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "d2")) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2")))) (EVar "inner")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "ds") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "d") (EVar "ds")) (EVar "pending2")))))
(DTypeSig false "rebuildLetBinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "rebuildLetBinds" (PWild (PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending")))
(DFunDef false "rebuildLetBinds" ((PVar "grouped") (PVar "pending") (PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "clauses2") (PVar "pending2")) (EApp (EApp (EApp (EApp (EVar "rebuildFunClauses") (EVar "grouped")) (EVar "pending")) (EVar "n")) (EVar "clauses"))) (DoLet false false (PTuple (PVar "binds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildLetBinds") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "clauses2")) (EVar "site")) (EVar "bid")) (EVar "binds")) (EVar "pending3")))))
(DTypeSig false "rebuildFunClauses" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "rebuildFunClauses" ((PVar "grouped") (PVar "pending0") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending"))) (clause ((PVar "pending") (PCons PWild (PVar "rest"))) (EBlock (DoLet false false (PTuple (PTuple (PVar "ps") (PVar "e")) (PVar "pending2")) (EApp (EApp (EApp (EVar "popMarkedClause") (EVar "grouped")) (EVar "pending")) (EVar "n"))) (DoLet false false (PTuple (PVar "cs") (PVar "pending3")) (EApp (EApp (EVar "go") (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "e")) (EVar "cs")) (EVar "pending3"))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "xs0"))))
(DTypeSig false "popMarkedClause" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "popMarkedClause" ((PVar "grouped") (PVar "pending") (PVar "n")) (EBlock (DoLet false false (PVar "remaining") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "pending")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EApp (EApp (EVar "clausesOf") (EVar "n")) (EVar "grouped"))))) (DoExpr (EMatch (EVar "remaining") (arm (PCons (PVar "c") (PVar "cs")) () (ETuple (EVar "c") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "cs")) (EVar "pending")))) (arm (PList) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "rebuildGroupDecls: no marked clause left for ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))))))
(DTypeSig false "buildStandaloneShadowsGraph" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "buildStandaloneShadowsGraph" ((PVar "allDecls") (PVar "userDecls")) (EBlock (DoLet false false (PVar "methodNames") (EApp (EApp (EVar "omFromNames") (EApp (EVar "allIfaceMethodNames") (EVar "allDecls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EVar "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "methodNames")))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "funDefs") (EVar "userDecls"))))))))
(DTypeSig false "methodMarkCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MarkSets") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MarkCtx"))))))
(DFunDef false "methodMarkCtx" ((PVar "gctx") (PVar "ms") (PLit (LString "")) (PVar "coreProg")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EApp (EApp (EVar "ifaceExportsIndex") (EVar "gctx")) (ELit LUnit))) (ELit (LInt 0))) (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msMarkRpNames")) (EVar "omEmpty"))) (fa "mcAn" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msArgNames")) (EVar "omEmpty"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nameable") (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (ELit (LString ""))) (EVar "coreProg"))) (DoLet false false (PVar "keep") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "nameable")))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msMarkRpNames"))) (EVar "omEmpty"))) (fa "mcAn" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msArgNames"))) (EVar "omEmpty"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "methodMarkCtx" ((PVar "gctx") (PVar "ms") (PVar "mid") (PVar "prog")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EApp (EApp (EVar "ifaceExportsIndex") (EVar "gctx")) (ELit LUnit))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "aliasRows") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dedup") (EBinOp "++" (EFieldAccess (EVar "ms") "msMarkSharedNames") (EFieldAccess (EVar "ms") "msGraphShadowNames")))) (EVar "omEmpty")))) (fa "mcAn" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msArgNames")) (EVar "omEmpty")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nameable") (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoLet false true (PVar "keep") (ELam ((PVar "n")) (EMatch (EApp (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid")) (EVar "n")) (arm (PCon "ScopeOther") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "nameable"))) (arm PWild () (EVar "True"))))) (DoLet false false (PVar "aliasRows") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msMarkSharedNames")) (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msGraphShadowNames"))))) (EVar "omEmpty")))) (fa "mcAn" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msArgNames"))) (EVar "omEmpty")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "moduleMarkCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MarkSets") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MarkCtx"))))))
(DFunDef false "moduleMarkCtx" ((PVar "gctx") (PVar "ms") (PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "methodMarkCtx") (EVar "gctx")) (EVar "ms")) (EVar "mid")) (EVar "prog"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declExternNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "candidates") "mcRp")) (EVar "externs"))) (fa "mcAn" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "candidates") "mcAn")) (EVar "externs"))))))))
(DTypeSig false "ladderMarkCtx" (TyFun (TyFun (TyCon "String") (TyCon "ScopeClass")) (TyFun (TyCon "MarkCtx") (TyCon "MarkCtx"))))
(DFunDef false "ladderMarkCtx" ((PVar "scopeOf") (PVar "mc")) (EBlock (DoLet false true (PVar "marked") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "scopeOf") (EVar "n")) (EVar "ScopeValue")))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "n") PWild) (EApp (EVar "marked") (EVar "n")))) (EFieldAccess (EVar "mc") "mcRp"))) (fa "mcAn" (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "n") PWild) (EApp (EVar "marked") (EVar "n")))) (EFieldAccess (EVar "mc") "mcAn"))))))))
(DTypeSig true "beginModuleMarking" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyFun (TyCon "ModuleSeed") (TyCon "Unit")))))))
(DFunDef false "beginModuleMarking" ((PVar "mctx") (PVar "mid") (PVar "prog") (PVar "top") (PVar "seed")) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "checkBodyImpl: Module arm entered with no mark sets (no driver preamble ran)"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value"))) (DoLet false false (PVar "inherited") (EMatch (EVar "mid") (arm (PLit (LString "")) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedNames"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "ms") "msPreludeDictNames")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "top"))))) (EBinOp "++" (EVar "prelude") (EFieldAccess (EVar "seed") "msImportedDictNames")))))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasNext")) (ETuple (EVar "mid") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasMinted")) (EListLit))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "moduleMarkCtx") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ms")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef")) (EApp (EVar "Some") (ERecordCreate "ModuleMarking" ((fa "mmCtx" (EApp (EApp (EVar "ladderMarkCtx") (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid"))) (EVar "candidates"))) (fa "mmTop" (EVar "top")) (fa "mmDictSet" (EApp (EVar "Ref") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "constrainedSigNames") (EVar "prog")) (EVar "inherited"))) (EVar "omEmpty")))) (fa "mmUserNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EFieldAccess (EVar "seed") "msImportedNames"))) (fa "mmExterns" (EApp (EApp (EVar "omFromNames") (EApp (EVar "declExternNames") (EVar "prog"))) (EFieldAccess (EVar "seed") "msImportedExterns"))))))))))
(DTypeSig true "finishModuleMarking" (TyFun (TyCon "ModuleMarking") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "finishModuleMarking" ((PVar "mm") (PVar "env") (PVar "grouped") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "markTailDecls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "mm") "mmCtx")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")) (EApp (EVar "grantNameIn") (EVar "env"))) (EApp (EApp (EVar "rebuildGroupDecls") (EVar "grouped")) (EVar "prog"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true) (mem "MarkSets" true) (mem "SiteCell" true) (mem "ArgRw" true) (mem "MarkCtx" true) (mem "ModuleCtx" true) (mem "ModuleMarking" true) (mem "PreludeMarkFacts" false) (mem "RecDictApp" true) (mem "ScopedMember" true) (mem "TcEnv" true) (mem "ModuleSeed" true) (mem "ScopeClass" true) (mem "ScopeAnswers" true) (mem "AliasKeyBinding" true) (mem "driveScopeAnswers" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "patVarsListTc" false) (mem "patVarsTc" false) (mem "propParamNamesTc" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "declTopFnNames" false) (mem "funDefs" false) (mem "ifaceExportsIndex" false) (mem "namesToSet" false) (mem "allIfaceMethodNames" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "aliasMethodSpellings" false) (mem "nameableIfaceMethodSet" false) (mem "withAliasMethodNames" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false) (mem "returnPosMethodNames" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "clausesOf" false) (mem "evOrdinal" false) (mem "grantNameIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Section" true) (mem "Arm" true) (mem "Decl" true) (mem "DoStmt" true) (mem "EvId" true) (mem "Expr" true) (mem "FieldAssign" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "Ident" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "InterpPart" true) (mem "LetBind" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "Route" true) (mem "isUnminted" false) (mem "UsePath" true) (mem "Ns" true) (mem "identModule" false) (mem "identOriginBuiltin" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "OrdMap" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "listLen" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("types" "chain_key") ((mem "constrainedSigName" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolvedProgram" false) (mem "primitiveConstructors" false) (mem "resolvedCore" false) (mem "resolvedCoreScope" false) (mem "resolvedPreludeScope" false) (mem "resolvedRuntime" false) (mem "resolvedScopes" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "NameBinding" true) (mem "NameScope" false) (mem "bareBinding" false) (mem "declaredNames" false) (mem "declaredValueSets" false) (mem "namespaceBinding" false) (mem "occurrenceBinding" false) (mem "recordHeadBinding" false) (mem "spellingNs" false))))
(DUse false (UseGroup ("types" "tc_foreign") ((mem "declExternNames" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "argDispatchIndicesById" false) (mem "argDispatchIndices" false) (mem "ctorHeadShaped" false) (mem "freshEvId" false) (mem "indexWithSlot" false) (mem "isGrantOnlyEv" false) (mem "methodConstraintNames" false) (mem "mintMethodCellRaw" false) (mem "pushRecDictAppGoal" false))))
(DTypeSig false "mintMethodCell" (TyFun (TyCon "ModuleCtx") (TyCon "EvId")))
(DFunDef false "mintMethodCell" ((PVar "mctx")) (EApp (EApp (EApp (EApp (EApp (EVar "mintMethodCellRaw") (EVar "mctx")) (ELit (LString ""))) (EVar "None")) (EVar "RNone")) (EListLit)))
(DTypeSig false "mintOpSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintOpSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EVar "OpSite") (EApp (EVar "Ref") (EVar "RNone")))))
(DTypeSig false "mintLitSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintLitSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EApp (EVar "LitSite") (EApp (EVar "Ref") (EVar "None"))) (EApp (EVar "Ref") (EVar "RNone")))))
(DTypeSig false "mintHeadSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EvId"))))
(DFunDef false "mintHeadSite" ((PVar "mctx") PWild) (EApp (EApp (EVar "mintSite") (EVar "mctx")) (EApp (EVar "HeadSite") (EApp (EVar "Ref") (ELit (LString ""))))))
(DTypeSig false "mintedOr" (TyFun (TyFun (TyCon "Unit") (TyCon "EvId")) (TyFun (TyCon "EvId") (TyCon "EvId"))))
(DFunDef false "mintedOr" ((PVar "mint") (PVar "ev")) (EIf (EApp (EVar "isUnminted") (EVar "ev")) (EApp (EVar "mint") (ELit LUnit)) (EVar "ev")))
(DTypeSig false "mintSite" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "SiteCell") (TyCon "EvId"))))
(DFunDef false "mintSite" ((PVar "mctx") (PVar "cell")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "g") (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun")) (DoLet false false (PVar "i") (EBinOp "-" (EApp (EVar "evOrdinal") (EVar "ev")) (EFieldAccess (EVar "g") "evBase"))) (DoLet false false (PVar "arr") (EApp (EApp (EVar "indexWithSlot") (EFieldAccess (EVar "g") "siteCells")) (EVar "i"))) (DoExpr (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "ev") (EVar "cell")))) (EVar "arr"))) (arm (PCon "Some" PWild) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "site cell #")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "evOrdinal") (EVar "ev"))))) (ELit (LString " minted twice"))))))) (DoExpr (EVar "ev"))))
(DTypeSig false "freshLocalAbsName" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshLocalAbsName" ((PVar "gctx") (PVar "x")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (DoLet false false (PTuple (PVar "mid") (PVar "k")) (EFieldAccess (EFieldAccess (EVar "st") "lasNext") "value")) (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "$"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "$lb")))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasNext")) (ETuple (EVar "mid") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "lasMinted")) (EBinOp "::" (EVar "name") (EFieldAccess (EFieldAccess (EVar "st") "lasMinted") "value")))) (DoExpr (EVar "name"))))
(DTypeSig false "mintGrantOnly" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Expr")))))
(DFunDef false "mintGrantOnly" ((PVar "mctx") (PVar "n") (PVar "r")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "gsGrantOnly")) (EApp (EApp (EApp (EVar "IdMap.set") (EApp (EVar "evOrdinal") (EVar "ev"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EVar "st") "gsGrantOnly") "value")))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))))
(DTypeSig false "unmarkGrantOnly" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyCon "Unit"))))
(DFunDef false "unmarkGrantOnly" ((PVar "gctx") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "st") "gsGrantOnly")) (EApp (EApp (EVar "IdMap.delete") (EApp (EVar "evOrdinal") (EVar "ev"))) (EFieldAccess (EFieldAccess (EVar "st") "gsGrantOnly") "value"))))))
(DTypeSig true "constrainedSigNames" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constrainedSigNames" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "constrainedSigName")) (EVar "prog")))
(DTypeSig false "noDictHook" (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))))
(DFunDef false "noDictHook" (PWild PWild) (ELit LUnit))
(DTypeSig false "mintDictAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Expr"))))))
(DFunDef false "mintDictAt" ((PVar "mctx") (PVar "onDict") (PVar "n") (PVar "r")) (EBlock (DoLet false false (PVar "ev") (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "onDict") (EVar "n")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))))
(DTypeSig false "prePassDeclScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "prePassDeclScoped" ((PVar "mctx") (PVar "rw") (PVar "x20")) (ELetGroup ((lgb "go" (clause ((PCon "DFunDef" (PVar "pub") (PVar "n") (PVar "ps") (PVar "e") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))) (EVar "site")) (EVar "bid"))) (clause ((PAs "d" (PRec "DInterface" ((rf "methods" None)) true))) (EVariantUpdate "DInterface" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "prePassIfaceMethodScoped") (EVar "mctx")) (EVar "rw"))) (EVar "methods")))))) (clause ((PAs "d" (PRec "DImpl" ((rf "methods" None)) true))) (EVariantUpdate "DImpl" (EVar "d") ((fa "methods" (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "prePassImplMethodScoped") (EVar "mctx")) (EVar "rw"))) (EVar "methods")))))) (clause ((PCon "DProp" (PVar "pub") (PVar "name") (PVar "params") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "DProp") (EVar "pub")) (EVar "name")) (EVar "params")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "propParamNamesTc") (EVar "params")))) (EVar "body")))) (clause ((PCon "DTest" (PVar "pub") (PVar "name") (PVar "body"))) (EApp (EApp (EApp (EVar "DTest") (EVar "pub")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "omEmpty")) (EVar "body")))) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "d")))) (clause ((PCon "DLetGroup" (PVar "pub") (PVar "binds"))) (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "prePassLetBindScoped") (EVar "mctx")) (EVar "rw"))) (EVar "binds")))) (clause ((PAs "d" (POr (PCon "DTypeSig" PWild PWild PWild PWild) (PCon "DExtern" PWild) (PRec "DData" () false) (PCon "DUse" PWild PWild PWild) (PCon "DEffect" PWild PWild PWild PWild PWild PWild) (PRec "DTypeAlias" () false) (PRec "DNewtype" () false)))) (EVar "d")))) (EApp (EVar "go") (EVar "x20"))))
(DTypeSig false "prePassLetBindScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "LetBind") (TyCon "LetBind")))))
(DFunDef false "prePassLetBindScoped" ((PVar "mctx") (PVar "rw") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "prePassFunClauseScoped") (EVar "mctx")) (EVar "rw"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "prePassFunClauseScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "FunClause") (TyCon "FunClause")))))
(DFunDef false "prePassFunClauseScoped" ((PVar "mctx") (PVar "rw") (PCon "FunClause" (PVar "ps") (PVar "e"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig false "prePassIfaceMethodScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "IfaceMethod") (TyCon "IfaceMethod")))))
(DFunDef false "prePassIfaceMethodScoped" ((PVar "_mctx") PWild (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "None") (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EVar "None")) (EVar "mloc")))
(DFunDef false "prePassIfaceMethodScoped" ((PVar "mctx") (PVar "rw") (PCon "IfaceMethod" (PVar "n") (PVar "ty") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) (PVar "mloc"))) (EApp (EApp (EApp (EApp (EVar "IfaceMethod") (EVar "n")) (EVar "ty")) (EApp (EVar "Some") (EApp (EVar "MethodDefault") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "prePassFunClauseScoped") (EVar "mctx")) (EVar "rw"))) (EVar "clauses"))))) (EVar "mloc")))
(DTypeSig false "prePassImplMethodScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "ImplMethod") (TyCon "ImplMethod")))))
(DFunDef false "prePassImplMethodScoped" ((PVar "mctx") (PVar "rw") (PCon "ImplMethod" (PVar "n") (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "ImplMethod") (EVar "n")) (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig false "boundInsert" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String")))))
(DFunDef false "boundInsert" ((PList) (PVar "b")) (EVar "b"))
(DFunDef false "boundInsert" ((PCons (PVar "n") (PVar "rest")) (PVar "b")) (EApp (EApp (EVar "boundInsert") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit (LString ""))) (EVar "b"))))
(DTypeSig false "localAbsCandidate" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "localAbsCandidate" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "localAbsCandidate") (EVar "e")))
(DFunDef false "localAbsCandidate" ((PCon "ELit" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EVar" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ERef" PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "EMethodRef" PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "localAbsCandidate" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "allList") (EVar "localAbsCandidate")) (EVar "es")))
(DFunDef false "localAbsCandidate" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "allList") (EVar "localAbsCandidate")) (EVar "es")))
(DFunDef false "localAbsCandidate" ((PAs "app" (PCon "EApp" PWild PWild))) (EApp (EVar "localAbsCtorSpine") (EVar "app")))
(DFunDef false "localAbsCandidate" ((PCon "ERecordCreate" PWild PWild (PVar "fs"))) (EApp (EApp (EVar "allList") (ELam ((PVar "fa")) (EMatch (EVar "fa") (arm (PCon "FieldAssign" PWild (PVar "e")) () (EApp (EVar "localAbsCandidate") (EVar "e")))))) (EVar "fs")))
(DFunDef false "localAbsCandidate" ((POr (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "localAbsCtorSpine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "localAbsCtorSpine" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "localAbsCtorSpine") (EVar "e")))
(DFunDef false "localAbsCtorSpine" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "localAbsCtorSpine") (EVar "e")))
(DFunDef false "localAbsCtorSpine" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "&&" (EApp (EVar "localAbsCtorSpine") (EVar "f")) (EApp (EVar "localAbsCandidate") (EVar "x"))))
(DFunDef false "localAbsCtorSpine" ((PCon "EVar" (PVar "name"))) (EApp (EVar "ctorHeadShaped") (EVar "name")))
(DFunDef false "localAbsCtorSpine" ((PCon "ERef" (PVar "name") PWild)) (EApp (EVar "ctorHeadShaped") (EVar "name")))
(DFunDef false "localAbsCtorSpine" ((POr (PCon "ELit" PWild) (PCon "ELam" PWild PWild) (PCon "ELet" PWild PWild PWild PWild PWild) (PCon "EMatch" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "EFieldAccess" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ELetGroup" PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EAnnot" PWild PWild) (PCon "EHeadAnnot" PWild PWild) (PCon "EBlock" PWild) (PCon "EDo" PWild PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "ERecordCreate" PWild PWild PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EVariantUpdate" PWild PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "False"))
(DTypeSig false "localAbsCandidateBind" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "localAbsCandidateBind" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "anyList") (EVar "localAbsCandidateClause")) (EVar "clauses")))
(DTypeSig false "localAbsCandidateClause" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "localAbsCandidateClause" ((PCon "FunClause" (PList) (PVar "body"))) (EApp (EVar "localAbsCandidate") (EVar "body")))
(DFunDef false "localAbsCandidateClause" ((PCon "FunClause" PWild PWild)) (EVar "True"))
(DTypeSig false "letPatRename" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyTuple (TyCon "Pat") (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "letPatRename" ((PVar "gctx") (PCon "PVar" (PVar "x") (PVar "l") (PVar "bid")) (PVar "e1") (PVar "b")) (EIf (EBinOp "&&" (EApp (EVar "localAbsCandidate") (EVar "e1")) (EApp (EVar "not") (EApp (EVar "isLocalAbsName") (EVar "x")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "freshLocalAbsName") (EVar "gctx")) (EVar "x"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "PVar") (EVar "fresh")) (EVar "l")) (EVar "bid")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "fresh")) (EVar "b"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "letPatRename" ((PVar "_gctx") (PVar "p") PWild (PVar "b")) (ETuple (EVar "p") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "b"))))
(DTypeSig false "bindsRename" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "OrdMap") (TyCon "String")))))))
(DFunDef false "bindsRename" ((PVar "_gctx") (PList) (PVar "b")) (ETuple (EListLit) (EVar "b")))
(DFunDef false "bindsRename" ((PVar "gctx") (PCons (PAs "bind" (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (PVar "rest")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "n2") (PVar "b1")) (EIf (EBinOp "&&" (EApp (EVar "localAbsCandidateBind") (EVar "bind")) (EApp (EVar "not") (EApp (EVar "isLocalAbsName") (EVar "n")))) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "freshLocalAbsName") (EVar "gctx")) (EVar "n"))) (DoExpr (ETuple (EVar "fresh") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "fresh")) (EVar "b"))))) (ETuple (EVar "n") (EApp (EApp (EVar "boundInsert") (EListLit (EVar "n"))) (EVar "b"))))) (DoLet false false (PTuple (PVar "rest2") (PVar "b2")) (EApp (EApp (EApp (EVar "bindsRename") (EVar "gctx")) (EVar "rest")) (EVar "b1"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n2")) (EVar "clauses")) (EVar "site")) (EVar "bid")) (EVar "rest2")) (EVar "b2")))))
(DTypeSig false "boundOfList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))
(DFunDef false "boundOfList" ((PVar "ns")) (EApp (EApp (EVar "boundInsert") (EVar "ns")) (EVar "omEmpty")))
(DTypeSig false "rewriteArgScoped" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Expr") (TyCon "Expr"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PCon "ArgRw" (PVar "rp") (PVar "dn") (PVar "an") (PVar "onDict") (PVar "granted")) (PVar "bound") (PAs "e" (PCon "ERef" (PVar "n") (PVar "r")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "bound")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "bound")) (arm (PCon "Some" (PLit (LString ""))) () (EVar "e")) (arm (PCon "Some" (PVar "renamed")) () (EApp (EApp (EApp (EVar "EDictAt") (EVar "renamed")) (EVar "r")) (EApp (EApp (EVar "freshEvId") (EVar "mctx")) (ELit LUnit)))) (arm (PCon "None") () (EVar "e"))) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "rp")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "an"))) (EApp (EApp (EApp (EVar "EMethodAt") (EVar "n")) (EVar "r")) (EApp (EVar "mintMethodCell") (EVar "mctx"))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "dn")) (EApp (EApp (EApp (EApp (EVar "mintDictAt") (EVar "mctx")) (EVar "onDict")) (EVar "n")) (EVar "r")) (EIf (EApp (EVar "granted") (EVar "n")) (EApp (EApp (EApp (EVar "mintGrantOnly") (EVar "mctx")) (EVar "n")) (EVar "r")) (EIf (EVar "otherwise") (EVar "e") (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DFunDef false "rewriteArgScoped" ((PVar "_mctx") PWild PWild (PAs "e" (PCon "EVar" PWild))) (EVar "e"))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PCon "ArgRw" PWild (PVar "dn") PWild (PVar "onDict") PWild) PWild (PCon "EDictAt" (PVar "n") (PVar "r") (PVar "ev"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "dn"))) (EBlock (DoExpr (EApp (EApp (EVar "unmarkGrantOnly") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev"))) (DoExpr (EApp (EApp (EVar "onDict") (EVar "n")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "EDictAt") (EVar "n")) (EVar "r")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELam" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "ELam") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELet" (PVar "m") (PVar "r") (PVar "p") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "after")) (EApp (EApp (EApp (EApp (EVar "letPatRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "p")) (EVar "e1")) (EVar "bound"))) (DoLet false false (PVar "b1") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "ELet") (EVar "m")) (EVar "r")) (EVar "p2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "b1")) (EVar "e1"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "after")) (EVar "e2"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELetGroup" (PVar "binds") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "binds2") (PVar "bnd")) (EApp (EApp (EApp (EVar "bindsRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "binds")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "ELetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgLetBind") (EVar "mctx")) (EVar "rw")) (EVar "bnd"))) (EVar "binds2"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "e2"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EMatch" (PVar "e0") (PVar "arms"))) (EApp (EApp (EVar "EMatch") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgArm") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "arms"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "EBlock") (EApp (EApp (EApp (EApp (EVar "rewriteArgStmts") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "stmts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "EDo") (EVar "d")) (EApp (EApp (EApp (EApp (EVar "rewriteArgStmts") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "stmts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "ELoc") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EDoOrigin" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "EDoOrigin") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EApp (EVar "EApp") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "f"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "x"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "EIf") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "c"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "t"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "ev"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "l"))) (DoLet false false (PVar "r2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EUnOp" (PVar "op") (PVar "x") (PVar "ev"))) (EBlock (DoLet false false (PVar "x2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EVar "EUnOp") (EVar "op")) (EVar "x2")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "EInfix") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "l"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "r"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EFieldAccess" (PVar "e0") (PVar "n") (PVar "ev"))) (EApp (EApp (EApp (EVar "EFieldAccess") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "n")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintHeadSite") (EVar "mctx"))) (EVar "ev"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ETuple" (PVar "es"))) (EApp (EVar "ETuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EListLit" (PVar "es"))) (EApp (EVar "EListLit") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "EArrayLit") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EVar "ERangeList") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EVar "ERangeArray") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESlice" (PVar "e0") (PVar "lo") (PVar "hi") (PVar "i"))) (EApp (EApp (EApp (EApp (EVar "ESlice") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "hi"))) (EVar "i")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EIndex" (PVar "e0") (PVar "i"))) (EApp (EApp (EVar "EIndex") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "i"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EAnnot") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "t")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EHeadAnnot" (PVar "e0") (PVar "t"))) (EApp (EApp (EVar "EHeadAnnot") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "t")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERecordCreate" (PVar "n") (PVar "org") (PVar "fs"))) (EApp (EApp (EApp (EVar "ERecordCreate") (EVar "n")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ERecordUpdate" (PVar "e0") (PVar "fs") (PVar "ev"))) (EApp (EApp (EApp (EVar "ERecordUpdate") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintHeadSite") (EVar "mctx"))) (EVar "ev"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EVariantUpdate" (PVar "c") (PVar "o") (PVar "e0") (PVar "fs"))) (EApp (EApp (EApp (EApp (EVar "EVariantUpdate") (EVar "c")) (EVar "o")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgField") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "fs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EStringInterp" (PVar "parts"))) (EApp (EVar "EStringInterp") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgInterp") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "parts"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EGuards" (PVar "arms"))) (EApp (EVar "EGuards") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgGuardArm") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "arms"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e0")))) (EApp (EVar "ESection") (EApp (EApp (EVar "SecRight") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0")))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESection" (PCon "SecLeft" (PVar "e0") (PVar "op")))) (EApp (EVar "ESection") (EApp (EApp (EVar "SecLeft") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e0"))) (EVar "op"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "EMapLit") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgKv") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "kvs"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "ESetLit") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EAsPat" (PVar "x") (PVar "sub"))) (EApp (EApp (EVar "EAsPat") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EMethodRef "sub"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "EOrPat" (PVar "es"))) (EApp (EVar "EOrPat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "es"))))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") PWild PWild (PCon "ENumLit" (PVar "n") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EVar "ENumLit") (EVar "n")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintLitSite") (EVar "mctx"))) (EVar "ev"))) (EVar "lx")))
(DFunDef false "rewriteArgScoped" ((PVar "mctx") PWild PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") (PVar "ev") (PVar "lx"))) (EApp (EApp (EApp (EApp (EVar "EWideLit") (EVar "hi")) (EVar "lo")) (EApp (EApp (EVar "mintedOr") (EApp (EVar "mintOpSite") (EVar "mctx"))) (EVar "ev"))) (EVar "lx")))
(DFunDef false "rewriteArgScoped" ((PVar "_mctx") PWild PWild (PAs "e" (POr (PCon "ESection" PWild) (PCon "ELit" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "EMethodAt" PWild PWild PWild)))) (EVar "e"))
(DTypeSig false "rewriteArgField" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "FieldAssign") (TyCon "FieldAssign"))))))
(DFunDef false "rewriteArgField" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "FieldAssign" (PVar "n") (PVar "e"))) (EApp (EApp (EVar "FieldAssign") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DTypeSig false "rewriteArgKv" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyCon "Expr")))))))
(DFunDef false "rewriteArgKv" ((PVar "mctx") (PVar "rw") (PVar "bound") (PTuple (PVar "k") (PVar "v"))) (ETuple (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "k")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "v"))))
(DTypeSig false "rewriteArgInterp" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "InterpPart") (TyCon "InterpPart"))))))
(DFunDef false "rewriteArgInterp" ((PVar "_mctx") PWild PWild (PCon "InterpStr" (PVar "s"))) (EApp (EVar "InterpStr") (EVar "s")))
(DFunDef false "rewriteArgInterp" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "InterpExpr" (PVar "e"))) (EApp (EVar "InterpExpr") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))))
(DTypeSig false "rewriteArgLetBind" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "LetBind") (TyCon "LetBind"))))))
(DFunDef false "rewriteArgLetBind" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "rewriteArgFunClause") (EVar "mctx")) (EVar "rw")) (EVar "bound"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "rewriteArgFunClause" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "FunClause") (TyCon "FunClause"))))))
(DFunDef false "rewriteArgFunClause" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EVar "FunClause") (EVar "ps")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsListTc") (EVar "ps"))) (EVar "bound"))) (EVar "body"))))
(DTypeSig false "rewriteArgArm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Arm") (TyCon "Arm"))))))
(DFunDef false "rewriteArgArm" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "Arm" (PVar "p") (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PVar "b0") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (DoLet false false (PTuple (PVar "gs2") (PVar "bnd")) (EApp (EApp (EApp (EApp (EVar "rewriteArgGuards") (EVar "mctx")) (EVar "rw")) (EVar "b0")) (EVar "gs"))) (DoExpr (EApp (EApp (EApp (EVar "Arm") (EVar "p")) (EVar "gs2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "body"))))))
(DTypeSig false "rewriteArgGuardArm" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "GuardArm") (TyCon "GuardArm"))))))
(DFunDef false "rewriteArgGuardArm" ((PVar "mctx") (PVar "rw") (PVar "bound") (PCon "GuardArm" (PVar "gs") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "gs2") (PVar "bnd")) (EApp (EApp (EApp (EApp (EVar "rewriteArgGuards") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "gs"))) (DoExpr (EApp (EApp (EVar "GuardArm") (EVar "gs2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bnd")) (EVar "body"))))))
(DTypeSig false "rewriteArgGuards" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyTuple (TyApp (TyCon "List") (TyCon "Guard")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))))
(DFunDef false "rewriteArgGuards" ((PVar "mctx") (PVar "rw") (PVar "bound0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "bound") (PList)) (ETuple (EListLit) (EVar "bound"))) (clause ((PVar "bound") (PCons (PCon "GBool" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "bnd")) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "GBool") (EVar "e2")) (EVar "rest2")) (EVar "bnd"))))) (clause ((PVar "bound") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "e2") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (DoLet false false (PTuple (PVar "rest2") (PVar "bnd")) (EApp (EApp (EVar "go") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "GBind") (EVar "p")) (EVar "e2")) (EVar "rest2")) (EVar "bnd"))))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "xs0"))))
(DTypeSig false "rewriteArgStmts" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyApp (TyCon "List") (TyCon "DoStmt")))))))
(DFunDef false "rewriteArgStmts" ((PVar "mctx") (PVar "rw") (PVar "bound0") (PVar "stmts0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "bound") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "DoExpr") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoBind" (PVar "p") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoBind") (EVar "p")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "boundInsert") (EApp (EVar "patVarsTc") (EVar "p"))) (EVar "bound"))) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoLet" (PVar "m") (PVar "r") (PVar "p") (PVar "e") (PVar "site")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "p2") (PVar "after")) (EApp (EApp (EApp (EApp (EVar "letPatRename") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "p")) (EVar "e")) (EVar "bound"))) (DoLet false false (PVar "b1") (EIf (EVar "r") (EVar "after") (EVar "bound"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "m")) (EVar "r")) (EVar "p2")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "b1")) (EVar "e"))) (EVar "site")) (EApp (EApp (EVar "go") (EVar "after")) (EVar "rest")))))) (clause ((PVar "bound") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "DoAssign") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))) (clause ((PVar "bound") (PCons (PCon "DoFieldAssign" (PVar "x") (PVar "fs") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "DoFieldAssign") (EVar "x")) (EVar "fs")) (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EVar "bound")) (EVar "e"))) (EApp (EApp (EVar "go") (EVar "bound")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "bound0")) (EVar "stmts0"))))
(DTypeSig false "argRwOf" (TyFun (TyCon "MarkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyCon "ArgRw"))))))
(DFunDef false "argRwOf" ((PVar "mc") (PVar "dn") (PVar "onDict") (PVar "granted")) (EApp (EApp (EApp (EApp (EApp (EVar "ArgRw") (EFieldAccess (EVar "mc") "mcRp")) (EVar "dn")) (EFieldAccess (EVar "mc") "mcAn")) (EVar "onDict")) (EVar "granted")))
(DTypeSig true "markTailDecls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "MarkCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "markTailDecls" ((PVar "mctx") (PVar "mc") (PVar "dn") (PVar "granted") (PVar "decls")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "markTailDecl") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "argRwOf") (EVar "mc")) (EVar "dn")) (EVar "noDictHook")) (EVar "granted")))) (EVar "decls")))
(DTypeSig false "markTailDecl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyCon "Decl") (TyCon "Decl")))))
(DFunDef false "markTailDecl" ((PVar "mctx") (PVar "rw") (PVar "x20")) (ELetGroup ((lgb "go" (clause ((PAs "d" (PCon "DFunDef" PWild PWild PWild PWild PWild PWild))) (EVar "d")) (clause ((PAs "d" (PCon "DLetGroup" PWild PWild))) (EVar "d")) (clause ((PCon "DAttrib" (PVar "attrs") (PVar "d"))) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EApp (EVar "go") (EVar "d")))) (clause ((PVar "d")) (EApp (EApp (EApp (EVar "prePassDeclScoped") (EVar "mctx")) (EVar "rw")) (EVar "d"))))) (EApp (EVar "go") (EVar "x20"))))
(DTypeSig false "markClauseWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ArgRw") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "markClauseWith" ((PVar "mctx") (PVar "rw") (PTuple (PVar "ps") (PVar "e"))) (ETuple (EVar "ps") (EApp (EApp (EApp (EApp (EVar "rewriteArgScoped") (EVar "mctx")) (EVar "rw")) (EApp (EVar "boundOfList") (EApp (EVar "patVarsListTc") (EVar "ps")))) (EVar "e"))))
(DTypeSig true "markSetsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "PreludeMarkFacts") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "MarkSets"))))))))
(DFunDef false "markSetsOf" ((PVar "gctx") (PVar "pmf") (PVar "coreDecls") (PVar "modules") (PVar "allDecls") (PVar "answers")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "driveScopeAnswers") (EVar "answers"))) (DoLet false false (PVar "units") (EBinOp "::" (ETuple (ELit (LString "core")) (EVar "coreDecls")) (EVar "modules"))) (DoLet false false (PVar "userDecls") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "modules"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "gctx") "argDispatchIdxByIdRef")) (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfArgDispatchById") (EApp (EVar "argDispatchIndicesById") (EVar "userDecls"))))) (DoLet false false (PVar "rpNames") (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfReturnPos") (EApp (EVar "returnPosMethodNames") (EVar "userDecls")))) (DoLet false false (PVar "markSharedNames") (EApp (EVar "dedup") (EBinOp "++" (EBinOp "++" (EVar "rpNames") (EFieldAccess (EVar "pmf") "pmfMethodConstraints")) (EApp (EVar "methodConstraintNames") (EVar "userDecls"))))) (DoLet false false (PVar "graphShadowNames") (EApp (EApp (EVar "buildStandaloneShadowsGraph") (EVar "allDecls")) (EVar "userDecls"))) (DoLet false false (PVar "ms") (ERecordCreate "MarkSets" ((fa "msMarkRpNames" (EApp (EVar "dedup") (EBinOp "++" (EVar "markSharedNames") (EVar "graphShadowNames")))) (fa "msMarkSharedNames" (EVar "markSharedNames")) (fa "msGraphShadowNames" (EVar "graphShadowNames")) (fa "msArgNames" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EBinOp "++" (EFieldAccess (EVar "pmf") "pmfArgDispatch") (EApp (EVar "argDispatchIndices") (EVar "userDecls"))))) (fa "msPreludeDictNames" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "pmf") "pmfConstrainedNames")) (EVar "omEmpty"))) (fa "msScopeClass" (EFieldAccess (EVar "scopes") "saScopeClass")) (fa "msAliasKey" (EFieldAccess (EVar "scopes") "saAliasKey")) (fa "msReference" (EFieldAccess (EVar "scopes") "saReference")) (fa "msHeadReference" (EFieldAccess (EVar "scopes") "saHeadReference")) (fa "msDeclared" (EApp (EVar "declaredIn") (EBinOp "::" (ETuple (ELit (LString "runtime")) (EFieldAccess (EVar "scopes") "saRuntime")) (EVar "units"))))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "gctx") "markSetsRef")) (EApp (EVar "Some") (EVar "ms")))) (DoExpr (EVar "ms"))))
(DData Private "UnitDecls" () ((variant "UnitDecls" (ConNamed (field "udValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "udMethods" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "udCtors" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig false "unitDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "UnitDecls")))
(DFunDef false "unitDeclsOf" ((PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "methods")) (EApp (EVar "declaredValueSets") (EVar "prog"))) (DoExpr (ERecordCreate "UnitDecls" ((fa "udValues" (EVar "values")) (fa "udMethods" (EVar "methods")) (fa "udCtors" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "declaredNames") (EVar "NsCtor")) (EVar "prog"))) (EVar "omEmpty"))))))))
(DTypeSig false "unitInto" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "unitInto" ((PVar "m") (PTuple (PVar "k") (PVar "prog"))) (EBlock (DoLet false false (PVar "combined") (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "earlier")) () (EBinOp "++" (EVar "prog") (EVar "earlier"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "combined")) (EVar "m")))))
(DData Private "UnitIndex" () ((variant "Unindexed" (ConPos (TyApp (TyCon "List") (TyCon "Decl")))) (variant "Indexed" (ConPos (TyCon "UnitDecls")))) ())
(DTypeSig false "indexedUnit" (TyFun (TyApp (TyCon "Ref") (TyCon "UnitIndex")) (TyCon "UnitDecls")))
(DFunDef false "indexedUnit" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Indexed" (PVar "table")) () (EVar "table")) (arm (PCon "Unindexed" (PVar "decls")) () (EBlock (DoLet false false (PVar "table") (EApp (EVar "unitDeclsOf") (EVar "decls"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "cell")) (EApp (EVar "Indexed") (EVar "table")))) (DoExpr (EVar "table"))))))
(DTypeSig false "declaredIn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "Ident") (TyCon "Bool"))))
(DFunDef false "declaredIn" ((PVar "units")) (EBlock (DoLet false false (PVar "tables") (EApp (EApp (EVar "omMapValues") (ELam ((PVar "ds")) (EApp (EVar "Ref") (EApp (EVar "Unindexed") (EVar "ds"))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "unitInto")) (EVar "omEmpty")) (EVar "units")))) (DoExpr (ELam ((PAs "i" (PCon "Ident" (PVar "ns") (PVar "o") (PVar "n")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "ns") (EVar "NsCtor")) (EBinOp "==" (EVar "o") (EVar "identOriginBuiltin"))) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "primitiveConstructors")) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "identModule") (EVar "i"))) (EVar "tables")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "cell")) () (EMatch (EVar "ns") (arm (PCon "NsValue") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udValues"))) (arm (PCon "NsMethod") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udMethods"))) (arm (PCon "NsCtor") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "indexedUnit") (EVar "cell")) "udCtors"))) (arm PWild () (EVar "False"))))))))))
(DTypeSig true "scopeAnswersOf" (TyFun (TyCon "ResolvedProgram") (TyCon "ScopeAnswers")))
(DFunDef false "scopeAnswersOf" ((PVar "rp")) (EBlock (DoLet false false (PVar "scopes") (EApp (EVar "resolvedScopes") (EVar "rp"))) (DoLet false false (PVar "userScopes") (EApp (EApp (EVar "omDelete") (ELit (LString "core"))) (EVar "scopes"))) (DoLet false false (PVar "built") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false (PVar "rung") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ERecordCreate "ScopeAnswers" ((fa "saScopeClass" (EApp (EVar "scopeClassFrom") (EVar "userScopes"))) (fa "saAliasKey" (EApp (EVar "aliasKeyFrom") (EVar "userScopes"))) (fa "saReference" (ELam ((PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "n")) (EApp (EApp (EVar "referenceIn") (EApp (EApp (EApp (EVar "coreScopeIn") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (EVar "n"))) (EApp (EApp (EVar "referenceFrom") (EVar "userScopes")) (EVar "mid"))))) (fa "saHeadReference" (EApp (EApp (EApp (EVar "headReferenceOf") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (fa "saNamespace" (EApp (EApp (EApp (EVar "namespaceReferenceOf") (EVar "rung")) (EVar "scopes")) (EVar "rp"))) (fa "saPrelude" (ELam ((PVar "core")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "resolvedPreludeScope") (EVar "rp")) (EVar "core"))) (DoExpr (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EVar "ns")) (EVar "n")))))))) (fa "saRuntime" (EApp (EVar "resolvedRuntime") (EVar "rp"))))))))
(DTypeSig false "namespaceReferenceOf" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))))))
(DFunDef false "namespaceReferenceOf" ((PVar "rung") (PVar "scopes") (PVar "rp") (PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EApp (EApp (EApp (EVar "coreSpacesIn") (EVar "rung")) (EVar "scopes")) (EVar "rp"))) (EVar "ns")) (EVar "n")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (ELam ((PVar "ns") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EVar "ns")) (EVar "n"))))) (arm (PCon "None") () (ELam (PWild PWild) (EVar "None"))))))
(DTypeSig false "headReferenceOf" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))))
(DFunDef false "headReferenceOf" ((PVar "built") (PVar "scopes") (PVar "rp") (PVar "mid")) (EIf (EBinOp "||" (EBinOp "==" (EVar "mid") (ELit (LString ""))) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (ELam ((PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EVar "recordHeadBinding") (EApp (EApp (EApp (EVar "coreScopeIn") (EVar "built")) (EVar "scopes")) (EVar "rp"))) (EVar "n")))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (ELam ((PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EVar "recordHeadBinding") (EVar "scope")) (EVar "n"))))) (arm (PCon "None") () (ELam (PWild) (EVar "None"))))))
(DTypeSig false "coreScopeIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))))
(DFunDef false "coreScopeIn" ((PVar "built") (PVar "scopes") (PVar "rp")) (EMatch (EUnOp "!" (EVar "built")) (arm (PCon "Some" (PVar "scope")) () (EVar "scope")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "scope") (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "scopes")) (arm (PCon "Some" (PVar "own")) () (EVar "own")) (arm (PCon "None") () (EApp (EVar "resolvedCoreScope") (EVar "rp"))))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "built")) (EApp (EVar "Some") (EVar "scope")))) (DoExpr (EVar "scope"))))))
(DTypeSig false "coreSpacesIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope")))))
(DFunDef false "coreSpacesIn" ((PVar "rung") (PVar "scopes") (PVar "rp")) (EMatch (EApp (EApp (EVar "omLookup") (ELit (LString "core"))) (EVar "scopes")) (arm (PCon "Some" (PVar "own")) () (EVar "own")) (arm (PCon "None") () (EApp (EApp (EVar "preludeRungIn") (EVar "rung")) (EVar "rp")))))
(DTypeSig false "preludeRungIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "NameScope"))) (TyFun (TyCon "ResolvedProgram") (TyCon "NameScope"))))
(DFunDef false "preludeRungIn" ((PVar "rung") (PVar "rp")) (EMatch (EUnOp "!" (EVar "rung")) (arm (PCon "Some" (PVar "scope")) () (EVar "scope")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "resolvedPreludeScope") (EVar "rp")) (EApp (EVar "resolvedCore") (EVar "rp")))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "rung")) (EApp (EVar "Some") (EVar "scope")))) (DoExpr (EVar "scope"))))))
(DTypeSig false "scopeClassFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))))
(DFunDef false "scopeClassFrom" ((PVar "scopes") (PVar "mid") (PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (EApp (EVar "scopeClassOf") (EApp (EApp (EVar "bareBinding") (EVar "scope")) (EVar "n")))) (arm (PCon "None") () (EVar "ScopeOther"))))
(DTypeSig false "aliasKeyFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))))
(DFunDef false "aliasKeyFrom" ((PVar "scopes") (PVar "mid") (PVar "k")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes")) (arm (PCon "Some" (PVar "scope")) () (EApp (EVar "aliasKeyOf") (EApp (EApp (EVar "occurrenceBinding") (EVar "scope")) (EVar "k")))) (arm (PCon "None") () (EVar "AliasKeyUnknown"))))
(DTypeSig false "referenceFrom" (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameScope")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))))
(DFunDef false "referenceFrom" ((PVar "scopes") (PVar "mid") (PVar "n")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "scopes"))) (ELam ((PVar "scope")) (EApp (EApp (EVar "referenceIn") (EVar "scope")) (EVar "n")))))
(DTypeSig false "referenceIn" (TyFun (TyCon "NameScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DFunDef false "referenceIn" ((PVar "scope") (PVar "n")) (EApp (EVar "referenceOf") (EApp (EApp (EApp (EVar "namespaceBinding") (EVar "scope")) (EApp (EVar "spellingNs") (EVar "n"))) (EVar "n"))))
(DTypeSig false "referenceOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyApp (TyCon "Option") (TyCon "NameRef"))))
(DFunDef false "referenceOf" ((PCon "Some" (PCon "Bound" PWild (PVar "i")))) (EApp (EVar "Some") (EApp (EVar "Global") (EVar "i"))))
(DFunDef false "referenceOf" (PWild) (EVar "None"))
(DTypeSig false "aliasKeyOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyCon "AliasKeyBinding")))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Bound" PWild (PAs "i" (PCon "Ident" (PCon "NsMethod") PWild PWild))))) (EApp (EVar "AliasKeyMethod") (EVar "i")))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Bound" PWild PWild))) (EVar "AliasKeyValue"))
(DFunDef false "aliasKeyOf" ((PCon "Some" (PCon "Ambiguous" PWild (PVar "ids")))) (EBlock (DoLet false false (PVar "methods") (EApp (EApp (EMethodRef "filterMap") (EVar "methodIdentOf")) (EVar "ids"))) (DoLet false false (PVar "values") (EApp (EApp (EMethodRef "filterMap") (EVar "valueModuleOf")) (EVar "ids"))) (DoExpr (EIf (EBinOp "==" (EBinOp "+" (EApp (EVar "listLen") (EVar "methods")) (EApp (EVar "listLen") (EVar "values"))) (EApp (EVar "listLen") (EVar "ids"))) (EApp (EApp (EVar "AliasKeyAmbiguous") (EVar "methods")) (EVar "values")) (EVar "AliasKeyUnknown")))))
(DFunDef false "aliasKeyOf" ((PCon "None")) (EVar "AliasKeyUnknown"))
(DTypeSig false "methodIdentOf" (TyFun (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "Ident"))))
(DFunDef false "methodIdentOf" ((PAs "i" (PCon "Ident" (PCon "NsMethod") PWild PWild))) (EApp (EVar "Some") (EVar "i")))
(DFunDef false "methodIdentOf" (PWild) (EVar "None"))
(DTypeSig false "valueModuleOf" (TyFun (TyCon "Ident") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "valueModuleOf" ((PCon "Ident" (PCon "NsMethod") PWild PWild)) (EVar "None"))
(DFunDef false "valueModuleOf" ((PVar "i")) (EApp (EVar "Some") (EApp (EVar "identModule") (EVar "i"))))
(DTypeSig false "scopeClassOf" (TyFun (TyApp (TyCon "Option") (TyCon "NameBinding")) (TyCon "ScopeClass")))
(DFunDef false "scopeClassOf" ((PCon "Some" (PCon "Bound" PWild (PCon "Ident" (PCon "NsMethod") PWild PWild)))) (EVar "ScopeMethod"))
(DFunDef false "scopeClassOf" ((PCon "Some" (PCon "Bound" PWild PWild))) (EVar "ScopeValue"))
(DFunDef false "scopeClassOf" (PWild) (EVar "ScopeOther"))
(DTypeSig true "scopeClassIn" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))))
(DFunDef false "scopeClassIn" ((PVar "gctx") (PVar "mid") (PVar "n")) (EMatch (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value") (arm (PCon "Some" (PVar "ms")) () (EApp (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid")) (EVar "n"))) (arm (PCon "None") () (EVar "ScopeOther"))))
(DTypeSig true "markDictNames" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "markDictNames" ((PVar "gctx") (PVar "mid") (PVar "prog")) (EBinOp "++" (EApp (EVar "constrainedSigNames") (EVar "prog")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "gctx") "promotionHarvestRef") "value")))))
(DTypeSig true "markGroupClauses" (TyFun (TyCon "ModuleMarking") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "markGroupClauses" ((PVar "mm") (PVar "env") (PVar "members") (PVar "grouped")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "omFromNames") (EVar "members")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "mapGroupClauses") (EApp (EApp (EVar "markClauseWith") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EApp (EApp (EApp (EApp (EVar "argRwOf") (EFieldAccess (EVar "mm") "mmCtx")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")) (EVar "noDictHook")) (ELam ((PVar "n")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "own")) (EApp (EApp (EVar "grantNameIn") (EVar "env")) (EVar "n"))))))) (EVar "members")) (EVar "grouped")))))
(DTypeSig true "mapGroupClauses" (TyFun (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))
(DFunDef false "mapGroupClauses" (PWild (PList) (PVar "grouped")) (EVar "grouped"))
(DFunDef false "mapGroupClauses" ((PVar "f") (PCons (PVar "m") (PVar "rest")) (PVar "grouped")) (EApp (EApp (EApp (EVar "mapGroupClauses") (EVar "f")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EApp (EVar "reverse") (EApp (EApp (EMethodRef "map") (EVar "f")) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "grouped"))))
(DTypeSig true "markRecursiveOccurrences" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ModuleMarking") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "markRecursiveOccurrences" ((PVar "mctx") (PVar "mm") (PVar "placeholders") (PVar "scopedMembers") (PVar "grouped")) (EBlock (DoLet false false (PVar "promoted") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")) (EVar "omEmpty"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "m")) (EVar "promoted")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "m")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "member")) (EFieldAccess (EVar "member") "smName"))) (EVar "scopedMembers")))) (DoExpr (EMatch (EVar "fresh") (arm (PList) () (EVar "grouped")) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EVar "mm") "mmDictSet")) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recMarkMembers") (EVar "mctx")) (EApp (EApp (EVar "omFromNames") (EVar "fresh")) (EVar "omEmpty"))) (EVar "placeholders")) (EVar "scopedMembers")) (EVar "grouped")))))))))
(DTypeSig false "recMarkMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "recMarkMembers" ((PVar "mctx") (PVar "dn") (PVar "placeholders") (PVar "xs0") (PVar "grouped0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "grouped")) (EVar "grouped")) (clause ((PCons (PVar "member") (PVar "rest")) (PVar "grouped")) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "onDict") (ELam ((PVar "callee") (PVar "ev")) (EApp (EApp (EVar "pushRecDictAppGoal") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "RecDictApp") (EApp (EVar "Ref") (EListLit))) (EVar "callee")) (EVar "m")) (EApp (EApp (EVar "placeholderMonoOf") (EVar "callee")) (EVar "placeholders"))) (EFieldAccess (EVar "member") "smScope")) (EVar "ev"))))) (DoLet false false (PVar "rw") (EApp (EApp (EApp (EApp (EApp (EVar "ArgRw") (EVar "omEmpty")) (EVar "dn")) (EVar "omEmpty")) (EVar "onDict")) (ELam (PWild) (EVar "False")))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "mapGroupClauses") (EApp (EApp (EVar "markClauseWith") (EVar "mctx")) (EVar "rw"))) (EListLit (EVar "m"))) (EVar "grouped")))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "grouped0"))))
(DTypeSig false "placeholderMonoOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Mono"))))
(DFunDef false "placeholderMonoOf" ((PVar "callee") (PVar "placeholders")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "callee")) (EVar "placeholders")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "markRecursiveOccurrences: ")) (EApp (EVar "$core.display") (EVar "callee"))) (ELit (LString " is not a member of the group")))))))
(DTypeSig true "rebuildGroupDecls" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "rebuildGroupDecls" ((PVar "grouped") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "omEmpty")) (EVar "prog"))))
(DTypeSig false "rebuildGroupDeclsGo" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "rebuildGroupDeclsGo" (PWild (PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending")))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DFunDef" (PVar "pub") (PVar "n") PWild PWild (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PTuple (PVar "ps") (PVar "e")) (PVar "pending2")) (EApp (EApp (EApp (EVar "popMarkedClause") (EVar "grouped")) (EVar "pending")) (EVar "n"))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "pub")) (EVar "n")) (EVar "ps")) (EVar "e")) (EVar "site")) (EVar "bid")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DLetGroup" (PVar "pub") (PVar "binds")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "binds2") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildLetBinds") (EVar "grouped")) (EVar "pending")) (EVar "binds"))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "DLetGroup") (EVar "pub")) (EVar "binds2")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PCon "DAttrib" (PVar "attrs") (PVar "d")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "inner") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending")) (EListLit (EVar "d")))) (DoLet false false (PTuple (PVar "ds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "d2")) (EApp (EApp (EVar "DAttrib") (EVar "attrs")) (EVar "d2")))) (EVar "inner")) (EVar "ds")) (EVar "pending3")))))
(DFunDef false "rebuildGroupDeclsGo" ((PVar "grouped") (PVar "pending") (PCons (PVar "d") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "ds") (PVar "pending2")) (EApp (EApp (EApp (EVar "rebuildGroupDeclsGo") (EVar "grouped")) (EVar "pending")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "d") (EVar "ds")) (EVar "pending2")))))
(DTypeSig false "rebuildLetBinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyTuple (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "rebuildLetBinds" (PWild (PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending")))
(DFunDef false "rebuildLetBinds" ((PVar "grouped") (PVar "pending") (PCons (PCon "LetBind" (PVar "n") (PVar "clauses") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "clauses2") (PVar "pending2")) (EApp (EApp (EApp (EApp (EVar "rebuildFunClauses") (EVar "grouped")) (EVar "pending")) (EVar "n")) (EVar "clauses"))) (DoLet false false (PTuple (PVar "binds") (PVar "pending3")) (EApp (EApp (EApp (EVar "rebuildLetBinds") (EVar "grouped")) (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "LetBind") (EVar "n")) (EVar "clauses2")) (EVar "site")) (EVar "bid")) (EVar "binds")) (EVar "pending3")))))
(DTypeSig false "rebuildFunClauses" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "FunClause")) (TyTuple (TyApp (TyCon "List") (TyCon "FunClause")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))))))
(DFunDef false "rebuildFunClauses" ((PVar "grouped") (PVar "pending0") (PVar "n") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "pending") (PList)) (ETuple (EListLit) (EVar "pending"))) (clause ((PVar "pending") (PCons PWild (PVar "rest"))) (EBlock (DoLet false false (PTuple (PTuple (PVar "ps") (PVar "e")) (PVar "pending2")) (EApp (EApp (EApp (EVar "popMarkedClause") (EVar "grouped")) (EVar "pending")) (EVar "n"))) (DoLet false false (PTuple (PVar "cs") (PVar "pending3")) (EApp (EApp (EVar "go") (EVar "pending2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "FunClause") (EVar "ps")) (EVar "e")) (EVar "cs")) (EVar "pending3"))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "xs0"))))
(DTypeSig false "popMarkedClause" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyCon "String") (TyTuple (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))))))))
(DFunDef false "popMarkedClause" ((PVar "grouped") (PVar "pending") (PVar "n")) (EBlock (DoLet false false (PVar "remaining") (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "pending")) (arm (PCon "Some" (PVar "cs")) () (EVar "cs")) (arm (PCon "None") () (EApp (EApp (EVar "clausesOf") (EVar "n")) (EVar "grouped"))))) (DoExpr (EMatch (EVar "remaining") (arm (PCons (PVar "c") (PVar "cs")) () (ETuple (EVar "c") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "cs")) (EVar "pending")))) (arm (PList) () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "rebuildGroupDecls: no marked clause left for ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))))))
(DTypeSig false "buildStandaloneShadowsGraph" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "buildStandaloneShadowsGraph" ((PVar "allDecls") (PVar "userDecls")) (EBlock (DoLet false false (PVar "methodNames") (EApp (EApp (EVar "omFromNames") (EApp (EVar "allIfaceMethodNames") (EVar "allDecls"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "dedup") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "methodNames")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "funDefs") (EVar "userDecls"))))))))
(DTypeSig false "methodMarkCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MarkSets") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MarkCtx"))))))
(DFunDef false "methodMarkCtx" ((PVar "gctx") (PVar "ms") (PLit (LString "")) (PVar "coreProg")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EApp (EApp (EVar "ifaceExportsIndex") (EVar "gctx")) (ELit LUnit))) (ELit (LInt 0))) (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msMarkRpNames")) (EVar "omEmpty"))) (fa "mcAn" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msArgNames")) (EVar "omEmpty"))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nameable") (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (ELit (LString ""))) (EVar "coreProg"))) (DoLet false false (PVar "keep") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "nameable")))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msMarkRpNames"))) (EVar "omEmpty"))) (fa "mcAn" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msArgNames"))) (EVar "omEmpty"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "methodMarkCtx" ((PVar "gctx") (PVar "ms") (PVar "mid") (PVar "prog")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EApp (EApp (EVar "ifaceExportsIndex") (EVar "gctx")) (ELit LUnit))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "aliasRows") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dedup") (EBinOp "++" (EFieldAccess (EVar "ms") "msMarkSharedNames") (EFieldAccess (EVar "ms") "msGraphShadowNames")))) (EVar "omEmpty")))) (fa "mcAn" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "ms") "msArgNames")) (EVar "omEmpty")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "nameable") (EApp (EApp (EApp (EVar "nameableIfaceMethodSet") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoLet false true (PVar "keep") (ELam ((PVar "n")) (EMatch (EApp (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid")) (EVar "n")) (arm (PCon "ScopeOther") () (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "nameable"))) (arm PWild () (EVar "True"))))) (DoLet false false (PVar "aliasRows") (EApp (EApp (EApp (EVar "aliasMethodSpellings") (EVar "gctx")) (EVar "mid")) (EVar "prog"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EVar "dedup") (EBinOp "++" (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msMarkSharedNames")) (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msGraphShadowNames"))))) (EVar "omEmpty")))) (fa "mcAn" (EApp (EApp (EVar "withAliasMethodNames") (EVar "aliasRows")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterList") (EVar "keep")) (EFieldAccess (EVar "ms") "msArgNames"))) (EVar "omEmpty")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "moduleMarkCtx" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "MarkSets") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "MarkCtx"))))))
(DFunDef false "moduleMarkCtx" ((PVar "gctx") (PVar "ms") (PVar "mid") (PVar "prog")) (EBlock (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "methodMarkCtx") (EVar "gctx")) (EVar "ms")) (EVar "mid")) (EVar "prog"))) (DoLet false false (PVar "externs") (EApp (EApp (EVar "namesToSet") (EApp (EVar "declExternNames") (EVar "prog"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "candidates") "mcRp")) (EVar "externs"))) (fa "mcAn" (EApp (EApp (EVar "IdMap.difference") (EFieldAccess (EVar "candidates") "mcAn")) (EVar "externs"))))))))
(DTypeSig false "ladderMarkCtx" (TyFun (TyFun (TyCon "String") (TyCon "ScopeClass")) (TyFun (TyCon "MarkCtx") (TyCon "MarkCtx"))))
(DFunDef false "ladderMarkCtx" ((PVar "scopeOf") (PVar "mc")) (EBlock (DoLet false true (PVar "marked") (ELam ((PVar "n")) (EBinOp "/=" (EApp (EVar "scopeOf") (EVar "n")) (EVar "ScopeValue")))) (DoExpr (ERecordCreate "MarkCtx" ((fa "mcRp" (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "n") PWild) (EApp (EVar "marked") (EVar "n")))) (EFieldAccess (EVar "mc") "mcRp"))) (fa "mcAn" (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "n") PWild) (EApp (EVar "marked") (EVar "n")))) (EFieldAccess (EVar "mc") "mcAn"))))))))
(DTypeSig true "beginModuleMarking" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "NameRef")) (TyFun (TyCon "ModuleSeed") (TyCon "Unit")))))))
(DFunDef false "beginModuleMarking" ((PVar "mctx") (PVar "mid") (PVar "prog") (PVar "top") (PVar "seed")) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "checkBodyImpl: Module arm entered with no mark sets (no driver preamble ran)"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "markSetsRef") "value"))) (DoLet false false (PVar "inherited") (EMatch (EVar "mid") (arm (PLit (LString "")) () (EListLit)) (arm PWild () (EBlock (DoLet false false (PVar "prelude") (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EVar "seed") "msImportedNames"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "ms") "msPreludeDictNames")))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "top"))))) (EBinOp "++" (EVar "prelude") (EFieldAccess (EVar "seed") "msImportedDictNames")))))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasNext")) (ETuple (EVar "mid") (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasMinted")) (EListLit))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "moduleMarkCtx") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ms")) (EVar "mid")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef")) (EApp (EVar "Some") (ERecordCreate "ModuleMarking" ((fa "mmCtx" (EApp (EApp (EVar "ladderMarkCtx") (EApp (EFieldAccess (EVar "ms") "msScopeClass") (EVar "mid"))) (EVar "candidates"))) (fa "mmTop" (EVar "top")) (fa "mmDictSet" (EApp (EVar "Ref") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "constrainedSigNames") (EVar "prog")) (EVar "inherited"))) (EVar "omEmpty")))) (fa "mmUserNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "declTopFnNames") (EVar "prog"))) (EFieldAccess (EVar "seed") "msImportedNames"))) (fa "mmExterns" (EApp (EApp (EVar "omFromNames") (EApp (EVar "declExternNames") (EVar "prog"))) (EFieldAccess (EVar "seed") "msImportedExterns"))))))))))
(DTypeSig true "finishModuleMarking" (TyFun (TyCon "ModuleMarking") (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "finishModuleMarking" ((PVar "mm") (PVar "env") (PVar "grouped") (PVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "markTailDecls") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EVar "mm") "mmCtx")) (EFieldAccess (EFieldAccess (EVar "mm") "mmDictSet") "value")) (EApp (EVar "grantNameIn") (EVar "env"))) (EApp (EApp (EVar "rebuildGroupDecls") (EVar "grouped")) (EVar "prog"))))
