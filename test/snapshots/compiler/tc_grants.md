# META
source_lines=1210
stages=DESUGAR,MARK
# SOURCE
-- tc_grants: capability grant recording: which grants a binding records (the top, recursive,
-- local and method grant rows and the occurrences that carry them), and the file-bound values a
-- clause's grants fix (authority bounds at binding boundaries: keys, recording, flow and settle
-- checks).
--
-- Spec: EFFECTS section 2.3, section 4.1, section 8.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_effects`,
-- `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`, `tc_infer_records`, `tc_infer`, `tc_elab`,
-- `tc_global`, `tc_stamp`, `tc_module`.

import types.tc_term_env.{lookupBinding}
import types.tc_solve.{isLocalAbsName}
import types.tc_types.{refBindingId, GraphCtx, ModuleCtx, TcEnv}
import types.tc_diag.{pushTypeErrorOncePerSite}
import types.tc_slots.{MethodSchemeRow}
import types.tc_recording.{captureScope}
import types.tc_state.{currentScopeStore, wPushAll, wRestore, wWindow}
import types.tc_mono.{
  tconBuiltin, arrowArity, authCellsIn, authOrderIn, authOrderRow, authRowCells,
  containsI, rowSame, schemeAuthIds, tyArrowCount
}
import types.tc_bodies.{BindingRole(..)}
import types.tc_grant_state.{
  grantTopKey, methodGrantKey, setGrantIds, GrantBinder(..), GrantCallee(..),
  GrantOcc(..), MethodGrant(..)
}
import types.tc_held.{AbsorptionEvent(..), FileBoundCandidate(..), OwnCall(..)}
import support.diag_codes.{DiagCode(..)}
import types.expr_loc.{isNoLoc}
import types.effect_authority.{
  Authority(..),
  Authvar(..),
  authHasVars,
  authNorm,
  authSub,
  authvarName,
}
import types.effect_rows.{
  Atom(..),
  EffLabel(..),
  EffRow(..),
  Effvar(..),
  atomAuth,
  atomKey,
  atomLabelOf,
  effvarId,
  narrowFileAtom,
  pureRow,
  rowFlat,
  runtimeBoundLabels,
}
import types.repr.{
  AuthResidual(..),
  Mono(..),
  Scheme(..),
  normalize,
  ppMonosShared,
  IfaceRef(..),
}
import types.effect_bindings.{BindingSummary(..)}
import frontend.ast.{
  Decl(..),
  EffAtomTy(..),
  EvId(..),
  Expr(..),
  IfaceMethod(..),
  LetBind(..),
  Loc(..),
  Pat(..),
  Ty(..),
  TyConOrigin(..),
  Lit(..),
}
import map.{Map, entries, split}
import support.ordmap.{omDelete, omHasKey, omInsert, omLookup, OrdMap}
import types.evidence.{ScopeId(..)}
import types.effect_solver.{ScopeRoles(..)}
import support.util.{
  anyList, fallthroughName, filterList, isEmptyL, isNonEmptyL, listLen,
  lookupAssoc, reverseL
}
import list.{elemIndex, reverse, lookup}
import types.route_key.{ifaceWordOf}
import frontend.ast_walk.{mapChildExprs}
import frontend.desugar.{mapExpr}
import types.scopes as Scopes
import types.runtime_grants.{fileGrantExterns}
import map as IdMap
import types.scopes.{ScopeOwner(..)}
import types.effect_domain.{Param(..)}

export
evOrdinal : EvId -> Int
evOrdinal (EvId _ i) = i

-- Grants are passed only on a graph whose driver ran the marking preamble: a
-- driver that never marks has no use that could carry one.
grantsEnabled : GraphCtx -> Unit -> Bool
grantsEnabled gctx _ = isSome gctx.markSetsRef.value

-- What a use of [name] in the module being marked denotes.  An extern the module
-- declares or imports is a foreign call, which takes no grant; any other value the
-- module defines or imports is a source binding; a name the module neither defines
-- nor imports is the catalog extern when the catalog declares it.
grantCalleeOf : ModuleCtx -> String -> GrantCallee
grantCalleeOf mctx name
  | isLocalAbsName name = SourceCallee
  | otherwise = match mctx.mcCells.markingRef.value
    Some mm =>
      if omHasKey name mm.mmExterns then
        NoGrantCallee
      else if omHasKey name mm.mmUserNames then
        SourceCallee
      else
        catalogCallee mctx.mcGraph name
    None => catalogCallee mctx.mcGraph name

catalogCallee : GraphCtx -> String -> GrantCallee
catalogCallee gctx name =
  if omHasKey name gctx.builtinExternNamesRef.value then
    externCallee name
  else
    SourceCallee

externCallee : String -> GrantCallee
externCallee name =
  if omHasKey name fileGrantExterns then FileExternCallee else NoGrantCallee

-- Whether the marker gives a use of [n] a grant identity: the binding [n] denotes
-- in [env] is a value, not an interface method (whose uses are method
-- occurrences), that takes grants, and its own scheme quantifies an authority or,
-- for a source binding, takes a tail grant.
export
grantNameIn : TcEnv -> String -> Bool
grantNameIn env n
  | not (grantsEnabled env.teDyn.dcModule.mcGraph ()) = False
  | otherwise = match lookupBinding env n
    Some b => match b.ebMethodRow
      Some _ => False
      None => match grantCalleeOf env.teDyn.dcModule n
        SourceCallee =>
          isNonEmptyL (schemeAuthIds b.ebValue.vsScheme)
            || isNonEmptyL (tailGrantPairs b.ebValue.vsScheme)
        FileExternCallee => isNonEmptyL (schemeAuthIds b.ebValue.vsScheme)
        NoGrantCallee => False
    None => False

-- A scheme's quantified authorities in grant order: first occurrence in the
-- type read left to right (an arrow's domain, its row, its result), so a
-- scheme and every copy of it list them alike whatever ids they carry.
authGrantOrder : Scheme -> List Int
authGrantOrder (Forall _ _ [] _ _ _) = []
authGrantOrder (Forall _ _ avars _ force body) =
  let seen = reverseL (authOrderRow force (authOrderIn body []))
  let quantified = filterList (i => containsI i avars) seen
  quantified ++ filterList (i => not (containsI i quantified)) avars

-- The ids of the grants a source binding of this scheme takes, in order: its
-- authorities', then its tail grants'.
export
grantOrder : Scheme -> List Int
grantOrder scheme =
  authGrantOrder scheme
    ++ map
      ((cell, label) => tailGrantId (effvarId cell) label)
      (tailGrantPairs scheme)

-- A scheme's tail grants: each row variable it quantifies, with each label the
-- runtime bounds that some row of its type names beside that variable, in the
-- order the type is read.  A body holds a bound of the label beside the variable
-- only inside a row that covers both, so these are all a binding of the scheme can
-- need (EFFECTS-SEMANTICS §2.3).
tailGrantPairs : Scheme -> List (Ref Effvar, String)
tailGrantPairs (Forall _ [] _ _ _ _) = []
tailGrantPairs (Forall _ evars _ _ _ body) =
  reverseL (tailPairsIn (i => containsI i evars) body [])

-- The ids of the tail grants of a method body checked against [expected], the
-- method's type at an instance: the pairs of every row variable but the
-- instance head's, [heads], which no caller supplies.  They occur in the order
-- `tailGrantPairs` reads the method's scheme in, since both are the one written
-- type read left to right.
export
ownTailIds : List Mono -> Mono -> List Int
ownTailIds heads expected =
  let headIds = fold (acc h => effvarIdsIn h acc) [] heads
  map
    (pair => tailGrantId (effvarId (fst pair)) (snd pair))
    (reverseL (tailPairsIn (i => not (containsI i headIds)) expected []))

-- Bound: an instance head names a handful of row variables.
effvarIdsIn : Mono -> List Int -> List Int
effvarIdsIn t acc = match normalize t
  TFun a row b => effvarIdsIn b (rowEffvarIds row (effvarIdsIn a acc))
  TApp a b => effvarIdsIn b (effvarIdsIn a acc)
  TEff row => rowEffvarIds row acc
  TQual inner _ => effvarIdsIn inner acc
  _ => acc

rowEffvarIds : EffRow -> List Int -> List Int
rowEffvarIds row acc = map effvarId (snd (rowFlat row)) ++ acc

tailPairsIn : (Int -> Bool) ->
  Mono ->
  List (Ref Effvar, String) ->
  List (Ref Effvar, String)
tailPairsIn own t acc = match normalize t
  TFun a row b =>
    tailPairsIn own b (tailPairsRow own row (tailPairsIn own a acc))
  TApp a b => tailPairsIn own b (tailPairsIn own a acc)
  TEff row => tailPairsRow own row acc
  TQual inner _ => tailPairsIn own inner acc
  _ => acc

tailPairsRow : (Int -> Bool) ->
  EffRow ->
  List (Ref Effvar, String) ->
  List (Ref Effvar, String)
tailPairsRow _ (EffRow _ None) acc = acc
tailPairsRow own row acc =
  let (atoms, tails) = rowFlat row
  match filterMap boundLabelOf atoms
    [] => acc
    labels =>
      fold
        (held cell =>
          if own (effvarId cell) then
            fold (addTailPair cell) held labels
          else
            held)
        acc
        tails

addTailPair : Ref Effvar ->
  List (Ref Effvar, String) ->
  String ->
  List (Ref Effvar, String)
addTailPair cell held label =
  let i = effvarId cell
  -- Bound: a scheme's tail grants are a handful.
  -- lint-disable-next-line rule-list-as-set
  if any ((c, l) => l == label && effvarId c == i) held then
    held
  else
    (cell, label) :: held

-- The label of an atom the runtime holds calls to, whatever its authority.
export
boundLabelOf : Atom -> Option String
boundLabelOf atom = match atomLabelOf atom
  EffLabel label OriginBuiltin =>
    if elem label runtimeBoundLabels then Some label else None
  _ => None

-- The grant id of the pair of a row variable and a bounded label.  An authority
-- variable's id is not negative, and -1 stands for none.
export
tailGrantId : Int -> String -> Int
tailGrantId effvar label =
  0 - (effvar * 4 + optionOr 0 (elemIndex label runtimeBoundLabels) + 2)

export
isTailGrantId : Int -> Bool
isTailGrantId i = i < 0 - 1

export
grantOccOf : GraphCtx -> EvId -> Option GrantOcc
grantOccOf gctx ev = IdMap.get (evOrdinal ev) gctx.graphRun.grants.gsOccs.value

setGrantOcc : GraphCtx -> EvId -> GrantOcc -> Unit
setGrantOcc gctx ev occ =
  let st = gctx.graphRun.grants
  st.gsOccs := IdMap.insert (evOrdinal ev) occ st.gsOccs.value

-- The binding id resolve's stamp would have given this use: its top-level
-- binder's, or 0 for an imported name.
export
grantOnlyBindingId : ModuleCtx -> String -> Int
grantOnlyBindingId mctx name = match mctx.mcCells.markingRef.value
  Some mm => match omLookup name mm.mmTop
    Some ref => refBindingId mctx name ref
    None => 0
  None => 0

export
recordGrantOcc : ModuleCtx ->
  String ->
  EvId ->
  Scheme ->
  List (Int, Authority) ->
  List (Int, Ref Effvar) ->
  Unit
recordGrantOcc mctx name ev (scheme@(Forall _ _ _ _ _ body)) subst rows =
  match grantCalleeOf mctx name
    NoGrantCallee => ()
    SourceCallee =>
      recordOccWith mctx name ev scheme subst (tailCells scheme rows) None
    FileExternCallee =>
      recordOccWith mctx name ev scheme subst [] (Some (arrowArity body))

-- The row each tail grant of [scheme] was instantiated with by [rows].  A variable
-- [rows] has no cell for stands for itself.
tailCells : Scheme -> List (Int, Ref Effvar) -> List (String, EffRow)
tailCells scheme rows =
  map
    ((cell, label) => (
      label,
      EffRow [] (Some (optionOr cell (lookup (effvarId cell) rows))),
    ))
    (tailGrantPairs scheme)

-- A method candidate's use: its grants lead its value arguments.  [name] is
-- the method's declared name, which `methodGrantTerms` looks its grants up by.
export
recordMethodGrantOcc : ModuleCtx ->
  String ->
  EvId ->
  Scheme ->
  List (Int, Authority) ->
  List (Int, Ref Effvar) ->
  Unit
recordMethodGrantOcc mctx name ev (scheme@(Forall _ _ _ _ _ body)) subst rows =
  recordOccWith
    mctx
    name
    ev
    scheme
    subst
    (tailCells scheme rows)
    (Some (arrowArity body))

recordOccWith : ModuleCtx ->
  String ->
  EvId ->
  Scheme ->
  List (Int, Authority) ->
  List (String, EffRow) ->
  Option Int ->
  Unit
recordOccWith mctx name ev scheme subst tails trailing = match (
  authGrantOrder scheme,
  tails,
)
  ([], []) => ()
  (ids, _) => setGrantOcc mctx.mcGraph ev GrantOcc {
    goCallee = name,
    goCells = map (i => optionOr (AJoin []) (lookup i subst)) ids,
    goRecIds = [],
    goTrailing = trailing,
    goChain = grantChainAt mctx.mcGraph (captureScope mctx ()),
    goTails = tails,
  }

export
methodGrantOf : GraphCtx -> String -> String -> Option MethodGrant
methodGrantOf gctx ifaceWord method =
  omLookup
    (methodGrantKey ifaceWord method)
    gctx.graphRun.grants.gsMethods.value

-- The interface methods a module declares that take grants, an authority's or a
-- tail's; any other method it declares has no row, whatever an earlier check of
-- the module id left.
export
recordMethodGrants : GraphCtx -> List MethodSchemeRow -> Unit
recordMethodGrants gctx rows =
  let st = gctx.graphRun.grants
  st.gsMethods :=
    fold
      (acc row =>
        let key =
          methodGrantKey
            (ifaceWordOf row.msrIface.irOrigin row.msrIface.irName)
            row.msrName
        match methodGrantOfRow row
          Some mg => omInsert key mg acc
          None => omDelete key acc)
      st.gsMethods.value
      rows

methodGrantOfRow : MethodSchemeRow -> Option MethodGrant
methodGrantOfRow row = match row.msrScheme
  Forall _ _ _ _ force body => match (
    authGrantOrder row.msrScheme,
    tailGrantPairs row.msrScheme,
  )
    ([], []) => None
    (ids, tails) =>
      let cells = authCellsIn body (authRowCells force Map.empty)
      Some MethodGrant {
        mgArity = tyArrowCount row.msrType,
        mgNames =
          map
            (i => match IdMap.get i cells
              Some cell => optionOr "" (authvarName cell)
              None => "")
            ids,
        mgTails = listLen tails,
      }

-- The grants a method takes: its authorities', then its tail grants'.
export
methodGrantCount : MethodGrant -> Int
methodGrantCount mg = listLen mg.mgNames + mg.mgTails

-- Authority variables no caller supplies, whose grant is the whole domain: the
-- escape check has already held every declaration they reach to its label's top.
export
markSourceless : GraphCtx -> List Int -> Unit
markSourceless gctx ids =
  let st = gctx.graphRun.grants
  st.gsSourceless := fold (m i => IdMap.insert i () m) st.gsSourceless.value ids

-- The binders around [sid] whose authority parameters a grant may forward,
-- innermost first.
grantChainAt : GraphCtx -> ScopeId -> List GrantBinder
grantChainAt gctx (sid@(ScopeId i)) =
  let frame = Scopes.scopeFrame (currentScopeStore gctx ()) sid
  let outer = match frame.sfParent
    Some parent => grantChainAt gctx parent
    None => []
  let own = match frame.sfOwner
    BindingOwner n => TopGrantBinder frame.sfModuleId n :: outer
    ImplMethodOwner _ n => TopGrantBinder frame.sfModuleId n :: outer
    LocalBindingOwner n => LocalGrantBinder n :: outer
    _ => outer
  match IdMap.get i gctx.graphRun.grants.gsBodies.value
    Some body => body :: own
    None => own

-- A generalized top-level group: each member whose scheme quantifies
-- authorities takes them as parameters, and each use of such a member inside
-- the group that instantiated nothing (its type was the member's own) forwards
-- them.  A member that takes none has no row, whatever an earlier check of the
-- module id left.
export
recordTopGrants : GraphCtx ->
  String ->
  List (String, Scheme) ->
  OrdMap (List (List Pat, Expr)) ->
  Unit
recordTopGrants gctx mid schemes grouped =
  let st = gctx.graphRun.grants
  let enabled = grantsEnabled gctx ()
  let granted =
    map ((n, sch) => (n, if enabled then grantOrder sch else [])) schemes
  each (e => setGrantIds st.gsTopIds (grantTopKey mid (fst e), snd e)) granted
  let taking = filterList (e => isNonEmptyL (snd e)) granted
  match taking
    [] => ()
    _ =>
      each
        ((m, _) =>
          each
            (clause => recordRecursiveGrants gctx mid m taking (snd clause))
            (clausesOf m grouped))
        schemes

recordRecursiveGrants : GraphCtx ->
  String ->
  String ->
  List (String, List Int) ->
  Expr ->
  Unit
recordRecursiveGrants gctx mid m taking body =
  let visit =
    e => match e
      EDictAt n _ ev => match (lookupAssoc n taking, grantOccOf gctx ev)
        (Some ids, None) =>
          setGrantOcc gctx ev GrantOcc {
            goCallee = n,
            goCells = [],
            goRecIds = ids,
            goTrailing = None,
            goChain = [TopGrantBinder mid m],
            goTails = [],
          }
          e
        _ => e
      _ => e
  let _ = mapExpr visit body
  ()

-- A generalized candidate local: its quantified authorities become its
-- parameters, and its uses inside its own right-hand side forward them.
export
registerLocalGrants : GraphCtx -> String -> Scheme -> Unit
registerLocalGrants gctx name sch = match grantOrder sch
  [] => ()
  ids =>
    let st = gctx.graphRun.grants
    st.gsLocalIds := omInsert name ids st.gsLocalIds.value
    let recOccs =
      optionOr [] (omLookup name gctx.graphRun.localAbs.lasRecOccs.value)
    each
      ((ev, scope, _) => setGrantOcc gctx ev GrantOcc {
        goCallee = name,
        goCells = [],
        goRecIds = ids,
        goTrailing = None,
        goChain = grantChainAt gctx scope,
        goTails = [],
      })
      recOccs

-- Chunk C: number of arguments applied in this spine (`f a b c` ⇒ 3).
export
appSpineArgCount : Expr -> Int
appSpineArgCount (ELoc _ e) = appSpineArgCount e
appSpineArgCount (EDoOrigin _ e) = appSpineArgCount e
appSpineArgCount (EAnnot e _) = appSpineArgCount e
appSpineArgCount (EApp f _) = 1 + appSpineArgCount f
appSpineArgCount _ = 0

-- A declared file row bounds every operation performed while its body runs,
-- including operations in helpers and callbacks. The bound is checked in
-- addition to each extern's own grant; a statically named symlink can change
-- the physical order between the two authorities.
fileBoundKey : Loc -> String
fileBoundKey (Loc file line col endLine endCol) =
  "\{file}:\{intToString line}:\{intToString col}:\{intToString endLine}:\{intToString endCol}"

-- Some application and block roots carry locations only on their children.
-- Key the body by its first source node, and guard the whole body at its
-- binding/lambda seam, rather than guarding that child alone.  A body that
-- starts with a local function starts at that function's own first node, so the
-- key also counts the nodes down to it (`fileValueKey`).  A tree parsed
-- without locations gives every node the same placeholder span, which would
-- key every body of the module alike and hand one body's bound to all of them,
-- so a placeholder identifies no body.
-- The first located node of [e] in source order, and the number of nodes from
-- [e] down to it.  Expressions that begin at one located node all lie on the
-- one path that leads to it, so the count tells them apart.
firstSpanAt : Expr -> Option (Loc, Int)
firstSpanAt e = match firstSpanBelow e
  Some (l, depth) if not (isNoLoc l) => Some (l, depth)
  _ => None

firstSpanBelow : Expr -> Option (Loc, Int)
firstSpanBelow (ELoc l _) = Some (l, 0)
firstSpanBelow e =
  let found = Ref None
  let _ =
    mapChildExprs
      (child =>
        match found.value
          None =>
            found := map ((l, depth) => (l, depth + 1)) (firstSpanBelow child)
          Some _ => ()
        child)
      e
  found.value

fileBoundSite : String -> Loc -> String
-- Parsed locations may have an empty file field; the module keeps equal
-- source spans in different modules from sharing a bound.
fileBoundSite mid loc =
  "\{intToString (stringLength mid)}:\{mid}:\{fileBoundKey loc}"

export
fileValueKey : String -> Expr -> Option String
fileValueKey mid e =
  map
    ((loc, depth) =>
      "\{fileBoundSite mid loc}:\{intToString depth}:\{fileValueShape e}")
    (firstSpanAt e)

-- Desugaring gives one span to several nodes it makes (a `do` bind's call and
-- the match inside its continuation), so two expressions on different paths
-- can begin at equal spans at equal depths.  The node's own form tells those
-- apart.
fileValueShape : Expr -> String
fileValueShape (ELoc _ _) = "loc"
fileValueShape (EApp _ _) = "app"
fileValueShape (ELam _ _) = "lambda"
fileValueShape (EMatch _ _) = "match"
fileValueShape (ELet _ _ _ _ _) = "let"
fileValueShape (EBinOp _ _ _ _) = "op"
fileValueShape _ = "value"

export
finishFileValueScope : ModuleCtx -> Unit -> Unit
finishFileValueScope mctx _ = match mctx.mcCells.openEffectScopes.value
  scope :: rest =>
    let saved = scope.oesFlows
    mctx.mcCells.openEffectScopes := rest
    let flows = wWindow mctx.mcCells.fileValueFlows (snd saved)
    wRestore mctx.mcCells.fileValueFlows saved
    each
      (flow =>
        if not (unsettledFileValueFlow flow) then
          checkFileValueFlow mctx flow
        else if isEmptyL rest then
          holdForModule mctx (packedFlow flow))
      flows
    -- A local result can be shaped by a later use in its enclosing scope.
    -- Keep its producer evidence until that receiving type is determined.
    match rest
      [] => settleFileBoundCandidates mctx ()
      _ =>
        wPushAll
          mctx.mcCells.fileValueFlows
          (reverseL (filterList unsettledFileValueFlow flows))
    ()
  [] => ()

-- A function is bound by the arrow it is checked against (EFFECTS-SEMANTICS
-- §2.3), and that arrow's row can be settled after the function is met: a
-- constructor's field at `<e>` takes its row from the `Effect` index the
-- result is declared at.  So a function met at an open row waits for the
-- outermost scope to close, when every row the scope can solve is solved, and
-- is bound by the row its slot ended with.  A row still open then belongs to a
-- declaration that quantifies it or to no binding at all, as the row of a
-- callback a module-level `Ref` holds does, and is read again when the module
-- closes (`settleModuleFileBounds`).
settleFileBoundCandidates : ModuleCtx -> Unit -> Unit
settleFileBoundCandidates mctx _ = match mctx.mcCells.fileBoundCandidates.value
  [] => ()
  candidates =>
    mctx.mcCells.fileBoundCandidates := []
    each
      (candidate =>
        if candidateOpen candidate then
          holdForModule mctx candidate
        else
          recordCandidate mctx candidate)
      (reverseL candidates)

holdForModule : ModuleCtx -> FileBoundCandidate -> Unit
holdForModule mctx candidate =
  mctx.mcCells.moduleBoundCandidates :=
    candidate :: mctx.mcCells.moduleBoundCandidates.value

-- Every row of the module is solved (`closeModuleRows`).  A row still open is one a
-- declaration quantifies: the bound belongs to whoever instantiates it.
export
settleModuleFileBounds : ModuleCtx -> Unit
settleModuleFileBounds mctx =
  let candidates = mctx.mcCells.moduleBoundCandidates.value
  let calls = mctx.mcCells.ownCalls.value
  mctx.mcCells.moduleBoundCandidates := []
  mctx.mcCells.ownCalls := []
  each (recordCandidate mctx) (reverseL candidates)
  -- after the bodies' bounds, which a call's is read from
  each (recordOwnCall mctx) (reverseL calls)

-- A call whose row has no tail performs nothing but the function's own share.
-- Where the function's row has a tail, the call runs inside the function's
-- elements of each label it names, whatever the tail stands for
-- (EFFECTS-SEMANTICS §2.3).
recordOwnCall : ModuleCtx -> OwnCall -> Unit
recordOwnCall mctx (OwnCall callee row scope body) =
  let (atoms, tails) = rowFlat row
  let called = filterList narrowFileAtom atoms
  if isEmptyL tails && isNonEmptyL called then
    let unit = tconBuiltin "Unit"
    each
      (own => match filterList (ownAtomHolds called) (fst (rowFlat own))
        [] => ()
        held =>
          recordValueBoundAt
            mctx
            scope
            callee
            (TFun unit (EffRow held None) unit))
      (tailedBodyRows mctx scope body)

-- The rows with a tail that bound the function body [body], met in [scope].
tailedBodyRows : ModuleCtx -> ScopeId -> Expr -> List EffRow
tailedBodyRows mctx scope body =
  let mid =
    (Scopes.scopeFrame (currentScopeStore mctx.mcGraph ()) scope).sfModuleId
  match fileValueKey mid body
    None => []
    Some key =>
      filterList
        rowOpen
        (map
          fst
          (optionOr
            []
            (omLookup key mctx.mcGraph.graphRun.grants.gsBounds.value)))

-- The function's narrow element [own] holds a call that names its label at
-- [called], unless the call names that very element and is held by it already.
ownAtomHolds : List Atom -> Atom -> Bool
ownAtomHolds called own =
  let sameLabel = filterList (c => atomKey c == atomKey own) called
  narrowFileAtom own
    && isNonEmptyL sameLabel
    && not
      (anyList
        (c =>
          authSub (atomAuth c) (atomAuth own)
            && authSub (atomAuth own) (atomAuth c))
        sameLabel)

recordCandidate : ModuleCtx -> FileBoundCandidate -> Unit
recordCandidate mctx (FunctionInSlot e ty actual scope) =
  recordSlotBoundAt mctx scope e ty actual
recordCandidate mctx (InstanceOf e scheme ty scope) =
  recordInstanceBoundAt mctx scope e scheme ty
recordCandidate mctx (ComposedOf e parts ty scope) =
  recordCompositionBoundAt mctx scope e parts ty
recordCandidate mctx (FunctionBody body arity ty scope) =
  recordFunctionBoundAt mctx scope body arity ty
recordCandidate mctx (CalledAtRow callee row scope forcing) =
  recordCallBoundAt mctx scope callee (callBoundRow forcing row)
recordCandidate mctx (ForcedBody body row scope) =
  recordForcedBoundAt mctx scope body row
recordCandidate mctx (PackedFlow loc upper lower) =
  checkFileValueFlow mctx (loc, upper, lower)

-- A row the bound of a candidate is read from still has a tail.
candidateOpen : FileBoundCandidate -> Bool
candidateOpen (FunctionInSlot _ ty actual _) = arrowOpen ty || arrowOpen actual
candidateOpen (InstanceOf _ _ ty _) = arrowOpen ty
candidateOpen (ComposedOf _ parts ty _) = any arrowOpen parts || arrowOpen ty
candidateOpen (FunctionBody _ _ ty _) = arrowOpen ty
candidateOpen (CalledAtRow _ row _ _) = rowOpen row
candidateOpen (ForcedBody _ row _) = rowOpen row
candidateOpen (PackedFlow loc upper lower) =
  unsettledFileValueFlow (loc, upper, lower)

-- Some arrow [t] ends with has an open row, or [t] can still become a function.
arrowOpen : Mono -> Bool
arrowOpen t = match normalize t
  TFun _ row result => rowOpen row || arrowOpen result
  TQual inner _ => arrowOpen inner
  TVar _ => True
  TCon _ _ | TRigid _ | TApp _ _ | TEff _ | TAuth _ => False

rowOpen : EffRow -> Bool
rowOpen row = isNonEmptyL (snd (rowFlat row))

packedFlow : (Option Loc, Mono, Mono) -> FileBoundCandidate
packedFlow (loc, upper, lower) = PackedFlow loc upper lower

unsettledFileValueFlow : (Option Loc, Mono, Mono) -> Bool
unsettledFileValueFlow (_, upper, lower) =
  unsettledPackedFileBound False upper lower

unsettledPackedFileBound : Bool -> Mono -> Mono -> Bool
unsettledPackedFileBound packed upper lower = match (
  normalize upper,
  normalize lower,
)
  (TVar _, _) => True
  (_, TVar _) => True
  (TQual u _, l) => unsettledPackedFileBound packed u l
  (u, TQual l _) => unsettledPackedFileBound packed u l
  (TApp uf ux, TApp lf lx) =>
    unsettledPackedFileBound True uf lf || unsettledPackedFileBound True ux lx
  (TFun ud ur ux, TFun ld lr lx) =>
    packed && unsettledFileRow ur lr
      || unsettledPackedFileBound True ld ud
      || unsettledPackedFileBound packed ux lx
  _ => False

unsettledFileRow : EffRow -> EffRow -> Bool
unsettledFileRow upper lower =
  let (ua, ut) = rowFlat upper
  let (la, lt) = rowFlat lower
  isNonEmptyL ut
    || isNonEmptyL lt
    || anyList (a => narrowFileAtom a && authHasVars (atomAuth a)) (ua ++ la)

checkFileValueFlow : ModuleCtx -> (Option Loc, Mono, Mono) -> Unit
checkFileValueFlow mctx (loc, upper, lower) =
  if changesPackedFileBound False upper lower then
    pushTypeErrorOncePerSite
      mctx
      TFileBoundValue
      loc
      ("a function's bound cannot change inside a container or a function's parameter: "
        ++ ppMonosShared [lower, upper]
        ++ "; annotate the function with the FileRead, FileWrite, Exec or Net bound it is used at, where it is written, before it is packed or passed")

-- [packed] is a position no wrapper reaches: inside a container, and a
-- function's parameter, whose argument is supplied later by other code.  A
-- function's own arrow and its result are wrapped where it flows
-- (`recordValueFileBound`).
changesPackedFileBound : Bool -> Mono -> Mono -> Bool
changesPackedFileBound packed upper lower = match (
  normalize upper,
  normalize lower,
)
  (TQual u _, l) => changesPackedFileBound packed u l
  (u, TQual l _) => changesPackedFileBound packed u l
  (TApp uf ux, TApp lf lx) =>
    changesPackedFileBound True uf lf || changesPackedFileBound True ux lx
  (TFun ud ur ux, TFun ld lr lx) =>
    packed && changesFileRow ur lr
      || changesPackedFileBound True ld ud
      || changesPackedFileBound packed ux lx
  _ => False

changesFileRow : EffRow -> EffRow -> Bool
changesFileRow upper lower =
  let (ua, ut) = rowFlat upper
  let (la, lt) = rowFlat lower
  isEmptyL ut
    && anyList
      (u =>
        narrowFileAtom u
          && (isNonEmptyL lt
            || anyList
              (l =>
                atomKey l == atomKey u
                  && not
                    (authSub (atomAuth l) (atomAuth u)
                      && authSub (atomAuth u) (atomAuth l)))
              la))
      ua

export
hasFileBoundValue : Mono -> Bool
hasFileBoundValue t = match normalize t
  TFun _ row result =>
    anyList narrowFileAtom (fst (rowFlat row)) || hasFileBoundValue result
  TQual inner _ => hasFileBoundValue inner
  _ => False

-- The expression [e], of type [actual], is used at the type [ty].  Inside an effect
-- scope a type that is a function's, or can still become one, is held as a candidate
-- and read once, when the outermost scope closes
-- (`settleFileBoundCandidates`); outside any scope nothing is left to solve
-- and it is read now.
export
recordValueFileBound : ModuleCtx -> Expr -> Mono -> Mono -> Unit
recordValueFileBound mctx e ty actual =
  if mayBeFunction ty && mayBeFunction actual && not (isFallthrough e) then
    let scope = captureScope mctx ()
    if isEmptyL mctx.mcCells.openEffectScopes.value then
      recordSlotBoundAt mctx scope e ty actual
    else
      holdFileBound mctx (FunctionInSlot e ty actual scope)

holdFileBound : ModuleCtx -> FileBoundCandidate -> Unit
holdFileBound mctx candidate =
  mctx.mcCells.fileBoundCandidates :=
    candidate :: mctx.mcCells.fileBoundCandidates.value

-- The arm desugaring adds after a clause's last guard: it returns to no slot.
export
isFallthrough : Expr -> Bool
isFallthrough (EApp (EVar name) _) = name == fallthroughName
isFallthrough (EApp (ERef name _) _) = name == fallthroughName
isFallthrough _ = False

-- A function is bounded at its own row wherever that row is made: at its body
-- (`recordClauseFileBound`), at an instance (`recordInstanceFileBound`) and at a
-- composition (`recordCompositionFileBound`).  So only a use at another row bounds it
-- again, at that row.  A function read out of a container can have been stored before its
-- row was closed, so the use bounds it at the row it had there too.
recordSlotBoundAt : ModuleCtx -> ScopeId -> Expr -> Mono -> Mono -> Unit
recordSlotBoundAt mctx scope e ty actual =
  if not (sameRows ty actual) then
    if hasFileBoundValue ty then recordValueBoundAt mctx scope e ty
    if hasFileBoundValue actual && not (isLambda e) then
      recordValueBoundAt mctx scope e actual

export
isLambda : Expr -> Bool
isLambda (ELoc _ e) = isLambda e
isLambda (ELam _ _) = True
isLambda _ = False

-- The arrows a function of type [a] ends with have the rows of [b]'s.
sameRows : Mono -> Mono -> Bool
sameRows a b = match (normalize a, normalize b)
  (TQual x _, y) => sameRows x y
  (x, TQual y _) => sameRows x y
  (TFun _ r x, TFun _ s y) => rowSame r s && sameRows x y
  (x, y) => not (mayBeFunction x) && not (mayBeFunction y)

-- The name [e], of scheme body [scheme], is used at the instance [ty].  A row of [ty]
-- that no body was bounded at is bounded here (`madeByInstance`).
export
recordInstanceFileBound : ModuleCtx -> Expr -> Mono -> Mono -> Unit
recordInstanceFileBound mctx e scheme ty =
  if rowsMayAbsorb scheme then
    let scope = captureScope mctx ()
    if isEmptyL mctx.mcCells.openEffectScopes.value then
      recordInstanceBoundAt mctx scope e scheme ty
    else
      holdFileBound mctx (InstanceOf e scheme ty scope)

recordInstanceBoundAt : ModuleCtx -> ScopeId -> Expr -> Mono -> Mono -> Unit
recordInstanceBoundAt mctx scope e scheme ty =
  if hasFileBoundValue ty && madeByInstance scheme ty then
    recordValueBoundAt mctx scope e ty

-- Some arrow of a scheme has a row an instance can make narrower than its body's own
-- bound: a named authority, or a tail beside a file atom or another tail.
rowsMayAbsorb : Mono -> Bool
rowsMayAbsorb scheme = match normalize scheme
  TFun _ row result => rowMayAbsorb row || rowsMayAbsorb result
  TQual inner _ => rowsMayAbsorb inner
  _ => False

rowMayAbsorb : EffRow -> Bool
rowMayAbsorb row =
  let (atoms, tails) = rowFlat row
  let files = filterList narrowFileAtom atoms
  anyList (a => authHasVars (atomAuth a)) files
    || isNonEmptyL tails && (isNonEmptyL files || listLen tails > 1)

-- An instance joins what the scheme kept apart: `<e | f>` at `cfg/*` and
-- `cfg/link/*` is `cfg/*`, which bounds neither the body nor the callbacks.  Two
-- schemes keep nothing apart.  A row that is one tail performs through callbacks
-- alone, each bounded at that row; and one named authority that is still one at the
-- instance is the same grant.
madeByInstance : Mono -> Mono -> Bool
madeByInstance scheme ty = match (normalize scheme, normalize ty)
  (TQual s _, t) => madeByInstance s t
  (s, TQual t _) => madeByInstance s t
  (TFun _ r s, TFun _ u t) =>
    rowMayAbsorb r && not (oneAuthorityEach r u) || madeByInstance s t
  _ => False

oneAuthorityEach : EffRow -> EffRow -> Bool
oneAuthorityEach r u = match (rowFlat r, rowFlat u)
  (([a], []), ([b], [])) => isOneAuthority a && isOneAuthority b
  _ => False

isOneAuthority : Atom -> Bool
isOneAuthority atom = match authNorm (atomAuth atom)
  AVar _ => True
  _ => False

-- The composition [e] of functions of types [parts] has the type [ty].  Its row joins
-- theirs, and no body has the joined row.
export
recordCompositionFileBound : ModuleCtx -> Expr -> List Mono -> Mono -> Unit
recordCompositionFileBound mctx e parts ty =
  let scope = captureScope mctx ()
  if isEmptyL mctx.mcCells.openEffectScopes.value then
    recordCompositionBoundAt mctx scope e parts ty
  else
    holdFileBound mctx (ComposedOf e parts ty scope)

recordCompositionBoundAt : ModuleCtx ->
  ScopeId ->
  Expr ->
  List Mono ->
  Mono ->
  Unit
recordCompositionBoundAt mctx scope e parts ty =
  let own = performedRow 1 ty
  if hasFileBoundValue ty
    && not (all (part => performsWithin own part) parts) then
    recordValueBoundAt mctx scope e ty

-- A function of type [part] performs nothing, or the row [own] exactly.
performsWithin : Option EffRow -> Mono -> Bool
performsWithin own part = match (own, performedRow 1 part)
  (Some row, Some r) => rowSame r row || rowSame r pureRow
  _ => True

-- A call runs inside the file bound of the row it performs, the row of the
-- arrow [callee] is applied at (EFFECTS-SEMANTICS §2.3), whatever that function
-- was stored in or passed through on the way: a function's own bound can be
-- wider than the row its caller sees.  The row is read when the outermost scope
-- closes, like a slot's.  [forcing]: the call is made while a top-level value is
-- forced, with no function around it.  [owner]: the body of the function the
-- call is made in.
export
recordCallFileBound : ModuleCtx -> Bool -> Option Expr -> Expr -> EffRow -> Unit
recordCallFileBound mctx forcing owner callee row =
  each
    (body =>
      mctx.mcCells.ownCalls :=
        OwnCall callee row (captureScope mctx ()) body
          :: mctx.mcCells.ownCalls.value)
    owner
  match mctx.mcCells.openEffectScopes.value
    [] =>
      recordCallBoundAt
        mctx
        (captureScope mctx ())
        callee
        (callBoundRow forcing row)
    _ =>
      mctx.mcCells.fileBoundCandidates :=
        CalledAtRow callee row (captureScope mctx ()) forcing
          :: mctx.mcCells.fileBoundCandidates.value

-- A call at the row [row] may have a bound: the row names a narrow file atom, or
-- its tail is still open.
export
rowMayBoundCall : EffRow -> Bool
rowMayBoundCall row =
  let (atoms, tails) = rowFlat row
  isNonEmptyL tails || anyList narrowFileAtom atoms

-- A tail left open belongs to whoever instantiates the function around the
-- call, and that caller's own call is bounded.  A call made while a value is
-- forced has no such caller: the row's atoms are all it performs.
callBoundRow : Bool -> EffRow -> EffRow
callBoundRow forcing row
  | forcing = EffRow (fst (rowFlat row)) None
  | otherwise = row

recordCallBoundAt : ModuleCtx -> ScopeId -> Expr -> EffRow -> Unit
recordCallBoundAt mctx scope callee row =
  let unit = tconBuiltin "Unit"
  let ty = TFun unit row unit
  if hasFileBoundValue ty then recordValueBoundAt mctx scope callee ty

-- A type that is still a variable has no shape yet.  A slot that is one takes
-- its shape from the value met at it, as `push`'s `a` does in
-- `push (f x) rest`, so it is an arrow only when that value's type is one or
-- is itself still a variable.
mayBeFunction : Mono -> Bool
mayBeFunction t = match normalize t
  TFun _ _ _ => True
  TVar _ => True
  TQual inner _ => mayBeFunction inner
  _ => False

recordValueBoundAt : ModuleCtx -> ScopeId -> Expr -> Mono -> Unit
recordValueBoundAt mctx scope e ty =
  let mid =
    (Scopes.scopeFrame (currentScopeStore mctx.mcGraph ()) scope).sfModuleId
  let key = optionOrElse (_ => fileUnplacedKey mid) (fileValueKey mid e)
  let st = mctx.mcGraph.graphRun.grants
  let held = optionOr [] (omLookup key st.gsValueBounds.value)
  if not (any (bound => sameConstantBound ty (fst bound)) held) then
    st.gsValueBounds :=
      omInsert
        key
        ((ty, grantChainAt mctx.mcGraph scope) :: held)
        st.gsValueBounds.value

-- Two bounds that name the same constant files at every arrow.  Desugaring can
-- copy an expression (the arms after a guard with several qualifiers), and each
-- copy records the one bound its span is keyed by.
sameConstantBound : Mono -> Mono -> Bool
sameConstantBound a b = match (normalize a, normalize b)
  (TQual x _, y) => sameConstantBound x y
  (x, TQual y _) => sameConstantBound x y
  (TFun _ r x, TFun _ s y) =>
    not (rowNamesAuthority r) && rowSame r s && sameConstantBound x y
  (x, y) => not (hasFileBoundValue x) && not (hasFileBoundValue y)

rowNamesAuthority : EffRow -> Bool
rowNamesAuthority row = any (a => authHasVars (atomAuth a)) (fst (rowFlat row))

-- A bound is placed by the source span of what it bounds, so one whose
-- expression has no span cannot be placed.  It is recorded under this key of
-- its module, which no span spells, and the pass that places bounds refuses
-- the module (`refuseUnplacedFileBounds`).  A tree that is only checked is
-- never passed, and has nothing to refuse.
fileUnplacedKey : String -> String
fileUnplacedKey mid = "\{intToString (stringLength mid)}:\{mid}:unplaced"

-- The rows of [bounds] keyed by a site of module [mid]: those whose key starts
-- with the module's part of `fileBoundSite`.  Most modules have none, and one
-- without any is passed without spelling a key per expression.
export
moduleValueBounds : String -> OrdMap a -> OrdMap a
moduleValueBounds mid bounds =
  let part = "\{intToString (stringLength mid)}:\{mid}"
  -- `;` is the character after `:`
  let (_, _, from) = split "\{part}:" bounds
  let (own, _, _) = split "\{part};" from
  own

-- Module [mid] is about to have its bounds placed.  Each bound recorded with
-- no span would leave its expression running unbound, so each is an error,
-- reported once: the refused bounds are dropped.
export
refuseUnplacedFileBounds : ModuleCtx -> String -> Unit
refuseUnplacedFileBounds mctx mid =
  let st = mctx.mcGraph.graphRun.grants
  let key = fileUnplacedKey mid
  each
    (bound => unplacedFileBound mctx (ppMonosShared [TEff (fst bound)]))
    (optionOr [] (omLookup key st.gsBounds.value))
  each
    (bound => unplacedFileBound mctx (ppMonosShared [fst bound]))
    (optionOr [] (omLookup key st.gsValueBounds.value))
  st.gsBounds := omDelete key st.gsBounds.value
  st.gsValueBounds := omDelete key st.gsValueBounds.value

-- The grant pass has rebuilt module [mid].  A bound whose site it never met would leave
-- its expression running unbound, so each is an error.
export
refuseLostFileBounds : ModuleCtx -> String -> Unit
refuseLostFileBounds mctx mid =
  let st = mctx.mcGraph.graphRun.grants
  each
    ((_, held) =>
      each ((row, _) => unplacedFileBound mctx (ppMonosShared [TEff row])) held)
    (unplacedSites
      st.gsPlacedBodies.value
      (moduleValueBounds mid st.gsBounds.value))
  each
    ((_, held) =>
      each ((ty, _) => unplacedFileBound mctx (ppMonosShared [ty])) held)
    (unplacedSites
      st.gsPlacedValues.value
      (moduleValueBounds mid st.gsValueBounds.value))

unplacedSites : OrdMap Unit -> OrdMap a -> List (String, a)
unplacedSites placed recorded =
  filterList (entry => not (omHasKey (fst entry) placed)) (entries recorded)

unplacedFileBound : ModuleCtx -> String -> Unit
unplacedFileBound mctx bound =
  pushTypeErrorOncePerSite
    mctx
    TFileBoundValue
    mctx.mcLoc
    ("internal: the expression bounded by "
      ++ bound
      ++ " has no source position to place its file bound at; please report this, and name the expression with `let` first")

export
recordFileBound : ModuleCtx -> Expr -> EffRow -> Unit
recordFileBound mctx body row =
  recordFileBoundAt mctx (captureScope mctx ()) body row

recordFileBoundAt : ModuleCtx -> ScopeId -> Expr -> EffRow -> Unit
recordFileBoundAt mctx scope body row =
  if anyList narrowFileAtom (fst (rowFlat row)) then
    let st = mctx.mcGraph.graphRun.grants
    let mid =
      (Scopes.scopeFrame (currentScopeStore mctx.mcGraph ()) scope).sfModuleId
    let key = optionOrElse (_ => fileUnplacedKey mid) (fileValueKey mid body)
    let held = optionOr [] (omLookup key st.gsBounds.value)
    if not
      (any
        (bound => not (rowNamesAuthority row) && rowSame row (fst bound))
        held) then
      st.gsBounds :=
        omInsert
          key
          ((row, grantChainAt mctx.mcGraph scope) :: held)
          st.gsBounds.value

-- The row forcing a top-level value performs bounds its body whether the row
-- is declared or inferred: the published row is what a manifest reports, and
-- every file the value reaches lies within it (EFFECTS-SEMANTICS §7).  An
-- inferred row is settled when the outermost scope closes
-- (`settleFileBoundCandidates`).
export
recordForcedFileBound : ModuleCtx -> Expr -> EffRow -> Unit
recordForcedFileBound mctx body row =
  if isEmptyL mctx.mcCells.openEffectScopes.value then
    recordForcedBound mctx body row
  else
    mctx.mcCells.fileBoundCandidates :=
      ForcedBody body row (captureScope mctx ())
        :: mctx.mcCells.fileBoundCandidates.value

-- A top-level value has no caller, so nothing instantiates a tail its row
-- still has: the row's atoms are all the value performs, and its bound is the
-- one a manifest reports for them.
export
recordForcedBound : ModuleCtx -> Expr -> EffRow -> Unit
recordForcedBound mctx body row =
  recordForcedBoundAt mctx (captureScope mctx ()) body row

recordForcedBoundAt : ModuleCtx -> ScopeId -> Expr -> EffRow -> Unit
recordForcedBoundAt mctx scope body row =
  recordFileBoundAt mctx scope body (EffRow (fst (rowFlat row)) None)

-- [body] is the body of a function of [arity] parameters and type [ty]: it runs
-- inside the file bound of the row its last parameter's arrow performs, written or
-- inferred, wherever the function goes and whoever calls it (EFFECTS-SEMANTICS §2.3).
export
recordClauseFileBound : ModuleCtx -> Expr -> Int -> Mono -> Unit
recordClauseFileBound mctx body arity ty =
  match mctx.mcCells.openEffectScopes.value
    [] => recordFunctionBoundAt mctx (captureScope mctx ()) body arity ty
    _ =>
      if any rowMayBoundCall (performedRow arity ty) then
        mctx.mcCells.fileBoundCandidates :=
          FunctionBody body arity ty (captureScope mctx ())
            :: mctx.mcCells.fileBoundCandidates.value

recordFunctionBoundAt : ModuleCtx -> ScopeId -> Expr -> Int -> Mono -> Unit
recordFunctionBoundAt mctx scope body arity ty =
  each (recordFileBoundAt mctx scope body) (performedRow arity ty)

-- The row of the arrow a function of type [ty] is left with after all but the last of
-- [arity] arguments.
performedRow : Int -> Mono -> Option EffRow
performedRow arity ty
  | arity <= 0 = None
  | otherwise = match normalize ty
    TFun _ row result =>
      if arity == 1 then Some row else performedRow (arity - 1) result
    TQual inner _ => performedRow arity inner
    _ => None

export
clausesAt : String -> OrdMap (List (List Pat, Expr)) -> List (List Pat, Expr)
clausesAt n m = match omLookup n m
  Some xs => xs
  None => []

export
clausesOf : String -> OrdMap (List (List Pat, Expr)) -> List (List Pat, Expr)
clausesOf n m = reverse (clausesAt n m)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodSchemeRow" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wPushAll" false) (mem "wRestore" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tconBuiltin" false) (mem "arrowArity" false) (mem "authCellsIn" false) (mem "authOrderIn" false) (mem "authOrderRow" false) (mem "authRowCells" false) (mem "containsI" false) (mem "rowSame" false) (mem "schemeAuthIds" false) (mem "tyArrowCount" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "BindingRole" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "grantTopKey" false) (mem "methodGrantKey" false) (mem "setGrantIds" false) (mem "GrantBinder" true) (mem "GrantCallee" true) (mem "GrantOcc" true) (mem "MethodGrant" true))))
(DUse false (UseGroup ("types" "tc_held") ((mem "AbsorptionEvent" true) (mem "FileBoundCandidate" true) (mem "OwnCall" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authHasVars" false) (mem "authNorm" false) (mem "authSub" false) (mem "authvarName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomLabelOf" false) (mem "effvarId" false) (mem "narrowFileAtom" false) (mem "pureRow" false) (mem "rowFlat" false) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "IfaceRef" true))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EvId" true) (mem "Expr" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Lit" true))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "split" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "fallthroughName" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "reverse" false) (mem "lookup" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapExpr" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("types" "runtime_grants") ((mem "fileGrantExterns" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DTypeSig true "evOrdinal" (TyFun (TyCon "EvId") (TyCon "Int")))
(DFunDef false "evOrdinal" ((PCon "EvId" PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "grantsEnabled" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "grantsEnabled" ((PVar "gctx") PWild) (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value")))
(DTypeSig false "grantCalleeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "GrantCallee"))))
(DFunDef false "grantCalleeOf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EVar "SourceCallee") (EIf (EVar "otherwise") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "mm") "mmExterns")) (EVar "NoGrantCallee") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "mm") "mmUserNames")) (EVar "SourceCallee") (EApp (EApp (EVar "catalogCallee") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))))) (arm (PCon "None") () (EApp (EApp (EVar "catalogCallee") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "catalogCallee" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "GrantCallee"))))
(DFunDef false "catalogCallee" ((PVar "gctx") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "gctx") "builtinExternNamesRef") "value")) (EApp (EVar "externCallee") (EVar "name")) (EVar "SourceCallee")))
(DTypeSig false "externCallee" (TyFun (TyCon "String") (TyCon "GrantCallee")))
(DFunDef false "externCallee" ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "fileGrantExterns")) (EVar "FileExternCallee") (EVar "NoGrantCallee")))
(DTypeSig true "grantNameIn" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "grantNameIn" ((PVar "env") (PVar "n")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "grantsEnabled") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "b")) () (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "grantCalleeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "n")) (arm (PCon "SourceCallee") () (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "schemeAuthIds") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "tailGrantPairs") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme"))))) (arm (PCon "FileExternCallee") () (EApp (EVar "isNonEmptyL") (EApp (EVar "schemeAuthIds") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")))) (arm (PCon "NoGrantCallee") () (EVar "False")))))) (arm (PCon "None") () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "authGrantOrder" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "authGrantOrder" ((PCon "Forall" PWild PWild (PList) PWild PWild PWild)) (EListLit))
(DFunDef false "authGrantOrder" ((PCon "Forall" PWild PWild (PVar "avars") PWild (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "reverseL") (EApp (EApp (EVar "authOrderRow") (EVar "force")) (EApp (EApp (EVar "authOrderIn") (EVar "body")) (EListLit))))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "avars")))) (EVar "seen"))) (DoExpr (EBinOp "++" (EVar "quantified") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "quantified"))))) (EVar "avars"))))))
(DTypeSig true "grantOrder" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "grantOrder" ((PVar "scheme")) (EBinOp "++" (EApp (EVar "authGrantOrder") (EVar "scheme")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "cell") (PVar "label"))) (EApp (EApp (EVar "tailGrantId") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "label")))) (EApp (EVar "tailGrantPairs") (EVar "scheme")))))
(DTypeSig false "tailGrantPairs" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))
(DFunDef false "tailGrantPairs" ((PCon "Forall" PWild (PList) PWild PWild PWild PWild)) (EListLit))
(DFunDef false "tailGrantPairs" ((PCon "Forall" PWild (PVar "evars") PWild PWild PWild (PVar "body"))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "tailPairsIn") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "evars")))) (EVar "body")) (EListLit))))
(DTypeSig true "ownTailIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ownTailIds" ((PVar "heads") (PVar "expected")) (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "h")) (EApp (EApp (EVar "effvarIdsIn") (EVar "h")) (EVar "acc")))) (EListLit)) (EVar "heads"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "pair")) (EApp (EApp (EVar "tailGrantId") (EApp (EVar "effvarId") (EApp (EVar "fst") (EVar "pair")))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "tailPairsIn") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds"))))) (EVar "expected")) (EListLit)))))))
(DTypeSig false "effvarIdsIn" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "effvarIdsIn" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EVar "effvarIdsIn") (EVar "b")) (EApp (EApp (EVar "rowEffvarIds") (EVar "row")) (EApp (EApp (EVar "effvarIdsIn") (EVar "a")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "effvarIdsIn") (EVar "b")) (EApp (EApp (EVar "effvarIdsIn") (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EVar "rowEffvarIds") (EVar "row")) (EVar "acc"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "effvarIdsIn") (EVar "inner")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DTypeSig false "rowEffvarIds" (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowEffvarIds" ((PVar "row") (PVar "acc")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "effvarId")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "acc")))
(DTypeSig false "tailPairsIn" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "tailPairsIn" ((PVar "own") (PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "b")) (EApp (EApp (EApp (EVar "tailPairsRow") (EVar "own")) (EVar "row")) (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "a")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "b")) (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "tailPairsRow") (EVar "own")) (EVar "row")) (EVar "acc"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "inner")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DTypeSig false "tailPairsRow" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "tailPairsRow" (PWild (PCon "EffRow" PWild (PCon "None")) (PVar "acc")) (EVar "acc"))
(DFunDef false "tailPairsRow" ((PVar "own") (PVar "row") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EVar "filterMap") (EVar "boundLabelOf")) (EVar "atoms")) (arm (PList) () (EVar "acc")) (arm (PVar "labels") () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "held") (PVar "cell")) (EIf (EApp (EVar "own") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "addTailPair") (EVar "cell"))) (EVar "held")) (EVar "labels")) (EVar "held")))) (EVar "acc")) (EVar "tails")))))))
(DTypeSig false "addTailPair" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "addTailPair" ((PVar "cell") (PVar "held") (PVar "label")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "effvarId") (EVar "cell"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "c") (PVar "l"))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "label")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "c")) (EVar "i"))))) (EVar "held")) (EVar "held") (EBinOp "::" (ETuple (EVar "cell") (EVar "label")) (EVar "held"))))))
(DTypeSig true "boundLabelOf" (TyFun (TyCon "Atom") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "boundLabelOf" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EIf (EApp (EApp (EVar "elem") (EVar "label")) (EVar "runtimeBoundLabels")) (EApp (EVar "Some") (EVar "label")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "tailGrantId" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "tailGrantId" ((PVar "effvar") (PVar "label")) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "effvar") (ELit (LInt 4))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "elemIndex") (EVar "label")) (EVar "runtimeBoundLabels")))) (ELit (LInt 2)))))
(DTypeSig true "isTailGrantId" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isTailGrantId" ((PVar "i")) (EBinOp "<" (EVar "i") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "grantOccOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyCon "GrantOcc")))))
(DFunDef false "grantOccOf" ((PVar "gctx") (PVar "ev")) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "evOrdinal") (EVar "ev"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsOccs") "value")))
(DTypeSig false "setGrantOcc" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyFun (TyCon "GrantOcc") (TyCon "Unit")))))
(DFunDef false "setGrantOcc" ((PVar "gctx") (PVar "ev") (PVar "occ")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsOccs")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "evOrdinal") (EVar "ev"))) (EVar "occ")) (EFieldAccess (EFieldAccess (EVar "st") "gsOccs") "value"))))))
(DTypeSig true "grantOnlyBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "grantOnlyBindingId" ((PVar "mctx") (PVar "name")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "mm") "mmTop")) (arm (PCon "Some" (PVar "ref")) () (EApp (EApp (EApp (EVar "refBindingId") (EVar "mctx")) (EVar "name")) (EVar "ref"))) (arm (PCon "None") () (ELit (LInt 0))))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig true "recordGrantOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))))
(DFunDef false "recordGrantOcc" ((PVar "mctx") (PVar "name") (PVar "ev") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (PVar "subst") (PVar "rows")) (EMatch (EApp (EApp (EVar "grantCalleeOf") (EVar "mctx")) (EVar "name")) (arm (PCon "NoGrantCallee") () (ELit LUnit)) (arm (PCon "SourceCallee") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EApp (EApp (EVar "tailCells") (EVar "scheme")) (EVar "rows"))) (EVar "None"))) (arm (PCon "FileExternCallee") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EListLit)) (EApp (EVar "Some") (EApp (EVar "arrowArity") (EVar "body")))))))
(DTypeSig false "tailCells" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))
(DFunDef false "tailCells" ((PVar "scheme") (PVar "rows")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "cell") (PVar "label"))) (ETuple (EVar "label") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "cell")) (EApp (EApp (EVar "lookup") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "rows")))))))) (EApp (EVar "tailGrantPairs") (EVar "scheme"))))
(DTypeSig true "recordMethodGrantOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))))
(DFunDef false "recordMethodGrantOcc" ((PVar "mctx") (PVar "name") (PVar "ev") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (PVar "subst") (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EApp (EApp (EVar "tailCells") (EVar "scheme")) (EVar "rows"))) (EApp (EVar "Some") (EApp (EVar "arrowArity") (EVar "body")))))
(DTypeSig false "recordOccWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Unit")))))))))
(DFunDef false "recordOccWith" ((PVar "mctx") (PVar "name") (PVar "ev") (PVar "scheme") (PVar "subst") (PVar "tails") (PVar "trailing")) (EMatch (ETuple (EApp (EVar "authGrantOrder") (EVar "scheme")) (EVar "tails")) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ids") PWild) () (EApp (EApp (EApp (EVar "setGrantOcc") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "name")) (fa "goCells" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (EApp (EVar "AJoin") (EListLit))) (EApp (EApp (EVar "lookup") (EVar "i")) (EVar "subst"))))) (EVar "ids"))) (fa "goRecIds" (EListLit)) (fa "goTrailing" (EVar "trailing")) (fa "goChain" (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))) (fa "goTails" (EVar "tails"))))))))
(DTypeSig true "methodGrantOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))))
(DFunDef false "methodGrantOf" ((PVar "gctx") (PVar "ifaceWord") (PVar "method")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "methodGrantKey") (EVar "ifaceWord")) (EVar "method"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsMethods") "value")))
(DTypeSig true "recordMethodGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "Unit"))))
(DFunDef false "recordMethodGrants" ((PVar "gctx") (PVar "rows")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsMethods")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodGrantKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName"))) (EFieldAccess (EVar "row") "msrName"))) (DoExpr (EMatch (EApp (EVar "methodGrantOfRow") (EVar "row")) (arm (PCon "Some" (PVar "mg")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mg")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "omDelete") (EVar "key")) (EVar "acc")))))))) (EFieldAccess (EFieldAccess (EVar "st") "gsMethods") "value")) (EVar "rows"))))))
(DTypeSig false "methodGrantOfRow" (TyFun (TyCon "MethodSchemeRow") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))
(DFunDef false "methodGrantOfRow" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "msrScheme") (arm (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "body")) () (EMatch (ETuple (EApp (EVar "authGrantOrder") (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "tailGrantPairs") (EFieldAccess (EVar "row") "msrScheme"))) (arm (PTuple (PList) (PList)) () (EVar "None")) (arm (PTuple (PVar "ids") (PVar "tails")) () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty")))) (DoExpr (EApp (EVar "Some") (ERecordCreate "MethodGrant" ((fa "mgArity" (EApp (EVar "tyArrowCount") (EFieldAccess (EVar "row") "msrType"))) (fa "mgNames" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "authvarName") (EVar "cell")))) (arm (PCon "None") () (ELit (LString "")))))) (EVar "ids"))) (fa "mgTails" (EApp (EVar "listLen") (EVar "tails")))))))))))))
(DTypeSig true "methodGrantCount" (TyFun (TyCon "MethodGrant") (TyCon "Int")))
(DFunDef false "methodGrantCount" ((PVar "mg")) (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EVar "mg") "mgNames")) (EFieldAccess (EVar "mg") "mgTails")))
(DTypeSig true "markSourceless" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "markSourceless" ((PVar "gctx") (PVar "ids")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsSourceless")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EVar "st") "gsSourceless") "value")) (EVar "ids"))))))
(DTypeSig false "grantChainAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GrantBinder")))))
(DFunDef false "grantChainAt" ((PVar "gctx") (PAs "sid" (PCon "ScopeId" (PVar "i")))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "sid"))) (DoLet false false (PVar "outer") (EMatch (EFieldAccess (EVar "frame") "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EApp (EVar "grantChainAt") (EVar "gctx")) (EVar "parent"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "own") (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "BindingOwner" (PVar "n")) () (EBinOp "::" (EApp (EApp (EVar "TopGrantBinder") (EFieldAccess (EVar "frame") "sfModuleId")) (EVar "n")) (EVar "outer"))) (arm (PCon "ImplMethodOwner" PWild (PVar "n")) () (EBinOp "::" (EApp (EApp (EVar "TopGrantBinder") (EFieldAccess (EVar "frame") "sfModuleId")) (EVar "n")) (EVar "outer"))) (arm (PCon "LocalBindingOwner" (PVar "n")) () (EBinOp "::" (EApp (EVar "LocalGrantBinder") (EVar "n")) (EVar "outer"))) (arm PWild () (EVar "outer")))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsBodies") "value")) (arm (PCon "Some" (PVar "body")) () (EBinOp "::" (EVar "body") (EVar "own"))) (arm (PCon "None") () (EVar "own"))))))
(DTypeSig true "recordTopGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyCon "Unit"))))))
(DFunDef false "recordTopGrants" ((PVar "gctx") (PVar "mid") (PVar "schemes") (PVar "grouped")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoLet false false (PVar "enabled") (EApp (EApp (EVar "grantsEnabled") (EVar "gctx")) (ELit LUnit))) (DoLet false false (PVar "granted") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "sch"))) (ETuple (EVar "n") (EIf (EVar "enabled") (EApp (EVar "grantOrder") (EVar "sch")) (EListLit))))) (EVar "schemes"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "e")) (EApp (EApp (EVar "setGrantIds") (EFieldAccess (EVar "st") "gsTopIds")) (ETuple (EApp (EApp (EVar "grantTopKey") (EVar "mid")) (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e")))))) (EVar "granted"))) (DoLet false false (PVar "taking") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EVar "e"))))) (EVar "granted"))) (DoExpr (EMatch (EVar "taking") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "m") PWild)) (EApp (EApp (EVar "each") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EApp (EVar "recordRecursiveGrants") (EVar "gctx")) (EVar "mid")) (EVar "m")) (EVar "taking")) (EApp (EVar "snd") (EVar "clause"))))) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "schemes")))))))
(DTypeSig false "recordRecursiveGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Expr") (TyCon "Unit")))))))
(DFunDef false "recordRecursiveGrants" ((PVar "gctx") (PVar "mid") (PVar "m") (PVar "taking") (PVar "body")) (EBlock (DoLet false false (PVar "visit") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "EDictAt" (PVar "n") PWild (PVar "ev")) () (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "taking")) (EApp (EApp (EVar "grantOccOf") (EVar "gctx")) (EVar "ev"))) (arm (PTuple (PCon "Some" (PVar "ids")) (PCon "None")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "setGrantOcc") (EVar "gctx")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "n")) (fa "goCells" (EListLit)) (fa "goRecIds" (EVar "ids")) (fa "goTrailing" (EVar "None")) (fa "goChain" (EListLit (EApp (EApp (EVar "TopGrantBinder") (EVar "mid")) (EVar "m")))) (fa "goTails" (EListLit)))))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))))) (DoLet false false PWild (EApp (EApp (EVar "mapExpr") (EVar "visit")) (EVar "body"))) (DoExpr (ELit LUnit))))
(DTypeSig true "registerLocalGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "Unit")))))
(DFunDef false "registerLocalGrants" ((PVar "gctx") (PVar "name") (PVar "sch")) (EMatch (EApp (EVar "grantOrder") (EVar "sch")) (arm (PList) () (ELit LUnit)) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLocalIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "ids")) (EFieldAccess (EFieldAccess (EVar "st") "gsLocalIds") "value")))) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ev") (PVar "scope") PWild)) (EApp (EApp (EApp (EVar "setGrantOcc") (EVar "gctx")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "name")) (fa "goCells" (EListLit)) (fa "goRecIds" (EVar "ids")) (fa "goTrailing" (EVar "None")) (fa "goChain" (EApp (EApp (EVar "grantChainAt") (EVar "gctx")) (EVar "scope"))) (fa "goTails" (EListLit))))))) (EVar "recOccs")))))))
(DTypeSig true "appSpineArgCount" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "appSpineArgCount" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EApp" (PVar "f") PWild)) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "appSpineArgCount") (EVar "f"))))
(DFunDef false "appSpineArgCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "fileBoundKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "fileBoundKey" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endLine")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endCol")))) (ELit (LString ""))))
(DTypeSig false "firstSpanAt" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "firstSpanAt" ((PVar "e")) (EMatch (EApp (EVar "firstSpanBelow") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "l") (PVar "depth"))) ((GBool (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "l"))))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "depth")))) (arm PWild () (EVar "None"))))
(DTypeSig false "firstSpanBelow" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "firstSpanBelow" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (ETuple (EVar "l") (ELit (LInt 0)))))
(DFunDef false "firstSpanBelow" ((PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "child")) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "found") "value") (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "l") (PVar "depth"))) (ETuple (EVar "l") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))))) (EApp (EVar "firstSpanBelow") (EVar "child"))))) (arm (PCon "Some" PWild) () (ELit LUnit)))) (DoExpr (EVar "child"))))) (EVar "e"))) (DoExpr (EFieldAccess (EVar "found") "value"))))
(DTypeSig false "fileBoundSite" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "fileBoundSite" ((PVar "mid") (PVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "fileBoundKey") (EVar "loc")))) (ELit (LString ""))))
(DTypeSig true "fileValueKey" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fileValueKey" ((PVar "mid") (PVar "e")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") (PVar "depth"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileBoundSite") (EVar "mid")) (EVar "loc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "depth")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "fileValueShape") (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "firstSpanAt") (EVar "e"))))
(DTypeSig false "fileValueShape" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "fileValueShape" ((PCon "ELoc" PWild PWild)) (ELit (LString "loc")))
(DFunDef false "fileValueShape" ((PCon "EApp" PWild PWild)) (ELit (LString "app")))
(DFunDef false "fileValueShape" ((PCon "ELam" PWild PWild)) (ELit (LString "lambda")))
(DFunDef false "fileValueShape" ((PCon "EMatch" PWild PWild)) (ELit (LString "match")))
(DFunDef false "fileValueShape" ((PCon "ELet" PWild PWild PWild PWild PWild)) (ELit (LString "let")))
(DFunDef false "fileValueShape" ((PCon "EBinOp" PWild PWild PWild PWild)) (ELit (LString "op")))
(DFunDef false "fileValueShape" (PWild) (ELit (LString "value")))
(DTypeSig true "finishFileValueScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "finishFileValueScope" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") (PVar "rest")) () (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EVar "scope") "oesFlows")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes")) (EVar "rest"))) (DoLet false false (PVar "flows") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EApp (EVar "snd") (EVar "saved")))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "flow")) (EIf (EApp (EVar "not") (EApp (EVar "unsettledFileValueFlow") (EVar "flow"))) (EApp (EApp (EVar "checkFileValueFlow") (EVar "mctx")) (EVar "flow")) (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EApp (EVar "holdForModule") (EVar "mctx")) (EApp (EVar "packedFlow") (EVar "flow"))) (ELit LUnit))))) (EVar "flows"))) (DoExpr (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EVar "settleFileBoundCandidates") (EVar "mctx")) (ELit LUnit))) (arm PWild () (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EApp (EVar "reverseL") (EApp (EApp (EVar "filterList") (EVar "unsettledFileValueFlow")) (EVar "flows"))))))) (DoExpr (ELit LUnit)))) (arm (PList) () (ELit LUnit))))
(DTypeSig false "settleFileBoundCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleFileBoundCandidates" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "candidates") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "candidate")) (EIf (EApp (EVar "candidateOpen") (EVar "candidate")) (EApp (EApp (EVar "holdForModule") (EVar "mctx")) (EVar "candidate")) (EApp (EApp (EVar "recordCandidate") (EVar "mctx")) (EVar "candidate"))))) (EApp (EVar "reverseL") (EVar "candidates"))))))))
(DTypeSig false "holdForModule" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "holdForModule" ((PVar "mctx") (PVar "candidate")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates")) (EBinOp "::" (EVar "candidate") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates") "value"))))
(DTypeSig true "settleModuleFileBounds" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "settleModuleFileBounds" ((PVar "mctx")) (EBlock (DoLet false false (PVar "candidates") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates") "value")) (DoLet false false (PVar "calls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls")) (EListLit))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordCandidate") (EVar "mctx"))) (EApp (EVar "reverseL") (EVar "candidates")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "recordOwnCall") (EVar "mctx"))) (EApp (EVar "reverseL") (EVar "calls"))))))
(DTypeSig false "recordOwnCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "OwnCall") (TyCon "Unit"))))
(DFunDef false "recordOwnCall" ((PVar "mctx") (PCon "OwnCall" (PVar "callee") (PVar "row") (PVar "scope") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoLet false false (PVar "called") (EApp (EApp (EVar "filterList") (EVar "narrowFileAtom")) (EVar "atoms"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "tails")) (EApp (EVar "isNonEmptyL") (EVar "called"))) (EBlock (DoLet false false (PVar "unit") (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "own")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "ownAtomHolds") (EVar "called"))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "own")))) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EApp (EApp (EApp (EVar "TFun") (EVar "unit")) (EApp (EApp (EVar "EffRow") (EVar "held")) (EVar "None"))) (EVar "unit"))))))) (EApp (EApp (EApp (EVar "tailedBodyRows") (EVar "mctx")) (EVar "scope")) (EVar "body"))))) (ELit LUnit)))))
(DTypeSig false "tailedBodyRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "tailedBodyRows" ((PVar "mctx") (PVar "scope") (PVar "body")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoExpr (EMatch (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "body")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "filterList") (EVar "rowOpen")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsBounds") "value"))))))))))
(DTypeSig false "ownAtomHolds" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "ownAtomHolds" ((PVar "called") (PVar "own")) (EBlock (DoLet false false (PVar "sameLabel") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "c")) (EApp (EVar "atomKey") (EVar "own"))))) (EVar "called"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "own")) (EApp (EVar "isNonEmptyL") (EVar "sameLabel"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "c"))) (EApp (EVar "atomAuth") (EVar "own"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "own"))) (EApp (EVar "atomAuth") (EVar "c")))))) (EVar "sameLabel")))))))
(DTypeSig false "recordCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "FunctionInSlot" (PVar "e") (PVar "ty") (PVar "actual") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordSlotBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (EVar "actual")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "InstanceOf" (PVar "e") (PVar "scheme") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordInstanceBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "scheme")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "ComposedOf" (PVar "e") (PVar "parts") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCompositionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "parts")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "FunctionBody" (PVar "body") (PVar "arity") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordFunctionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EVar "arity")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "CalledAtRow" (PVar "callee") (PVar "row") (PVar "scope") (PVar "forcing"))) (EApp (EApp (EApp (EApp (EVar "recordCallBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EApp (EApp (EVar "callBoundRow") (EVar "forcing")) (EVar "row"))))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "ForcedBody" (PVar "body") (PVar "row") (PVar "scope"))) (EApp (EApp (EApp (EApp (EVar "recordForcedBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EVar "row")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "PackedFlow" (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EApp (EVar "checkFileValueFlow") (EVar "mctx")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig false "candidateOpen" (TyFun (TyCon "FileBoundCandidate") (TyCon "Bool")))
(DFunDef false "candidateOpen" ((PCon "FunctionInSlot" PWild (PVar "ty") (PVar "actual") PWild)) (EBinOp "||" (EApp (EVar "arrowOpen") (EVar "ty")) (EApp (EVar "arrowOpen") (EVar "actual"))))
(DFunDef false "candidateOpen" ((PCon "InstanceOf" PWild PWild (PVar "ty") PWild)) (EApp (EVar "arrowOpen") (EVar "ty")))
(DFunDef false "candidateOpen" ((PCon "ComposedOf" PWild (PVar "parts") (PVar "ty") PWild)) (EBinOp "||" (EApp (EApp (EVar "any") (EVar "arrowOpen")) (EVar "parts")) (EApp (EVar "arrowOpen") (EVar "ty"))))
(DFunDef false "candidateOpen" ((PCon "FunctionBody" PWild PWild (PVar "ty") PWild)) (EApp (EVar "arrowOpen") (EVar "ty")))
(DFunDef false "candidateOpen" ((PCon "CalledAtRow" PWild (PVar "row") PWild PWild)) (EApp (EVar "rowOpen") (EVar "row")))
(DFunDef false "candidateOpen" ((PCon "ForcedBody" PWild (PVar "row") PWild)) (EApp (EVar "rowOpen") (EVar "row")))
(DFunDef false "candidateOpen" ((PCon "PackedFlow" (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EVar "unsettledFileValueFlow") (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig false "arrowOpen" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "arrowOpen" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EVar "rowOpen") (EVar "row")) (EApp (EVar "arrowOpen") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "arrowOpen") (EVar "inner"))) (arm (PCon "TVar" PWild) () (EVar "True")) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "rowOpen" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowOpen" ((PVar "row")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "packedFlow" (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "FileBoundCandidate")))
(DFunDef false "packedFlow" ((PTuple (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EApp (EApp (EVar "PackedFlow") (EVar "loc")) (EVar "upper")) (EVar "lower")))
(DTypeSig false "unsettledFileValueFlow" (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "unsettledFileValueFlow" ((PTuple PWild (PVar "upper") (PVar "lower"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "False")) (EVar "upper")) (EVar "lower")))
(DTypeSig false "unsettledPackedFileBound" (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "unsettledPackedFileBound" ((PVar "packed") (PVar "upper") (PVar "lower")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "upper")) (EApp (EVar "normalize") (EVar "lower"))) (arm (PTuple (PCon "TVar" PWild) PWild) () (EVar "True")) (arm (PTuple PWild (PCon "TVar" PWild)) () (EVar "True")) (arm (PTuple (PCon "TQual" (PVar "u") PWild) (PVar "l")) () (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PVar "u") (PCon "TQual" (PVar "l") PWild)) () (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PCon "TApp" (PVar "uf") (PVar "ux")) (PCon "TApp" (PVar "lf") (PVar "lx"))) () (EBinOp "||" (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "uf")) (EVar "lf")) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "ux")) (EVar "lx")))) (arm (PTuple (PCon "TFun" (PVar "ud") (PVar "ur") (PVar "ux")) (PCon "TFun" (PVar "ld") (PVar "lr") (PVar "lx"))) () (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EVar "packed") (EApp (EApp (EVar "unsettledFileRow") (EVar "ur")) (EVar "lr"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "ld")) (EVar "ud"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "ux")) (EVar "lx")))) (arm PWild () (EVar "False"))))
(DTypeSig false "unsettledFileRow" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "unsettledFileRow" ((PVar "upper") (PVar "lower")) (EBlock (DoLet false false (PTuple (PVar "ua") (PVar "ut")) (EApp (EVar "rowFlat") (EVar "upper"))) (DoLet false false (PTuple (PVar "la") (PVar "lt")) (EApp (EVar "rowFlat") (EVar "lower"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "ut")) (EApp (EVar "isNonEmptyL") (EVar "lt"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EBinOp "++" (EVar "ua") (EVar "la")))))))
(DTypeSig false "checkFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "checkFileValueFlow" ((PVar "mctx") (PTuple (PVar "loc") (PVar "upper") (PVar "lower"))) (EIf (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "False")) (EVar "upper")) (EVar "lower")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TFileBoundValue")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (ELit (LString "a function's bound cannot change inside a container or a function's parameter: ")) (EApp (EVar "ppMonosShared") (EListLit (EVar "lower") (EVar "upper")))) (ELit (LString "; annotate the function with the FileRead, FileWrite, Exec or Net bound it is used at, where it is written, before it is packed or passed")))) (ELit LUnit)))
(DTypeSig false "changesPackedFileBound" (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "changesPackedFileBound" ((PVar "packed") (PVar "upper") (PVar "lower")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "upper")) (EApp (EVar "normalize") (EVar "lower"))) (arm (PTuple (PCon "TQual" (PVar "u") PWild) (PVar "l")) () (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PVar "u") (PCon "TQual" (PVar "l") PWild)) () (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PCon "TApp" (PVar "uf") (PVar "ux")) (PCon "TApp" (PVar "lf") (PVar "lx"))) () (EBinOp "||" (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "uf")) (EVar "lf")) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "ux")) (EVar "lx")))) (arm (PTuple (PCon "TFun" (PVar "ud") (PVar "ur") (PVar "ux")) (PCon "TFun" (PVar "ld") (PVar "lr") (PVar "lx"))) () (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EVar "packed") (EApp (EApp (EVar "changesFileRow") (EVar "ur")) (EVar "lr"))) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "ld")) (EVar "ud"))) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "ux")) (EVar "lx")))) (arm PWild () (EVar "False"))))
(DTypeSig false "changesFileRow" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "changesFileRow" ((PVar "upper") (PVar "lower")) (EBlock (DoLet false false (PTuple (PVar "ua") (PVar "ut")) (EApp (EVar "rowFlat") (EVar "upper"))) (DoLet false false (PTuple (PVar "la") (PVar "lt")) (EApp (EVar "rowFlat") (EVar "lower"))) (DoExpr (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "u")) (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "u")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "lt")) (EApp (EApp (EVar "anyList") (ELam ((PVar "l")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomKey") (EVar "l")) (EApp (EVar "atomKey") (EVar "u"))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "l"))) (EApp (EVar "atomAuth") (EVar "u"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "u"))) (EApp (EVar "atomAuth") (EVar "l")))))))) (EVar "la")))))) (EVar "ua"))))))
(DTypeSig true "hasFileBoundValue" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "hasFileBoundValue" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EApp (EVar "hasFileBoundValue") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "hasFileBoundValue") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig true "recordValueFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordValueFileBound" ((PVar "mctx") (PVar "e") (PVar "ty") (PVar "actual")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "mayBeFunction") (EVar "ty")) (EApp (EVar "mayBeFunction") (EVar "actual"))) (EApp (EVar "not") (EApp (EVar "isFallthrough") (EVar "e")))) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordSlotBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (EVar "actual")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "FunctionInSlot") (EVar "e")) (EVar "ty")) (EVar "actual")) (EVar "scope")))))) (ELit LUnit)))
(DTypeSig false "holdFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "holdFileBound" ((PVar "mctx") (PVar "candidate")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EVar "candidate") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))))
(DTypeSig true "isFallthrough" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "EApp" (PCon "EVar" (PVar "name")) PWild)) (EBinOp "==" (EVar "name") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" ((PCon "EApp" (PCon "ERef" (PVar "name") PWild) PWild)) (EBinOp "==" (EVar "name") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig false "recordSlotBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordSlotBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "ty") (PVar "actual")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameRows") (EVar "ty")) (EVar "actual"))) (EBlock (DoExpr (EIf (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "actual")) (EApp (EVar "not") (EApp (EVar "isLambda") (EVar "e")))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "actual")) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "sameRows" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "sameRows" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "x")) (PCon "TFun" PWild (PVar "s") (PVar "y"))) () (EBinOp "&&" (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "s")) (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y")))) (arm (PTuple (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "mayBeFunction") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "mayBeFunction") (EVar "y")))))))
(DTypeSig true "recordInstanceFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordInstanceFileBound" ((PVar "mctx") (PVar "e") (PVar "scheme") (PVar "ty")) (EIf (EApp (EVar "rowsMayAbsorb") (EVar "scheme")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordInstanceBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "scheme")) (EVar "ty")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "InstanceOf") (EVar "e")) (EVar "scheme")) (EVar "ty")) (EVar "scope")))))) (ELit LUnit)))
(DTypeSig false "recordInstanceBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordInstanceBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "scheme") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EVar "madeByInstance") (EVar "scheme")) (EVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit)))
(DTypeSig false "rowsMayAbsorb" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "rowsMayAbsorb" ((PVar "scheme")) (EMatch (EApp (EVar "normalize") (EVar "scheme")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EVar "rowMayAbsorb") (EVar "row")) (EApp (EVar "rowsMayAbsorb") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsMayAbsorb") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "rowMayAbsorb" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayAbsorb" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "filterList") (EVar "narrowFileAtom")) (EVar "atoms"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a"))))) (EVar "files")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "files")) (EBinOp ">" (EApp (EVar "listLen") (EVar "tails")) (ELit (LInt 1)))))))))
(DTypeSig false "madeByInstance" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "madeByInstance" ((PVar "scheme") (PVar "ty")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "scheme")) (EApp (EVar "normalize") (EVar "ty"))) (arm (PTuple (PCon "TQual" (PVar "s") PWild) (PVar "t")) () (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t"))) (arm (PTuple (PVar "s") (PCon "TQual" (PVar "t") PWild)) () (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "s")) (PCon "TFun" PWild (PVar "u") (PVar "t"))) () (EBinOp "||" (EBinOp "&&" (EApp (EVar "rowMayAbsorb") (EVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "oneAuthorityEach") (EVar "r")) (EVar "u")))) (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t")))) (arm PWild () (EVar "False"))))
(DTypeSig false "oneAuthorityEach" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "oneAuthorityEach" ((PVar "r") (PVar "u")) (EMatch (ETuple (EApp (EVar "rowFlat") (EVar "r")) (EApp (EVar "rowFlat") (EVar "u"))) (arm (PTuple (PTuple (PList (PVar "a")) (PList)) (PTuple (PList (PVar "b")) (PList))) () (EBinOp "&&" (EApp (EVar "isOneAuthority") (EVar "a")) (EApp (EVar "isOneAuthority") (EVar "b")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOneAuthority" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "isOneAuthority" ((PVar "atom")) (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "atom"))) (arm (PCon "AVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "recordCompositionFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordCompositionFileBound" ((PVar "mctx") (PVar "e") (PVar "parts") (PVar "ty")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCompositionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "parts")) (EVar "ty")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "ComposedOf") (EVar "e")) (EVar "parts")) (EVar "ty")) (EVar "scope")))))))
(DTypeSig false "recordCompositionBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordCompositionBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "parts") (PVar "ty")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "performedRow") (ELit (LInt 1))) (EVar "ty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "part")) (EApp (EApp (EVar "performsWithin") (EVar "own")) (EVar "part")))) (EVar "parts")))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit)))))
(DTypeSig false "performsWithin" (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "performsWithin" ((PVar "own") (PVar "part")) (EMatch (ETuple (EVar "own") (EApp (EApp (EVar "performedRow") (ELit (LInt 1))) (EVar "part"))) (arm (PTuple (PCon "Some" (PVar "row")) (PCon "Some" (PVar "r"))) () (EBinOp "||" (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "row")) (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "pureRow")))) (arm PWild () (EVar "True"))))
(DTypeSig true "recordCallFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "recordCallFileBound" ((PVar "mctx") (PVar "forcing") (PVar "owner") (PVar "callee") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "body")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "OwnCall") (EVar "callee")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls") "value"))))) (EVar "owner"))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordCallBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "callee")) (EApp (EApp (EVar "callBoundRow") (EVar "forcing")) (EVar "row")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "CalledAtRow") (EVar "callee")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "forcing")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))))))))
(DTypeSig true "rowMayBoundCall" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayBoundCall" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EVar "atoms"))))))
(DTypeSig false "callBoundRow" (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "callBoundRow" ((PVar "forcing") (PVar "row")) (EIf (EVar "forcing") (EApp (EApp (EVar "EffRow") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "None")) (EIf (EVar "otherwise") (EVar "row") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordCallBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordCallBoundAt" ((PVar "mctx") (PVar "scope") (PVar "callee") (PVar "row")) (EBlock (DoLet false false (PVar "unit") (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))) (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "TFun") (EVar "unit")) (EVar "row")) (EVar "unit"))) (DoExpr (EIf (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EVar "ty")) (ELit LUnit)))))
(DTypeSig false "mayBeFunction" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "mayBeFunction" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "mayBeFunction") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "recordValueBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordValueBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoLet false false (PVar "key") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "fileUnplacedKey") (EVar "mid")))) (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "e")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "bound")) (EApp (EApp (EVar "sameConstantBound") (EVar "ty")) (EApp (EVar "fst") (EVar "bound"))))) (EVar "held"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsValueBounds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "ty") (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope"))) (EVar "held"))) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))) (ELit LUnit)))))
(DTypeSig false "sameConstantBound" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "sameConstantBound" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "x")) (PCon "TFun" PWild (PVar "s") (PVar "y"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rowNamesAuthority") (EVar "r"))) (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "s"))) (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y")))) (arm (PTuple (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasFileBoundValue") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "hasFileBoundValue") (EVar "y")))))))
(DTypeSig false "rowNamesAuthority" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowNamesAuthority" ((PVar "row")) (EApp (EApp (EVar "any") (ELam ((PVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a"))))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "fileUnplacedKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUnplacedKey" ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ":unplaced"))))
(DTypeSig true "moduleValueBounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "moduleValueBounds" ((PVar "mid") (PVar "bounds")) (EBlock (DoLet false false (PVar "part") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (DoLet false false (PTuple PWild PWild (PVar "from")) (EApp (EApp (EVar "split") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString ":")))) (EVar "bounds"))) (DoLet false false (PTuple (PVar "own") PWild PWild) (EApp (EApp (EVar "split") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString ";")))) (EVar "from"))) (DoExpr (EVar "own"))))
(DTypeSig true "refuseUnplacedFileBounds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedFileBounds" ((PVar "mctx") (PVar "mid")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "key") (EApp (EVar "fileUnplacedKey") (EVar "mid"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "bound")) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "TEff") (EApp (EVar "fst") (EVar "bound")))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "bound")) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "fst") (EVar "bound"))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBounds")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsValueBounds")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))))))
(DTypeSig true "refuseLostFileBounds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "refuseLostFileBounds" ((PVar "mctx") (PVar "mid")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "held"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "row") PWild)) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "TEff") (EVar "row"))))))) (EVar "held")))) (EApp (EApp (EVar "unplacedSites") (EFieldAccess (EFieldAccess (EVar "st") "gsPlacedBodies") "value")) (EApp (EApp (EVar "moduleValueBounds") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "held"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "ty") PWild)) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EVar "ty")))))) (EVar "held")))) (EApp (EApp (EVar "unplacedSites") (EFieldAccess (EFieldAccess (EVar "st") "gsPlacedValues") "value")) (EApp (EApp (EVar "moduleValueBounds") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value")))))))
(DTypeSig false "unplacedSites" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "unplacedSites" ((PVar "placed") (PVar "recorded")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "entry"))) (EVar "placed"))))) (EApp (EVar "entries") (EVar "recorded"))))
(DTypeSig false "unplacedFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "unplacedFileBound" ((PVar "mctx") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TFileBoundValue")) (EFieldAccess (EVar "mctx") "mcLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal: the expression bounded by ")) (EVar "bound")) (ELit (LString " has no source position to place its file bound at; please report this, and name the expression with `let` first")))))
(DTypeSig true "recordFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordFileBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "row")))
(DTypeSig false "recordFileBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordFileBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "row")) (EIf (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoLet false false (PVar "key") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "fileUnplacedKey") (EVar "mid")))) (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "body")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "bound")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rowNamesAuthority") (EVar "row"))) (EApp (EApp (EVar "rowSame") (EVar "row")) (EApp (EVar "fst") (EVar "bound")))))) (EVar "held"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBounds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "row") (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope"))) (EVar "held"))) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "recordForcedFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordForcedFileBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EVar "recordForcedBound") (EVar "mctx")) (EVar "body")) (EVar "row")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EVar "ForcedBody") (EVar "body")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value")))))
(DTypeSig true "recordForcedBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordForcedBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordForcedBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "row")))
(DTypeSig false "recordForcedBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordForcedBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EApp (EApp (EVar "EffRow") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "None"))))
(DTypeSig true "recordClauseFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordClauseFileBound" ((PVar "mctx") (PVar "body") (PVar "arity") (PVar "ty")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "recordFunctionBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "arity")) (EVar "ty"))) (arm PWild () (EIf (EApp (EApp (EVar "any") (EVar "rowMayBoundCall")) (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "ty"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "FunctionBody") (EVar "body")) (EVar "arity")) (EVar "ty")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))) (ELit LUnit)))))
(DTypeSig false "recordFunctionBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordFunctionBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "arity") (PVar "ty")) (EApp (EApp (EVar "each") (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body"))) (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "ty"))))
(DTypeSig false "performedRow" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "EffRow")))))
(DFunDef false "performedRow" ((PVar "arity") (PVar "ty")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 1))) (EApp (EVar "Some") (EVar "row")) (EApp (EApp (EVar "performedRow") (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "inner"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clausesAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesAt" ((PVar "n") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m")) (arm (PCon "Some" (PVar "xs")) () (EVar "xs")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "clausesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesOf" ((PVar "n") (PVar "m")) (EApp (EVar "reverse") (EApp (EApp (EVar "clausesAt") (EVar "n")) (EVar "m"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBinding" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "GraphCtx" false) (mem "ModuleCtx" false) (mem "TcEnv" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "MethodSchemeRow" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wPushAll" false) (mem "wRestore" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tconBuiltin" false) (mem "arrowArity" false) (mem "authCellsIn" false) (mem "authOrderIn" false) (mem "authOrderRow" false) (mem "authRowCells" false) (mem "containsI" false) (mem "rowSame" false) (mem "schemeAuthIds" false) (mem "tyArrowCount" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "BindingRole" true))))
(DUse false (UseGroup ("types" "tc_grant_state") ((mem "grantTopKey" false) (mem "methodGrantKey" false) (mem "setGrantIds" false) (mem "GrantBinder" true) (mem "GrantCallee" true) (mem "GrantOcc" true) (mem "MethodGrant" true))))
(DUse false (UseGroup ("types" "tc_held") ((mem "AbsorptionEvent" true) (mem "FileBoundCandidate" true) (mem "OwnCall" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authHasVars" false) (mem "authNorm" false) (mem "authSub" false) (mem "authvarName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "atomLabelOf" false) (mem "effvarId" false) (mem "narrowFileAtom" false) (mem "pureRow" false) (mem "rowFlat" false) (mem "runtimeBoundLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" true) (mem "Mono" true) (mem "Scheme" true) (mem "normalize" false) (mem "ppMonosShared" false) (mem "IfaceRef" true))))
(DUse false (UseGroup ("types" "effect_bindings") ((mem "BindingSummary" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "EffAtomTy" true) (mem "EvId" true) (mem "Expr" true) (mem "IfaceMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "Lit" true))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false) (mem "split" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "effect_solver") ((mem "ScopeRoles" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "fallthroughName" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "reverse" false) (mem "lookup" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "mapChildExprs" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "mapExpr" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("types" "runtime_grants") ((mem "fileGrantExterns" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DTypeSig true "evOrdinal" (TyFun (TyCon "EvId") (TyCon "Int")))
(DFunDef false "evOrdinal" ((PCon "EvId" PWild (PVar "i"))) (EVar "i"))
(DTypeSig false "grantsEnabled" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Bool"))))
(DFunDef false "grantsEnabled" ((PVar "gctx") PWild) (EApp (EVar "isSome") (EFieldAccess (EFieldAccess (EVar "gctx") "markSetsRef") "value")))
(DTypeSig false "grantCalleeOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "GrantCallee"))))
(DFunDef false "grantCalleeOf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EVar "SourceCallee") (EIf (EVar "otherwise") (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "mm") "mmExterns")) (EVar "NoGrantCallee") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "mm") "mmUserNames")) (EVar "SourceCallee") (EApp (EApp (EVar "catalogCallee") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))))) (arm (PCon "None") () (EApp (EApp (EVar "catalogCallee") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "catalogCallee" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "GrantCallee"))))
(DFunDef false "catalogCallee" ((PVar "gctx") (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "gctx") "builtinExternNamesRef") "value")) (EApp (EVar "externCallee") (EVar "name")) (EVar "SourceCallee")))
(DTypeSig false "externCallee" (TyFun (TyCon "String") (TyCon "GrantCallee")))
(DFunDef false "externCallee" ((PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "fileGrantExterns")) (EVar "FileExternCallee") (EVar "NoGrantCallee")))
(DTypeSig true "grantNameIn" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "grantNameIn" ((PVar "env") (PVar "n")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "grantsEnabled") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (ELit LUnit))) (EVar "False") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "n")) (arm (PCon "Some" (PVar "b")) () (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EVar "False")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "grantCalleeOf") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "n")) (arm (PCon "SourceCallee") () (EBinOp "||" (EApp (EVar "isNonEmptyL") (EApp (EVar "schemeAuthIds") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme"))) (EApp (EVar "isNonEmptyL") (EApp (EVar "tailGrantPairs") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme"))))) (arm (PCon "FileExternCallee") () (EApp (EVar "isNonEmptyL") (EApp (EVar "schemeAuthIds") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")))) (arm (PCon "NoGrantCallee") () (EVar "False")))))) (arm (PCon "None") () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "authGrantOrder" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "authGrantOrder" ((PCon "Forall" PWild PWild (PList) PWild PWild PWild)) (EListLit))
(DFunDef false "authGrantOrder" ((PCon "Forall" PWild PWild (PVar "avars") PWild (PVar "force") (PVar "body"))) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "reverseL") (EApp (EApp (EVar "authOrderRow") (EVar "force")) (EApp (EApp (EVar "authOrderIn") (EVar "body")) (EListLit))))) (DoLet false false (PVar "quantified") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "avars")))) (EVar "seen"))) (DoExpr (EBinOp "++" (EVar "quantified") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "quantified"))))) (EVar "avars"))))))
(DTypeSig true "grantOrder" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "grantOrder" ((PVar "scheme")) (EBinOp "++" (EApp (EVar "authGrantOrder") (EVar "scheme")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "cell") (PVar "label"))) (EApp (EApp (EVar "tailGrantId") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "label")))) (EApp (EVar "tailGrantPairs") (EVar "scheme")))))
(DTypeSig false "tailGrantPairs" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))
(DFunDef false "tailGrantPairs" ((PCon "Forall" PWild (PList) PWild PWild PWild PWild)) (EListLit))
(DFunDef false "tailGrantPairs" ((PCon "Forall" PWild (PVar "evars") PWild PWild PWild (PVar "body"))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "tailPairsIn") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "evars")))) (EVar "body")) (EListLit))))
(DTypeSig true "ownTailIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "ownTailIds" ((PVar "heads") (PVar "expected")) (EBlock (DoLet false false (PVar "headIds") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "h")) (EApp (EApp (EVar "effvarIdsIn") (EVar "h")) (EVar "acc")))) (EListLit)) (EVar "heads"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "pair")) (EApp (EApp (EVar "tailGrantId") (EApp (EVar "effvarId") (EApp (EVar "fst") (EVar "pair")))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "tailPairsIn") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "headIds"))))) (EVar "expected")) (EListLit)))))))
(DTypeSig false "effvarIdsIn" (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "effvarIdsIn" ((PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EVar "effvarIdsIn") (EVar "b")) (EApp (EApp (EVar "rowEffvarIds") (EVar "row")) (EApp (EApp (EVar "effvarIdsIn") (EVar "a")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "effvarIdsIn") (EVar "b")) (EApp (EApp (EVar "effvarIdsIn") (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EVar "rowEffvarIds") (EVar "row")) (EVar "acc"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "effvarIdsIn") (EVar "inner")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DTypeSig false "rowEffvarIds" (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowEffvarIds" ((PVar "row") (PVar "acc")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "effvarId")) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "acc")))
(DTypeSig false "tailPairsIn" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "tailPairsIn" ((PVar "own") (PVar "t") (PVar "acc")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" (PVar "a") (PVar "row") (PVar "b")) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "b")) (EApp (EApp (EApp (EVar "tailPairsRow") (EVar "own")) (EVar "row")) (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "a")) (EVar "acc"))))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "b")) (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "a")) (EVar "acc")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EApp (EApp (EVar "tailPairsRow") (EVar "own")) (EVar "row")) (EVar "acc"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EApp (EVar "tailPairsIn") (EVar "own")) (EVar "inner")) (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DTypeSig false "tailPairsRow" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "tailPairsRow" (PWild (PCon "EffRow" PWild (PCon "None")) (PVar "acc")) (EVar "acc"))
(DFunDef false "tailPairsRow" ((PVar "own") (PVar "row") (PVar "acc")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filterMap") (EVar "boundLabelOf")) (EVar "atoms")) (arm (PList) () (EVar "acc")) (arm (PVar "labels") () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "held") (PVar "cell")) (EIf (EApp (EVar "own") (EApp (EVar "effvarId") (EVar "cell"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "addTailPair") (EVar "cell"))) (EVar "held")) (EVar "labels")) (EVar "held")))) (EVar "acc")) (EVar "tails")))))))
(DTypeSig false "addTailPair" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "String")))))))
(DFunDef false "addTailPair" ((PVar "cell") (PVar "held") (PVar "label")) (EBlock (DoLet false false (PVar "i") (EApp (EVar "effvarId") (EVar "cell"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "c") (PVar "l"))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EVar "label")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "c")) (EVar "i"))))) (EVar "held")) (EVar "held") (EBinOp "::" (ETuple (EVar "cell") (EVar "label")) (EVar "held"))))))
(DTypeSig true "boundLabelOf" (TyFun (TyCon "Atom") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "boundLabelOf" ((PVar "atom")) (EMatch (EApp (EVar "atomLabelOf") (EVar "atom")) (arm (PCon "EffLabel" (PVar "label") (PCon "OriginBuiltin")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "label")) (EVar "runtimeBoundLabels")) (EApp (EVar "Some") (EVar "label")) (EVar "None"))) (arm PWild () (EVar "None"))))
(DTypeSig true "tailGrantId" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "tailGrantId" ((PVar "effvar") (PVar "label")) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "+" (EBinOp "*" (EVar "effvar") (ELit (LInt 4))) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "elemIndex") (EVar "label")) (EVar "runtimeBoundLabels")))) (ELit (LInt 2)))))
(DTypeSig true "isTailGrantId" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isTailGrantId" ((PVar "i")) (EBinOp "<" (EVar "i") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))))
(DTypeSig true "grantOccOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyApp (TyCon "Option") (TyCon "GrantOcc")))))
(DFunDef false "grantOccOf" ((PVar "gctx") (PVar "ev")) (EApp (EApp (EVar "IdMap.get") (EApp (EVar "evOrdinal") (EVar "ev"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsOccs") "value")))
(DTypeSig false "setGrantOcc" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "EvId") (TyFun (TyCon "GrantOcc") (TyCon "Unit")))))
(DFunDef false "setGrantOcc" ((PVar "gctx") (PVar "ev") (PVar "occ")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsOccs")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "evOrdinal") (EVar "ev"))) (EVar "occ")) (EFieldAccess (EFieldAccess (EVar "st") "gsOccs") "value"))))))
(DTypeSig true "grantOnlyBindingId" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "grantOnlyBindingId" ((PVar "mctx") (PVar "name")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "markingRef") "value") (arm (PCon "Some" (PVar "mm")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "mm") "mmTop")) (arm (PCon "Some" (PVar "ref")) () (EApp (EApp (EApp (EVar "refBindingId") (EVar "mctx")) (EVar "name")) (EVar "ref"))) (arm (PCon "None") () (ELit (LInt 0))))) (arm (PCon "None") () (ELit (LInt 0)))))
(DTypeSig true "recordGrantOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))))
(DFunDef false "recordGrantOcc" ((PVar "mctx") (PVar "name") (PVar "ev") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (PVar "subst") (PVar "rows")) (EMatch (EApp (EApp (EVar "grantCalleeOf") (EVar "mctx")) (EVar "name")) (arm (PCon "NoGrantCallee") () (ELit LUnit)) (arm (PCon "SourceCallee") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EApp (EApp (EVar "tailCells") (EVar "scheme")) (EVar "rows"))) (EVar "None"))) (arm (PCon "FileExternCallee") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EListLit)) (EApp (EVar "Some") (EApp (EVar "arrowArity") (EVar "body")))))))
(DTypeSig false "tailCells" (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))))))
(DFunDef false "tailCells" ((PVar "scheme") (PVar "rows")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "cell") (PVar "label"))) (ETuple (EVar "label") (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EVar "cell")) (EApp (EApp (EVar "lookup") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "rows")))))))) (EApp (EVar "tailGrantPairs") (EVar "scheme"))))
(DTypeSig true "recordMethodGrantOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))) (TyCon "Unit"))))))))
(DFunDef false "recordMethodGrantOcc" ((PVar "mctx") (PVar "name") (PVar "ev") (PAs "scheme" (PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (PVar "subst") (PVar "rows")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOccWith") (EVar "mctx")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EApp (EApp (EVar "tailCells") (EVar "scheme")) (EVar "rows"))) (EApp (EVar "Some") (EApp (EVar "arrowArity") (EVar "body")))))
(DTypeSig false "recordOccWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyFun (TyCon "Scheme") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Authority"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffRow"))) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Unit")))))))))
(DFunDef false "recordOccWith" ((PVar "mctx") (PVar "name") (PVar "ev") (PVar "scheme") (PVar "subst") (PVar "tails") (PVar "trailing")) (EMatch (ETuple (EApp (EVar "authGrantOrder") (EVar "scheme")) (EVar "tails")) (arm (PTuple (PList) (PList)) () (ELit LUnit)) (arm (PTuple (PVar "ids") PWild) () (EApp (EApp (EApp (EVar "setGrantOcc") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "name")) (fa "goCells" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (EApp (EVar "AJoin") (EListLit))) (EApp (EApp (EVar "lookup") (EVar "i")) (EVar "subst"))))) (EVar "ids"))) (fa "goRecIds" (EListLit)) (fa "goTrailing" (EVar "trailing")) (fa "goChain" (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))) (fa "goTails" (EVar "tails"))))))))
(DTypeSig true "methodGrantOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))))
(DFunDef false "methodGrantOf" ((PVar "gctx") (PVar "ifaceWord") (PVar "method")) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "methodGrantKey") (EVar "ifaceWord")) (EVar "method"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsMethods") "value")))
(DTypeSig true "recordMethodGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "MethodSchemeRow")) (TyCon "Unit"))))
(DFunDef false "recordMethodGrants" ((PVar "gctx") (PVar "rows")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsMethods")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "methodGrantKey") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irOrigin")) (EFieldAccess (EFieldAccess (EVar "row") "msrIface") "irName"))) (EFieldAccess (EVar "row") "msrName"))) (DoExpr (EMatch (EApp (EVar "methodGrantOfRow") (EVar "row")) (arm (PCon "Some" (PVar "mg")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "mg")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "omDelete") (EVar "key")) (EVar "acc")))))))) (EFieldAccess (EFieldAccess (EVar "st") "gsMethods") "value")) (EVar "rows"))))))
(DTypeSig false "methodGrantOfRow" (TyFun (TyCon "MethodSchemeRow") (TyApp (TyCon "Option") (TyCon "MethodGrant"))))
(DFunDef false "methodGrantOfRow" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "msrScheme") (arm (PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "body")) () (EMatch (ETuple (EApp (EVar "authGrantOrder") (EFieldAccess (EVar "row") "msrScheme")) (EApp (EVar "tailGrantPairs") (EFieldAccess (EVar "row") "msrScheme"))) (arm (PTuple (PList) (PList)) () (EVar "None")) (arm (PTuple (PVar "ids") (PVar "tails")) () (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "authCellsIn") (EVar "body")) (EApp (EApp (EVar "authRowCells") (EVar "force")) (EVar "Map.empty")))) (DoExpr (EApp (EVar "Some") (ERecordCreate "MethodGrant" ((fa "mgArity" (EApp (EVar "tyArrowCount") (EFieldAccess (EVar "row") "msrType"))) (fa "mgNames" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "authvarName") (EVar "cell")))) (arm (PCon "None") () (ELit (LString "")))))) (EVar "ids"))) (fa "mgTails" (EApp (EVar "listLen") (EVar "tails")))))))))))))
(DTypeSig true "methodGrantCount" (TyFun (TyCon "MethodGrant") (TyCon "Int")))
(DFunDef false "methodGrantCount" ((PVar "mg")) (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EVar "mg") "mgNames")) (EFieldAccess (EVar "mg") "mgTails")))
(DTypeSig true "markSourceless" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "markSourceless" ((PVar "gctx") (PVar "ids")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsSourceless")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "i")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "i")) (ELit LUnit)) (EVar "m")))) (EFieldAccess (EFieldAccess (EVar "st") "gsSourceless") "value")) (EVar "ids"))))))
(DTypeSig false "grantChainAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "ScopeId") (TyApp (TyCon "List") (TyCon "GrantBinder")))))
(DFunDef false "grantChainAt" ((PVar "gctx") (PAs "sid" (PCon "ScopeId" (PVar "i")))) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EVar "gctx")) (ELit LUnit))) (EVar "sid"))) (DoLet false false (PVar "outer") (EMatch (EFieldAccess (EVar "frame") "sfParent") (arm (PCon "Some" (PVar "parent")) () (EApp (EApp (EVar "grantChainAt") (EVar "gctx")) (EVar "parent"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "own") (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "BindingOwner" (PVar "n")) () (EBinOp "::" (EApp (EApp (EVar "TopGrantBinder") (EFieldAccess (EVar "frame") "sfModuleId")) (EVar "n")) (EVar "outer"))) (arm (PCon "ImplMethodOwner" PWild (PVar "n")) () (EBinOp "::" (EApp (EApp (EVar "TopGrantBinder") (EFieldAccess (EVar "frame") "sfModuleId")) (EVar "n")) (EVar "outer"))) (arm (PCon "LocalBindingOwner" (PVar "n")) () (EBinOp "::" (EApp (EVar "LocalGrantBinder") (EVar "n")) (EVar "outer"))) (arm PWild () (EVar "outer")))) (DoExpr (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "i")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants") "gsBodies") "value")) (arm (PCon "Some" (PVar "body")) () (EBinOp "::" (EVar "body") (EVar "own"))) (arm (PCon "None") () (EVar "own"))))))
(DTypeSig true "recordTopGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyCon "Unit"))))))
(DFunDef false "recordTopGrants" ((PVar "gctx") (PVar "mid") (PVar "schemes") (PVar "grouped")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoLet false false (PVar "enabled") (EApp (EApp (EVar "grantsEnabled") (EVar "gctx")) (ELit LUnit))) (DoLet false false (PVar "granted") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "sch"))) (ETuple (EVar "n") (EIf (EVar "enabled") (EApp (EVar "grantOrder") (EVar "sch")) (EListLit))))) (EVar "schemes"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "e")) (EApp (EApp (EVar "setGrantIds") (EFieldAccess (EVar "st") "gsTopIds")) (ETuple (EApp (EApp (EVar "grantTopKey") (EVar "mid")) (EApp (EVar "fst") (EVar "e"))) (EApp (EVar "snd") (EVar "e")))))) (EVar "granted"))) (DoLet false false (PVar "taking") (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EVar "e"))))) (EVar "granted"))) (DoExpr (EMatch (EVar "taking") (arm (PList) () (ELit LUnit)) (arm PWild () (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "m") PWild)) (EApp (EApp (EDictApp "each") (ELam ((PVar "clause")) (EApp (EApp (EApp (EApp (EApp (EVar "recordRecursiveGrants") (EVar "gctx")) (EVar "mid")) (EVar "m")) (EVar "taking")) (EApp (EVar "snd") (EVar "clause"))))) (EApp (EApp (EVar "clausesOf") (EVar "m")) (EVar "grouped"))))) (EVar "schemes")))))))
(DTypeSig false "recordRecursiveGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))) (TyFun (TyCon "Expr") (TyCon "Unit")))))))
(DFunDef false "recordRecursiveGrants" ((PVar "gctx") (PVar "mid") (PVar "m") (PVar "taking") (PVar "body")) (EBlock (DoLet false false (PVar "visit") (ELam ((PVar "e")) (EMatch (EVar "e") (arm (PCon "EDictAt" (PVar "n") PWild (PVar "ev")) () (EMatch (ETuple (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "taking")) (EApp (EApp (EVar "grantOccOf") (EVar "gctx")) (EVar "ev"))) (arm (PTuple (PCon "Some" (PVar "ids")) (PCon "None")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "setGrantOcc") (EVar "gctx")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "n")) (fa "goCells" (EListLit)) (fa "goRecIds" (EVar "ids")) (fa "goTrailing" (EVar "None")) (fa "goChain" (EListLit (EApp (EApp (EVar "TopGrantBinder") (EVar "mid")) (EVar "m")))) (fa "goTails" (EListLit)))))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))))) (DoLet false false PWild (EApp (EApp (EVar "mapExpr") (EVar "visit")) (EVar "body"))) (DoExpr (ELit LUnit))))
(DTypeSig true "registerLocalGrants" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyCon "Unit")))))
(DFunDef false "registerLocalGrants" ((PVar "gctx") (PVar "name") (PVar "sch")) (EMatch (EApp (EVar "grantOrder") (EVar "sch")) (arm (PList) () (ELit LUnit)) (arm (PVar "ids") () (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLocalIds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "ids")) (EFieldAccess (EFieldAccess (EVar "st") "gsLocalIds") "value")))) (DoLet false false (PVar "recOccs") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs") "lasRecOccs") "value")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ev") (PVar "scope") PWild)) (EApp (EApp (EApp (EVar "setGrantOcc") (EVar "gctx")) (EVar "ev")) (ERecordCreate "GrantOcc" ((fa "goCallee" (EVar "name")) (fa "goCells" (EListLit)) (fa "goRecIds" (EVar "ids")) (fa "goTrailing" (EVar "None")) (fa "goChain" (EApp (EApp (EVar "grantChainAt") (EVar "gctx")) (EVar "scope"))) (fa "goTails" (EListLit))))))) (EVar "recOccs")))))))
(DTypeSig true "appSpineArgCount" (TyFun (TyCon "Expr") (TyCon "Int")))
(DFunDef false "appSpineArgCount" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "appSpineArgCount") (EVar "e")))
(DFunDef false "appSpineArgCount" ((PCon "EApp" (PVar "f") PWild)) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "appSpineArgCount") (EVar "f"))))
(DFunDef false "appSpineArgCount" (PWild) (ELit (LInt 0)))
(DTypeSig false "fileBoundKey" (TyFun (TyCon "Loc") (TyCon "String")))
(DFunDef false "fileBoundKey" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endLine")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "endCol")))) (ELit (LString ""))))
(DTypeSig false "firstSpanAt" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "firstSpanAt" ((PVar "e")) (EMatch (EApp (EVar "firstSpanBelow") (EVar "e")) (arm (PCon "Some" (PTuple (PVar "l") (PVar "depth"))) ((GBool (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "l"))))) (EApp (EVar "Some") (ETuple (EVar "l") (EVar "depth")))) (arm PWild () (EVar "None"))))
(DTypeSig false "firstSpanBelow" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Int")))))
(DFunDef false "firstSpanBelow" ((PCon "ELoc" (PVar "l") PWild)) (EApp (EVar "Some") (ETuple (EVar "l") (ELit (LInt 0)))))
(DFunDef false "firstSpanBelow" ((PVar "e")) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (EVar "None"))) (DoLet false false PWild (EApp (EApp (EVar "mapChildExprs") (ELam ((PVar "child")) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "found") "value") (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "found")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "l") (PVar "depth"))) (ETuple (EVar "l") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))))) (EApp (EVar "firstSpanBelow") (EVar "child"))))) (arm (PCon "Some" PWild) () (ELit LUnit)))) (DoExpr (EVar "child"))))) (EVar "e"))) (DoExpr (EFieldAccess (EVar "found") "value"))))
(DTypeSig false "fileBoundSite" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))
(DFunDef false "fileBoundSite" ((PVar "mid") (PVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "fileBoundKey") (EVar "loc")))) (ELit (LString ""))))
(DTypeSig true "fileValueKey" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fileValueKey" ((PVar "mid") (PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") (PVar "depth"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "fileBoundSite") (EVar "mid")) (EVar "loc")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "depth")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "fileValueShape") (EVar "e")))) (ELit (LString ""))))) (EApp (EVar "firstSpanAt") (EVar "e"))))
(DTypeSig false "fileValueShape" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "fileValueShape" ((PCon "ELoc" PWild PWild)) (ELit (LString "loc")))
(DFunDef false "fileValueShape" ((PCon "EApp" PWild PWild)) (ELit (LString "app")))
(DFunDef false "fileValueShape" ((PCon "ELam" PWild PWild)) (ELit (LString "lambda")))
(DFunDef false "fileValueShape" ((PCon "EMatch" PWild PWild)) (ELit (LString "match")))
(DFunDef false "fileValueShape" ((PCon "ELet" PWild PWild PWild PWild PWild)) (ELit (LString "let")))
(DFunDef false "fileValueShape" ((PCon "EBinOp" PWild PWild PWild PWild)) (ELit (LString "op")))
(DFunDef false "fileValueShape" (PWild) (ELit (LString "value")))
(DTypeSig true "finishFileValueScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "finishFileValueScope" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PCons (PVar "scope") (PVar "rest")) () (EBlock (DoLet false false (PVar "saved") (EFieldAccess (EVar "scope") "oesFlows")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes")) (EVar "rest"))) (DoLet false false (PVar "flows") (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EApp (EVar "snd") (EVar "saved")))) (DoExpr (EApp (EApp (EVar "wRestore") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EVar "saved"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "flow")) (EIf (EApp (EVar "not") (EApp (EVar "unsettledFileValueFlow") (EVar "flow"))) (EApp (EApp (EVar "checkFileValueFlow") (EVar "mctx")) (EVar "flow")) (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (EApp (EApp (EVar "holdForModule") (EVar "mctx")) (EApp (EVar "packedFlow") (EVar "flow"))) (ELit LUnit))))) (EVar "flows"))) (DoExpr (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EVar "settleFileBoundCandidates") (EVar "mctx")) (ELit LUnit))) (arm PWild () (EApp (EApp (EVar "wPushAll") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (EApp (EVar "reverseL") (EApp (EApp (EVar "filterList") (EVar "unsettledFileValueFlow")) (EVar "flows"))))))) (DoExpr (ELit LUnit)))) (arm (PList) () (ELit LUnit))))
(DTypeSig false "settleFileBoundCandidates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "settleFileBoundCandidates" ((PVar "mctx") PWild) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value") (arm (PList) () (ELit LUnit)) (arm (PVar "candidates") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "candidate")) (EIf (EApp (EVar "candidateOpen") (EVar "candidate")) (EApp (EApp (EVar "holdForModule") (EVar "mctx")) (EVar "candidate")) (EApp (EApp (EVar "recordCandidate") (EVar "mctx")) (EVar "candidate"))))) (EApp (EVar "reverseL") (EVar "candidates"))))))))
(DTypeSig false "holdForModule" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "holdForModule" ((PVar "mctx") (PVar "candidate")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates")) (EBinOp "::" (EVar "candidate") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates") "value"))))
(DTypeSig true "settleModuleFileBounds" (TyFun (TyCon "ModuleCtx") (TyCon "Unit")))
(DFunDef false "settleModuleFileBounds" ((PVar "mctx")) (EBlock (DoLet false false (PVar "candidates") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates") "value")) (DoLet false false (PVar "calls") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "moduleBoundCandidates")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls")) (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordCandidate") (EVar "mctx"))) (EApp (EVar "reverseL") (EVar "candidates")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "recordOwnCall") (EVar "mctx"))) (EApp (EVar "reverseL") (EVar "calls"))))))
(DTypeSig false "recordOwnCall" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "OwnCall") (TyCon "Unit"))))
(DFunDef false "recordOwnCall" ((PVar "mctx") (PCon "OwnCall" (PVar "callee") (PVar "row") (PVar "scope") (PVar "body"))) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoLet false false (PVar "called") (EApp (EApp (EVar "filterList") (EVar "narrowFileAtom")) (EVar "atoms"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "tails")) (EApp (EVar "isNonEmptyL") (EVar "called"))) (EBlock (DoLet false false (PVar "unit") (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "own")) (EMatch (EApp (EApp (EVar "filterList") (EApp (EVar "ownAtomHolds") (EVar "called"))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "own")))) (arm (PList) () (ELit LUnit)) (arm (PVar "held") () (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EApp (EApp (EApp (EVar "TFun") (EVar "unit")) (EApp (EApp (EVar "EffRow") (EVar "held")) (EVar "None"))) (EVar "unit"))))))) (EApp (EApp (EApp (EVar "tailedBodyRows") (EVar "mctx")) (EVar "scope")) (EVar "body"))))) (ELit LUnit)))))
(DTypeSig false "tailedBodyRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "EffRow"))))))
(DFunDef false "tailedBodyRows" ((PVar "mctx") (PVar "scope") (PVar "body")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoExpr (EMatch (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "body")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "filterList") (EVar "rowOpen")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants") "gsBounds") "value"))))))))))
(DTypeSig false "ownAtomHolds" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "ownAtomHolds" ((PVar "called") (PVar "own")) (EBlock (DoLet false false (PVar "sameLabel") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "atomKey") (EVar "c")) (EApp (EVar "atomKey") (EVar "own"))))) (EVar "called"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "own")) (EApp (EVar "isNonEmptyL") (EVar "sameLabel"))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "&&" (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "c"))) (EApp (EVar "atomAuth") (EVar "own"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "own"))) (EApp (EVar "atomAuth") (EVar "c")))))) (EVar "sameLabel")))))))
(DTypeSig false "recordCandidate" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "FunctionInSlot" (PVar "e") (PVar "ty") (PVar "actual") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordSlotBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (EVar "actual")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "InstanceOf" (PVar "e") (PVar "scheme") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordInstanceBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "scheme")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "ComposedOf" (PVar "e") (PVar "parts") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordCompositionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "parts")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "FunctionBody" (PVar "body") (PVar "arity") (PVar "ty") (PVar "scope"))) (EApp (EApp (EApp (EApp (EApp (EVar "recordFunctionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EVar "arity")) (EVar "ty")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "CalledAtRow" (PVar "callee") (PVar "row") (PVar "scope") (PVar "forcing"))) (EApp (EApp (EApp (EApp (EVar "recordCallBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EApp (EApp (EVar "callBoundRow") (EVar "forcing")) (EVar "row"))))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "ForcedBody" (PVar "body") (PVar "row") (PVar "scope"))) (EApp (EApp (EApp (EApp (EVar "recordForcedBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EVar "row")))
(DFunDef false "recordCandidate" ((PVar "mctx") (PCon "PackedFlow" (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EApp (EVar "checkFileValueFlow") (EVar "mctx")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig false "candidateOpen" (TyFun (TyCon "FileBoundCandidate") (TyCon "Bool")))
(DFunDef false "candidateOpen" ((PCon "FunctionInSlot" PWild (PVar "ty") (PVar "actual") PWild)) (EBinOp "||" (EApp (EVar "arrowOpen") (EVar "ty")) (EApp (EVar "arrowOpen") (EVar "actual"))))
(DFunDef false "candidateOpen" ((PCon "InstanceOf" PWild PWild (PVar "ty") PWild)) (EApp (EVar "arrowOpen") (EVar "ty")))
(DFunDef false "candidateOpen" ((PCon "ComposedOf" PWild (PVar "parts") (PVar "ty") PWild)) (EBinOp "||" (EApp (EApp (EDictApp "any") (EVar "arrowOpen")) (EVar "parts")) (EApp (EVar "arrowOpen") (EVar "ty"))))
(DFunDef false "candidateOpen" ((PCon "FunctionBody" PWild PWild (PVar "ty") PWild)) (EApp (EVar "arrowOpen") (EVar "ty")))
(DFunDef false "candidateOpen" ((PCon "CalledAtRow" PWild (PVar "row") PWild PWild)) (EApp (EVar "rowOpen") (EVar "row")))
(DFunDef false "candidateOpen" ((PCon "ForcedBody" PWild (PVar "row") PWild)) (EApp (EVar "rowOpen") (EVar "row")))
(DFunDef false "candidateOpen" ((PCon "PackedFlow" (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EVar "unsettledFileValueFlow") (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
(DTypeSig false "arrowOpen" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "arrowOpen" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EVar "rowOpen") (EVar "row")) (EApp (EVar "arrowOpen") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "arrowOpen") (EVar "inner"))) (arm (PCon "TVar" PWild) () (EVar "True")) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "False"))))
(DTypeSig false "rowOpen" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowOpen" ((PVar "row")) (EApp (EVar "isNonEmptyL") (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "packedFlow" (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "FileBoundCandidate")))
(DFunDef false "packedFlow" ((PTuple (PVar "loc") (PVar "upper") (PVar "lower"))) (EApp (EApp (EApp (EVar "PackedFlow") (EVar "loc")) (EVar "upper")) (EVar "lower")))
(DTypeSig false "unsettledFileValueFlow" (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "Bool")))
(DFunDef false "unsettledFileValueFlow" ((PTuple PWild (PVar "upper") (PVar "lower"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "False")) (EVar "upper")) (EVar "lower")))
(DTypeSig false "unsettledPackedFileBound" (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "unsettledPackedFileBound" ((PVar "packed") (PVar "upper") (PVar "lower")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "upper")) (EApp (EVar "normalize") (EVar "lower"))) (arm (PTuple (PCon "TVar" PWild) PWild) () (EVar "True")) (arm (PTuple PWild (PCon "TVar" PWild)) () (EVar "True")) (arm (PTuple (PCon "TQual" (PVar "u") PWild) (PVar "l")) () (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PVar "u") (PCon "TQual" (PVar "l") PWild)) () (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PCon "TApp" (PVar "uf") (PVar "ux")) (PCon "TApp" (PVar "lf") (PVar "lx"))) () (EBinOp "||" (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "uf")) (EVar "lf")) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "ux")) (EVar "lx")))) (arm (PTuple (PCon "TFun" (PVar "ud") (PVar "ur") (PVar "ux")) (PCon "TFun" (PVar "ld") (PVar "lr") (PVar "lx"))) () (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EVar "packed") (EApp (EApp (EVar "unsettledFileRow") (EVar "ur")) (EVar "lr"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "True")) (EVar "ld")) (EVar "ud"))) (EApp (EApp (EApp (EVar "unsettledPackedFileBound") (EVar "packed")) (EVar "ux")) (EVar "lx")))) (arm PWild () (EVar "False"))))
(DTypeSig false "unsettledFileRow" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "unsettledFileRow" ((PVar "upper") (PVar "lower")) (EBlock (DoLet false false (PTuple (PVar "ua") (PVar "ut")) (EApp (EVar "rowFlat") (EVar "upper"))) (DoLet false false (PTuple (PVar "la") (PVar "lt")) (EApp (EVar "rowFlat") (EVar "lower"))) (DoExpr (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "ut")) (EApp (EVar "isNonEmptyL") (EMethodRef "lt"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EBinOp "++" (EVar "ua") (EVar "la")))))))
(DTypeSig false "checkFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")) (TyCon "Unit"))))
(DFunDef false "checkFileValueFlow" ((PVar "mctx") (PTuple (PVar "loc") (PVar "upper") (PVar "lower"))) (EIf (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "False")) (EVar "upper")) (EVar "lower")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TFileBoundValue")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (ELit (LString "a function's bound cannot change inside a container or a function's parameter: ")) (EApp (EVar "ppMonosShared") (EListLit (EVar "lower") (EVar "upper")))) (ELit (LString "; annotate the function with the FileRead, FileWrite, Exec or Net bound it is used at, where it is written, before it is packed or passed")))) (ELit LUnit)))
(DTypeSig false "changesPackedFileBound" (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool")))))
(DFunDef false "changesPackedFileBound" ((PVar "packed") (PVar "upper") (PVar "lower")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "upper")) (EApp (EVar "normalize") (EVar "lower"))) (arm (PTuple (PCon "TQual" (PVar "u") PWild) (PVar "l")) () (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PVar "u") (PCon "TQual" (PVar "l") PWild)) () (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "u")) (EVar "l"))) (arm (PTuple (PCon "TApp" (PVar "uf") (PVar "ux")) (PCon "TApp" (PVar "lf") (PVar "lx"))) () (EBinOp "||" (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "uf")) (EVar "lf")) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "ux")) (EVar "lx")))) (arm (PTuple (PCon "TFun" (PVar "ud") (PVar "ur") (PVar "ux")) (PCon "TFun" (PVar "ld") (PVar "lr") (PVar "lx"))) () (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EVar "packed") (EApp (EApp (EVar "changesFileRow") (EVar "ur")) (EVar "lr"))) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "True")) (EVar "ld")) (EVar "ud"))) (EApp (EApp (EApp (EVar "changesPackedFileBound") (EVar "packed")) (EVar "ux")) (EVar "lx")))) (arm PWild () (EVar "False"))))
(DTypeSig false "changesFileRow" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "changesFileRow" ((PVar "upper") (PVar "lower")) (EBlock (DoLet false false (PTuple (PVar "ua") (PVar "ut")) (EApp (EVar "rowFlat") (EVar "upper"))) (DoLet false false (PTuple (PVar "la") (PVar "lt")) (EApp (EVar "rowFlat") (EVar "lower"))) (DoExpr (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ut")) (EApp (EApp (EVar "anyList") (ELam ((PVar "u")) (EBinOp "&&" (EApp (EVar "narrowFileAtom") (EVar "u")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EMethodRef "lt")) (EApp (EApp (EVar "anyList") (ELam ((PVar "l")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "atomKey") (EVar "l")) (EApp (EVar "atomKey") (EVar "u"))) (EApp (EVar "not") (EBinOp "&&" (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "l"))) (EApp (EVar "atomAuth") (EVar "u"))) (EApp (EApp (EVar "authSub") (EApp (EVar "atomAuth") (EVar "u"))) (EApp (EVar "atomAuth") (EVar "l")))))))) (EVar "la")))))) (EVar "ua"))))))
(DTypeSig true "hasFileBoundValue" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "hasFileBoundValue" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EApp (EVar "hasFileBoundValue") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "hasFileBoundValue") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig true "recordValueFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordValueFileBound" ((PVar "mctx") (PVar "e") (PVar "ty") (PVar "actual")) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "mayBeFunction") (EVar "ty")) (EApp (EVar "mayBeFunction") (EVar "actual"))) (EApp (EVar "not") (EApp (EVar "isFallthrough") (EVar "e")))) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordSlotBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (EVar "actual")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "FunctionInSlot") (EVar "e")) (EVar "ty")) (EVar "actual")) (EVar "scope")))))) (ELit LUnit)))
(DTypeSig false "holdFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "FileBoundCandidate") (TyCon "Unit"))))
(DFunDef false "holdFileBound" ((PVar "mctx") (PVar "candidate")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EVar "candidate") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))))
(DTypeSig true "isFallthrough" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isFallthrough" ((PCon "EApp" (PCon "EVar" (PVar "name")) PWild)) (EBinOp "==" (EVar "name") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" ((PCon "EApp" (PCon "ERef" (PVar "name") PWild) PWild)) (EBinOp "==" (EVar "name") (EVar "fallthroughName")))
(DFunDef false "isFallthrough" (PWild) (EVar "False"))
(DTypeSig false "recordSlotBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordSlotBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "ty") (PVar "actual")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameRows") (EVar "ty")) (EVar "actual"))) (EBlock (DoExpr (EIf (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "actual")) (EApp (EVar "not") (EApp (EVar "isLambda") (EVar "e")))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "actual")) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "sameRows" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "sameRows" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "x")) (PCon "TFun" PWild (PVar "s") (PVar "y"))) () (EBinOp "&&" (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "s")) (EApp (EApp (EVar "sameRows") (EVar "x")) (EVar "y")))) (arm (PTuple (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "mayBeFunction") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "mayBeFunction") (EVar "y")))))))
(DTypeSig true "recordInstanceFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordInstanceFileBound" ((PVar "mctx") (PVar "e") (PVar "scheme") (PVar "ty")) (EIf (EApp (EVar "rowsMayAbsorb") (EVar "scheme")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordInstanceBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "scheme")) (EVar "ty")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "InstanceOf") (EVar "e")) (EVar "scheme")) (EVar "ty")) (EVar "scope")))))) (ELit LUnit)))
(DTypeSig false "recordInstanceBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordInstanceBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "scheme") (PVar "ty")) (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EVar "madeByInstance") (EVar "scheme")) (EVar "ty"))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit)))
(DTypeSig false "rowsMayAbsorb" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "rowsMayAbsorb" ((PVar "scheme")) (EMatch (EApp (EVar "normalize") (EVar "scheme")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EBinOp "||" (EApp (EVar "rowMayAbsorb") (EVar "row")) (EApp (EVar "rowsMayAbsorb") (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "rowsMayAbsorb") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "rowMayAbsorb" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayAbsorb" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "filterList") (EVar "narrowFileAtom")) (EVar "atoms"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a"))))) (EVar "files")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "files")) (EBinOp ">" (EApp (EVar "listLen") (EVar "tails")) (ELit (LInt 1)))))))))
(DTypeSig false "madeByInstance" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "madeByInstance" ((PVar "scheme") (PVar "ty")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "scheme")) (EApp (EVar "normalize") (EVar "ty"))) (arm (PTuple (PCon "TQual" (PVar "s") PWild) (PVar "t")) () (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t"))) (arm (PTuple (PVar "s") (PCon "TQual" (PVar "t") PWild)) () (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "s")) (PCon "TFun" PWild (PVar "u") (PVar "t"))) () (EBinOp "||" (EBinOp "&&" (EApp (EVar "rowMayAbsorb") (EVar "r")) (EApp (EVar "not") (EApp (EApp (EVar "oneAuthorityEach") (EVar "r")) (EVar "u")))) (EApp (EApp (EVar "madeByInstance") (EVar "s")) (EVar "t")))) (arm PWild () (EVar "False"))))
(DTypeSig false "oneAuthorityEach" (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "oneAuthorityEach" ((PVar "r") (PVar "u")) (EMatch (ETuple (EApp (EVar "rowFlat") (EVar "r")) (EApp (EVar "rowFlat") (EVar "u"))) (arm (PTuple (PTuple (PList (PVar "a")) (PList)) (PTuple (PList (PVar "b")) (PList))) () (EBinOp "&&" (EApp (EVar "isOneAuthority") (EVar "a")) (EApp (EVar "isOneAuthority") (EVar "b")))) (arm PWild () (EVar "False"))))
(DTypeSig false "isOneAuthority" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "isOneAuthority" ((PVar "atom")) (EMatch (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "atom"))) (arm (PCon "AVar" PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "recordCompositionFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordCompositionFileBound" ((PVar "mctx") (PVar "e") (PVar "parts") (PVar "ty")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCompositionBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "parts")) (EVar "ty")) (EApp (EApp (EVar "holdFileBound") (EVar "mctx")) (EApp (EApp (EApp (EApp (EVar "ComposedOf") (EVar "e")) (EVar "parts")) (EVar "ty")) (EVar "scope")))))))
(DTypeSig false "recordCompositionBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordCompositionBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "parts") (PVar "ty")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "performedRow") (ELit (LInt 1))) (EVar "ty"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "part")) (EApp (EApp (EVar "performsWithin") (EVar "own")) (EVar "part")))) (EVar "parts")))) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "e")) (EVar "ty")) (ELit LUnit)))))
(DTypeSig false "performsWithin" (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "performsWithin" ((PVar "own") (PVar "part")) (EMatch (ETuple (EVar "own") (EApp (EApp (EVar "performedRow") (ELit (LInt 1))) (EVar "part"))) (arm (PTuple (PCon "Some" (PVar "row")) (PCon "Some" (PVar "r"))) () (EBinOp "||" (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "row")) (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "pureRow")))) (arm PWild () (EVar "True"))))
(DTypeSig true "recordCallFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))))
(DFunDef false "recordCallFileBound" ((PVar "mctx") (PVar "forcing") (PVar "owner") (PVar "callee") (PVar "row")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "body")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "OwnCall") (EVar "callee")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "ownCalls") "value"))))) (EVar "owner"))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PList) () (EApp (EApp (EApp (EApp (EVar "recordCallBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "callee")) (EApp (EApp (EVar "callBoundRow") (EVar "forcing")) (EVar "row")))) (arm PWild () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "CalledAtRow") (EVar "callee")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "forcing")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))))))))
(DTypeSig true "rowMayBoundCall" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowMayBoundCall" ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "tails")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "tails")) (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EVar "atoms"))))))
(DTypeSig false "callBoundRow" (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "callBoundRow" ((PVar "forcing") (PVar "row")) (EIf (EVar "forcing") (EApp (EApp (EVar "EffRow") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "None")) (EIf (EVar "otherwise") (EVar "row") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "recordCallBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordCallBoundAt" ((PVar "mctx") (PVar "scope") (PVar "callee") (PVar "row")) (EBlock (DoLet false false (PVar "unit") (EApp (EVar "tconBuiltin") (ELit (LString "Unit")))) (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "TFun") (EVar "unit")) (EVar "row")) (EVar "unit"))) (DoExpr (EIf (EApp (EVar "hasFileBoundValue") (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "recordValueBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "callee")) (EVar "ty")) (ELit LUnit)))))
(DTypeSig false "mayBeFunction" (TyFun (TyCon "Mono") (TyCon "Bool")))
(DFunDef false "mayBeFunction" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm (PCon "TVar" PWild) () (EVar "True")) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EVar "mayBeFunction") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "recordValueBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordValueBoundAt" ((PVar "mctx") (PVar "scope") (PVar "e") (PVar "ty")) (EBlock (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoLet false false (PVar "key") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "fileUnplacedKey") (EVar "mid")))) (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "e")))) (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "bound")) (EApp (EApp (EVar "sameConstantBound") (EVar "ty")) (EApp (EVar "fst") (EVar "bound"))))) (EVar "held"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsValueBounds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "ty") (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope"))) (EVar "held"))) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))) (ELit LUnit)))))
(DTypeSig false "sameConstantBound" (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "sameConstantBound" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a")) (EApp (EVar "normalize") (EVar "b"))) (arm (PTuple (PCon "TQual" (PVar "x") PWild) (PVar "y")) () (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y"))) (arm (PTuple (PVar "x") (PCon "TQual" (PVar "y") PWild)) () (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y"))) (arm (PTuple (PCon "TFun" PWild (PVar "r") (PVar "x")) (PCon "TFun" PWild (PVar "s") (PVar "y"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rowNamesAuthority") (EVar "r"))) (EApp (EApp (EVar "rowSame") (EVar "r")) (EVar "s"))) (EApp (EApp (EVar "sameConstantBound") (EVar "x")) (EVar "y")))) (arm (PTuple (PVar "x") (PVar "y")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "hasFileBoundValue") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "hasFileBoundValue") (EVar "y")))))))
(DTypeSig false "rowNamesAuthority" (TyFun (TyCon "EffRow") (TyCon "Bool")))
(DFunDef false "rowNamesAuthority" ((PVar "row")) (EApp (EApp (EDictApp "any") (ELam ((PVar "a")) (EApp (EVar "authHasVars") (EApp (EVar "atomAuth") (EVar "a"))))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "fileUnplacedKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fileUnplacedKey" ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ":unplaced"))))
(DTypeSig true "moduleValueBounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "moduleValueBounds" ((PVar "mid") (PVar "bounds")) (EBlock (DoLet false false (PVar "part") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "stringLength") (EVar "mid"))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (DoLet false false (PTuple PWild PWild (PVar "from")) (EApp (EApp (EVar "split") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString ":")))) (EVar "bounds"))) (DoLet false false (PTuple (PVar "own") PWild PWild) (EApp (EApp (EVar "split") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "part"))) (ELit (LString ";")))) (EVar "from"))) (DoExpr (EVar "own"))))
(DTypeSig true "refuseUnplacedFileBounds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "refuseUnplacedFileBounds" ((PVar "mctx") (PVar "mid")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "key") (EApp (EVar "fileUnplacedKey") (EVar "mid"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "bound")) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "TEff") (EApp (EVar "fst") (EVar "bound")))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "bound")) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "fst") (EVar "bound"))))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBounds")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsValueBounds")) (EApp (EApp (EVar "omDelete") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value"))))))
(DTypeSig true "refuseLostFileBounds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "refuseLostFileBounds" ((PVar "mctx") (PVar "mid")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "held"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "row") PWild)) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EApp (EVar "TEff") (EVar "row"))))))) (EVar "held")))) (EApp (EApp (EVar "unplacedSites") (EFieldAccess (EFieldAccess (EVar "st") "gsPlacedBodies") "value")) (EApp (EApp (EVar "moduleValueBounds") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "held"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "ty") PWild)) (EApp (EApp (EVar "unplacedFileBound") (EVar "mctx")) (EApp (EVar "ppMonosShared") (EListLit (EVar "ty")))))) (EVar "held")))) (EApp (EApp (EVar "unplacedSites") (EFieldAccess (EFieldAccess (EVar "st") "gsPlacedValues") "value")) (EApp (EApp (EVar "moduleValueBounds") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "st") "gsValueBounds") "value")))))))
(DTypeSig false "unplacedSites" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "unplacedSites" ((PVar "placed") (PVar "recorded")) (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EVar "entry"))) (EVar "placed"))))) (EApp (EVar "entries") (EVar "recorded"))))
(DTypeSig false "unplacedFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "unplacedFileBound" ((PVar "mctx") (PVar "bound")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "TFileBoundValue")) (EFieldAccess (EVar "mctx") "mcLoc")) (EBinOp "++" (EBinOp "++" (ELit (LString "internal: the expression bounded by ")) (EVar "bound")) (ELit (LString " has no source position to place its file bound at; please report this, and name the expression with `let` first")))))
(DTypeSig true "recordFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordFileBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "row")))
(DTypeSig false "recordFileBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordFileBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "row")) (EIf (EApp (EApp (EVar "anyList") (EVar "narrowFileAtom")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "grants")) (DoLet false false (PVar "mid") (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "scope")) "sfModuleId")) (DoLet false false (PVar "key") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "fileUnplacedKey") (EVar "mid")))) (EApp (EApp (EVar "fileValueKey") (EVar "mid")) (EVar "body")))) (DoLet false false (PVar "held") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "bound")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rowNamesAuthority") (EVar "row"))) (EApp (EApp (EVar "rowSame") (EVar "row")) (EApp (EVar "fst") (EVar "bound")))))) (EVar "held"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsBounds")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EVar "row") (EApp (EApp (EVar "grantChainAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "scope"))) (EVar "held"))) (EFieldAccess (EFieldAccess (EVar "st") "gsBounds") "value"))) (ELit LUnit)))) (ELit LUnit)))
(DTypeSig true "recordForcedFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordForcedFileBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value")) (EApp (EApp (EApp (EVar "recordForcedBound") (EVar "mctx")) (EVar "body")) (EVar "row")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EVar "ForcedBody") (EVar "body")) (EVar "row")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value")))))
(DTypeSig true "recordForcedBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordForcedBound" ((PVar "mctx") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordForcedBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "row")))
(DTypeSig false "recordForcedBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "recordForcedBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "row")) (EApp (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body")) (EApp (EApp (EVar "EffRow") (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "None"))))
(DTypeSig true "recordClauseFileBound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordClauseFileBound" ((PVar "mctx") (PVar "body") (PVar "arity") (PVar "ty")) (EMatch (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openEffectScopes") "value") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "recordFunctionBoundAt") (EVar "mctx")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EVar "body")) (EVar "arity")) (EVar "ty"))) (arm PWild () (EIf (EApp (EApp (EDictApp "any") (EVar "rowMayBoundCall")) (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "ty"))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "FunctionBody") (EVar "body")) (EVar "arity")) (EVar "ty")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileBoundCandidates") "value"))) (ELit LUnit)))))
(DTypeSig false "recordFunctionBoundAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyFun (TyCon "Expr") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "recordFunctionBoundAt" ((PVar "mctx") (PVar "scope") (PVar "body") (PVar "arity") (PVar "ty")) (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EVar "recordFileBoundAt") (EVar "mctx")) (EVar "scope")) (EVar "body"))) (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "ty"))))
(DTypeSig false "performedRow" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "EffRow")))))
(DFunDef false "performedRow" ((PVar "arity") (PVar "ty")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EVar "normalize") (EVar "ty")) (arm (PCon "TFun" PWild (PVar "row") (PVar "result")) () (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 1))) (EApp (EVar "Some") (EVar "row")) (EApp (EApp (EVar "performedRow") (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EVar "result")))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "performedRow") (EVar "arity")) (EVar "inner"))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "clausesAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesAt" ((PVar "n") (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "m")) (arm (PCon "Some" (PVar "xs")) () (EVar "xs")) (arm (PCon "None") () (EListLit))))
(DTypeSig true "clausesOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr")))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr"))))))
(DFunDef false "clausesOf" ((PVar "n") (PVar "m")) (EApp (EVar "reverse") (EApp (EApp (EVar "clausesAt") (EVar "n")) (EVar "m"))))
