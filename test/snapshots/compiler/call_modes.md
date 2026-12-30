# META
source_lines=545
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/call_modes.mdk - how each application calls its head: the arity a
-- head is defined at, the eta pass that brings a clause to it, and the call mode
-- and tail flag stamped on every application.

import support.symbol_encoding.{encodePair}
import ir.core_walk.{
  mapArm, mapBindClauses, mapChildren, mapGuard, mapImplBody, mapImplClause,
  mapProgram, mapStmt, patBinders, spineOf
}
import ir.occurrence_work.{OccurrenceWork, isAtomicArg, occurrenceWork}
import ir.constructor_facts.{planConstructors}
import frontend.ast.{
  noBinderId, Loc(..), noDeclLoc, Pat(..), Addr(..), Route(..)
}
import ir.core_ir.{
  CExpr(..), MethodEvidence(..), isGivenRooted, CArm(..), CGuard(..), CStmt(..),
  CBind(..), CClause(..), CImplEntry(..), CImplBody(..), entryKey, CProgram(..),
  CallMode(..), CallSite(..), mkApp, leadingDictParams, entryValueArity,
  entryArityKey
}
import list.{range}
import support.ordmap.{
  OrdMap, omEmpty, omInsert, omHasKey, omLookup, omFromPairs
}
import support.util.{listLen, allList, anyList, isNonEmptyL}
import ir.let_checks.{patCanMiss}

-- ── call modes: every application is read against its head's defined arity ────
-- A head's defined arity is the parameter count of the clause the lowering
-- emits for it: a binding's clause, the impl entry an `RKey` route selects, the
-- binding a `CDict` names (less the dictionaries the
-- occurrence supplies), a constructor's field count.  Each public lowering ends
-- with `finishPasses`: one eta pass, which may lengthen a clause, then
-- `stampCallModes`, which writes the mode into every application from the
-- clauses the eta pass produced.  `core_validate.validateCalls` reads the same
-- `definedArityOf`, so the stamp and the check cannot disagree about a table.

-- A program's defined arities: each top-level binding's clause pattern count,
-- each constructor's field count, each impl entry's value arity by method and
-- route word (`entryArityKey`), and each method's least entry value arity.  A
-- linked library's rows (`DeclFacts.factLinked`) stand for its bindings and
-- entries; the program's own binding of a name wins.
public export data ArityEnv =
  ArityEnv (OrdMap Int) (OrdMap Int) (OrdMap Int) (OrdMap Int)

-- The local binders in scope: `Some k` for a let-group function whose clauses
-- take k parameters or a `let` of a k-parameter lambda, `None` for any other
-- binder.  A local shadows a top-level name of the same spelling.
export type CallScope = OrdMap (Option Int)

export
programArities : CProgram -> ArityEnv
programArities (CProgram groups ctors _ impls _ facts) =
  let tables = facts.factLinked.linkedTables
  ArityEnv
    (omFromPairs (map bindArityRow groups) tables.ltArities)
    (omFromPairs ctors omEmpty)
    (omFromPairs (map entryArityRow impls) tables.ltEntries)
    (leastEntryArities impls tables.ltLeast)

bindArityRow : CBind -> (String, Int)
bindArityRow (CBind name clauses _ _) = (name, clausesArity clauses)

clausesArity : List CClause -> Int
clausesArity ((CClause pats _) :: _) = listLen pats
clausesArity [] = 0

-- An entry's group key (`entryArityKey`) and value arity.
export
entryArityRow : CImplEntry -> (String, Int)
entryArityRow ent =
  (entryArityKey (implEntryMethodName ent) (entryKey ent), entryValueArity ent)

-- the parameters an entry or binding takes after its leading dictionaries
export
valueArity : List Pat -> Int
valueArity pats = listLen pats - leadingDictParams pats

leastEntryArities : List CImplEntry -> OrdMap Int -> OrdMap Int
leastEntryArities [] acc = acc
leastEntryArities (ent :: rest) acc =
  let (_, n) = entryArityRow ent
  let m = implEntryMethodName ent
  let least = match omLookup m acc
    Some k => min k n
    None => n
  leastEntryArities rest (omInsert m least acc)

implEntryMethodName : CImplEntry -> String
implEntryMethodName (CImplEntry m _ _ _) = m

-- The defined arity of an application head, or None when it has none statically:
-- a local closure, a lambda, an extern, a method reached through a runtime
-- dictionary or through no route, an application's result.
export
definedArityOf : ArityEnv -> CallScope -> CExpr -> Option Int
definedArityOf (env@(ArityEnv _ _ entries _)) scope expr = go expr
  where
    go (CVar x _) = match omLookup x scope
      Some local => local
      None => globalArityOf env x
    go (CMethod name (MethodEvidence _ _ (RKey _ key _ _) _ _)) =
      omLookup (entryArityKey name key) entries
    go (CDict name routes) = lessDicts (listLen routes) (go (CVar name AGlobal))
    go (CMethod _ _ | CLit _ | CApp _ _ _ | CLam _ _ | CLet _ _ _ _ | CLetGroup _ _ | CMatch _ _ | CDecision _ _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CBlock _ | CStatic _) =
      None

lessDicts : Int -> Option Int -> Option Int
lessDicts n (Some k) = Some (k - n)
lessDicts _ None = None

-- A top-level binding, then a constructor, then the `core__` binding a bare
-- prelude reference resolves to in both emitters.
globalArityOf : ArityEnv -> String -> Option Int
globalArityOf (env@(ArityEnv _ ctors _ _)) x =
  orElse
    (orElse (topArityOf env x) (omLookup x ctors))
    (topArityOf env (encodePair "core" x))

topArityOf : ArityEnv -> String -> Option Int
topArityOf (ArityEnv top _ _ _) x = omLookup x top

-- The mode of n arguments applied to a head of defined arity [arity].
export
callModeFor : Option Int -> Int -> CallMode
callModeFor None _ = CallDynamic
callModeFor (Some k) n =
  if n == k then
    CallExact
  else if n < k then
    CallPartial (k - n)
  else
    CallOver (n - k)

-- The scope after `let pat = rhs`: a variable bound to a lambda is a function
-- local of the lambda's parameter count, any other binder a non-function local.
export
bindLetScope : Pat -> CExpr -> CallScope -> CallScope
bindLetScope (PVar x _ _) (CLam (ps@(_ :: _)) _) s =
  omInsert x (Some (listLen ps)) s
bindLetScope pat _ s = bindPatScope pat s

-- The scope after a pattern: each variable it binds is a non-function local.
export
bindPatScope : Pat -> CallScope -> CallScope
bindPatScope pat s = fold (acc n => omInsert n None acc) s (patBinders pat)

export
bindPatsScope : List Pat -> CallScope -> CallScope
bindPatsScope pats scope = fold (acc p => bindPatScope p acc) scope pats

-- A let group's functions, each at its clause pattern count.
export
bindGroupScope : List CBind -> CallScope -> CallScope
bindGroupScope [] s = s
bindGroupScope ((CBind name clauses _ _) :: rest) s =
  bindGroupScope rest (omInsert name (Some (clausesArity clauses)) s)

-- ── the eta pass ──────────────────────────────────────────────────────────────
-- What the pass reads of the program it is given.
-- [etaNamed] says a tail headed by a top-level function counts as one short of
-- arguments, besides a method's and a constrained function's.  [etaWhole] says
-- the program is all of the one being compiled (`PassConfig.wholeProgram`), so it
-- holds every entry of a method; a library's lowering does not see the entries
-- of the programs that import it.
data EtaEnv = EtaEnv {
  etaArities : ArityEnv,
  etaWork : OccurrenceWork,
  etaNamed : Bool,
  etaWhole : Bool,
}

-- A clause whose tail applies a method or a constrained function to fewer
-- arguments than that head is defined with takes the missing parameters itself,
-- and its tail applies them.  Only where nothing could tell the difference: every
-- argument of the tail is atomic, every `let` on the way to it binds an atomic
-- value, and every let-group binding on the way is a function, so delaying the
-- clause's work until its last parameter arrives runs nothing early or late.  A
-- clause with an effect before its result keeps its own arity.  The target is
-- the head's defined arity, read before the pass lengthens anything; through a
-- runtime dictionary it is the least arity of any entry of the method, known only
-- in a whole program: an entry that takes fewer parameters does its work before
-- the last one, once for each partial application.  An impl entry never grows
-- past its method's declared arity.  Applies to top-level bindings of one clause
-- and to impl entries.  The entries of one method and route word are the clauses
-- of one define, so they are expanded together: when the pass would leave them
-- taking different arities, each entry of the group whose body is a lambda literal
-- first takes that lambda's parameters (`mergeTailLambda`), and when even that
-- leaves them different, none of them is expanded.
export
etaSaturateProgram : Bool -> CProgram -> CProgram
etaSaturateProgram whole =
  etaSaturateWith EtaPass { named = False, whole = whole }

-- The eta pass ahead of the optimising ones, a tail headed by a top-level
-- function included.  `total = foldl add 0` then takes its container, so a call
-- of it is saturated and can be specialized and inlined.  The first sweep
-- lengthens `foldUntil = foldUntilList` in an impl, which the second reads as
-- that method's arity.
export
takeTailParams : Bool -> CProgram -> CProgram
takeTailParams whole prog =
  let pass = EtaPass { named = True, whole = whole }
  etaSaturateWith pass (etaSaturateWith pass prog)

-- [named] also expands a tail headed by a top-level function, and [whole] says
-- the program is a whole one
data EtaPass = EtaPass { named : Bool, whole : Bool }

etaSaturateWith : EtaPass -> CProgram -> CProgram
etaSaturateWith pass (prog@(CProgram groups ctors ctorTypes impls mctx facts)) =
  let env = EtaEnv {
    etaArities = programArities prog,
    etaWork = occurrenceWork prog,
    etaNamed = pass.named,
    etaWhole = pass.whole,
  }
  let expanded = map (ent => (ent, etaEntry env ent)) impls
  let split = splitEntryGroups (map snd expanded) omEmpty omEmpty
  let merged = map (pickMerged env split) expanded
  let stillSplit = splitEntryGroups (map snd merged) omEmpty omEmpty
  CProgram
    (map (etaBind env) groups)
    ctors
    ctorTypes
    (map (keepWholeGroup stillSplit) merged)
    mctx
    facts

-- A top-level value whose body is a lambda literal becomes the function of that
-- lambda's parameters, after the dictionaries it takes if it is constrained.  A
-- call of `f = x y => e` then names its define, as a call of `f x y = e` does, and
-- a self call in tail position is a jump.  Building the closure runs nothing, so
-- no one can tell the two apart, provided no parameter can miss: a missed lambda
-- parameter and a missed clause are reported at different places.  A function
-- that returns a lambda is left alone: applied to its own arguments it makes that
-- lambda's closure, which is cheaper to call than a partial application.  `main` is
-- the entry, never a function.
export
takeLambdaParams : CProgram -> CProgram
takeLambdaParams (prog@(CProgram groups ctors ctorTypes impls mctx facts)) =
  let canMiss = patCanMiss (planConstructors prog)
  CProgram
    (map (takeBindLambda canMiss) groups)
    ctors
    ctorTypes
    impls
    mctx
    facts

takeBindLambda : (Pat -> Bool) -> CBind -> CBind
takeBindLambda canMiss (b@(CBind name [CClause pats (CLam (params@(_ :: _)) body)] site bid)) =
  if name /= "main"
    && leadingDictParams pats == listLen pats
    && not (anyList canMiss params) then
    CBind name [CClause (pats ++ params) body] site bid
  else
    b
takeBindLambda _ b = b

-- An entry of a split group, paired with its lambda-merged expansion.
pickMerged : EtaEnv ->
  OrdMap Unit ->
  (CImplEntry, CImplEntry) ->
  (CImplEntry, CImplEntry)
pickMerged env split (before, after) =
  if omHasKey (fst (entryArityRow before)) split then
    (before, etaEntry env (mergeEntryLambda before))
  else
    (before, after)

keepWholeGroup : OrdMap Unit -> (CImplEntry, CImplEntry) -> CImplEntry
keepWholeGroup split (before, after) =
  if omHasKey (fst (entryArityRow before)) split then before else after

mergeEntryLambda : CImplEntry -> CImplEntry
mergeEntryLambda (ent@(CImplEntry _ _ declared _)) =
  mapImplClause (mergeTailLambda declared) ent

-- A clause whose body is a lambda literal takes the lambda's parameters as its
-- own, up to [declared] value parameters.  Building a closure runs nothing, so
-- no one can tell the two apart, provided each lambda parameter is a plain
-- variable (a refutable one would fall through to the next clause instead of
-- failing) that no clause parameter already binds.
mergeTailLambda : Int -> List Pat -> CExpr -> (List Pat, CExpr)
mergeTailLambda declared pats (body@(CLam (lamPats@(_ :: _)) inner)) =
  let bound = bindPatsScope pats omEmpty
  if valueArity pats + listLen lamPats <= declared
    && allList (isFreshVarPat bound) lamPats then
    -- Bound: one step per directly nested lambda literal, bounded by the declared arity.
    -- lint-disable-next-line rule-accumulator-append
    mergeTailLambda declared (pats ++ lamPats) inner
  else
    (pats, body)
mergeTailLambda _ pats body = (pats, body)

isFreshVarPat : CallScope -> Pat -> Bool
isFreshVarPat bound (PVar x _ _) = not (omHasKey x bound)
isFreshVarPat _ _ = False

-- The (method, route word) groups whose entries take more than one value arity,
-- keyed as `entryArityKey`.
splitEntryGroups : List CImplEntry -> OrdMap Int -> OrdMap Unit -> OrdMap Unit
splitEntryGroups [] _ split = split
splitEntryGroups (ent :: rest) seen split =
  let (key, n) = entryArityRow ent
  let split2 = match omLookup key seen
    Some k => if k == n then split else omInsert key () split
    None => split
  splitEntryGroups rest (omInsert key n seen) split2

etaBind : EtaEnv -> CBind -> CBind
etaBind _ (b@(CBind "main" _ _ _)) = b
etaBind env (b@(CBind name [CClause pats body] site bid)) =
  let missing = etaMissing env (bindPatsScope pats omEmpty) body
  if missing > 0 then CBind name [etaClause missing pats body] site bid else b
etaBind _ b = b

etaEntry : EtaEnv -> CImplEntry -> CImplEntry
etaEntry env (ent@(CImplEntry m s declared (CImplTagged tag key iface sym pos pats body))) =
  match etaEntryClause env declared pats body
    Some (CClause pats2 body2) =>
      CImplEntry m s declared (CImplTagged tag key iface sym pos pats2 body2)
    None => ent
etaEntry env (ent@(CImplEntry m s declared (CImplDefault w tag key sym pos pats body))) =
  match etaEntryClause env declared pats body
    Some (CClause pats2 body2) =>
      CImplEntry m s declared (CImplDefault w tag key sym pos pats2 body2)
    None => ent

etaEntryClause : EtaEnv -> Int -> List Pat -> CExpr -> Option CClause
etaEntryClause env declared pats body =
  let room = declared - valueArity pats
  let wanted = etaMissing env (bindPatsScope pats omEmpty) body
  let missing = min room wanted
  if missing > 0 then Some (etaClause missing pats body) else None

-- the parameters the clause's tail is short of, 0 when it may not be expanded
etaMissing : EtaEnv -> CallScope -> CExpr -> Int
etaMissing env scope (CLet _ pat rhs body) =
  if isAtomicArg env.etaWork scope rhs then
    etaMissing env (bindLetScope pat rhs scope) body
  else
    0
etaMissing env scope (CLetGroup binds body) =
  if allList isFunctionBind binds then
    etaMissing env (bindGroupScope binds scope) body
  else
    0
etaMissing env scope tailE =
  let (hd, args) = spineOf tailE
  if allList
    (isAtomicArg env.etaWork scope)
    args then match etaTargetArity env scope hd
    Some k => k - listLen args
    None => 0
  else
    0

-- the defined arity of a method or constrained-function head; through a runtime
-- dictionary, the least over the method's entries where all of them are known
etaTargetArity : EtaEnv -> CallScope -> CExpr -> Option Int
etaTargetArity env _ (CMethod name (MethodEvidence _ _ route _ _))
  | env.etaWhole && isGivenRooted route = leastArityOf env.etaArities name
etaTargetArity env scope (CVar x _)
  | env.etaNamed && not (omHasKey x scope) = topArityOf env.etaArities x
  | otherwise = None
etaTargetArity env scope hd = definedArityOf env.etaArities scope hd

leastArityOf : ArityEnv -> String -> Option Int
leastArityOf (ArityEnv _ _ _ least) name = omLookup name least

isFunctionBind : CBind -> Bool
isFunctionBind (CBind _ clauses _ _) = allList clauseHasParams clauses

export
clauseHasParams : CClause -> Bool
clauseHasParams (CClause pats _) = isNonEmptyL pats

-- [missing] fresh parameters after [pats], applied at the body's tail
etaClause : Int -> List Pat -> CExpr -> CClause
etaClause missing pats body =
  let fresh = map etaParamName (range (listLen pats) (listLen pats + missing))
  CClause
    (pats ++ map (x => PVar x noDeclLoc noBinderId) fresh)
    (applyAtTail body (map (x => CVar x AGlobal) fresh))

etaParamName : Int -> String
etaParamName i = "$eta_" ++ intToString i

applyAtTail : CExpr -> List CExpr -> CExpr
applyAtTail (CLet r pat rhs body) args = CLet r pat rhs (applyAtTail body args)
applyAtTail (CLetGroup binds body) args =
  CLetGroup binds (applyAtTail body args)
applyAtTail body args = mkApp body args

-- ── the stamp ─────────────────────────────────────────────────────────────────
-- Writes every application's mode from the program's defined arities, merging a
-- head that is itself an application into its spine.  A `CVar` carries no
-- address that tells a parameter from a global, so the walk tracks the binders
-- in scope itself: a local named like a top-level function is not that function.
export
stampCallModes : CProgram -> CProgram
stampCallModes prog =
  let env = programArities prog
  mapProgram (callsBind env omEmpty) (callsEntry env) prog

callsBind : ArityEnv -> CallScope -> CBind -> CBind
callsBind env scope = mapBindClauses (callsClause env scope)

callsClause : ArityEnv -> CallScope -> CClause -> CClause
callsClause env scope (CClause pats body) =
  CClause pats (callsExpr env (bindPatsScope pats scope) body)

callsEntry : ArityEnv -> CImplEntry -> CImplEntry
callsEntry env =
  mapImplBody (pats body => callsExpr env (bindPatsScope pats omEmpty) body)

-- Every constructor is listed, with no catch-all arm, so a new expression form
-- must decide where its binders scope.
callsExpr : ArityEnv -> CallScope -> CExpr -> CExpr
callsExpr env scope (CApp f args (CallSite _ tailPos loc)) =
  let args2 = map (callsExpr env scope) args
  match callsExpr env scope f
    CApp hd inner _ => callsApp env scope hd (inner ++ args2) tailPos loc
    hd => callsApp env scope hd args2 tailPos loc
callsExpr env scope (CLam pats body) =
  CLam pats (callsExpr env (bindPatsScope pats scope) body)
callsExpr env scope (CLet recF pat rhs body) =
  let inner = bindLetScope pat rhs scope
  CLet
    recF
    pat
    (callsExpr env (if recF then inner else scope) rhs)
    (callsExpr env inner body)
callsExpr env scope (CLetGroup binds body) =
  let inner = bindGroupScope binds scope
  CLetGroup (map (callsBind env inner) binds) (callsExpr env inner body)
callsExpr env scope (CMatch scrut arms) =
  CMatch (callsExpr env scope scrut) (map (callsArm env scope) arms)
callsExpr env scope (CDecision scrut arms tree) =
  CDecision (callsExpr env scope scrut) (map (callsArm env scope) arms) tree
callsExpr env scope (CBlock stmts) = CBlock (callsStmts env scope stmts)
callsExpr env scope (e@(CLit _ | CVar _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _ | CStatic _)) =
  mapChildren (callsExpr env scope) e

callsApp : ArityEnv -> CallScope -> CExpr -> List CExpr -> Bool -> Loc -> CExpr
callsApp env scope hd args tailPos loc =
  CApp
    hd
    args
    (CallSite
      (callModeFor (definedArityOf env scope hd) (listLen args))
      tailPos
      loc)

-- An arm's pattern scopes over its guards and body; a `Pat <- e` guard's
-- pattern scopes over the guards after it and the body.
callsArm : ArityEnv -> CallScope -> CArm -> CArm
callsArm env scope (CArm pat guards body) =
  let inner = bindPatScope pat scope
  let (guards2, bodyScope) = callsGuards env inner guards
  CArm pat guards2 (callsExpr env bodyScope body)
callsArm env scope (CArmAlt pat guards owner) =
  let (guards2, _) = callsGuards env (bindPatScope pat scope) guards
  CArmAlt pat guards2 owner

callsGuards : ArityEnv -> CallScope -> List CGuard -> (List CGuard, CallScope)
callsGuards _ scope [] = ([], scope)
callsGuards env scope ((CGBool c) :: rest) =
  let (rest2, out) = callsGuards env scope rest
  (CGBool (callsExpr env scope c) :: rest2, out)
callsGuards env scope ((CGBind pat e) :: rest) =
  let (rest2, out) = callsGuards env (bindPatScope pat scope) rest
  (CGBind pat (callsExpr env scope e) :: rest2, out)

callsStmts : ArityEnv -> CallScope -> List CStmt -> List CStmt
callsStmts _ _ [] = []
callsStmts env scope ((CSExpr e) :: rest) =
  CSExpr (callsExpr env scope e) :: callsStmts env scope rest
callsStmts env scope ((CSLet recF pat e) :: rest) =
  let inner = bindLetScope pat e scope
  CSLet recF pat (callsExpr env (if recF then inner else scope) e)
    :: callsStmts env inner rest
callsStmts env scope ((CSAssign x e) :: rest) =
  CSAssign x (callsExpr env scope e) :: callsStmts env scope rest

-- ── the tail flag ─────────────────────────────────────────────────────────────
-- Sets every application's tail flag from its position.  A clause with a
-- parameter and a lambda start a tail context; it passes through the branches
-- of an `if`, the arms of a match, the body of a `let` or let-group and the last
-- statement of a block.  A condition, scrutinee, guard, right-hand side,
-- argument, head or operand is never in tail position.  A partial application
-- allocates a closure and is never a call, so it is never flagged.  No catch-all
-- arm: a new expression form must decide whether it passes tail position on.
export
markTailSites : CProgram -> CProgram
markTailSites prog = mapProgram tailBind (mapImplBody tailBody) prog

tailBind : CBind -> CBind
tailBind bind =
  mapBindClauses ((CClause pats body) => CClause pats (tailBody pats body)) bind

-- The body of a clause or an impl entry with parameters [pats].
tailBody : List Pat -> CExpr -> CExpr
tailBody pats body = tailExpr (isNonEmptyL pats) body

tailExpr : Bool -> CExpr -> CExpr
tailExpr tl (CApp f args (CallSite mode _ loc)) =
  CApp
    (tailExpr False f)
    (map (tailExpr False) args)
    (CallSite mode (tl && not (isPartialMode mode)) loc)
tailExpr _ (CLam pats body) = CLam pats (tailExpr True body)
tailExpr tl (CLet recF pat rhs body) =
  CLet recF pat (tailExpr False rhs) (tailExpr tl body)
tailExpr tl (CLetGroup binds body) =
  CLetGroup (map tailBind binds) (tailExpr tl body)
tailExpr tl (CMatch scrut arms) =
  CMatch (tailExpr False scrut) (map (tailArm tl) arms)
tailExpr tl (CDecision scrut arms tree) =
  CDecision (tailExpr False scrut) (map (tailArm tl) arms) tree
tailExpr tl (CIf c t e) = CIf (tailExpr False c) (tailExpr tl t) (tailExpr tl e)
tailExpr tl (CBlock stmts) = CBlock (tailStmts tl stmts)
tailExpr tl (CStatic e) = CStatic (tailExpr tl e)
tailExpr _ (e@(CLit _ | CVar _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CRecord _ _ | CFieldAccess _ _ _ _ | CRecordUpdate _ _ _ | CVariantUpdate _ _ _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _)) =
  mapChildren (tailExpr False) e

-- A partial application builds a closure; it is never a call, so never a tail call.
export
isPartialMode : CallMode -> Bool
isPartialMode (CallPartial _) = True
isPartialMode CallExact = False
isPartialMode (CallOver _) = False
isPartialMode CallDynamic = False

tailArm : Bool -> CArm -> CArm
tailArm tl (CArm pat guards body) =
  CArm pat (map (mapGuard (tailExpr False)) guards) (tailExpr tl body)
tailArm _ (arm@(CArmAlt _ _ _)) = mapArm (tailExpr False) arm

tailStmts : Bool -> List CStmt -> List CStmt
tailStmts _ [] = []
tailStmts tl [CSExpr e] = [CSExpr (tailExpr tl e)]
tailStmts tl (st :: rest) = mapStmt (tailExpr False) st :: tailStmts tl rest
# DESUGAR
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapArm" false) (mem "mapBindClauses" false) (mem "mapChildren" false) (mem "mapGuard" false) (mem "mapImplBody" false) (mem "mapImplClause" false) (mem "mapProgram" false) (mem "mapStmt" false) (mem "patBinders" false) (mem "spineOf" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Addr" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "CProgram" true) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "entryValueArity" false) (mem "entryArityKey" false))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "patCanMiss" false))))
(DData Public "ArityEnv" () ((variant "ArityEnv" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))) ())
(DTypeAlias true "CallScope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))))
(DTypeSig true "programArities" (TyFun (TyCon "CProgram") (TyCon "ArityEnv")))
(DFunDef false "programArities" ((PCon "CProgram" (PVar "groups") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (DoExpr (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "bindArityRow")) (EVar "groups"))) (EFieldAccess (EVar "tables") "ltArities"))) (EApp (EApp (EVar "omFromPairs") (EVar "ctors")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "entryArityRow")) (EVar "impls"))) (EFieldAccess (EVar "tables") "ltEntries"))) (EApp (EApp (EVar "leastEntryArities") (EVar "impls")) (EFieldAccess (EVar "tables") "ltLeast"))))))
(DTypeSig false "bindArityRow" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "bindArityRow" ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesArity") (EVar "clauses"))))
(DTypeSig false "clausesArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clausesArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clausesArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "entryArityRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "entryArityRow" ((PVar "ent")) (ETuple (EApp (EApp (EVar "entryArityKey") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))) (EApp (EVar "entryValueArity") (EVar "ent"))))
(DTypeSig true "valueArity" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "valueArity" ((PVar "pats")) (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig false "leastEntryArities" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastEntryArities" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "leastEntryArities" ((PCons (PVar "ent") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "m") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (DoLet false false (PVar "least") (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "min") (EVar "k")) (EVar "n"))) (arm (PCon "None") () (EVar "n")))) (DoExpr (EApp (EApp (EVar "leastEntryArities") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "least")) (EVar "acc"))))))
(DTypeSig false "implEntryMethodName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethodName" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "definedArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "definedArityOf" ((PAs "env" (PCon "ArityEnv" PWild PWild (PVar "entries") PWild)) (PVar "scope") (PVar "expr")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "scope")) (arm (PCon "Some" (PVar "local")) () (EVar "local")) (arm (PCon "None") () (EApp (EApp (EVar "globalArityOf") (EVar "env")) (EVar "x"))))) (clause ((PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "key") PWild PWild) PWild PWild))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EVar "entries"))) (clause ((PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "lessDicts") (EApp (EVar "listLen") (EVar "routes"))) (EApp (EVar "go") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))) (clause ((POr (PCon "CMethod" PWild PWild) (PCon "CLit" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CStatic" PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "expr"))))
(DTypeSig false "lessDicts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lessDicts" ((PVar "n") (PCon "Some" (PVar "k"))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (EVar "n"))))
(DFunDef false "lessDicts" (PWild (PCon "None")) (EVar "None"))
(DTypeSig false "globalArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "globalArityOf" ((PAs "env" (PCon "ArityEnv" PWild (PVar "ctors") PWild PWild)) (PVar "x")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "topArityOf") (EVar "env")) (EVar "x"))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ctors")))) (EApp (EApp (EVar "topArityOf") (EVar "env")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x")))))
(DTypeSig false "topArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "topArityOf" ((PCon "ArityEnv" (PVar "top") PWild PWild PWild) (PVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "top")))
(DTypeSig true "callModeFor" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "CallMode"))))
(DFunDef false "callModeFor" ((PCon "None") PWild) (EVar "CallDynamic"))
(DFunDef false "callModeFor" ((PCon "Some" (PVar "k")) (PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EVar "CallExact") (EIf (EBinOp "<" (EVar "n") (EVar "k")) (EApp (EVar "CallPartial") (EBinOp "-" (EVar "k") (EVar "n"))) (EApp (EVar "CallOver") (EBinOp "-" (EVar "n") (EVar "k"))))))
(DTypeSig true "bindLetScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CallScope") (TyCon "CallScope")))))
(DFunDef false "bindLetScope" ((PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PAs "ps" (PCons PWild PWild)) PWild) (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "listLen") (EVar "ps")))) (EVar "s")))
(DFunDef false "bindLetScope" ((PVar "pat") PWild (PVar "s")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "s")))
(DTypeSig true "bindPatScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatScope" ((PVar "pat") (PVar "s")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "None")) (EVar "acc")))) (EVar "s")) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig true "bindPatsScope" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatsScope" ((PVar "pats") (PVar "scope")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "bindPatScope") (EVar "p")) (EVar "acc")))) (EVar "scope")) (EVar "pats")))
(DTypeSig true "bindGroupScope" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindGroupScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindGroupScope" ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindGroupScope") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "clausesArity") (EVar "clauses")))) (EVar "s"))))
(DData Private "EtaEnv" () ((variant "EtaEnv" (ConNamed (field "etaArities" (TyCon "ArityEnv")) (field "etaWork" (TyCon "OccurrenceWork")) (field "etaNamed" (TyCon "Bool")) (field "etaWhole" (TyCon "Bool"))))) ())
(DTypeSig true "etaSaturateProgram" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "etaSaturateProgram" ((PVar "whole")) (EApp (EVar "etaSaturateWith") (ERecordCreate "EtaPass" ((fa "named" (EVar "False")) (fa "whole" (EVar "whole"))))))
(DTypeSig true "takeTailParams" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "takeTailParams" ((PVar "whole") (PVar "prog")) (EBlock (DoLet false false (PVar "pass") (ERecordCreate "EtaPass" ((fa "named" (EVar "True")) (fa "whole" (EVar "whole"))))) (DoExpr (EApp (EApp (EVar "etaSaturateWith") (EVar "pass")) (EApp (EApp (EVar "etaSaturateWith") (EVar "pass")) (EVar "prog"))))))
(DData Private "EtaPass" () ((variant "EtaPass" (ConNamed (field "named" (TyCon "Bool")) (field "whole" (TyCon "Bool"))))) ())
(DTypeSig false "etaSaturateWith" (TyFun (TyCon "EtaPass") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "etaSaturateWith" ((PVar "pass") (PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (ERecordCreate "EtaEnv" ((fa "etaArities" (EApp (EVar "programArities") (EVar "prog"))) (fa "etaWork" (EApp (EVar "occurrenceWork") (EVar "prog"))) (fa "etaNamed" (EFieldAccess (EVar "pass") "named")) (fa "etaWhole" (EFieldAccess (EVar "pass") "whole"))))) (DoLet false false (PVar "expanded") (EApp (EApp (EVar "map") (ELam ((PVar "ent")) (ETuple (EVar "ent") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EVar "ent"))))) (EVar "impls"))) (DoLet false false (PVar "split") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "expanded"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "map") (EApp (EApp (EVar "pickMerged") (EVar "env")) (EVar "split"))) (EVar "expanded"))) (DoLet false false (PVar "stillSplit") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "merged"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "etaBind") (EVar "env"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "keepWholeGroup") (EVar "stillSplit"))) (EVar "merged"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig true "takeLambdaParams" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "takeLambdaParams" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "canMiss") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "takeBindLambda") (EVar "canMiss"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeBindLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "takeBindLambda" ((PVar "canMiss") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PCon "CLam" (PAs "params" (PCons PWild PWild)) (PVar "body")))) (PVar "site") (PVar "bid")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "main"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EVar "listLen") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "canMiss")) (EVar "params")))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EVar "params"))) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))
(DFunDef false "takeBindLambda" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "pickMerged" (TyFun (TyCon "EtaEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry"))))))
(DFunDef false "pickMerged" ((PVar "env") (PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (ETuple (EVar "before") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EApp (EVar "mergeEntryLambda") (EVar "before")))) (ETuple (EVar "before") (EVar "after"))))
(DTypeSig false "keepWholeGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyCon "CImplEntry"))))
(DFunDef false "keepWholeGroup" ((PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (EVar "before") (EVar "after")))
(DTypeSig false "mergeEntryLambda" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "mergeEntryLambda" ((PAs "ent" (PCon "CImplEntry" PWild PWild (PVar "declared") PWild))) (EApp (EApp (EVar "mapImplClause") (EApp (EVar "mergeTailLambda") (EVar "declared"))) (EVar "ent")))
(DTypeSig false "mergeTailLambda" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "mergeTailLambda" ((PVar "declared") (PVar "pats") (PAs "body" (PCon "CLam" (PAs "lamPats" (PCons PWild PWild)) (PVar "inner")))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EApp (EVar "valueArity") (EVar "pats")) (EApp (EVar "listLen") (EVar "lamPats"))) (EVar "declared")) (EApp (EApp (EVar "allList") (EApp (EVar "isFreshVarPat") (EVar "bound"))) (EVar "lamPats"))) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EBinOp "++" (EVar "pats") (EVar "lamPats"))) (EVar "inner")) (ETuple (EVar "pats") (EVar "body"))))))
(DFunDef false "mergeTailLambda" (PWild (PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig false "isFreshVarPat" (TyFun (TyCon "CallScope") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isFreshVarPat" ((PVar "bound") (PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreshVarPat" (PWild PWild) (EVar "False"))
(DTypeSig false "splitEntryGroups" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "splitEntryGroups" ((PList) PWild (PVar "split")) (EVar "split"))
(DFunDef false "splitEntryGroups" ((PCons (PVar "ent") (PVar "rest")) (PVar "seen") (PVar "split")) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "split2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "k")) () (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "split") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "split")))) (arm (PCon "None") () (EVar "split")))) (DoExpr (EApp (EApp (EApp (EVar "splitEntryGroups") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "seen"))) (EVar "split2")))))
(DTypeSig false "etaBind" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "etaBind" (PWild (PAs "b" (PCon "CBind" (PLit (LString "main")) PWild PWild PWild))) (EVar "b"))
(DFunDef false "etaBind" ((PVar "env") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") (PVar "bid")))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))))
(DFunDef false "etaBind" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "etaEntry" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DTypeSig false "etaEntryClause" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CClause")))))))
(DFunDef false "etaEntryClause" ((PVar "env") (PVar "declared") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "room") (EBinOp "-" (EVar "declared") (EApp (EVar "valueArity") (EVar "pats")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "missing") (EApp (EApp (EVar "min") (EVar "room")) (EVar "wanted"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body"))) (EVar "None")))))
(DTypeSig false "etaMissing" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLet" PWild (PVar "pat") (PVar "rhs") (PVar "body"))) (EIf (EApp (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope")) (EVar "rhs")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EIf (EApp (EApp (EVar "allList") (EVar "isFunctionBind")) (EVar "binds")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PVar "tailE")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "spineOf") (EVar "tailE"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope"))) (EVar "args")) (EMatch (EApp (EApp (EApp (EVar "etaTargetArity") (EVar "env")) (EVar "scope")) (EVar "hd")) (arm (PCon "Some" (PVar "k")) () (EBinOp "-" (EVar "k") (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "etaTargetArity" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "etaTargetArity" ((PVar "env") PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "etaWhole") (EApp (EVar "isGivenRooted") (EVar "route"))) (EApp (EApp (EVar "leastArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "etaNamed") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EApp (EVar "topArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "x")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "scope")) (EVar "hd")))
(DTypeSig false "leastArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leastArityOf" ((PCon "ArityEnv" PWild PWild PWild (PVar "least")) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "least")))
(DTypeSig false "isFunctionBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFunctionBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")))
(DTypeSig true "clauseHasParams" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseHasParams" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EVar "isNonEmptyL") (EVar "pats")))
(DTypeSig false "etaClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CClause")))))
(DFunDef false "etaClause" ((PVar "missing") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EVar "map") (EVar "etaParamName")) (EApp (EApp (EVar "range") (EApp (EVar "listLen") (EVar "pats"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "pats")) (EVar "missing"))))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EVar "fresh")))) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "fresh")))))))
(DTypeSig false "etaParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaParamName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig false "applyAtTail" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "applyAtTail" ((PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "args")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PVar "body") (PVar "args")) (EApp (EApp (EVar "mkApp") (EVar "body")) (EVar "args")))
(DTypeSig true "stampCallModes" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "stampCallModes" ((PVar "prog")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "programArities") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "omEmpty"))) (EApp (EVar "callsEntry") (EVar "env"))) (EVar "prog")))))
(DTypeSig false "callsBind" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "callsBind" ((PVar "env") (PVar "scope")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "callsClause") (EVar "env")) (EVar "scope"))))
(DTypeSig false "callsClause" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "callsClause" ((PVar "env") (PVar "scope") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DTypeSig false "callsEntry" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "callsEntry" ((PVar "env")) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "callsExpr" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild (PVar "tailPos") (PVar "loc")))) (EBlock (DoLet false false (PVar "args2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PCon "CApp" (PVar "hd") (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EBinOp "++" (EVar "inner") (EVar "args2"))) (EVar "tailPos")) (EVar "loc"))) (arm (PVar "hd") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EVar "args2")) (EVar "tailPos")) (EVar "loc")))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "stmts"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "e")))
(DTypeSig false "callsApp" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "CExpr"))))))))
(DFunDef false "callsApp" ((PVar "env") (PVar "scope") (PVar "hd") (PVar "args") (PVar "tailPos") (PVar "loc")) (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (EVar "tailPos")) (EVar "loc"))))
(DTypeSig false "callsArm" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (DoLet false false (PTuple (PVar "guards2") (PVar "bodyScope")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "inner")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "bodyScope")) (EVar "body"))))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PTuple (PVar "guards2") PWild) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards2")) (EVar "owner")))))
(DTypeSig false "callsGuards" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CallScope"))))))
(DFunDef false "callsGuards" (PWild (PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EVar "rest2")) (EVar "out")))))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "out")))))
(DTypeSig false "callsStmts" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "callsStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "inner")) (EVar "rest"))))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DTypeSig true "markTailSites" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "markTailSites" ((PVar "prog")) (EApp (EApp (EApp (EVar "mapProgram") (EVar "tailBind")) (EApp (EVar "mapImplBody") (EVar "tailBody"))) (EVar "prog")))
(DTypeSig false "tailBind" (TyFun (TyCon "CBind") (TyCon "CBind")))
(DFunDef false "tailBind" ((PVar "bind")) (EApp (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "tailBody") (EVar "pats")) (EVar "body"))))) (EVar "bind")))
(DTypeSig false "tailBody" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailBody" ((PVar "pats") (PVar "body")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))
(DTypeSig false "tailExpr" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "f"))) (EApp (EApp (EVar "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EBinOp "&&" (EVar "tl") (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode"))))) (EVar "loc"))))
(DFunDef false "tailExpr" (PWild (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EVar "True")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "rhs"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EVar "tailBind")) (EVar "binds"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "t"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "stmts"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" (PWild (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "e")))
(DTypeSig true "isPartialMode" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "isPartialMode" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "isPartialMode" ((PCon "CallExact")) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallOver" PWild)) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallDynamic")) (EVar "False"))
(DTypeSig false "tailArm" (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "tailArm" ((PVar "tl") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EVar "map") (EApp (EVar "mapGuard") (EApp (EVar "tailExpr") (EVar "False")))) (EVar "guards"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailArm" (PWild (PAs "arm" (PCon "CArmAlt" PWild PWild PWild))) (EApp (EApp (EVar "mapArm") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "arm")))
(DTypeSig false "tailStmts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "tailStmts" (PWild (PList)) (EListLit))
(DFunDef false "tailStmts" ((PVar "tl") (PList (PCon "CSExpr" (PVar "e")))) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e")))))
(DFunDef false "tailStmts" ((PVar "tl") (PCons (PVar "st") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "mapStmt") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "st")) (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "rest"))))
# MARK
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapArm" false) (mem "mapBindClauses" false) (mem "mapChildren" false) (mem "mapGuard" false) (mem "mapImplBody" false) (mem "mapImplClause" false) (mem "mapProgram" false) (mem "mapStmt" false) (mem "patBinders" false) (mem "spineOf" false))))
(DUse false (UseGroup ("ir" "occurrence_work") ((mem "OccurrenceWork" false) (mem "isAtomicArg" false) (mem "occurrenceWork" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "planConstructors" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "noBinderId" false) (mem "Loc" true) (mem "noDeclLoc" false) (mem "Pat" true) (mem "Addr" true) (mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CBind" true) (mem "CClause" true) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "entryKey" false) (mem "CProgram" true) (mem "CallMode" true) (mem "CallSite" true) (mem "mkApp" false) (mem "leadingDictParams" false) (mem "entryValueArity" false) (mem "entryArityKey" false))))
(DUse false (UseGroup ("list") ((mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("ir" "let_checks") ((mem "patCanMiss" false))))
(DData Public "ArityEnv" () ((variant "ArityEnv" (ConPos (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int"))))) ())
(DTypeAlias true "CallScope" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "Option") (TyCon "Int"))))
(DTypeSig true "programArities" (TyFun (TyCon "CProgram") (TyCon "ArityEnv")))
(DFunDef false "programArities" ((PCon "CProgram" (PVar "groups") (PVar "ctors") PWild (PVar "impls") PWild (PVar "facts"))) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedTables")) (DoExpr (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "bindArityRow")) (EVar "groups"))) (EFieldAccess (EVar "tables") "ltArities"))) (EApp (EApp (EVar "omFromPairs") (EVar "ctors")) (EVar "omEmpty"))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "entryArityRow")) (EVar "impls"))) (EFieldAccess (EVar "tables") "ltEntries"))) (EApp (EApp (EVar "leastEntryArities") (EVar "impls")) (EFieldAccess (EVar "tables") "ltLeast"))))))
(DTypeSig false "bindArityRow" (TyFun (TyCon "CBind") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "bindArityRow" ((PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (ETuple (EVar "name") (EApp (EVar "clausesArity") (EVar "clauses"))))
(DTypeSig false "clausesArity" (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Int")))
(DFunDef false "clausesArity" ((PCons (PCon "CClause" (PVar "pats") PWild) PWild)) (EApp (EVar "listLen") (EVar "pats")))
(DFunDef false "clausesArity" ((PList)) (ELit (LInt 0)))
(DTypeSig true "entryArityRow" (TyFun (TyCon "CImplEntry") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "entryArityRow" ((PVar "ent")) (ETuple (EApp (EApp (EVar "entryArityKey") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))) (EApp (EVar "entryValueArity") (EVar "ent"))))
(DTypeSig true "valueArity" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "valueArity" ((PVar "pats")) (EBinOp "-" (EApp (EVar "listLen") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))
(DTypeSig false "leastEntryArities" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastEntryArities" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "leastEntryArities" ((PCons (PVar "ent") (PVar "rest")) (PVar "acc")) (EBlock (DoLet false false (PTuple PWild (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "m") (EApp (EVar "implEntryMethodName") (EVar "ent"))) (DoLet false false (PVar "least") (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EVar "acc")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EMethodRef "min") (EVar "k")) (EVar "n"))) (arm (PCon "None") () (EVar "n")))) (DoExpr (EApp (EApp (EVar "leastEntryArities") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "m")) (EVar "least")) (EVar "acc"))))))
(DTypeSig false "implEntryMethodName" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "implEntryMethodName" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "definedArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "definedArityOf" ((PAs "env" (PCon "ArityEnv" PWild PWild (PVar "entries") PWild)) (PVar "scope") (PVar "expr")) (ELetGroup ((lgb "go" (clause ((PCon "CVar" (PVar "x") PWild)) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "scope")) (arm (PCon "Some" (PVar "local")) () (EVar "local")) (arm (PCon "None") () (EApp (EApp (EVar "globalArityOf") (EVar "env")) (EVar "x"))))) (clause ((PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "key") PWild PWild) PWild PWild))) (EApp (EApp (EVar "omLookup") (EApp (EApp (EVar "entryArityKey") (EVar "name")) (EVar "key"))) (EVar "entries"))) (clause ((PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EVar "lessDicts") (EApp (EVar "listLen") (EVar "routes"))) (EApp (EVar "go") (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal"))))) (clause ((POr (PCon "CMethod" PWild PWild) (PCon "CLit" PWild) (PCon "CApp" PWild PWild PWild) (PCon "CLam" PWild PWild) (PCon "CLet" PWild PWild PWild PWild) (PCon "CLetGroup" PWild PWild) (PCon "CMatch" PWild PWild) (PCon "CDecision" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CBlock" PWild) (PCon "CStatic" PWild))) (EVar "None")))) (EApp (EVar "go") (EVar "expr"))))
(DTypeSig false "lessDicts" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lessDicts" ((PVar "n") (PCon "Some" (PVar "k"))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (EVar "n"))))
(DFunDef false "lessDicts" (PWild (PCon "None")) (EVar "None"))
(DTypeSig false "globalArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "globalArityOf" ((PAs "env" (PCon "ArityEnv" PWild (PVar "ctors") PWild PWild)) (PVar "x")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EVar "topArityOf") (EVar "env")) (EVar "x"))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "ctors")))) (EApp (EApp (EVar "topArityOf") (EVar "env")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "x")))))
(DTypeSig false "topArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "topArityOf" ((PCon "ArityEnv" (PVar "top") PWild PWild PWild) (PVar "x")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "top")))
(DTypeSig true "callModeFor" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "CallMode"))))
(DFunDef false "callModeFor" ((PCon "None") PWild) (EVar "CallDynamic"))
(DFunDef false "callModeFor" ((PCon "Some" (PVar "k")) (PVar "n")) (EIf (EBinOp "==" (EVar "n") (EVar "k")) (EVar "CallExact") (EIf (EBinOp "<" (EVar "n") (EVar "k")) (EApp (EVar "CallPartial") (EBinOp "-" (EVar "k") (EVar "n"))) (EApp (EVar "CallOver") (EBinOp "-" (EVar "n") (EVar "k"))))))
(DTypeSig true "bindLetScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CallScope") (TyCon "CallScope")))))
(DFunDef false "bindLetScope" ((PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PAs "ps" (PCons PWild PWild)) PWild) (PVar "s")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EVar "Some") (EApp (EVar "listLen") (EVar "ps")))) (EVar "s")))
(DFunDef false "bindLetScope" ((PVar "pat") PWild (PVar "s")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "s")))
(DTypeSig true "bindPatScope" (TyFun (TyCon "Pat") (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatScope" ((PVar "pat") (PVar "s")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EVar "None")) (EVar "acc")))) (EVar "s")) (EApp (EVar "patBinders") (EVar "pat"))))
(DTypeSig true "bindPatsScope" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindPatsScope" ((PVar "pats") (PVar "scope")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "p")) (EApp (EApp (EVar "bindPatScope") (EVar "p")) (EVar "acc")))) (EVar "scope")) (EVar "pats")))
(DTypeSig true "bindGroupScope" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CallScope") (TyCon "CallScope"))))
(DFunDef false "bindGroupScope" ((PList) (PVar "s")) (EVar "s"))
(DFunDef false "bindGroupScope" ((PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest")) (PVar "s")) (EApp (EApp (EVar "bindGroupScope") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Some") (EApp (EVar "clausesArity") (EVar "clauses")))) (EVar "s"))))
(DData Private "EtaEnv" () ((variant "EtaEnv" (ConNamed (field "etaArities" (TyCon "ArityEnv")) (field "etaWork" (TyCon "OccurrenceWork")) (field "etaNamed" (TyCon "Bool")) (field "etaWhole" (TyCon "Bool"))))) ())
(DTypeSig true "etaSaturateProgram" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "etaSaturateProgram" ((PVar "whole")) (EApp (EVar "etaSaturateWith") (ERecordCreate "EtaPass" ((fa "named" (EVar "False")) (fa "whole" (EVar "whole"))))))
(DTypeSig true "takeTailParams" (TyFun (TyCon "Bool") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "takeTailParams" ((PVar "whole") (PVar "prog")) (EBlock (DoLet false false (PVar "pass") (ERecordCreate "EtaPass" ((fa "named" (EVar "True")) (fa "whole" (EVar "whole"))))) (DoExpr (EApp (EApp (EVar "etaSaturateWith") (EVar "pass")) (EApp (EApp (EVar "etaSaturateWith") (EVar "pass")) (EVar "prog"))))))
(DData Private "EtaPass" () ((variant "EtaPass" (ConNamed (field "named" (TyCon "Bool")) (field "whole" (TyCon "Bool"))))) ())
(DTypeSig false "etaSaturateWith" (TyFun (TyCon "EtaPass") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "etaSaturateWith" ((PVar "pass") (PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "env") (ERecordCreate "EtaEnv" ((fa "etaArities" (EApp (EVar "programArities") (EVar "prog"))) (fa "etaWork" (EApp (EVar "occurrenceWork") (EVar "prog"))) (fa "etaNamed" (EFieldAccess (EVar "pass") "named")) (fa "etaWhole" (EFieldAccess (EVar "pass") "whole"))))) (DoLet false false (PVar "expanded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ent")) (ETuple (EVar "ent") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EVar "ent"))))) (EVar "impls"))) (DoLet false false (PVar "split") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "expanded"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoLet false false (PVar "merged") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "pickMerged") (EVar "env")) (EVar "split"))) (EVar "expanded"))) (DoLet false false (PVar "stillSplit") (EApp (EApp (EApp (EVar "splitEntryGroups") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "merged"))) (EVar "omEmpty")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "etaBind") (EVar "env"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "keepWholeGroup") (EVar "stillSplit"))) (EVar "merged"))) (EVar "mctx")) (EVar "facts")))))
(DTypeSig true "takeLambdaParams" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "takeLambdaParams" ((PAs "prog" (PCon "CProgram" (PVar "groups") (PVar "ctors") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts")))) (EBlock (DoLet false false (PVar "canMiss") (EApp (EVar "patCanMiss") (EApp (EVar "planConstructors") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "takeBindLambda") (EVar "canMiss"))) (EVar "groups"))) (EVar "ctors")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "facts")))))
(DTypeSig false "takeBindLambda" (TyFun (TyFun (TyCon "Pat") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "takeBindLambda" ((PVar "canMiss") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PCon "CLam" (PAs "params" (PCons PWild PWild)) (PVar "body")))) (PVar "site") (PVar "bid")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString "main"))) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EApp (EVar "listLen") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "canMiss")) (EVar "params")))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EVar "params"))) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))
(DFunDef false "takeBindLambda" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "pickMerged" (TyFun (TyCon "EtaEnv") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry"))))))
(DFunDef false "pickMerged" ((PVar "env") (PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (ETuple (EVar "before") (EApp (EApp (EVar "etaEntry") (EVar "env")) (EApp (EVar "mergeEntryLambda") (EVar "before")))) (ETuple (EVar "before") (EVar "after"))))
(DTypeSig false "keepWholeGroup" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "CImplEntry") (TyCon "CImplEntry")) (TyCon "CImplEntry"))))
(DFunDef false "keepWholeGroup" ((PVar "split") (PTuple (PVar "before") (PVar "after"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "fst") (EApp (EVar "entryArityRow") (EVar "before")))) (EVar "split")) (EVar "before") (EVar "after")))
(DTypeSig false "mergeEntryLambda" (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry")))
(DFunDef false "mergeEntryLambda" ((PAs "ent" (PCon "CImplEntry" PWild PWild (PVar "declared") PWild))) (EApp (EApp (EVar "mapImplClause") (EApp (EVar "mergeTailLambda") (EVar "declared"))) (EVar "ent")))
(DTypeSig false "mergeTailLambda" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "mergeTailLambda" ((PVar "declared") (PVar "pats") (PAs "body" (PCon "CLam" (PAs "lamPats" (PCons PWild PWild)) (PVar "inner")))) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EBinOp "+" (EApp (EVar "valueArity") (EVar "pats")) (EApp (EVar "listLen") (EVar "lamPats"))) (EVar "declared")) (EApp (EApp (EVar "allList") (EApp (EVar "isFreshVarPat") (EVar "bound"))) (EVar "lamPats"))) (EApp (EApp (EApp (EVar "mergeTailLambda") (EVar "declared")) (EBinOp "++" (EVar "pats") (EVar "lamPats"))) (EVar "inner")) (ETuple (EVar "pats") (EVar "body"))))))
(DFunDef false "mergeTailLambda" (PWild (PVar "pats") (PVar "body")) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig false "isFreshVarPat" (TyFun (TyCon "CallScope") (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "isFreshVarPat" ((PVar "bound") (PCon "PVar" (PVar "x") PWild PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "bound"))))
(DFunDef false "isFreshVarPat" (PWild PWild) (EVar "False"))
(DTypeSig false "splitEntryGroups" (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "splitEntryGroups" ((PList) PWild (PVar "split")) (EVar "split"))
(DFunDef false "splitEntryGroups" ((PCons (PVar "ent") (PVar "rest")) (PVar "seen") (PVar "split")) (EBlock (DoLet false false (PTuple (PVar "key") (PVar "n")) (EApp (EVar "entryArityRow") (EVar "ent"))) (DoLet false false (PVar "split2") (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "seen")) (arm (PCon "Some" (PVar "k")) () (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "split") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EVar "split")))) (arm (PCon "None") () (EVar "split")))) (DoExpr (EApp (EApp (EApp (EVar "splitEntryGroups") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "n")) (EVar "seen"))) (EVar "split2")))))
(DTypeSig false "etaBind" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "etaBind" (PWild (PAs "b" (PCon "CBind" (PLit (LString "main")) PWild PWild PWild))) (EVar "b"))
(DFunDef false "etaBind" ((PVar "env") (PAs "b" (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "body"))) (PVar "site") (PVar "bid")))) (EBlock (DoLet false false (PVar "missing") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EListLit (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body")))) (EVar "site")) (EVar "bid")) (EVar "b")))))
(DFunDef false "etaBind" (PWild (PVar "b")) (EVar "b"))
(DTypeSig false "etaEntry" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DFunDef false "etaEntry" ((PVar "env") (PAs "ent" (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "declared") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "etaEntryClause") (EVar "env")) (EVar "declared")) (EVar "pats")) (EVar "body")) (arm (PCon "Some" (PCon "CClause" (PVar "pats2") (PVar "body2"))) () (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "declared")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EVar "body2")))) (arm (PCon "None") () (EVar "ent"))))
(DTypeSig false "etaEntryClause" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "CClause")))))))
(DFunDef false "etaEntryClause" ((PVar "env") (PVar "declared") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "room") (EBinOp "-" (EVar "declared") (EApp (EVar "valueArity") (EVar "pats")))) (DoLet false false (PVar "wanted") (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))) (DoLet false false (PVar "missing") (EApp (EApp (EMethodRef "min") (EVar "room")) (EVar "wanted"))) (DoExpr (EIf (EBinOp ">" (EVar "missing") (ELit (LInt 0))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "etaClause") (EVar "missing")) (EVar "pats")) (EVar "body"))) (EVar "None")))))
(DTypeSig false "etaMissing" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLet" PWild (PVar "pat") (PVar "rhs") (PVar "body"))) (EIf (EApp (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope")) (EVar "rhs")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EIf (EApp (EApp (EVar "allList") (EVar "isFunctionBind")) (EVar "binds")) (EApp (EApp (EApp (EVar "etaMissing") (EVar "env")) (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (EVar "body")) (ELit (LInt 0))))
(DFunDef false "etaMissing" ((PVar "env") (PVar "scope") (PVar "tailE")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EVar "spineOf") (EVar "tailE"))) (DoExpr (EIf (EApp (EApp (EVar "allList") (EApp (EApp (EVar "isAtomicArg") (EFieldAccess (EVar "env") "etaWork")) (EVar "scope"))) (EVar "args")) (EMatch (EApp (EApp (EApp (EVar "etaTargetArity") (EVar "env")) (EVar "scope")) (EVar "hd")) (arm (PCon "Some" (PVar "k")) () (EBinOp "-" (EVar "k") (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (ELit (LInt 0)))) (ELit (LInt 0))))))
(DTypeSig false "etaTargetArity" (TyFun (TyCon "EtaEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "etaTargetArity" ((PVar "env") PWild (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" PWild PWild (PVar "route") PWild PWild))) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "etaWhole") (EApp (EVar "isGivenRooted") (EVar "route"))) (EApp (EApp (EVar "leastArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "name")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "etaNamed") (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EApp (EVar "topArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "x")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "etaTargetArity" ((PVar "env") (PVar "scope") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EVar "env") "etaArities")) (EVar "scope")) (EVar "hd")))
(DTypeSig false "leastArityOf" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "leastArityOf" ((PCon "ArityEnv" PWild PWild PWild (PVar "least")) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "least")))
(DTypeSig false "isFunctionBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFunctionBind" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseHasParams")) (EVar "clauses")))
(DTypeSig true "clauseHasParams" (TyFun (TyCon "CClause") (TyCon "Bool")))
(DFunDef false "clauseHasParams" ((PCon "CClause" (PVar "pats") PWild)) (EApp (EVar "isNonEmptyL") (EVar "pats")))
(DTypeSig false "etaClause" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CClause")))))
(DFunDef false "etaClause" ((PVar "missing") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "fresh") (EApp (EApp (EMethodRef "map") (EVar "etaParamName")) (EApp (EApp (EVar "range") (EApp (EVar "listLen") (EVar "pats"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "pats")) (EVar "missing"))))) (DoExpr (EApp (EApp (EVar "CClause") (EBinOp "++" (EVar "pats") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "noDeclLoc")) (EVar "noBinderId")))) (EVar "fresh")))) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))) (EVar "fresh")))))))
(DTypeSig false "etaParamName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaParamName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig false "applyAtTail" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "applyAtTail" ((PCon "CLet" (PVar "r") (PVar "pat") (PVar "rhs") (PVar "body")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PCon "CLetGroup" (PVar "binds") (PVar "body")) (PVar "args")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EApp (EApp (EVar "applyAtTail") (EVar "body")) (EVar "args"))))
(DFunDef false "applyAtTail" ((PVar "body") (PVar "args")) (EApp (EApp (EVar "mkApp") (EVar "body")) (EVar "args")))
(DTypeSig true "stampCallModes" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "stampCallModes" ((PVar "prog")) (EBlock (DoLet false false (PVar "env") (EApp (EVar "programArities") (EVar "prog"))) (DoExpr (EApp (EApp (EApp (EVar "mapProgram") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "omEmpty"))) (EApp (EVar "callsEntry") (EVar "env"))) (EVar "prog")))))
(DTypeSig false "callsBind" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "callsBind" ((PVar "env") (PVar "scope")) (EApp (EVar "mapBindClauses") (EApp (EApp (EVar "callsClause") (EVar "env")) (EVar "scope"))))
(DTypeSig false "callsClause" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CClause") (TyCon "CClause")))))
(DFunDef false "callsClause" ((PVar "env") (PVar "scope") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DTypeSig false "callsEntry" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "callsEntry" ((PVar "env")) (EApp (EVar "mapImplBody") (ELam ((PVar "pats") (PVar "body")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "omEmpty"))) (EVar "body")))))
(DTypeSig false "callsExpr" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild (PVar "tailPos") (PVar "loc")))) (EBlock (DoLet false false (PVar "args2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "f")) (arm (PCon "CApp" (PVar "hd") (PVar "inner") PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EBinOp "++" (EVar "inner") (EVar "args2"))) (EVar "tailPos")) (EVar "loc"))) (arm (PVar "hd") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "callsApp") (EVar "env")) (EVar "scope")) (EVar "hd")) (EVar "args2")) (EVar "tailPos")) (EVar "loc")))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EApp (EApp (EVar "bindPatsScope") (EVar "pats")) (EVar "scope"))) (EVar "body"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "rhs")) (EVar "scope"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "rhs"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindGroupScope") (EVar "binds")) (EVar "scope"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsBind") (EVar "env")) (EVar "inner"))) (EVar "binds"))) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "inner")) (EVar "body"))))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "callsArm") (EVar "env")) (EVar "scope"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "stmts"))))
(DFunDef false "callsExpr" ((PVar "env") (PVar "scope") (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope"))) (EVar "e")))
(DTypeSig false "callsApp" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyFun (TyCon "Loc") (TyCon "CExpr"))))))))
(DFunDef false "callsApp" ((PVar "env") (PVar "scope") (PVar "hd") (PVar "args") (PVar "tailPos") (PVar "loc")) (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EApp (EVar "definedArityOf") (EVar "env")) (EVar "scope")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (EVar "tailPos")) (EVar "loc"))))
(DTypeSig false "callsArm" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyCon "CArm") (TyCon "CArm")))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (DoLet false false (PTuple (PVar "guards2") (PVar "bodyScope")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "inner")) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards2")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "bodyScope")) (EVar "body"))))))
(DFunDef false "callsArm" ((PVar "env") (PVar "scope") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PTuple (PVar "guards2") PWild) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat")) (EVar "guards2")) (EVar "owner")))))
(DTypeSig false "callsGuards" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CallScope"))))))
(DFunDef false "callsGuards" (PWild (PVar "scope") (PList)) (ETuple (EListLit) (EVar "scope")))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBool" (PVar "c")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EVar "scope")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EVar "CGBool") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "c"))) (EVar "rest2")) (EVar "out")))))
(DFunDef false "callsGuards" ((PVar "env") (PVar "scope") (PCons (PCon "CGBind" (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "rest2") (PVar "out")) (EApp (EApp (EApp (EVar "callsGuards") (EVar "env")) (EApp (EApp (EVar "bindPatScope") (EVar "pat")) (EVar "scope"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EVar "CGBind") (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EVar "rest2")) (EVar "out")))))
(DTypeSig false "callsStmts" (TyFun (TyCon "ArityEnv") (TyFun (TyCon "CallScope") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt"))))))
(DFunDef false "callsStmts" (PWild PWild (PList)) (EListLit))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSExpr" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EVar "CSExpr") (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "bindLetScope") (EVar "pat")) (EVar "e")) (EVar "scope"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EIf (EVar "recF") (EVar "inner") (EVar "scope"))) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "inner")) (EVar "rest"))))))
(DFunDef false "callsStmts" ((PVar "env") (PVar "scope") (PCons (PCon "CSAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EApp (EVar "callsExpr") (EVar "env")) (EVar "scope")) (EVar "e"))) (EApp (EApp (EApp (EVar "callsStmts") (EVar "env")) (EVar "scope")) (EVar "rest"))))
(DTypeSig true "markTailSites" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "markTailSites" ((PVar "prog")) (EApp (EApp (EApp (EVar "mapProgram") (EVar "tailBind")) (EApp (EVar "mapImplBody") (EVar "tailBody"))) (EVar "prog")))
(DTypeSig false "tailBind" (TyFun (TyCon "CBind") (TyCon "CBind")))
(DFunDef false "tailBind" ((PVar "bind")) (EApp (EApp (EVar "mapBindClauses") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EVar "tailBody") (EVar "pats")) (EVar "body"))))) (EVar "bind")))
(DTypeSig false "tailBody" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailBody" ((PVar "pats") (PVar "body")) (EApp (EApp (EVar "tailExpr") (EApp (EVar "isNonEmptyL") (EVar "pats"))) (EVar "body")))
(DTypeSig false "tailExpr" (TyFun (TyCon "Bool") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" (PVar "mode") PWild (PVar "loc")))) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "f"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "args"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EBinOp "&&" (EVar "tl") (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode"))))) (EVar "loc"))))
(DFunDef false "tailExpr" (PWild (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "tailExpr") (EVar "True")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "rhs"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EVar "tailBind")) (EVar "binds"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EVar "CDecision") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "tailArm") (EVar "tl"))) (EVar "arms"))) (EVar "tree")))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "CIf") (EApp (EApp (EVar "tailExpr") (EVar "False")) (EVar "c"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "t"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "stmts"))))
(DFunDef false "tailExpr" ((PVar "tl") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e"))))
(DFunDef false "tailExpr" (PWild (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CRecord" PWild PWild) (PCon "CFieldAccess" PWild PWild PWild PWild) (PCon "CRecordUpdate" PWild PWild PWild) (PCon "CVariantUpdate" PWild PWild PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "e")))
(DTypeSig true "isPartialMode" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "isPartialMode" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "isPartialMode" ((PCon "CallExact")) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallOver" PWild)) (EVar "False"))
(DFunDef false "isPartialMode" ((PCon "CallDynamic")) (EVar "False"))
(DTypeSig false "tailArm" (TyFun (TyCon "Bool") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "tailArm" ((PVar "tl") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuard") (EApp (EVar "tailExpr") (EVar "False")))) (EVar "guards"))) (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "body"))))
(DFunDef false "tailArm" (PWild (PAs "arm" (PCon "CArmAlt" PWild PWild PWild))) (EApp (EApp (EVar "mapArm") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "arm")))
(DTypeSig false "tailStmts" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "CStmt")))))
(DFunDef false "tailStmts" (PWild (PList)) (EListLit))
(DFunDef false "tailStmts" ((PVar "tl") (PList (PCon "CSExpr" (PVar "e")))) (EListLit (EApp (EVar "CSExpr") (EApp (EApp (EVar "tailExpr") (EVar "tl")) (EVar "e")))))
(DFunDef false "tailStmts" ((PVar "tl") (PCons (PVar "st") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "mapStmt") (EApp (EVar "tailExpr") (EVar "False"))) (EVar "st")) (EApp (EApp (EVar "tailStmts") (EVar "tl")) (EVar "rest"))))
