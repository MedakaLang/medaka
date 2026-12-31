# META
source_lines=664
stages=DESUGAR,MARK
# SOURCE
-- The evaluator proper.  A closure holds an expression and an expression applies
-- closures, so application and evaluation are one cycle: what needs neither is in a
-- module below this one.

import eval.abort.{
  currentEvalLoc, currentEvalFile, updateEvalLoc, markTrapSite, runtimePanic
}
import eval.clauses.{
  SitedClause(..), funClauseToClause, orClauses, groupSite, clauseClosure,
  isNullary
}
import eval.dict_params.{
  isInheritedEntry, subClampZero, lookupMethodReqCountOpt
}
import eval.dicts.{
  dictOfRoute, methodAtNarrow, requireMethodRoute, receiverOf, narrowedWord,
  implDictRoutes
}
import eval.dispatch.{
  isClauseGroup, reTag, filterByTag, checkArgTagDecidable, awaitsArgs,
  isLastParamClause, narrowToIface
}
import eval.env.{
  startsWithAt, lookupEnv, lookupEnvOpt, lookupMethod, readCell,
  lookupFrameCell, lookupAtAddr, extendEnv, pushFrame, findCell, evalFileTagName
}
import eval.operators.{
  evalRange, rangeListMk, rangeArrayMk, evalUnopAt, evalUnop, consVal,
  appendVal, evalArith, evalArithAt
}
import eval.patterns.{matchPat}
import eval.records.{
  recordCreateValue, evalRecordUpdate, variantReceiver, evalVariantUpdate,
  evalValueField, evalField
}
import eval.render.{ppValue}
import eval.value.{Value(..), EvalEnv(..)}
import frontend.ast.{
  Loc, Lit(..), Ty(..), Pat(..), Guard(..), Arm(..), DoStmt(..),
  FieldAssign(..), LetBind(..), Expr(..), NameRef(..), Ident(..), Ns(..),
  identModule, Route, isTaggedFixedHead, orCandidates, armHasOr
}
import list.{findMap, last, take}
import support.diag_codes.{DiagCode(..)}
import support.util.{listLen, reverseL, isNonEmptyL}
import types.expr_loc.{noTrapLoc, isNoLoc, exprStartLoc}
import types.route_key.{evDictRoutesIn, evMethodRoutesIn, MethodAnswer}

-- `apply` under another name, for a module that also has the prelude's.
export
applyValue : Value e -> Value e -> <e> Value e
applyValue f x = apply f x

-- Applies [f] to one argument, counting the depth of calls for `evalDepthLimit`.
export
apply : Value e -> Value e -> <e> Value e
apply f x =
  let d = !evalDepthRef + 1
  evalDepthRef := d
  let _ =
    if d > evalDepthLimit then
      runtimePanic
        EStackOverflow
        "recursion too deep: evaluator call depth exceeded \{intToString evalDepthLimit}; try `medaka run --engine=vm` or build a native binary with `medaka build`"
  let r = applyDispatch f x
  evalDepthRef := d - 1
  r

applyDispatch : Value e -> Value e -> <e> Value e
applyDispatch f x = match applyOpt f x
  Some v => v
  None => optionOrElse (_ => refuseSaturated f) (refusingRest f)

refuseSaturated : Value e -> <e> Value e
refuseSaturated f =
  markFunSite f
  runtimePanic ENonexhaustiveMatch "non-exhaustive match"

-- What [f] is after an argument every clause of it refused, when it takes more:
-- a function of the rest that refuses the last one.  A clause is tried when the
-- function has all its arguments, so the miss is not raised before they are.
refusingRest : Value e -> Option (Value e)
refusingRest (VClosure env (_ :: ps@(_ :: _)) body site) =
  Some (VClosure env (refusingLast ps) body site)
refusingRest (VClosureF env (_ :: ps@(_ :: _)) f) =
  Some (VClosureF env (refusingLast ps) f)
refusingRest (VMulti (v :: _)) = refusingRest v
refusingRest (VTypedImpl t key pos seen inner) =
  map (reTag t key pos (seen + 1)) (refusingRest inner)
-- A value with no parameters left, or none written in Medaka.
-- lint-disable-next-line rule-walker-wildcard
refusingRest _ = None

-- As many parameters as [ps], the last one a pattern nothing matches.
refusingLast : List Pat -> List Pat
refusingLast [] = []
refusingLast [_] = [POr []]
refusingLast (_ :: ps) = PWild :: refusingLast ps

export
applyOpt : Value e -> Value e -> <e> Option (Value e)
applyOpt (VClosure env pats body site) arg = applyClosure env pats body site arg
applyOpt (VClosureF env pats f) arg = applyClosureF env pats f arg
applyOpt (VPrim f) arg = Some (f arg)
-- An impl method with no parameters that tag dispatch selected: this application is
-- its one occurrence.
applyOpt (VThunk f) arg = applyOpt (f ()) arg
applyOpt (VTypedImpl t key pos seen inner) arg =
  applyTyped t key pos seen inner arg
applyOpt (VMulti vs) arg =
  let _ = checkArgTagDecidable vs arg in
    match collectPartials [] (filterByTag vs arg) arg
      Some r => Some r
      None => noCandidateMatched vs
applyOpt other _ =
  runtimePanic ENotAFunction ("applied non-function: " ++ ppValue other)

-- Every candidate refused the argument.  The clauses of one user function
-- fall through like a `match` (applyDispatch raises at the function's site);
-- any other dispatch set has no impl for it.
noCandidateMatched : List (Value e) -> Option (Value e)
noCandidateMatched vs
  | isClauseGroup vs = None
  | otherwise = panic "no matching impl for dispatch"

hasFunSite : Value e -> Bool
hasFunSite (VClosure _ _ _ site) = not (isNoLoc site)
hasFunSite _ = False

-- Point the evaluator at the first clause of the function [f] whose clauses all
-- refused an argument, in the file the function was defined in (a cross-module
-- callee's body has already restored the caller's file).
markFunSite : Value e -> <e> Unit
markFunSite (v@(VClosure env _ _ site))
  | hasFunSite v =
    stampDefiningFile env
    currentEvalLoc := site
markFunSite (VMulti (v :: _)) = markFunSite v
markFunSite _ = ()

-- Makes the file a closure's module was loaded from the current one.
stampDefiningFile : EvalEnv (Value e) -> <e> Unit
stampDefiningFile env = match lookupEnvOpt env evalFileTagName
  Some (VString file) => currentEvalFile := file
  _ => ()

-- Applies an impl's method, keeping the wrapper on a partial application so that later
-- arguments reach the same impl.
applyTyped : String ->
  String ->
  List Int ->
  Int ->
  Value e ->
  Value e ->
  <e> Option (Value e)
applyTyped t key pos seen inner arg =
  map (reTag t key pos (seen + 1)) (applyOpt inner arg)

-- A constrained function's occurrence: one dictionary for each route, applied ahead of
-- its arguments.
export
applyDicts : EvalEnv (Value e) -> Value e -> List Route -> <e> Value e
applyDicts env v routes = fold (acc r => apply acc (dictOfRoute env r)) v routes

-- Applies dictionaries that are built already.
export
applyValues : Value e -> List (Value e) -> <e> Value e
applyValues v args = fold apply v args

-- An unlocated library call inherits the caller's site. Returning from a
-- callback must restore its coordinates along with its file, so a later
-- pattern failure cannot inherit the previous callback's last expression.
withCallFile : EvalEnv (Value e) -> (Unit -> <e> Value e) -> <e> Value e
withCallFile env thunk =
  let file = !currentEvalFile
  let loc = !currentEvalLoc
  stampDefiningFile env
  let value = thunk ()
  currentEvalFile := file
  currentEvalLoc := loc
  value

export
applyClosure : EvalEnv (Value e) ->
  List Pat ->
  Expr ->
  Loc ->
  Value e ->
  <e> Option (Value e)
applyClosure _ [] _ _ _ = panic "applied closure with no parameters"
-- A variable parameter needs one cell, without an intermediate bindings list.
applyClosure env [PVar name _ _] body _ arg =
  fallthroughToNone
    (withCallFile env (() => eval (pushFrame env [(name, Ref arg)]) body))
applyClosure env [p] body _ arg = do
  binds <- matchPat p arg
  fallthroughToNone (withCallFile env (() => eval (extendEnv env binds) body))
applyClosure env ((PVar name _ _) :: ps) body site arg =
  Some (VClosure (pushFrame env [(name, Ref arg)]) ps body site)
applyClosure env (p :: ps) body site arg =
  map (binds => VClosure (extendEnv env binds) ps body site) (matchPat p arg)

-- `applyClosure` for a `VClosureF`.
export
applyClosureF : EvalEnv (Value e) ->
  List Pat ->
  (EvalEnv (Value e) -> <e> Value e) ->
  Value e ->
  <e> Option (Value e)
applyClosureF _ [] _ _ = panic "applied closure with no parameters"
applyClosureF env [PVar name _ _] f arg =
  fallthroughToNone
    (withCallFile env (() => f (pushFrame env [(name, Ref arg)])))
applyClosureF env [p] f arg = do
  binds <- matchPat p arg
  fallthroughToNone (withCallFile env (() => f (extendEnv env binds)))
applyClosureF env ((PVar name _ _) :: ps) f arg =
  Some (VClosureF (pushFrame env [(name, Ref arg)]) ps f)
applyClosureF env (p :: ps) f arg =
  map (binds => VClosureF (extendEnv env binds) ps f) (matchPat p arg)

-- `None` when the clause's guards all failed, so that dispatch tries the next clause.
fallthroughToNone : Value e -> Option (Value e)
fallthroughToNone VFallthrough = None
fallthroughToNone v = Some v

collectPartials : List (Value e) ->
  List (Value e) ->
  Value e ->
  <e> Option (Value e)
collectPartials [] [] _ = None
collectPartials [v] [] _ = Some v
collectPartials many [] _ = Some (VMulti (reverseL many))
collectPartials acc (v :: rest) arg = match applyOpt v arg
  None => collectPartials acc rest arg
  Some r =>
    if awaitsArgs r && not (isLastParamClause v) then
      collectPartials (r :: acc) rest arg
    else
      Some r

export
eval : EvalEnv (Value e) -> Expr -> <e> Value e
eval _ (ELit (LInt n)) = VInt n
-- Elaboration turns every `ENumLit` into an `ELit`; an untyped program keeps them.
eval _ (ENumLit n _ _) = VInt n
eval _ (ELit (LFloat f)) = VFloat f
eval _ (ELit (LU64 hi lo)) = VU64 hi lo
eval _ (ELit (LI64 hi lo)) = VI64 hi lo
eval _ (EWideLit hi lo _ _) = VU64 hi lo
eval _ (ELit (LString s)) = VString s
eval _ (ELit (LChar c)) = VChar c
eval _ (ELit (LByte n)) = VInt n
eval _ (ELit (LBool b)) = VBool b
eval _ (ELit LUnit) = VUnit
eval env (EVar x) = if startsWithAt x then VUnit else lookupEnv env x
-- A runtime-catalog reference (`Ident NsValue runtime n`) reads the extern `n`
-- from the runtime frame, the final frame of every module environment, even
-- where a method dispatcher shares its spelling (SHADOW-SEMANTICS L2 rung 5) or
-- a member alias spells it otherwise (rung 3). Where the final frame does not
-- bind `n` (a flattened test environment), and for every other reference, the
-- name is read as written.
eval env (ERef x (Global (i@(Ident NsValue _ n))))
  | identModule i == "runtime" = match env
    EvalEnv _ frames => match last frames
      Some frame => match lookupFrameCell frame n
        Some cell => readCell cell n
        None => lookupEnv env x
      None => lookupEnv env x
eval env (ERef x _) = if startsWithAt x then VUnit else lookupEnv env x
-- No driver runs `annotateProgram`, which makes these nodes, before evaluation: the
-- indexed lookup is no faster here than the scan by name
-- (archive/design/PERF-NOTES.md).
eval env (EVarAt x addr) =
  if startsWithAt x then VUnit else lookupAtAddr env x addr
eval (env@(EvalEnv facts _)) (EMethodAt name _ ev) =
  evalMethodAtEv env name (evMethodRoutesIn facts.pfEvidence ev)

eval (env@(EvalEnv facts _)) (EDictAt name _ ev) =
  applyDicts env (lookupEnv env name) (evDictRoutesIn facts.pfEvidence ev)
eval env (app@(EApp _ _)) = evalApp env app
eval env (ELam pats body) = VClosure env pats body noTrapLoc
eval env (ELet _ True (PVar f _ _) e1 e2) = evalRecLet env f e1 e2
eval env (ELet site _ pat e1 e2) = evalLet site env pat e1 e2
eval env (ELetGroup binds body) = evalLetGroup env binds body
eval env (EMatch scrut arms) = evalMatch noTrapLoc env (eval env scrut) arms
eval env (EIf c t e) = evalIf env (eval env c) t e
eval env (EBinOp op l r _) = evalBinop env op l r
eval env (EInfix op l r) =
  apply (apply (lookupEnv env op) (eval env l)) (eval env r)
eval env (EUnOp op e _) = evalUnop op (eval env e)
eval env (ETuple es) = VTuple (map (eval env) es)
eval env (EListLit es) = VList (map (eval env) es)
eval env (EArrayLit es) = VArray (arrayFromList (map (eval env) es))
eval env (ERecordCreate name _ fields) =
  recordCreateValue name (map (evalFieldAssign env) fields)
eval env (ERecordUpdate base fields _) =
  evalRecordUpdate (eval env base) (map (evalFieldAssign env) fields)
eval env (EVariantUpdate con _ base fields) =
  let receiver = variantReceiver (exprStartLoc base) con (eval env base)
  evalVariantUpdate con receiver (map (evalFieldAssign env) fields)
eval env (EFieldAccess e "value" _) = evalValueField (eval env e)
eval env (EFieldAccess e field _) = evalField (eval env e) field
-- a tagged fixed-width arithmetic operator: typecheck stamped the operand's head,
-- and the `Int` result is reduced modulo 2^n (see `evalArithAt`).
eval env (EAnnot (EBinOp op l r _) (TyCon { tyConName = tag }))
  | isTaggedFixedHead tag =
    let lv = eval env l
    let rv = eval env r
    markTrapSite l
    evalArithAt tag op lv rv
eval env (EAnnot e _) = eval env e
eval env (EHeadAnnot e _) = eval env e
eval env (EBlock stmts) = evalBlock env stmts
-- `EIndex` and `ESlice` have no arm: `desugar` makes them calls of `index` and `slice`.
eval env (ERangeList lo hi incl) =
  evalRange (eval env lo) (eval env hi) incl rangeListMk
eval env (ERangeArray lo hi incl) =
  evalRange (eval env lo) (eval env hi) incl rangeArrayMk
-- A location is recorded for `runtimePanic` before its expression is evaluated.
eval env (ELoc l (EMatch scrut arms)) =
  updateEvalLoc l
  evalMatch l env (eval env scrut) arms
eval env (ELoc l (EUnOp op e _)) = evalUnopAt l op (eval env e)
eval env (ELoc l e) =
  updateEvalLoc l
  eval env e
eval env (EDoOrigin _ e) = eval env e
eval _ _ = panic "eval: unsupported node"

-- An application spine `f a1 … an` evaluates its head and every argument, left
-- to right, before it applies any of them, so a function applied to more
-- arguments than it takes runs its body after all of them, as every engine does.
-- Each application's own start is marked after its operands ran, so a trap raised
-- by a primitive callee (`panic`, an index bound check reached through a prelude
-- impl, whose locations are placeholders) names this call site.
-- A head that names a method or a constrained function is a function of its
-- dictionaries, so its body too runs after the arguments.
evalApp : EvalEnv (Value e) -> Expr -> <e> Value e
evalApp env app
  | namesEvidence app =
    let (hd, nodes) = appSpine app []
    let vs = evalSpineArgs env nodes
    applySpine (eval env hd) nodes vs
evalApp env (app@(EApp hd arg))
  | not (isAppSpine hd) =
    let fv = eval env hd
    let av = eval env arg
    markTrapSite app
    apply fv av
evalApp env app =
  let (hd, nodes) = appSpine app []
  let fv = eval env hd
  applySpine fv nodes (evalSpineArgs env nodes)

-- Whether the head of an application spine is a method or constrained-function
-- occurrence.
namesEvidence : Expr -> Bool
namesEvidence (EApp f _) = namesEvidence f
namesEvidence (EBinOp "|>" _ r _) = namesEvidence r
namesEvidence (ELoc _ e) = namesEvidence e
namesEvidence (EAnnot e _) = namesEvidence e
namesEvidence (EHeadAnnot e _) = namesEvidence e
namesEvidence (EDoOrigin _ e) = namesEvidence e
namesEvidence (EMethodAt _ _ _) = True
namesEvidence (EDictAt _ _ _) = True
namesEvidence _ = False

-- The head of an application spine and its application nodes, innermost first.
-- A spine in head position is part of the spine, through the wrappers the Core IR
-- lowering strips: `(f a) b` and `(f a : T) b` are `f a b`, and `x |> f a` is
-- `f a x`, as `core_ir_lower.lowerBinop` builds it.  A located head's location is
-- current while the head evaluates, as when it was its own node.
appSpine : Expr -> List Expr -> (Expr, List Expr)
appSpine (node@(EApp f _)) acc = appSpine f (node :: acc)
appSpine (EBinOp "|>" l r _) acc = appSpine r (EApp r l :: acc)
appSpine (ELoc l inner) acc
  | isAppSpine inner =
    updateEvalLoc l
    appSpine inner acc
appSpine (EAnnot inner _) acc
  | isAppSpine inner = appSpine inner acc
appSpine (EHeadAnnot inner _) acc
  | isAppSpine inner = appSpine inner acc
appSpine (EDoOrigin _ inner) acc
  | isAppSpine inner = appSpine inner acc
appSpine hd acc = (hd, acc)

-- Whether an expression lowers to an application the Core IR flattens into an
-- enclosing one (`core_ir.mkApp`).
isAppSpine : Expr -> Bool
isAppSpine (EApp _ _) = True
isAppSpine (EBinOp "|>" _ _ _) = True
isAppSpine (ELoc _ e) = isAppSpine e
isAppSpine (EAnnot e _) = isAppSpine e
isAppSpine (EHeadAnnot e _) = isAppSpine e
isAppSpine (EDoOrigin _ e) = isAppSpine e
isAppSpine _ = False

evalSpineArgs : EvalEnv (Value e) -> List Expr -> <e> List (Value e)
evalSpineArgs _ [] = []
evalSpineArgs env ((EApp _ x) :: rest) =
  let v = eval env x
  v :: evalSpineArgs env rest
evalSpineArgs env (_ :: rest) = evalSpineArgs env rest

applySpine : Value e -> List Expr -> List (Value e) -> <e> Value e
applySpine f (node :: nodes) (v :: vs) =
  markTrapSite node
  applySpine (apply f v) nodes vs
applySpine f _ _ = f

evalMethodAtEv : EvalEnv (Value e) -> String -> MethodAnswer -> <e> Value e
evalMethodAtEv env name m =
  evalMethodAt env name m.maIface m.maRoute m.maImplRoutes m.maMethodRoutes

evalMethodAt : EvalEnv (Value e) ->
  String ->
  String ->
  Route ->
  List Route ->
  List Route ->
  <e> Value e
evalMethodAt env name iface route implRoutes methodRoutes =
  let lm = narrowToIface iface (lookupMethod env name)
  let routed = requireMethodRoute name iface route
  let (narrowed, fwdReqs0) = methodAtNarrow env lm routed
  applyMethodDicts env name routed narrowed fwdReqs0 implRoutes methodRoutes

-- Applies a narrowed method to its dictionaries: [methodRoutes] the method-level ones,
-- [implRoutes] and [fwdReqs] those of the impl's `requires`.  `ceval`'s `CMethod` arm
-- calls this too, because the two evaluators must agree on it
-- (docs/spec/DICT-SEMANTICS.md §7).
--
-- A method already narrowed to a value (`def = []`) takes no dictionary, so all are
-- dropped.  One that awaits arguments may still take fewer than the site has, and
-- `lookupMethodReqCountOpt` says how many.
export
applyMethodDicts : EvalEnv (Value e) ->
  String ->
  Route ->
  Value e ->
  List (Value e) ->
  List Route ->
  List Route ->
  <e> Value e
applyMethodDicts env name route narrowed fwdReqs0 implRoutes methodRoutes =
  -- The declared count includes the method-level dictionaries, which [methodRoutes]
  -- supplies, so they are subtracted.  The method is looked up by the candidate's own
  -- key, which names one interface's impl where a route's word may name a head several
  -- interfaces implement.
  let word = narrowedWord env route narrowed
  let reqCount =
    map
      (n => subClampZero n (listLen methodRoutes))
      (lookupMethodReqCountOpt name word)
  let fwdReqs = take (optionOr 0 reqCount) fwdReqs0
  if awaitsArgs narrowed then
    let v1 = applyDicts env narrowed methodRoutes
    if isInheritedEntry name word then
      applyValues v1 [receiverOf env route implRoutes]
    else
      let v2 = applyDicts env v1 (implDictRoutes reqCount implRoutes)
      applyValues v2 fwdReqs
  else
    narrowed

evalFieldAssign : EvalEnv (Value e) -> FieldAssign -> <e> (String, Value e)
evalFieldAssign env (FieldAssign k e) = (k, eval env e)

-- A block's value is that of its last statement.
evalBlock : EvalEnv (Value e) -> List DoStmt -> <e> Value e
evalBlock _ [] = VUnit
evalBlock env [DoExpr e] = eval env e
evalBlock env [DoLet _ _ pat e site] = blockLetLast site env pat e
evalBlock env ((DoExpr e) :: rest) =
  let _ = eval env e
  evalBlock env rest
evalBlock env ((DoLet _ True (PVar f _ _) e _) :: rest) =
  blockRecLet env f e rest
evalBlock env ((DoLet _ _ pat e site) :: rest) = blockLet site env pat e rest
evalBlock env [DoAssign _ e] =
  let _ = eval env e
  VUnit
evalBlock env ((DoAssign x e) :: rest) =
  evalBlock (extendEnv env [(x, eval env e)]) rest
evalBlock _ (_ :: _) = panic "eval: unsupported block statement"

blockLetLast : Loc -> EvalEnv (Value e) -> Pat -> Expr -> <e> Value e
blockLetLast site env pat e = match matchPat pat (eval env e)
  None => letRefuted site
  Some _ => VUnit

-- A `let` pattern that did not match, reported at the `let` keyword [site]
-- (`noTrapLoc` leaves the evaluator where the right-hand side left it).
letRefuted : Loc -> a
letRefuted site =
  updateEvalLoc site
  runtimePanic ELetRefute "let pattern match failed"

blockRecLet : EvalEnv (Value e) -> String -> Expr -> List DoStmt -> <e> Value e
blockRecLet env f e rest = evalBlock (recEnv env f e) rest

blockLet : Loc -> EvalEnv (Value e) -> Pat -> Expr -> List DoStmt -> <e> Value e
blockLet site env pat e rest = match matchPat pat (eval env e)
  None => letRefuted site
  Some binds => evalBlock (extendEnv env binds) rest

evalRecLet : EvalEnv (Value e) -> String -> Expr -> Expr -> <e> Value e
evalRecLet env f e1 e2 = eval (recEnv env f e1) e2

-- [env] with [f] bound to the value of [e], which may read [f].
recEnv : EvalEnv (Value e) -> String -> Expr -> <e> EvalEnv (Value e)
recEnv env f e =
  let cell = Ref VUnit
  let inner = pushFrame env [(f, cell)]
  let v = eval inner e
  cell := v
  inner

evalLet : Loc -> EvalEnv (Value e) -> Pat -> Expr -> Expr -> <e> Value e
evalLet site env pat e1 e2 = match matchPat pat (eval env e1)
  None => letRefuted site
  Some binds => eval (extendEnv env binds) e2

evalLetGroup : EvalEnv (Value e) -> List LetBind -> Expr -> <e> Value e
evalLetGroup env binds body =
  let cells = map letBindCell binds
  let env2 = pushFrame env cells
  installGroup env2 cells binds
  eval env2 body

letBindCell : LetBind -> (String, Ref (Value e))
letBindCell (LetBind name _ _ _) = (name, Ref VUnit)

installGroup : EvalEnv (Value e) ->
  List (String, Ref (Value e)) ->
  List LetBind ->
  <e> Unit
installGroup env cells binds0 = go binds0
  where
    go [] = ()
    go ((LetBind name clauses site _) :: rest) =
      findCell cells name :=
        groupValue env (map (funClauseToClause site) clauses)
      go rest

-- A function's clauses.  Every closure of the group
-- carries the FIRST clause's site, so a partial application that has already
-- dropped clause 1 still reports the function where it starts.
groupValue : EvalEnv (Value e) -> List SitedClause -> <e> Value e
groupValue env clauses = clausesValue env (orClauses clauses)

clausesValue : EvalEnv (Value e) -> List SitedClause -> <e> Value e
clausesValue env [SitedClause pats body site]
  | isNullary pats = eval env body
  | otherwise = VClosure env pats body site
clausesValue env clauses =
  VMulti (map (clauseClosure env (groupSite clauses)) clauses)

-- [site] is the `match` keyword's span (`noTrapLoc` for an unlocated match); the
-- arms' patterns and guards move the evaluator's location, so a fall-through
-- re-points it before raising.
evalMatch : Loc -> EvalEnv (Value e) -> Value e -> List Arm -> <e> Value e
evalMatch site env sv arms0 = go arms0
  where
    go [] =
      updateEvalLoc site
      runtimePanic ENonexhaustiveMatch "non-exhaustive match"
    go ((Arm pat guards body) :: rest)
      | isNonEmptyL guards && armHasOr pat guards =
        evalOrArm site env sv (orCandidates pat) guards body rest
    go ((Arm pat guards body) :: rest) = match matchPat pat sv
      None => go rest
      Some binds => match runGuards (extendEnv env binds) guards
        Some env2 => eval env2 body
        None => go rest

-- A guarded or-pattern arm, one candidate at a time: a guard that fails under
-- one alternative re-tries the next with its own bindings, and only after the
-- last does the match move to the next arm.  An unguarded or-arm needs no
-- re-try: its first matching alternative is `matchPat`'s.
evalOrArm : Loc ->
  EvalEnv (Value e) ->
  Value e ->
  List Pat ->
  List Guard ->
  Expr ->
  List Arm ->
  <e> Value e
evalOrArm site env sv cands0 guards body rest = go cands0
  where
    go [] = evalMatch site env sv rest
    go (pat :: cands) = match matchPat pat sv
      None => go cands
      Some binds => match runGuards (extendEnv env binds) guards
        Some env2 => eval env2 body
        None => go cands

runGuards : EvalEnv (Value e) -> List Guard -> <e> Option (EvalEnv (Value e))
runGuards env [] = Some env
runGuards env ((GBool g) :: qs) = match eval env g
  VBool True => runGuards env qs
  VCon "True" [] => runGuards env qs
  _ => None
runGuards env ((GBind p e) :: qs) =
  let v = eval env e
  -- The guards after a bind run under each alternative that matches, until they pass.
  let under =
    alt =>
      andThen (matchPat alt v) (binds => runGuards (extendEnv env binds) qs)
  findMap under (orCandidates p)

evalIf : EvalEnv (Value e) -> Value e -> Expr -> Expr -> <e> Value e
evalIf env (VBool True) t _ = eval env t
evalIf env (VCon "True" []) t _ = eval env t
evalIf env (VBool False) _ e = eval env e
evalIf env (VCon "False" []) _ e = eval env e
evalIf _ _ _ _ = panic "if condition is not a Bool"

evalBinop : EvalEnv (Value e) -> String -> Expr -> Expr -> <e> Value e
evalBinop env "|>" l r = evalApp env (EApp r l)
evalBinop env ">>" l r = composeFwd (eval env l) (eval env r)
evalBinop env "<<" l r = composeBwd (eval env l) (eval env r)
evalBinop env "&&" l r = evalAnd env (eval env l) r
evalBinop env "||" l r = evalOr env (eval env l) r
evalBinop env "::" l r = consVal (eval env l) (eval env r)
evalBinop env "++" l r = appendVal (eval env l) (eval env r)
evalBinop env op l r =
  let lv = eval env l
  let rv = eval env r
  markTrapSite l
  evalArith op lv rv

composeFwd : Value e -> Value e -> Value e
composeFwd fv gv = VPrim (x => apply gv (apply fv x))

composeBwd : Value e -> Value e -> Value e
composeBwd fv gv = VPrim (x => apply fv (apply gv x))

evalAnd : EvalEnv (Value e) -> Value e -> Expr -> <e> Value e
evalAnd _ (VBool False) _ = VBool False
evalAnd _ (VCon "False" []) _ = VBool False
evalAnd env (VBool True) r = eval env r
evalAnd env (VCon "True" []) r = eval env r
evalAnd _ _ _ = panic "'&&' on non-Bool"

evalOr : EvalEnv (Value e) -> Value e -> Expr -> <e> Value e
evalOr _ (VBool True) _ = VBool True
evalOr _ (VCon "True" []) _ = VBool True
evalOr env (VBool False) r = eval env r
evalOr env (VCon "False" []) r = eval env r
evalOr _ _ _ = panic "'||' on non-Bool"

-- How many calls of `apply` are open.  The evaluator recurses on the host's stack and
-- removes no tail call, so without a bound a deep recursion ends in a signal.  The
-- limit is a little under the depth at which the simplest program crashes `medaka run`
-- (about 28,000 calls on an unoptimised build).  A program with larger frames can
-- crash below it, and the runtime's signal handler (runtime/medaka_rt.c) reports that.
evalDepthRef : Ref Int
evalDepthRef = Ref 0

evalDepthLimit : Int
evalDepthLimit = 25000
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalLoc" false) (mem "currentEvalFile" false) (mem "updateEvalLoc" false) (mem "markTrapSite" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" true) (mem "funClauseToClause" false) (mem "orClauses" false) (mem "groupSite" false) (mem "clauseClosure" false) (mem "isNullary" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "isInheritedEntry" false) (mem "subClampZero" false) (mem "lookupMethodReqCountOpt" false))))
(DUse false (UseGroup ("eval" "dicts") ((mem "dictOfRoute" false) (mem "methodAtNarrow" false) (mem "requireMethodRoute" false) (mem "receiverOf" false) (mem "narrowedWord" false) (mem "implDictRoutes" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "isClauseGroup" false) (mem "reTag" false) (mem "filterByTag" false) (mem "checkArgTagDecidable" false) (mem "awaitsArgs" false) (mem "isLastParamClause" false) (mem "narrowToIface" false))))
(DUse false (UseGroup ("eval" "env") ((mem "startsWithAt" false) (mem "lookupEnv" false) (mem "lookupEnvOpt" false) (mem "lookupMethod" false) (mem "readCell" false) (mem "lookupFrameCell" false) (mem "lookupAtAddr" false) (mem "extendEnv" false) (mem "pushFrame" false) (mem "findCell" false) (mem "evalFileTagName" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "evalRange" false) (mem "rangeListMk" false) (mem "rangeArrayMk" false) (mem "evalUnopAt" false) (mem "evalUnop" false) (mem "consVal" false) (mem "appendVal" false) (mem "evalArith" false) (mem "evalArithAt" false))))
(DUse false (UseGroup ("eval" "patterns") ((mem "matchPat" false))))
(DUse false (UseGroup ("eval" "records") ((mem "recordCreateValue" false) (mem "evalRecordUpdate" false) (mem "variantReceiver" false) (mem "evalVariantUpdate" false) (mem "evalValueField" false) (mem "evalField" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Lit" true) (mem "Ty" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "Expr" true) (mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "Route" false) (mem "isTaggedFixedHead" false) (mem "orCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false) (mem "isNoLoc" false) (mem "exprStartLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "MethodAnswer" false))))
(DTypeSig true "applyValue" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyValue" ((PVar "f") (PVar "x")) (EApp (EApp (EVar "apply") (EVar "f")) (EVar "x")))
(DTypeSig true "apply" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "apply" ((PVar "f") (PVar "x")) (EBlock (DoLet false false (PVar "d") (EBinOp "+" (EUnOp "!" (EVar "evalDepthRef")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "evalDepthRef")) (EVar "d"))) (DoLet false false PWild (EIf (EBinOp ">" (EVar "d") (EVar "evalDepthLimit")) (EApp (EApp (EVar "runtimePanic") (EVar "EStackOverflow")) (EBinOp "++" (EBinOp "++" (ELit (LString "recursion too deep: evaluator call depth exceeded ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "evalDepthLimit")))) (ELit (LString "; try `medaka run --engine=vm` or build a native binary with `medaka build`")))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "applyDispatch") (EVar "f")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "evalDepthRef")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))) (DoExpr (EVar "r"))))
(DTypeSig false "applyDispatch" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyDispatch" ((PVar "f") (PVar "x")) (EMatch (EApp (EApp (EVar "applyOpt") (EVar "f")) (EVar "x")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "refuseSaturated") (EVar "f")))) (EApp (EVar "refusingRest") (EVar "f"))))))
(DTypeSig false "refuseSaturated" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "refuseSaturated" ((PVar "f")) (EBlock (DoExpr (EApp (EVar "markFunSite") (EVar "f"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match"))))))
(DTypeSig false "refusingRest" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "refusingRest" ((PCon "VClosure" (PVar "env") (PCons PWild (PAs "ps" (PCons PWild PWild))) (PVar "body") (PVar "site"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EApp (EVar "refusingLast") (EVar "ps"))) (EVar "body")) (EVar "site"))))
(DFunDef false "refusingRest" ((PCon "VClosureF" (PVar "env") (PCons PWild (PAs "ps" (PCons PWild PWild))) (PVar "f"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EApp (EVar "refusingLast") (EVar "ps"))) (EVar "f"))))
(DFunDef false "refusingRest" ((PCon "VMulti" (PCons (PVar "v") PWild))) (EApp (EVar "refusingRest") (EVar "v")))
(DFunDef false "refusingRest" ((PCon "VTypedImpl" (PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner"))) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "reTag") (EVar "t")) (EVar "key")) (EVar "pos")) (EBinOp "+" (EVar "seen") (ELit (LInt 1))))) (EApp (EVar "refusingRest") (EVar "inner"))))
(DFunDef false "refusingRest" (PWild) (EVar "None"))
(DTypeSig false "refusingLast" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "refusingLast" ((PList)) (EListLit))
(DFunDef false "refusingLast" ((PList PWild)) (EListLit (EApp (EVar "POr") (EListLit))))
(DFunDef false "refusingLast" ((PCons PWild (PVar "ps"))) (EBinOp "::" (EVar "PWild") (EApp (EVar "refusingLast") (EVar "ps"))))
(DTypeSig true "applyOpt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyOpt" ((PCon "VClosure" (PVar "env") (PVar "pats") (PVar "body") (PVar "site")) (PVar "arg")) (EApp (EApp (EApp (EApp (EApp (EVar "applyClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VClosureF" (PVar "env") (PVar "pats") (PVar "f")) (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "applyClosureF") (EVar "env")) (EVar "pats")) (EVar "f")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VPrim" (PVar "f")) (PVar "arg")) (EApp (EVar "Some") (EApp (EVar "f") (EVar "arg"))))
(DFunDef false "applyOpt" ((PCon "VThunk" (PVar "f")) (PVar "arg")) (EApp (EApp (EVar "applyOpt") (EApp (EVar "f") (ELit LUnit))) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VTypedImpl" (PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner")) (PVar "arg")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyTyped") (EVar "t")) (EVar "key")) (EVar "pos")) (EVar "seen")) (EVar "inner")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VMulti" (PVar "vs")) (PVar "arg")) (ELet false PWild (EApp (EApp (EVar "checkArgTagDecidable") (EVar "vs")) (EVar "arg")) (EMatch (EApp (EApp (EApp (EVar "collectPartials") (EListLit)) (EApp (EApp (EVar "filterByTag") (EVar "vs")) (EVar "arg"))) (EVar "arg")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "noCandidateMatched") (EVar "vs"))))))
(DFunDef false "applyOpt" ((PVar "other") PWild) (EApp (EApp (EVar "runtimePanic") (EVar "ENotAFunction")) (EBinOp "++" (ELit (LString "applied non-function: ")) (EApp (EVar "ppValue") (EVar "other")))))
(DTypeSig false "noCandidateMatched" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "noCandidateMatched" ((PVar "vs")) (EIf (EApp (EVar "isClauseGroup") (EVar "vs")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "no matching impl for dispatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hasFunSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "hasFunSite" ((PCon "VClosure" PWild PWild PWild (PVar "site"))) (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "site"))))
(DFunDef false "hasFunSite" (PWild) (EVar "False"))
(DTypeSig false "markFunSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "markFunSite" ((PAs "v" (PCon "VClosure" (PVar "env") PWild PWild (PVar "site")))) (EIf (EApp (EVar "hasFunSite") (EVar "v")) (EBlock (DoExpr (EApp (EVar "stampDefiningFile") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "site")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "markFunSite" ((PCon "VMulti" (PCons (PVar "v") PWild))) (EApp (EVar "markFunSite") (EVar "v")))
(DFunDef false "markFunSite" (PWild) (ELit LUnit))
(DTypeSig false "stampDefiningFile" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "stampDefiningFile" ((PVar "env")) (EMatch (EApp (EApp (EVar "lookupEnvOpt") (EVar "env")) (EVar "evalFileTagName")) (arm (PCon "Some" (PCon "VString" (PVar "file"))) () (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "file"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "applyTyped" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "applyTyped" ((PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner") (PVar "arg")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EVar "reTag") (EVar "t")) (EVar "key")) (EVar "pos")) (EBinOp "+" (EVar "seen") (ELit (LInt 1))))) (EApp (EApp (EVar "applyOpt") (EVar "inner")) (EVar "arg"))))
(DTypeSig true "applyDicts" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyDicts" ((PVar "env") (PVar "v") (PVar "routes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "r")) (EApp (EApp (EVar "apply") (EVar "acc")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "r"))))) (EVar "v")) (EVar "routes")))
(DTypeSig true "applyValues" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyValues" ((PVar "v") (PVar "args")) (EApp (EApp (EApp (EVar "fold") (EVar "apply")) (EVar "v")) (EVar "args")))
(DTypeSig false "withCallFile" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "withCallFile" ((PVar "env") (PVar "thunk")) (EBlock (DoLet false false (PVar "file") (EUnOp "!" (EVar "currentEvalFile"))) (DoLet false false (PVar "loc") (EUnOp "!" (EVar "currentEvalLoc"))) (DoExpr (EApp (EVar "stampDefiningFile") (EVar "env"))) (DoLet false false (PVar "value") (EApp (EVar "thunk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "file"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "loc"))) (DoExpr (EVar "value"))))
(DTypeSig true "applyClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "applyClosure" (PWild (PList) PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "applied closure with no parameters"))))
(DFunDef false "applyClosure" ((PVar "env") (PList (PCon "PVar" (PVar "name") PWild PWild)) (PVar "body") PWild (PVar "arg")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EApp (EVar "eval") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "body"))))))
(DFunDef false "applyClosure" ((PVar "env") (PList (PVar "p")) (PVar "body") PWild (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))) (ELam ((PVar "binds")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EApp (EVar "eval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "body"))))))))
(DFunDef false "applyClosure" ((PVar "env") (PCons (PCon "PVar" (PVar "name") PWild PWild) (PVar "ps")) (PVar "body") (PVar "site") (PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "VClosure") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "ps")) (EVar "body")) (EVar "site"))))
(DFunDef false "applyClosure" ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "body") (PVar "site") (PVar "arg")) (EApp (EApp (EVar "map") (ELam ((PVar "binds")) (EApp (EApp (EApp (EApp (EVar "VClosure") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "ps")) (EVar "body")) (EVar "site")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))))
(DTypeSig true "applyClosureF" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "applyClosureF" (PWild (PList) PWild PWild) (EApp (EVar "panic") (ELit (LString "applied closure with no parameters"))))
(DFunDef false "applyClosureF" ((PVar "env") (PList (PCon "PVar" (PVar "name") PWild PWild)) (PVar "f") (PVar "arg")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg"))))))))))
(DFunDef false "applyClosureF" ((PVar "env") (PList (PVar "p")) (PVar "f") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))) (ELam ((PVar "binds")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds")))))))))
(DFunDef false "applyClosureF" ((PVar "env") (PCons (PCon "PVar" (PVar "name") PWild PWild) (PVar "ps")) (PVar "f") (PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VClosureF") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "ps")) (EVar "f"))))
(DFunDef false "applyClosureF" ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "f") (PVar "arg")) (EApp (EApp (EVar "map") (ELam ((PVar "binds")) (EApp (EApp (EApp (EVar "VClosureF") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "ps")) (EVar "f")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))))
(DTypeSig false "fallthroughToNone" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fallthroughToNone" ((PCon "VFallthrough")) (EVar "None"))
(DFunDef false "fallthroughToNone" ((PVar "v")) (EApp (EVar "Some") (EVar "v")))
(DTypeSig false "collectPartials" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "collectPartials" ((PList) (PList) PWild) (EVar "None"))
(DFunDef false "collectPartials" ((PList (PVar "v")) (PList) PWild) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "collectPartials" ((PVar "many") (PList) PWild) (EApp (EVar "Some") (EApp (EVar "VMulti") (EApp (EVar "reverseL") (EVar "many")))))
(DFunDef false "collectPartials" ((PVar "acc") (PCons (PVar "v") (PVar "rest")) (PVar "arg")) (EMatch (EApp (EApp (EVar "applyOpt") (EVar "v")) (EVar "arg")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collectPartials") (EVar "acc")) (EVar "rest")) (EVar "arg"))) (arm (PCon "Some" (PVar "r")) () (EIf (EBinOp "&&" (EApp (EVar "awaitsArgs") (EVar "r")) (EApp (EVar "not") (EApp (EVar "isLastParamClause") (EVar "v")))) (EApp (EApp (EApp (EVar "collectPartials") (EBinOp "::" (EVar "r") (EVar "acc"))) (EVar "rest")) (EVar "arg")) (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig true "eval" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LInt" (PVar "n")))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "VFloat") (EVar "f")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LU64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LI64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "VChar") (EVar "c")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LBool" (PVar "b")))) (EApp (EVar "VBool") (EVar "b")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LUnit"))) (EVar "VUnit"))
(DFunDef false "eval" ((PVar "env") (PCon "EVar" (PVar "x"))) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "eval" ((PVar "env") (PCon "ERef" (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "n")))))) (EIf (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EMatch (EVar "env") (arm (PCon "EvalEnv" PWild (PVar "frames")) () (EMatch (EApp (EVar "last") (EVar "frames")) (arm (PCon "Some" (PVar "frame")) () (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "n")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "n"))) (arm (PCon "None") () (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))) (arm (PCon "None") () (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "eval" ((PVar "env") (PCon "ERef" (PVar "x") PWild)) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "eval" ((PVar "env") (PCon "EVarAt" (PVar "x") (PVar "addr"))) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EApp (EVar "lookupAtAddr") (EVar "env")) (EVar "x")) (EVar "addr"))))
(DFunDef false "eval" ((PAs "env" (PCon "EvalEnv" (PVar "facts") PWild)) (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "evalMethodAtEv") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "evMethodRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "eval" ((PAs "env" (PCon "EvalEnv" (PVar "facts") PWild)) (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name"))) (EApp (EApp (EVar "evDictRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "eval" ((PVar "env") (PAs "app" (PCon "EApp" PWild PWild))) (EApp (EApp (EVar "evalApp") (EVar "env")) (EVar "app")))
(DFunDef false "eval" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "noTrapLoc")))
(DFunDef false "eval" ((PVar "env") (PCon "ELet" PWild (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "evalRecLet") (EVar "env")) (EVar "f")) (EVar "e1")) (EVar "e2")))
(DFunDef false "eval" ((PVar "env") (PCon "ELet" (PVar "site") PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "evalLet") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "eval" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "evalLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "eval" ((PVar "env") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "noTrapLoc")) (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "eval" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "evalIf") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "c"))) (EVar "t")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild)) (EApp (EApp (EApp (EApp (EVar "evalBinop") (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "eval" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "apply") (EApp (EApp (EVar "apply") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "op"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l")))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "eval" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EApp (EApp (EVar "evalUnop") (EVar "op")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EVar "VTuple") (EApp (EApp (EVar "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es"))))
(DFunDef false "eval" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EVar "VList") (EApp (EApp (EVar "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es"))))
(DFunDef false "eval" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es")))))
(DFunDef false "eval" ((PVar "env") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fields"))) (EApp (EApp (EVar "recordCreateValue") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))
(DFunDef false "eval" ((PVar "env") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") PWild)) (EApp (EApp (EVar "evalRecordUpdate") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))
(DFunDef false "eval" ((PVar "env") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "variantReceiver") (EApp (EVar "exprStartLoc") (EVar "base"))) (EVar "con")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "evalVariantUpdate") (EVar "con")) (EVar "receiver")) (EApp (EApp (EVar "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))))
(DFunDef false "eval" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PLit (LString "value")) PWild)) (EApp (EVar "evalValueField") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PVar "field") PWild)) (EApp (EApp (EVar "evalField") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (EVar "field")))
(DFunDef false "eval" ((PVar "env") (PCon "EAnnot" (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PRec "TyCon" ((rf "tyConName" (PVar "tag"))) false))) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EBlock (DoLet false false (PVar "lv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalArithAt") (EVar "tag")) (EVar "op")) (EVar "lv")) (EVar "rv")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "eval" ((PVar "env") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "evalBlock") (EVar "env")) (EVar "stmts")))
(DFunDef false "eval" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeListMk")))
(DFunDef false "eval" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeArrayMk")))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PCon "EMatch" (PVar "scrut") (PVar "arms")))) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "l")) (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PCon "EUnOp" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EApp (EVar "evalUnopAt") (EVar "l")) (EVar "op")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))))
(DFunDef false "eval" ((PVar "env") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" (PWild PWild) (EApp (EVar "panic") (ELit (LString "eval: unsupported node"))))
(DTypeSig false "evalApp" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalApp" ((PVar "env") (PVar "app")) (EIf (EApp (EVar "namesEvidence") (EVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "nodes")) (EApp (EApp (EVar "appSpine") (EVar "app")) (EListLit))) (DoLet false false (PVar "vs") (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "nodes"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (EVar "nodes")) (EVar "vs")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "evalApp" ((PVar "env") (PAs "app" (PCon "EApp" (PVar "hd") (PVar "arg")))) (EIf (EApp (EVar "not") (EApp (EVar "isAppSpine") (EVar "hd"))) (EBlock (DoLet false false (PVar "fv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "av") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "arg"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "app"))) (DoExpr (EApp (EApp (EVar "apply") (EVar "fv")) (EVar "av")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "evalApp" ((PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "nodes")) (EApp (EApp (EVar "appSpine") (EVar "app")) (EListLit))) (DoLet false false (PVar "fv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EVar "fv")) (EVar "nodes")) (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "nodes"))))))
(DTypeSig false "namesEvidence" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "namesEvidence" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "namesEvidence") (EVar "f")))
(DFunDef false "namesEvidence" ((PCon "EBinOp" (PLit (LString "|>")) PWild (PVar "r") PWild)) (EApp (EVar "namesEvidence") (EVar "r")))
(DFunDef false "namesEvidence" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesEvidence" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesEvidence" (PWild) (EVar "False"))
(DTypeSig false "appSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpine" ((PAs "node" (PCon "EApp" (PVar "f") PWild)) (PVar "acc")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EBinOp "::" (EVar "node") (EVar "acc"))))
(DFunDef false "appSpine" ((PCon "EBinOp" (PLit (LString "|>")) (PVar "l") (PVar "r") PWild) (PVar "acc")) (EApp (EApp (EVar "appSpine") (EVar "r")) (EBinOp "::" (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l")) (EVar "acc"))))
(DFunDef false "appSpine" ((PCon "ELoc" (PVar "l") (PVar "inner")) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EAnnot" (PVar "inner") PWild) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EHeadAnnot" (PVar "inner") PWild) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EDoOrigin" PWild (PVar "inner")) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PVar "hd") (PVar "acc")) (ETuple (EVar "hd") (EVar "acc")))
(DTypeSig false "isAppSpine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isAppSpine" ((PCon "EApp" PWild PWild)) (EVar "True"))
(DFunDef false "isAppSpine" ((PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "isAppSpine" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" (PWild) (EVar "False"))
(DTypeSig false "evalSpineArgs" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalSpineArgs" (PWild (PList)) (EListLit))
(DFunDef false "evalSpineArgs" ((PVar "env") (PCons (PCon "EApp" PWild (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "rest"))))))
(DFunDef false "evalSpineArgs" ((PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "rest")))
(DTypeSig false "applySpine" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applySpine" ((PVar "f") (PCons (PVar "node") (PVar "nodes")) (PCons (PVar "v") (PVar "vs"))) (EBlock (DoExpr (EApp (EVar "markTrapSite") (EVar "node"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EApp (EApp (EVar "apply") (EVar "f")) (EVar "v"))) (EVar "nodes")) (EVar "vs")))))
(DFunDef false "applySpine" ((PVar "f") PWild PWild) (EVar "f"))
(DTypeSig false "evalMethodAtEv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodAnswer") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalMethodAtEv" ((PVar "env") (PVar "name") (PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalMethodAt") (EVar "env")) (EVar "name")) (EFieldAccess (EVar "m") "maIface")) (EFieldAccess (EVar "m") "maRoute")) (EFieldAccess (EVar "m") "maImplRoutes")) (EFieldAccess (EVar "m") "maMethodRoutes")))
(DTypeSig false "evalMethodAt" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalMethodAt" ((PVar "env") (PVar "name") (PVar "iface") (PVar "route") (PVar "implRoutes") (PVar "methodRoutes")) (EBlock (DoLet false false (PVar "lm") (EApp (EApp (EVar "narrowToIface") (EVar "iface")) (EApp (EApp (EVar "lookupMethod") (EVar "env")) (EVar "name")))) (DoLet false false (PVar "routed") (EApp (EApp (EApp (EVar "requireMethodRoute") (EVar "name")) (EVar "iface")) (EVar "route"))) (DoLet false false (PTuple (PVar "narrowed") (PVar "fwdReqs0")) (EApp (EApp (EApp (EVar "methodAtNarrow") (EVar "env")) (EVar "lm")) (EVar "routed"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyMethodDicts") (EVar "env")) (EVar "name")) (EVar "routed")) (EVar "narrowed")) (EVar "fwdReqs0")) (EVar "implRoutes")) (EVar "methodRoutes")))))
(DTypeSig true "applyMethodDicts" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "applyMethodDicts" ((PVar "env") (PVar "name") (PVar "route") (PVar "narrowed") (PVar "fwdReqs0") (PVar "implRoutes") (PVar "methodRoutes")) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EApp (EVar "narrowedWord") (EVar "env")) (EVar "route")) (EVar "narrowed"))) (DoLet false false (PVar "reqCount") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "subClampZero") (EVar "n")) (EApp (EVar "listLen") (EVar "methodRoutes"))))) (EApp (EApp (EVar "lookupMethodReqCountOpt") (EVar "name")) (EVar "word")))) (DoLet false false (PVar "fwdReqs") (EApp (EApp (EVar "take") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "reqCount"))) (EVar "fwdReqs0"))) (DoExpr (EIf (EApp (EVar "awaitsArgs") (EVar "narrowed")) (EBlock (DoLet false false (PVar "v1") (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EVar "narrowed")) (EVar "methodRoutes"))) (DoExpr (EIf (EApp (EApp (EVar "isInheritedEntry") (EVar "name")) (EVar "word")) (EApp (EApp (EVar "applyValues") (EVar "v1")) (EListLit (EApp (EApp (EApp (EVar "receiverOf") (EVar "env")) (EVar "route")) (EVar "implRoutes")))) (EBlock (DoLet false false (PVar "v2") (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EVar "v1")) (EApp (EApp (EVar "implDictRoutes") (EVar "reqCount")) (EVar "implRoutes")))) (DoExpr (EApp (EApp (EVar "applyValues") (EVar "v2")) (EVar "fwdReqs"))))))) (EVar "narrowed")))))
(DTypeSig false "evalFieldAssign" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "FieldAssign") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalFieldAssign" ((PVar "env") (PCon "FieldAssign" (PVar "k") (PVar "e"))) (ETuple (EVar "k") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DTypeSig false "evalBlock" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalBlock" (PWild (PList)) (EVar "VUnit"))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") (PVar "site")))) (EApp (EApp (EApp (EApp (EVar "blockLetLast") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "evalBlock") (EVar "env")) (EVar "rest")))))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e") PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "f")) (EVar "e")) (EVar "rest")))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EVar "blockLet") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e")) (EVar "rest")))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoAssign" PWild (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "evalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EListLit (ETuple (EVar "x") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))))) (EVar "rest")))
(DFunDef false "evalBlock" (PWild (PCons PWild PWild)) (EApp (EVar "panic") (ELit (LString "eval: unsupported block statement"))))
(DTypeSig false "blockLetLast" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "blockLetLast" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" PWild) () (EVar "VUnit"))))
(DTypeSig false "letRefuted" (TyFun (TyCon "Loc") (TyVar "a")))
(DFunDef false "letRefuted" ((PVar "site")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ELetRefute")) (ELit (LString "let pattern match failed"))))))
(DTypeSig false "blockRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "f") (PVar "e") (PVar "rest")) (EApp (EApp (EVar "evalBlock") (EApp (EApp (EApp (EVar "recEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "blockLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "blockLet" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e") (PVar "rest")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "evalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "rest")))))
(DTypeSig false "evalRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalRecLet" ((PVar "env") (PVar "f") (PVar "e1") (PVar "e2")) (EApp (EApp (EVar "eval") (EApp (EApp (EApp (EVar "recEnv") (EVar "env")) (EVar "f")) (EVar "e1"))) (EVar "e2")))
(DTypeSig false "recEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "recEnv" ((PVar "env") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "inner")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EVar "inner"))))
(DTypeSig false "evalLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalLet" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e1"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "eval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "e2")))))
(DTypeSig false "evalLetGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EVar "map") (EVar "letBindCell")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "installGroup") (EVar "env2")) (EVar "cells")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body")))))
(DTypeSig false "letBindCell" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "letBindCell" ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "VUnit"))))
(DTypeSig false "installGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "installGroup" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name"))) (EApp (EApp (EVar "groupValue") (EVar "env")) (EApp (EApp (EVar "map") (EApp (EVar "funClauseToClause") (EVar "site"))) (EVar "clauses"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "groupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "groupValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "clausesValue") (EVar "env")) (EApp (EVar "orClauses") (EVar "clauses"))))
(DTypeSig false "clausesValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "clausesValue" ((PVar "env") (PList (PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "clausesValue" ((PVar "env") (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EVar "map") (EApp (EApp (EVar "clauseClosure") (EVar "env")) (EApp (EVar "groupSite") (EVar "clauses")))) (EVar "clauses"))))
(DTypeSig false "evalMatch" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalMatch" ((PVar "site") (PVar "env") (PVar "sv") (PVar "arms0")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match")))))) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "guards")) (EApp (EApp (EVar "armHasOr") (EVar "pat")) (EVar "guards"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalOrArm") (EVar "site")) (EVar "env")) (EVar "sv")) (EApp (EVar "orCandidates") (EVar "pat"))) (EVar "guards")) (EVar "body")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "arms0"))))
(DTypeSig false "evalOrArm" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "evalOrArm" ((PVar "site") (PVar "env") (PVar "sv") (PVar "cands0") (PVar "guards") (PVar "body") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "site")) (EVar "env")) (EVar "sv")) (EVar "rest"))) (clause ((PCons (PVar "pat") (PVar "cands"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "cands"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "cands"))))))))) (EApp (EVar "go") (EVar "cands0"))))
(DTypeSig false "runGuards" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "runGuards" ((PVar "env") (PList)) (EApp (EVar "Some") (EVar "env")))
(DFunDef false "runGuards" ((PVar "env") (PCons (PCon "GBool" (PVar "g")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "eval") (EVar "env")) (EVar "g")) (arm (PCon "VBool" (PCon "True")) () (EApp (EApp (EVar "runGuards") (EVar "env")) (EVar "qs"))) (arm (PCon "VCon" (PLit (LString "True")) (PList)) () (EApp (EApp (EVar "runGuards") (EVar "env")) (EVar "qs"))) (arm PWild () (EVar "None"))))
(DFunDef false "runGuards" ((PVar "env") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "qs"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "under") (ELam ((PVar "alt")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "matchPat") (EVar "alt")) (EVar "v"))) (ELam ((PVar "binds")) (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "qs")))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "under")) (EApp (EVar "orCandidates") (EVar "p"))))))
(DTypeSig false "evalIf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalIf" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "t") PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "t")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "t") PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "t")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VBool" (PCon "False")) PWild (PVar "e")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) PWild (PVar "e")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalIf" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "if condition is not a Bool"))))
(DTypeSig false "evalBinop" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "|>")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "evalApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString ">>")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "composeFwd") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "<<")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "composeBwd") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "&&")) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "evalAnd") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EVar "r")))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "||")) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "evalOr") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EVar "r")))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "::")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "consVal") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "++")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "appendVal") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "lv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "lv")) (EVar "rv")))))
(DTypeSig false "composeFwd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "composeFwd" ((PVar "fv") (PVar "gv")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EVar "apply") (EVar "gv")) (EApp (EApp (EVar "apply") (EVar "fv")) (EVar "x"))))))
(DTypeSig false "composeBwd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "composeBwd" ((PVar "fv") (PVar "gv")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EVar "apply") (EVar "fv")) (EApp (EApp (EVar "apply") (EVar "gv")) (EVar "x"))))))
(DTypeSig false "evalAnd" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalAnd" (PWild (PCon "VBool" (PCon "False")) PWild) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "evalAnd" (PWild (PCon "VCon" (PLit (LString "False")) (PList)) PWild) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "evalAnd" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalAnd" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalAnd" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "'&&' on non-Bool"))))
(DTypeSig false "evalOr" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalOr" (PWild (PCon "VBool" (PCon "True")) PWild) (EApp (EVar "VBool") (EVar "True")))
(DFunDef false "evalOr" (PWild (PCon "VCon" (PLit (LString "True")) (PList)) PWild) (EApp (EVar "VBool") (EVar "True")))
(DFunDef false "evalOr" ((PVar "env") (PCon "VBool" (PCon "False")) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalOr" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalOr" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "'||' on non-Bool"))))
(DTypeSig false "evalDepthRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "evalDepthRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "evalDepthLimit" (TyCon "Int"))
(DFunDef false "evalDepthLimit" () (ELit (LInt 25000)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "currentEvalLoc" false) (mem "currentEvalFile" false) (mem "updateEvalLoc" false) (mem "markTrapSite" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "clauses") ((mem "SitedClause" true) (mem "funClauseToClause" false) (mem "orClauses" false) (mem "groupSite" false) (mem "clauseClosure" false) (mem "isNullary" false))))
(DUse false (UseGroup ("eval" "dict_params") ((mem "isInheritedEntry" false) (mem "subClampZero" false) (mem "lookupMethodReqCountOpt" false))))
(DUse false (UseGroup ("eval" "dicts") ((mem "dictOfRoute" false) (mem "methodAtNarrow" false) (mem "requireMethodRoute" false) (mem "receiverOf" false) (mem "narrowedWord" false) (mem "implDictRoutes" false))))
(DUse false (UseGroup ("eval" "dispatch") ((mem "isClauseGroup" false) (mem "reTag" false) (mem "filterByTag" false) (mem "checkArgTagDecidable" false) (mem "awaitsArgs" false) (mem "isLastParamClause" false) (mem "narrowToIface" false))))
(DUse false (UseGroup ("eval" "env") ((mem "startsWithAt" false) (mem "lookupEnv" false) (mem "lookupEnvOpt" false) (mem "lookupMethod" false) (mem "readCell" false) (mem "lookupFrameCell" false) (mem "lookupAtAddr" false) (mem "extendEnv" false) (mem "pushFrame" false) (mem "findCell" false) (mem "evalFileTagName" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "evalRange" false) (mem "rangeListMk" false) (mem "rangeArrayMk" false) (mem "evalUnopAt" false) (mem "evalUnop" false) (mem "consVal" false) (mem "appendVal" false) (mem "evalArith" false) (mem "evalArithAt" false))))
(DUse false (UseGroup ("eval" "patterns") ((mem "matchPat" false))))
(DUse false (UseGroup ("eval" "records") ((mem "recordCreateValue" false) (mem "evalRecordUpdate" false) (mem "variantReceiver" false) (mem "evalVariantUpdate" false) (mem "evalValueField" false) (mem "evalField" false))))
(DUse false (UseGroup ("eval" "render") ((mem "ppValue" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "EvalEnv" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "Lit" true) (mem "Ty" true) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "FieldAssign" true) (mem "LetBind" true) (mem "Expr" true) (mem "NameRef" true) (mem "Ident" true) (mem "Ns" true) (mem "identModule" false) (mem "Route" false) (mem "isTaggedFixedHead" false) (mem "orCandidates" false) (mem "armHasOr" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "noTrapLoc" false) (mem "isNoLoc" false) (mem "exprStartLoc" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "evDictRoutesIn" false) (mem "evMethodRoutesIn" false) (mem "MethodAnswer" false))))
(DTypeSig true "applyValue" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyValue" ((PVar "f") (PVar "x")) (EApp (EApp (EVar "apply") (EVar "f")) (EVar "x")))
(DTypeSig true "apply" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "apply" ((PVar "f") (PVar "x")) (EBlock (DoLet false false (PVar "d") (EBinOp "+" (EUnOp "!" (EVar "evalDepthRef")) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "evalDepthRef")) (EVar "d"))) (DoLet false false PWild (EIf (EBinOp ">" (EVar "d") (EVar "evalDepthLimit")) (EApp (EApp (EVar "runtimePanic") (EVar "EStackOverflow")) (EBinOp "++" (EBinOp "++" (ELit (LString "recursion too deep: evaluator call depth exceeded ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "evalDepthLimit")))) (ELit (LString "; try `medaka run --engine=vm` or build a native binary with `medaka build`")))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "applyDispatch") (EVar "f")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "evalDepthRef")) (EBinOp "-" (EVar "d") (ELit (LInt 1))))) (DoExpr (EVar "r"))))
(DTypeSig false "applyDispatch" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyDispatch" ((PVar "f") (PVar "x")) (EMatch (EApp (EApp (EVar "applyOpt") (EVar "f")) (EVar "x")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "refuseSaturated") (EVar "f")))) (EApp (EVar "refusingRest") (EVar "f"))))))
(DTypeSig false "refuseSaturated" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "refuseSaturated" ((PVar "f")) (EBlock (DoExpr (EApp (EVar "markFunSite") (EVar "f"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match"))))))
(DTypeSig false "refusingRest" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "refusingRest" ((PCon "VClosure" (PVar "env") (PCons PWild (PAs "ps" (PCons PWild PWild))) (PVar "body") (PVar "site"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EApp (EVar "refusingLast") (EVar "ps"))) (EVar "body")) (EVar "site"))))
(DFunDef false "refusingRest" ((PCon "VClosureF" (PVar "env") (PCons PWild (PAs "ps" (PCons PWild PWild))) (PVar "f"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VClosureF") (EVar "env")) (EApp (EVar "refusingLast") (EVar "ps"))) (EVar "f"))))
(DFunDef false "refusingRest" ((PCon "VMulti" (PCons (PVar "v") PWild))) (EApp (EVar "refusingRest") (EVar "v")))
(DFunDef false "refusingRest" ((PCon "VTypedImpl" (PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner"))) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "reTag") (EVar "t")) (EVar "key")) (EVar "pos")) (EBinOp "+" (EVar "seen") (ELit (LInt 1))))) (EApp (EVar "refusingRest") (EVar "inner"))))
(DFunDef false "refusingRest" (PWild) (EVar "None"))
(DTypeSig false "refusingLast" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "refusingLast" ((PList)) (EListLit))
(DFunDef false "refusingLast" ((PList PWild)) (EListLit (EApp (EVar "POr") (EListLit))))
(DFunDef false "refusingLast" ((PCons PWild (PVar "ps"))) (EBinOp "::" (EVar "PWild") (EApp (EVar "refusingLast") (EVar "ps"))))
(DTypeSig true "applyOpt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyOpt" ((PCon "VClosure" (PVar "env") (PVar "pats") (PVar "body") (PVar "site")) (PVar "arg")) (EApp (EApp (EApp (EApp (EApp (EVar "applyClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VClosureF" (PVar "env") (PVar "pats") (PVar "f")) (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "applyClosureF") (EVar "env")) (EVar "pats")) (EVar "f")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VPrim" (PVar "f")) (PVar "arg")) (EApp (EVar "Some") (EApp (EVar "f") (EVar "arg"))))
(DFunDef false "applyOpt" ((PCon "VThunk" (PVar "f")) (PVar "arg")) (EApp (EApp (EVar "applyOpt") (EApp (EVar "f") (ELit LUnit))) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VTypedImpl" (PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner")) (PVar "arg")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyTyped") (EVar "t")) (EVar "key")) (EVar "pos")) (EVar "seen")) (EVar "inner")) (EVar "arg")))
(DFunDef false "applyOpt" ((PCon "VMulti" (PVar "vs")) (PVar "arg")) (ELet false PWild (EApp (EApp (EVar "checkArgTagDecidable") (EVar "vs")) (EVar "arg")) (EMatch (EApp (EApp (EApp (EVar "collectPartials") (EListLit)) (EApp (EApp (EVar "filterByTag") (EVar "vs")) (EVar "arg"))) (EVar "arg")) (arm (PCon "Some" (PVar "r")) () (EApp (EVar "Some") (EVar "r"))) (arm (PCon "None") () (EApp (EVar "noCandidateMatched") (EVar "vs"))))))
(DFunDef false "applyOpt" ((PVar "other") PWild) (EApp (EApp (EVar "runtimePanic") (EVar "ENotAFunction")) (EBinOp "++" (ELit (LString "applied non-function: ")) (EApp (EVar "ppValue") (EVar "other")))))
(DTypeSig false "noCandidateMatched" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "noCandidateMatched" ((PVar "vs")) (EIf (EApp (EVar "isClauseGroup") (EVar "vs")) (EVar "None") (EIf (EVar "otherwise") (EApp (EVar "panic") (ELit (LString "no matching impl for dispatch"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hasFunSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "hasFunSite" ((PCon "VClosure" PWild PWild PWild (PVar "site"))) (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "site"))))
(DFunDef false "hasFunSite" (PWild) (EVar "False"))
(DTypeSig false "markFunSite" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "markFunSite" ((PAs "v" (PCon "VClosure" (PVar "env") PWild PWild (PVar "site")))) (EIf (EApp (EVar "hasFunSite") (EVar "v")) (EBlock (DoExpr (EApp (EVar "stampDefiningFile") (EVar "env"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "site")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "markFunSite" ((PCon "VMulti" (PCons (PVar "v") PWild))) (EApp (EVar "markFunSite") (EVar "v")))
(DFunDef false "markFunSite" (PWild) (ELit LUnit))
(DTypeSig false "stampDefiningFile" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyCon "Unit"))))
(DFunDef false "stampDefiningFile" ((PVar "env")) (EMatch (EApp (EApp (EVar "lookupEnvOpt") (EVar "env")) (EVar "evalFileTagName")) (arm (PCon "Some" (PCon "VString" (PVar "file"))) () (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "file"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "applyTyped" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "applyTyped" ((PVar "t") (PVar "key") (PVar "pos") (PVar "seen") (PVar "inner") (PVar "arg")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EVar "reTag") (EVar "t")) (EVar "key")) (EVar "pos")) (EBinOp "+" (EVar "seen") (ELit (LInt 1))))) (EApp (EApp (EVar "applyOpt") (EVar "inner")) (EVar "arg"))))
(DTypeSig true "applyDicts" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applyDicts" ((PVar "env") (PVar "v") (PVar "routes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "r")) (EApp (EApp (EVar "apply") (EVar "acc")) (EApp (EApp (EVar "dictOfRoute") (EVar "env")) (EVar "r"))))) (EVar "v")) (EVar "routes")))
(DTypeSig true "applyValues" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "applyValues" ((PVar "v") (PVar "args")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "apply")) (EVar "v")) (EVar "args")))
(DTypeSig false "withCallFile" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "withCallFile" ((PVar "env") (PVar "thunk")) (EBlock (DoLet false false (PVar "file") (EUnOp "!" (EVar "currentEvalFile"))) (DoLet false false (PVar "loc") (EUnOp "!" (EVar "currentEvalLoc"))) (DoExpr (EApp (EVar "stampDefiningFile") (EVar "env"))) (DoLet false false (PVar "value") (EApp (EVar "thunk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalFile")) (EVar "file"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "currentEvalLoc")) (EVar "loc"))) (DoExpr (EVar "value"))))
(DTypeSig true "applyClosure" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "applyClosure" (PWild (PList) PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "applied closure with no parameters"))))
(DFunDef false "applyClosure" ((PVar "env") (PList (PCon "PVar" (PVar "name") PWild PWild)) (PVar "body") PWild (PVar "arg")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EApp (EVar "eval") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "body"))))))
(DFunDef false "applyClosure" ((PVar "env") (PList (PVar "p")) (PVar "body") PWild (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))) (ELam ((PVar "binds")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EApp (EVar "eval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "body"))))))))
(DFunDef false "applyClosure" ((PVar "env") (PCons (PCon "PVar" (PVar "name") PWild PWild) (PVar "ps")) (PVar "body") (PVar "site") (PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "VClosure") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "ps")) (EVar "body")) (EVar "site"))))
(DFunDef false "applyClosure" ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "body") (PVar "site") (PVar "arg")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "binds")) (EApp (EApp (EApp (EApp (EVar "VClosure") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "ps")) (EVar "body")) (EVar "site")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))))
(DTypeSig true "applyClosureF" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "applyClosureF" (PWild (PList) PWild PWild) (EApp (EVar "panic") (ELit (LString "applied closure with no parameters"))))
(DFunDef false "applyClosureF" ((PVar "env") (PList (PCon "PVar" (PVar "name") PWild PWild)) (PVar "f") (PVar "arg")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg"))))))))))
(DFunDef false "applyClosureF" ((PVar "env") (PList (PVar "p")) (PVar "f") (PVar "arg")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))) (ELam ((PVar "binds")) (EApp (EVar "fallthroughToNone") (EApp (EApp (EVar "withCallFile") (EVar "env")) (ELam ((PLit LUnit)) (EApp (EVar "f") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds")))))))))
(DFunDef false "applyClosureF" ((PVar "env") (PCons (PCon "PVar" (PVar "name") PWild PWild) (PVar "ps")) (PVar "f") (PVar "arg")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "VClosureF") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "arg")))))) (EVar "ps")) (EVar "f"))))
(DFunDef false "applyClosureF" ((PVar "env") (PCons (PVar "p") (PVar "ps")) (PVar "f") (PVar "arg")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "binds")) (EApp (EApp (EApp (EVar "VClosureF") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "ps")) (EVar "f")))) (EApp (EApp (EVar "matchPat") (EVar "p")) (EVar "arg"))))
(DTypeSig false "fallthroughToNone" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "fallthroughToNone" ((PCon "VFallthrough")) (EVar "None"))
(DFunDef false "fallthroughToNone" ((PVar "v")) (EApp (EVar "Some") (EVar "v")))
(DTypeSig false "collectPartials" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "collectPartials" ((PList) (PList) PWild) (EVar "None"))
(DFunDef false "collectPartials" ((PList (PVar "v")) (PList) PWild) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "collectPartials" ((PVar "many") (PList) PWild) (EApp (EVar "Some") (EApp (EVar "VMulti") (EApp (EVar "reverseL") (EVar "many")))))
(DFunDef false "collectPartials" ((PVar "acc") (PCons (PVar "v") (PVar "rest")) (PVar "arg")) (EMatch (EApp (EApp (EVar "applyOpt") (EVar "v")) (EVar "arg")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "collectPartials") (EVar "acc")) (EVar "rest")) (EVar "arg"))) (arm (PCon "Some" (PVar "r")) () (EIf (EBinOp "&&" (EApp (EVar "awaitsArgs") (EVar "r")) (EApp (EVar "not") (EApp (EVar "isLastParamClause") (EVar "v")))) (EApp (EApp (EApp (EVar "collectPartials") (EBinOp "::" (EVar "r") (EVar "acc"))) (EVar "rest")) (EVar "arg")) (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig true "eval" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LInt" (PVar "n")))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ENumLit" (PVar "n") PWild PWild)) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "VFloat") (EVar "f")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LU64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LI64" (PVar "hi") (PVar "lo")))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild PWild)) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LString" (PVar "s")))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LChar" (PVar "c")))) (EApp (EVar "VChar") (EVar "c")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LByte" (PVar "n")))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LBool" (PVar "b")))) (EApp (EVar "VBool") (EVar "b")))
(DFunDef false "eval" (PWild (PCon "ELit" (PCon "LUnit"))) (EVar "VUnit"))
(DFunDef false "eval" ((PVar "env") (PCon "EVar" (PVar "x"))) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "eval" ((PVar "env") (PCon "ERef" (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsValue") PWild (PVar "n")))))) (EIf (EBinOp "==" (EApp (EVar "identModule") (EVar "i")) (ELit (LString "runtime"))) (EMatch (EVar "env") (arm (PCon "EvalEnv" PWild (PVar "frames")) () (EMatch (EApp (EVar "last") (EVar "frames")) (arm (PCon "Some" (PVar "frame")) () (EMatch (EApp (EApp (EVar "lookupFrameCell") (EVar "frame")) (EVar "n")) (arm (PCon "Some" (PVar "cell")) () (EApp (EApp (EVar "readCell") (EVar "cell")) (EVar "n"))) (arm (PCon "None") () (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))) (arm (PCon "None") () (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "eval" ((PVar "env") (PCon "ERef" (PVar "x") PWild)) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "x"))))
(DFunDef false "eval" ((PVar "env") (PCon "EVarAt" (PVar "x") (PVar "addr"))) (EIf (EApp (EVar "startsWithAt") (EVar "x")) (EVar "VUnit") (EApp (EApp (EApp (EVar "lookupAtAddr") (EVar "env")) (EVar "x")) (EVar "addr"))))
(DFunDef false "eval" ((PAs "env" (PCon "EvalEnv" (PVar "facts") PWild)) (PCon "EMethodAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "evalMethodAtEv") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "evMethodRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "eval" ((PAs "env" (PCon "EvalEnv" (PVar "facts") PWild)) (PCon "EDictAt" (PVar "name") PWild (PVar "ev"))) (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "name"))) (EApp (EApp (EVar "evDictRoutesIn") (EFieldAccess (EVar "facts") "pfEvidence")) (EVar "ev"))))
(DFunDef false "eval" ((PVar "env") (PAs "app" (PCon "EApp" PWild PWild))) (EApp (EApp (EVar "evalApp") (EVar "env")) (EVar "app")))
(DFunDef false "eval" ((PVar "env") (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "noTrapLoc")))
(DFunDef false "eval" ((PVar "env") (PCon "ELet" PWild (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "evalRecLet") (EVar "env")) (EVar "f")) (EVar "e1")) (EVar "e2")))
(DFunDef false "eval" ((PVar "env") (PCon "ELet" (PVar "site") PWild (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EVar "evalLet") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "eval" ((PVar "env") (PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "evalLetGroup") (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "eval" ((PVar "env") (PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "noTrapLoc")) (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))
(DFunDef false "eval" ((PVar "env") (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EApp (EVar "evalIf") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "c"))) (EVar "t")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild)) (EApp (EApp (EApp (EApp (EVar "evalBinop") (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")))
(DFunDef false "eval" ((PVar "env") (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "apply") (EApp (EApp (EVar "apply") (EApp (EApp (EVar "lookupEnv") (EVar "env")) (EVar "op"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l")))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "eval" ((PVar "env") (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EApp (EApp (EVar "evalUnop") (EVar "op")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "ETuple" (PVar "es"))) (EApp (EVar "VTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es"))))
(DFunDef false "eval" ((PVar "env") (PCon "EListLit" (PVar "es"))) (EApp (EVar "VList") (EApp (EApp (EMethodRef "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es"))))
(DFunDef false "eval" ((PVar "env") (PCon "EArrayLit" (PVar "es"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EApp (EVar "eval") (EVar "env"))) (EVar "es")))))
(DFunDef false "eval" ((PVar "env") (PCon "ERecordCreate" (PVar "name") PWild (PVar "fields"))) (EApp (EApp (EVar "recordCreateValue") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))
(DFunDef false "eval" ((PVar "env") (PCon "ERecordUpdate" (PVar "base") (PVar "fields") PWild)) (EApp (EApp (EVar "evalRecordUpdate") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))
(DFunDef false "eval" ((PVar "env") (PCon "EVariantUpdate" (PVar "con") PWild (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "receiver") (EApp (EApp (EApp (EVar "variantReceiver") (EApp (EVar "exprStartLoc") (EVar "base"))) (EVar "con")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "base")))) (DoExpr (EApp (EApp (EApp (EVar "evalVariantUpdate") (EVar "con")) (EVar "receiver")) (EApp (EApp (EMethodRef "map") (EApp (EVar "evalFieldAssign") (EVar "env"))) (EVar "fields"))))))
(DFunDef false "eval" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PLit (LString "value")) PWild)) (EApp (EVar "evalValueField") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "EFieldAccess" (PVar "e") (PVar "field") PWild)) (EApp (EApp (EVar "evalField") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (EVar "field")))
(DFunDef false "eval" ((PVar "env") (PCon "EAnnot" (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") PWild) (PRec "TyCon" ((rf "tyConName" (PVar "tag"))) false))) (EIf (EApp (EVar "isTaggedFixedHead") (EVar "tag")) (EBlock (DoLet false false (PVar "lv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalArithAt") (EVar "tag")) (EVar "op")) (EVar "lv")) (EVar "rv")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "eval" ((PVar "env") (PCon "EAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" ((PVar "env") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "evalBlock") (EVar "env")) (EVar "stmts")))
(DFunDef false "eval" ((PVar "env") (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeListMk")))
(DFunDef false "eval" ((PVar "env") (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EVar "evalRange") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "lo"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hi"))) (EVar "incl")) (EVar "rangeArrayMk")))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PCon "EMatch" (PVar "scrut") (PVar "arms")))) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "l")) (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "scrut"))) (EVar "arms")))))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PCon "EUnOp" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EApp (EVar "evalUnopAt") (EVar "l")) (EVar "op")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DFunDef false "eval" ((PVar "env") (PCon "ELoc" (PVar "l") (PVar "e"))) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))))
(DFunDef false "eval" ((PVar "env") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "eval" (PWild PWild) (EApp (EVar "panic") (ELit (LString "eval: unsupported node"))))
(DTypeSig false "evalApp" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalApp" ((PVar "env") (PVar "app")) (EIf (EApp (EVar "namesEvidence") (EVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "nodes")) (EApp (EApp (EVar "appSpine") (EVar "app")) (EListLit))) (DoLet false false (PVar "vs") (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "nodes"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (EVar "nodes")) (EVar "vs")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "evalApp" ((PVar "env") (PAs "app" (PCon "EApp" (PVar "hd") (PVar "arg")))) (EIf (EApp (EVar "not") (EApp (EVar "isAppSpine") (EVar "hd"))) (EBlock (DoLet false false (PVar "fv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "av") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "arg"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "app"))) (DoExpr (EApp (EApp (EVar "apply") (EVar "fv")) (EVar "av")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "evalApp" ((PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "nodes")) (EApp (EApp (EVar "appSpine") (EVar "app")) (EListLit))) (DoLet false false (PVar "fv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EVar "fv")) (EVar "nodes")) (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "nodes"))))))
(DTypeSig false "namesEvidence" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "namesEvidence" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "namesEvidence") (EVar "f")))
(DFunDef false "namesEvidence" ((PCon "EBinOp" (PLit (LString "|>")) PWild (PVar "r") PWild)) (EApp (EVar "namesEvidence") (EVar "r")))
(DFunDef false "namesEvidence" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "namesEvidence") (EVar "e")))
(DFunDef false "namesEvidence" ((PCon "EMethodAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesEvidence" ((PCon "EDictAt" PWild PWild PWild)) (EVar "True"))
(DFunDef false "namesEvidence" (PWild) (EVar "False"))
(DTypeSig false "appSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "appSpine" ((PAs "node" (PCon "EApp" (PVar "f") PWild)) (PVar "acc")) (EApp (EApp (EVar "appSpine") (EVar "f")) (EBinOp "::" (EVar "node") (EVar "acc"))))
(DFunDef false "appSpine" ((PCon "EBinOp" (PLit (LString "|>")) (PVar "l") (PVar "r") PWild) (PVar "acc")) (EApp (EApp (EVar "appSpine") (EVar "r")) (EBinOp "::" (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l")) (EVar "acc"))))
(DFunDef false "appSpine" ((PCon "ELoc" (PVar "l") (PVar "inner")) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "l"))) (DoExpr (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EAnnot" (PVar "inner") PWild) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EHeadAnnot" (PVar "inner") PWild) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PCon "EDoOrigin" PWild (PVar "inner")) (PVar "acc")) (EIf (EApp (EVar "isAppSpine") (EVar "inner")) (EApp (EApp (EVar "appSpine") (EVar "inner")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "appSpine" ((PVar "hd") (PVar "acc")) (ETuple (EVar "hd") (EVar "acc")))
(DTypeSig false "isAppSpine" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isAppSpine" ((PCon "EApp" PWild PWild)) (EVar "True"))
(DFunDef false "isAppSpine" ((PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild)) (EVar "True"))
(DFunDef false "isAppSpine" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "isAppSpine") (EVar "e")))
(DFunDef false "isAppSpine" (PWild) (EVar "False"))
(DTypeSig false "evalSpineArgs" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalSpineArgs" (PWild (PList)) (EListLit))
(DFunDef false "evalSpineArgs" ((PVar "env") (PCons (PCon "EApp" PWild (PVar "x")) (PVar "rest"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "rest"))))))
(DFunDef false "evalSpineArgs" ((PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "evalSpineArgs") (EVar "env")) (EVar "rest")))
(DTypeSig false "applySpine" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "applySpine" ((PVar "f") (PCons (PVar "node") (PVar "nodes")) (PCons (PVar "v") (PVar "vs"))) (EBlock (DoExpr (EApp (EVar "markTrapSite") (EVar "node"))) (DoExpr (EApp (EApp (EApp (EVar "applySpine") (EApp (EApp (EVar "apply") (EVar "f")) (EVar "v"))) (EVar "nodes")) (EVar "vs")))))
(DFunDef false "applySpine" ((PVar "f") PWild PWild) (EVar "f"))
(DTypeSig false "evalMethodAtEv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodAnswer") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalMethodAtEv" ((PVar "env") (PVar "name") (PVar "m")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalMethodAt") (EVar "env")) (EVar "name")) (EFieldAccess (EVar "m") "maIface")) (EFieldAccess (EVar "m") "maRoute")) (EFieldAccess (EVar "m") "maImplRoutes")) (EFieldAccess (EVar "m") "maMethodRoutes")))
(DTypeSig false "evalMethodAt" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))))
(DFunDef false "evalMethodAt" ((PVar "env") (PVar "name") (PVar "iface") (PVar "route") (PVar "implRoutes") (PVar "methodRoutes")) (EBlock (DoLet false false (PVar "lm") (EApp (EApp (EVar "narrowToIface") (EVar "iface")) (EApp (EApp (EVar "lookupMethod") (EVar "env")) (EVar "name")))) (DoLet false false (PVar "routed") (EApp (EApp (EApp (EVar "requireMethodRoute") (EVar "name")) (EVar "iface")) (EVar "route"))) (DoLet false false (PTuple (PVar "narrowed") (PVar "fwdReqs0")) (EApp (EApp (EApp (EVar "methodAtNarrow") (EVar "env")) (EVar "lm")) (EVar "routed"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "applyMethodDicts") (EVar "env")) (EVar "name")) (EVar "routed")) (EVar "narrowed")) (EVar "fwdReqs0")) (EVar "implRoutes")) (EVar "methodRoutes")))))
(DTypeSig true "applyMethodDicts" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "applyMethodDicts" ((PVar "env") (PVar "name") (PVar "route") (PVar "narrowed") (PVar "fwdReqs0") (PVar "implRoutes") (PVar "methodRoutes")) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EApp (EVar "narrowedWord") (EVar "env")) (EVar "route")) (EVar "narrowed"))) (DoLet false false (PVar "reqCount") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "subClampZero") (EVar "n")) (EApp (EVar "listLen") (EVar "methodRoutes"))))) (EApp (EApp (EVar "lookupMethodReqCountOpt") (EVar "name")) (EVar "word")))) (DoLet false false (PVar "fwdReqs") (EApp (EApp (EVar "take") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EVar "reqCount"))) (EVar "fwdReqs0"))) (DoExpr (EIf (EApp (EVar "awaitsArgs") (EVar "narrowed")) (EBlock (DoLet false false (PVar "v1") (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EVar "narrowed")) (EVar "methodRoutes"))) (DoExpr (EIf (EApp (EApp (EVar "isInheritedEntry") (EVar "name")) (EVar "word")) (EApp (EApp (EVar "applyValues") (EVar "v1")) (EListLit (EApp (EApp (EApp (EVar "receiverOf") (EVar "env")) (EVar "route")) (EVar "implRoutes")))) (EBlock (DoLet false false (PVar "v2") (EApp (EApp (EApp (EVar "applyDicts") (EVar "env")) (EVar "v1")) (EApp (EApp (EVar "implDictRoutes") (EVar "reqCount")) (EVar "implRoutes")))) (DoExpr (EApp (EApp (EVar "applyValues") (EVar "v2")) (EVar "fwdReqs"))))))) (EVar "narrowed")))))
(DTypeSig false "evalFieldAssign" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "FieldAssign") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalFieldAssign" ((PVar "env") (PCon "FieldAssign" (PVar "k") (PVar "e"))) (ETuple (EVar "k") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))))
(DTypeSig false "evalBlock" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalBlock" (PWild (PList)) (EVar "VUnit"))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoExpr" (PVar "e")))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") (PVar "site")))) (EApp (EApp (EApp (EApp (EVar "blockLetLast") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e")))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoExpr" (PVar "e")) (PVar "rest"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "evalBlock") (EVar "env")) (EVar "rest")))))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoLet" PWild (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "e") PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "blockRecLet") (EVar "env")) (EVar "f")) (EVar "e")) (EVar "rest")))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoLet" PWild PWild (PVar "pat") (PVar "e") (PVar "site")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EApp (EVar "blockLet") (EVar "site")) (EVar "env")) (EVar "pat")) (EVar "e")) (EVar "rest")))
(DFunDef false "evalBlock" ((PVar "env") (PList (PCon "DoAssign" PWild (PVar "e")))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "evalBlock" ((PVar "env") (PCons (PCon "DoAssign" (PVar "x") (PVar "e")) (PVar "rest"))) (EApp (EApp (EVar "evalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EListLit (ETuple (EVar "x") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))))) (EVar "rest")))
(DFunDef false "evalBlock" (PWild (PCons PWild PWild)) (EApp (EVar "panic") (ELit (LString "eval: unsupported block statement"))))
(DTypeSig false "blockLetLast" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "blockLetLast" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" PWild) () (EVar "VUnit"))))
(DTypeSig false "letRefuted" (TyFun (TyCon "Loc") (TyVar "a")))
(DFunDef false "letRefuted" ((PVar "site")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ELetRefute")) (ELit (LString "let pattern match failed"))))))
(DTypeSig false "blockRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "blockRecLet" ((PVar "env") (PVar "f") (PVar "e") (PVar "rest")) (EApp (EApp (EVar "evalBlock") (EApp (EApp (EApp (EVar "recEnv") (EVar "env")) (EVar "f")) (EVar "e"))) (EVar "rest")))
(DTypeSig false "blockLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "blockLet" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e") (PVar "rest")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "evalBlock") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "rest")))))
(DTypeSig false "evalRecLet" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalRecLet" ((PVar "env") (PVar "f") (PVar "e1") (PVar "e2")) (EApp (EApp (EVar "eval") (EApp (EApp (EApp (EVar "recEnv") (EVar "env")) (EVar "f")) (EVar "e1"))) (EVar "e2")))
(DTypeSig false "recEnv" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "recEnv" ((PVar "env") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "cell") (EApp (EVar "Ref") (EVar "VUnit"))) (DoLet false false (PVar "inner") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EListLit (ETuple (EVar "f") (EVar "cell"))))) (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "inner")) (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EVar "inner"))))
(DTypeSig false "evalLet" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "evalLet" ((PVar "site") (PVar "env") (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e1"))) (arm (PCon "None") () (EApp (EVar "letRefuted") (EVar "site"))) (arm (PCon "Some" (PVar "binds")) () (EApp (EApp (EVar "eval") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "e2")))))
(DTypeSig false "evalLetGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalLetGroup" ((PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "cells") (EApp (EApp (EMethodRef "map") (EVar "letBindCell")) (EVar "binds"))) (DoLet false false (PVar "env2") (EApp (EApp (EVar "pushFrame") (EVar "env")) (EVar "cells"))) (DoExpr (EApp (EApp (EApp (EVar "installGroup") (EVar "env2")) (EVar "cells")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body")))))
(DTypeSig false "letBindCell" (TyFun (TyCon "LetBind") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "letBindCell" ((PCon "LetBind" (PVar "name") PWild PWild PWild)) (ETuple (EVar "name") (EApp (EVar "Ref") (EVar "VUnit"))))
(DTypeSig false "installGroup" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))))) (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "installGroup" ((PVar "env") (PVar "cells") (PVar "binds0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EApp (EVar "findCell") (EVar "cells")) (EVar "name"))) (EApp (EApp (EVar "groupValue") (EVar "env")) (EApp (EApp (EMethodRef "map") (EApp (EVar "funClauseToClause") (EVar "site"))) (EVar "clauses"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "binds0"))))
(DTypeSig false "groupValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "groupValue" ((PVar "env") (PVar "clauses")) (EApp (EApp (EVar "clausesValue") (EVar "env")) (EApp (EVar "orClauses") (EVar "clauses"))))
(DTypeSig false "clausesValue" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "SitedClause")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "clausesValue" ((PVar "env") (PList (PCon "SitedClause" (PVar "pats") (PVar "body") (PVar "site")))) (EIf (EApp (EVar "isNullary") (EVar "pats")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "body")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "VClosure") (EVar "env")) (EVar "pats")) (EVar "body")) (EVar "site")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "clausesValue" ((PVar "env") (PVar "clauses")) (EApp (EVar "VMulti") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "clauseClosure") (EVar "env")) (EApp (EVar "groupSite") (EVar "clauses")))) (EVar "clauses"))))
(DTypeSig false "evalMatch" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalMatch" ((PVar "site") (PVar "env") (PVar "sv") (PVar "arms0")) (ELetGroup ((lgb "go" (clause ((PList)) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "runtimePanic") (EVar "ENonexhaustiveMatch")) (ELit (LString "non-exhaustive match")))))) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "guards")) (EApp (EApp (EVar "armHasOr") (EVar "pat")) (EVar "guards"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evalOrArm") (EVar "site")) (EVar "env")) (EVar "sv")) (EApp (EVar "orCandidates") (EVar "pat"))) (EVar "guards")) (EVar "body")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "rest"))))))))) (EApp (EVar "go") (EVar "arms0"))))
(DTypeSig false "evalOrArm" (TyFun (TyCon "Loc") (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))))
(DFunDef false "evalOrArm" ((PVar "site") (PVar "env") (PVar "sv") (PVar "cands0") (PVar "guards") (PVar "body") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EVar "evalMatch") (EVar "site")) (EVar "env")) (EVar "sv")) (EVar "rest"))) (clause ((PCons (PVar "pat") (PVar "cands"))) (EMatch (EApp (EApp (EVar "matchPat") (EVar "pat")) (EVar "sv")) (arm (PCon "None") () (EApp (EVar "go") (EVar "cands"))) (arm (PCon "Some" (PVar "binds")) () (EMatch (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "guards")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "eval") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "go") (EVar "cands"))))))))) (EApp (EVar "go") (EVar "cands0"))))
(DTypeSig false "runGuards" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "runGuards" ((PVar "env") (PList)) (EApp (EVar "Some") (EVar "env")))
(DFunDef false "runGuards" ((PVar "env") (PCons (PCon "GBool" (PVar "g")) (PVar "qs"))) (EMatch (EApp (EApp (EVar "eval") (EVar "env")) (EVar "g")) (arm (PCon "VBool" (PCon "True")) () (EApp (EApp (EVar "runGuards") (EVar "env")) (EVar "qs"))) (arm (PCon "VCon" (PLit (LString "True")) (PList)) () (EApp (EApp (EVar "runGuards") (EVar "env")) (EVar "qs"))) (arm PWild () (EVar "None"))))
(DFunDef false "runGuards" ((PVar "env") (PCons (PCon "GBind" (PVar "p") (PVar "e")) (PVar "qs"))) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e"))) (DoLet false false (PVar "under") (ELam ((PVar "alt")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "matchPat") (EVar "alt")) (EVar "v"))) (ELam ((PVar "binds")) (EApp (EApp (EVar "runGuards") (EApp (EApp (EVar "extendEnv") (EVar "env")) (EVar "binds"))) (EVar "qs")))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "under")) (EApp (EVar "orCandidates") (EVar "p"))))))
(DTypeSig false "evalIf" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalIf" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "t") PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "t")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "t") PWild) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "t")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VBool" (PCon "False")) PWild (PVar "e")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalIf" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) PWild (PVar "e")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "e")))
(DFunDef false "evalIf" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "if condition is not a Bool"))))
(DTypeSig false "evalBinop" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "|>")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "evalApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "r")) (EVar "l"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString ">>")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "composeFwd") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "<<")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "composeBwd") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "&&")) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "evalAnd") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EVar "r")))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "||")) (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "evalOr") (EVar "env")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EVar "r")))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "::")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "consVal") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PLit (LString "++")) (PVar "l") (PVar "r")) (EApp (EApp (EVar "appendVal") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))))
(DFunDef false "evalBinop" ((PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "lv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rv") (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r"))) (DoExpr (EApp (EVar "markTrapSite") (EVar "l"))) (DoExpr (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "lv")) (EVar "rv")))))
(DTypeSig false "composeFwd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "composeFwd" ((PVar "fv") (PVar "gv")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EVar "apply") (EVar "gv")) (EApp (EApp (EVar "apply") (EVar "fv")) (EVar "x"))))))
(DTypeSig false "composeBwd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "composeBwd" ((PVar "fv") (PVar "gv")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EVar "apply") (EVar "fv")) (EApp (EApp (EVar "apply") (EVar "gv")) (EVar "x"))))))
(DTypeSig false "evalAnd" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalAnd" (PWild (PCon "VBool" (PCon "False")) PWild) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "evalAnd" (PWild (PCon "VCon" (PLit (LString "False")) (PList)) PWild) (EApp (EVar "VBool") (EVar "False")))
(DFunDef false "evalAnd" ((PVar "env") (PCon "VBool" (PCon "True")) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalAnd" ((PVar "env") (PCon "VCon" (PLit (LString "True")) (PList)) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalAnd" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "'&&' on non-Bool"))))
(DTypeSig false "evalOr" (TyFun (TyApp (TyCon "EvalEnv") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Expr") (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalOr" (PWild (PCon "VBool" (PCon "True")) PWild) (EApp (EVar "VBool") (EVar "True")))
(DFunDef false "evalOr" (PWild (PCon "VCon" (PLit (LString "True")) (PList)) PWild) (EApp (EVar "VBool") (EVar "True")))
(DFunDef false "evalOr" ((PVar "env") (PCon "VBool" (PCon "False")) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalOr" ((PVar "env") (PCon "VCon" (PLit (LString "False")) (PList)) (PVar "r")) (EApp (EApp (EVar "eval") (EVar "env")) (EVar "r")))
(DFunDef false "evalOr" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "'||' on non-Bool"))))
(DTypeSig false "evalDepthRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "evalDepthRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "evalDepthLimit" (TyCon "Int"))
(DFunDef false "evalDepthLimit" () (ELit (LInt 25000)))
