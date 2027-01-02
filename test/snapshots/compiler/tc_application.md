# META
source_lines=532
stages=DESUGAR,MARK
# SOURCE
-- The application rule over types already inferred: the callee's type is met, the argument
-- flows into the parameter, the call's row is owed.  Also what is reported when the callee is
-- not a function, takes a tuple, or is the `andThen` of a `do` block.
--
-- Spec: HM-CORE section 3; EFFECTS section 3.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{notePerformSite}
import types.tc_term_env.{lookupVar}
import types.tc_diag_text.{
  appSpineName, calleeSpelling, containerArgHint, containerArgMsg,
  doBindArgHint, doBindArgMsg, thenableArgHint, thenableArgMsg,
  lambdaCallMeantHelp, notAFunctionHint, wordOperatorHint, notAFunctionMsg,
  notAFunctionMsgFor, joinedStatementText, overAppliedMsg, plainDoHelp,
  renderCallArgs
}
import types.tc_unify.{bindFrom, unifyIn}
import types.tc_types.{
  ArgumentRead(..), DoCtx(..), DynCtx(..), TcEnv(..), ModuleCtx
}
import types.tc_diag.{
  erredDuring, noteExprPart, noteTypeErrorDetected, pushTypeError,
  pushTypeErrorHelpFixAt, ppTypeHere
}
import types.tc_grants.{appSpineArgCount, recordCallFileBound, rowMayBoundCall}
import types.tc_recording.{performEffect}
import types.tc_groups.{exprLoc}
import types.tc_state.{callUOblsWindow, envAtIfSome, mctxAt}
import types.tc_mono.{
  containerParamScalarArg, monoUnboundIds, containsI, domainIsTupleOfArity,
  funArity, headTyconNameMono, resultAfterArrows, schemeMono
}
import types.tc_expr_shape.{calleeName, appArgExpr, appCalleeExpr}
import types.tc_vars.{freshVar, openRow, poisonMismatchVars}
import types.tc_value_slots.{argumentInto}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  stripLocE, Expr(..), Lit(..), Loc(..), OpPlace(..), Pat(..),
  isPreludeSpelling, orElseLoc
}
import types.effect_rows.{EffRow(..)}
import types.repr.{Mono(..), Scheme(..), normalize}
import support.util.{
  anyList,
  orElseOpt,
  joinWith,
  listLen,
}
import frontend.desugar.{exprSpanLoc}

-- is this lowered do-chain a `defer` block?  Its head callee is the tagged
-- `deferThen` (see `callAndThen` in desugar.mdk), seen unmarked or, once the
-- mark pass has run, as the marked method occurrence.
export
doChainIsDeferred : Expr -> Bool
doChainIsDeferred (EApp f _) = doChainIsDeferred f
doChainIsDeferred (ELoc _ e) = doChainIsDeferred e
doChainIsDeferred (EDoOrigin _ (EVar x)) = isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (ERef x _)) = isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (EMethodAt x _ _)) =
  isPreludeSpelling "deferThen" x
doChainIsDeferred (EDoOrigin _ (EDictAt x _ _)) =
  isPreludeSpelling "deferThen" x
doChainIsDeferred _ = False

-- The span of an application's outermost argument: peel any ELoc
-- wrapper on the `EApp` head, then read the argument Expr's span (an unwrapped
-- argument included).  Non-EApp shapes (never passed as `appExpr`) return None.
appArgLoc : Expr -> Option Loc
appArgLoc (ELoc _ e) = appArgLoc e
appArgLoc (EApp _ x) = exprSpanLoc x
appArgLoc _ = None

-- The span of a check about the application [app] itself: its own span, head
-- through last argument, or the [enclosing] construct's when that construct
-- begins with the application (at its first column, or one before it: an
-- opening bracket), so it does not start on unrelated code.
appSpanLoc : Option Loc -> Expr -> Option Loc
appSpanLoc enclosing app = match exprSpanLoc app
  None => enclosing
  Some own => if beginsWithSpan enclosing own then enclosing else Some own

-- Does [outer] start where [inner] starts, or one column before it, and reach
-- at least as far?
beginsWithSpan : Option Loc -> Loc -> Bool
beginsWithSpan (Some (Loc _ sl sc el ec)) (Loc _ isl isc iel iec) =
  sl == isl
    && isc - sc >= 0
    && isc - sc <= 1
    && (el > iel || el == iel && ec >= iec)
beginsWithSpan None _ = False

-- The names of [pats] when each of them is a plain name.
export
plainParameters : List Pat -> Option (List String)
plainParameters [] = Some []
plainParameters ((PVar x _ _) :: rest) = map (x :: _) (plainParameters rest)
plainParameters _ = None

-- A lambda whose first parameter is spelled as a function in scope, with more
-- parameters after it, reads as a call of that function written without the
-- parentheses its lambda argument needs.
export
callMeantHelp : TcEnv -> List Pat -> Option String
callMeantHelp env ((PVar f _ _) :: rest) = match (
  map functionScheme (lookupVar env f),
  plainParameters rest,
)
  (Some True, Some (p :: ps)) => Some (lambdaCallMeantHelp f (p :: ps))
  _ => None
callMeantHelp _ _ = None

functionScheme : Scheme -> Bool
functionScheme s = match normalize (schemeMono s)
  TFun _ _ _ => True
  _ => False

-- `f x`, where [x] may be the tuple of a call written `f(a, b)`.  A domain that is no
-- tuple meets it here, and that mismatch carries the hint; the result is then
-- explained.  A domain that takes any type accepts it, and the hint is kept for an
-- error on the residual type.  [later] are the arguments the application has after [x].
export
inferCall : TcEnv -> List Expr -> Expr -> Expr -> Mono -> Mono -> Mono
inferCall env later f x ft xt = match tupleCallShapeHint later f x ft
  None => inferApp env (EApp f x) ft xt
  Some (help, fix) =>
    let mctx = env.teDyn.dcModule
    let hinted =
      { env | teDyn = { env.teDyn | dcForeignCall = Some (help, fix) } }
    let (erred, res) = erredDuring mctx (_ => inferApp hinted (EApp f x) ft xt)
    if erred then
      let explained = freshVar mctx ()
      poisonMismatchVars mctx explained explained
      explained
    else
      mctx.mcCells.tupleCallCandidates :=
        (res, help, fix) :: mctx.mcCells.tupleCallCandidates.value
      res

-- #894: is `appExpr`'s own callee EXACTLY the synthesized `andThen` `lowerDo` builds
-- for a `do`-bind (`callAndThen`, `compiler/frontend/desugar.mdk`)?  A STRUCTURAL
-- check off the one node `inferApp` was called for, with no ambient/dynamic flag: a
-- callee-name + do-origin-context test would also light up on a user's own explicit
-- `andThen` call nested inside a do-bind's scrutinee (`x <- andThen b f`), which is
-- neither `lowerDo`'s callee nor wants the `let`-instead-of-`<-` advice.
-- `callAndThen` tags ONLY the callee it itself constructs, so no user-authored
-- `andThen` occurrence can carry this wrapper.
isDoLoweredAndThenCallee : Expr -> Bool
isDoLoweredAndThenCallee (EApp callee _) = isDoLoweredAndThenCalleeExpr callee
isDoLoweredAndThenCallee _ = False

export
isDoLoweredAndThenCalleeExpr : Expr -> Bool
isDoLoweredAndThenCalleeExpr (ELoc _ e) = isDoLoweredAndThenCalleeExpr e
-- `lowerDo` spells the callee through the prelude alias, which inference keeps
-- until it is done.  `defer` blocks (#824) lower through the same `callAndThen`
-- with `deferThen` as the bind method, so they get the same tailored reframing.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EVar x)) = isDoBindMethod x
-- A stamped callee is an `ERef`; one the stamp does not hold stays the `EVar`
-- `lowerDo` spelled.  Both arms are live.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (ERef x _)) = isDoBindMethod x
-- #2705: the mark pass runs on every driver before inference, and `andThen` /
-- `deferThen` are interface methods, so `lowerDo`'s callee reaches `inferApp` as
-- the marked occurrence shape; the wrapper is the same.
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EMethodAt x _ _)) = isDoBindMethod x
isDoLoweredAndThenCalleeExpr (EDoOrigin _ (EDictAt x _ _)) = isDoBindMethod x
isDoLoweredAndThenCalleeExpr _ = False

isDoBindMethod : String -> Bool
isDoBindMethod x =
  isPreludeSpelling "andThen" x || isPreludeSpelling "deferThen" x

-- the elements of a tuple-literal argument (through the transparent ELoc wrapper).
tupleArgElems : Expr -> Option (List Expr)
tupleArgElems (ELoc _ e) = tupleArgElems e
tupleArgElems (ETuple es) = Some es
tupleArgElems _ = None

-- source span covering the whole `name(args)` call: callee start → tuple end.
tupleCallSpanLoc : Expr -> Expr -> Option Loc
tupleCallSpanLoc f x = match (exprLoc f, exprLoc x)
  (Some (Loc file sl sc _ _), Some (Loc _ _ _ el ec)) =>
    Some (Loc file sl sc el ec)
  _ => None

-- build the (help, optional fix) for a detected tuple-call.  The help names the
-- rule (Medaka calls with spaces, `(…)` is a tuple) and gives the exact rewrite;
-- when every element renders, a machine-applicable `fix` rewrites `add(1, 2)` →
-- `add 1 2` verbatim.  ERROR-QUALITY: located (caller sets loc), names the issue,
-- actionable fix, carries a code (T-NO-IMPL / T-TYPE-MISMATCH at the surface site).
buildTupleCallHint : String ->
  List Expr ->
  Expr ->
  Expr ->
  (String, Option (Loc, String))
buildTupleCallHint name es f x = match renderCallArgs es
  Some parts =>
    let argsCsv = joinWith ", " parts
    let argsSpaced = joinWith " " parts
    let spread = "\{name} \{argsSpaced}"
    let help =
      "Medaka calls functions with spaces, not parentheses: `\{name}(\{argsCsv})` passes the single tuple `(\{argsCsv})`; did you mean `\{spread}`?"
    let fix = map (span => (span, spread)) (tupleCallSpanLoc f x)
    (help, fix)
  None =>
    let n = listLen es
    let help =
      "Medaka calls functions with spaces, not parentheses: `\{name}(...)` passes one \{intToString n}-tuple, not \{intToString n} arguments; separate them with spaces, as in `\{name} x y`"
    (help, None)

-- detect the tuple-call shape on the PRISTINE ft (before inferApp) and return the
-- (help, fix) to record against the residual result type, else None.  Fires only
-- when the argument is a tuple literal of arity N ≥ 2, the callee takes the N
-- elements and the arguments after the tuple, or takes more, is written against the
-- tuple and its first param is of a known type (one that takes any type accepts the
-- tuple), and its first param is not itself an N-tuple (the genuine tuple-arg case),
-- and the callee is a named spine.
tupleCallShapeHint : List Expr ->
  Expr ->
  Expr ->
  Mono ->
  Option (String, Option (Loc, String))
tupleCallShapeHint later f x ft = do
  es <- tupleArgElems x
  let n = listLen es
  let arity = funArity ft
  let given = n + listLen later
  if n < 2 || arity < given then
    None
  else if arity > given
    && (isNone (domainHeadName ft)
      || not (touches (exprLoc f) (exprLoc x))) then
    None
  else if domainIsTupleOfArity ft n then
    None
  else
    map (name => buildTupleCallHint name es f x) (appSpineName f)

-- Whether the second span begins where the first ends.
touches : Option Loc -> Option Loc -> Bool
touches (Some (Loc _ _ _ el ec)) (Some (Loc _ sl sc _ _)) = el == sl && ec == sc
touches _ _ = False

-- [env] for reading the argument [x] of [f], which may be the `!(…)` of a macro call in
-- another language: a `!` against the name before it, or before a literal that is no
-- `Ref`.
export
argumentEnv : TcEnv -> Expr -> Expr -> TcEnv
argumentEnv env f x = match macroCallHint f x
  None => env
  hint => { env | teDyn = { env.teDyn | dcForeignCall = hint } }

macroCallHint : Expr -> Expr -> Option (String, Option (Loc, String))
macroCallHint f x = match stripLocE x
  EUnOp "!" e (OpPlace at _) if isNamed f
    && (touches (exprLoc f) (Some at) || isLiteral e) =>
    map (name => macroCallHelp name f e) (appSpineName f)
  _ => None

isNamed : Expr -> Bool
isNamed f = match stripLocE f
  EApp _ _ => False
  _ => True

isLiteral : Expr -> Bool
isLiteral e = match stripLocE e
  ELit _ | ETuple _ | ENumLit _ _ _ => True
  _ => False

-- The help for `name!(…)`, where [e] is what the parentheses hold.
macroCallHelp : String -> Expr -> Expr -> (String, Option (Loc, String))
macroCallHelp name f e =
  let call = match (tupleArgElems e, renderCallArgs [e])
    (None, Some [arg]) => Some "\{name} \{arg}"
    _ => None
  let remedy = match (call, tupleArgElems e)
    (Some written, _) => "write `\{written}`"
    (None, Some (first :: _)) if isStringLit first =>
      "write one string with the values inside it, as in `\{name} \"x is \\{x}\"`"
    _ => "write `\{name} x`"
  let fix = do
    written <- call
    span <- tupleCallSpanLoc f e
    Some (span, written)
  ("Medaka has no macros, and a `!` reads a `Ref`; \{remedy}", fix)

isStringLit : Expr -> Bool
isStringLit e = match stripLocE e
  ELit (LString _) => True
  _ => False

-- The type constructor of [ft]'s first parameter, when it is known.
domainHeadName : Mono -> Option String
domainHeadName ft = match normalize ft
  TFun dom _ _ => headTyconNameMono dom
  _ => None

-- True iff the head variable of [ft]'s next parameter (`m` in `m a`) is
-- constrained by a recorded `Thenable` obligation, read off the module's call
-- obligation channel.  Only the diagnostic path asks, so the whole-channel read
-- is paid once per rejected application.
containerParamIsThenable : TcEnv -> Mono -> Bool
containerParamIsThenable env ft = match normalize ft
  TFun dom _ _ => match normalize dom
    TApp h _ =>
      let ids = monoUnboundIds h
      let thenableIds =
        flatMap
          (o =>
            if o.pred.iface.irName == "Thenable" then
              flatMap monoUnboundIds o.pred.args
            else
              [])
          (callUOblsWindow env.teDyn.dcModule 0)
      anyList (i => containsI i thenableIds) ids
    _ => False
  _ => False

export
inferApp : TcEnv -> Expr -> Mono -> Mono -> Mono
inferApp env appExpr ft xt =
  let r = freshVar env.teDyn.dcModule ()
  -- If the callee normalizes to a concrete NON-arrow head (a known type
  -- constructor like `Int`/`List Int`, never a tyvar or an arrow), applying it
  -- is genuinely impossible.  Emit a context-aware `T-NOT-A-FUNCTION` instead of
  -- letting `unify ft (TFun …)` render a leaked `Int vs a -> b` mismatch, and
  -- poison the fresh result var so no secondary obligation cascade fires (reuses
  -- the poisoned-var set).  Fires ONLY on a ground non-arrow head: a real
  -- function (`TFun`) or an as-yet-unresolved var (`TVar`) is unaffected.
  match headTyconNameMono ft
    Some _ => inferAppNotFunction env.teDyn.dcModule appExpr ft xt r
    None => match containerParamScalarArg ft xt
      Some scalarTy =>
        refuseScalarArgument env appExpr ft xt scalarTy
        poisonMismatchVars env.teDyn.dcModule r r
        r
      None =>
        -- A mismatch is located at the argument, not the callee: `len 5`, for
        -- `len : String -> Int`, underlines the `5`.
        let at = envAtIfSome (appArgLoc appExpr) env
        -- The argument flows INTO the callee's domain, so a closed~closed row
        -- pair there is checked directionally (`unifyInto`): a purer argument in
        -- an effect-allowing slot is accepted, the reverse is not.  A callee whose
        -- type is still a variable has no domain to direct against yet.
        let eff = applicationRow at appExpr ft xt r
        performEffect at.teDyn.dcModule at.teDyn.dcModule.mcCells.curEffect eff
        notePerformSite env eff
        r

-- [appExpr] passes a value of the scalar type [scalarTy] where the parameter of its callee
-- [ft] is `m a`.  Refused here, where the callee's name and the argument's span are known,
-- and without the unification, which would report `a b vs String` beside it.  The variables
-- of both types are poisoned as that unification would, so an obligation on them is silent.
--
-- The `andThen` a `do` statement lowers to is told from one the program wrote by its
-- callee node (`isDoLoweredAndThenCallee`): the program's own may stand inside a bind.
refuseScalarArgument : TcEnv -> Expr -> Mono -> Mono -> String -> Unit
refuseScalarArgument env appExpr ft xt scalarTy =
  let mctx = env.teDyn.dcModule
  let isDoBind = isDoLoweredAndThenCallee appExpr
  let isUnitDo = isDoBind && scalarTy == "Unit"
  let callee = appSpineName appExpr
  let (msg, hint) =
    if isDoBind then
      let isDeferred = doChainIsDeferred appExpr
      let hint =
        if isUnitDo
          && not isDeferred
          && any (isPlainChain env) env.teDyn.dcDo then
          plainDoHelp
        else
          doBindArgHint isDeferred scalarTy
      (doBindArgMsg isDeferred scalarTy, hint)
    else if containerParamIsThenable env ft then
      (thenableArgMsg callee scalarTy, thenableArgHint scalarTy)
    else
      (containerArgMsg callee scalarTy, containerArgHint callee scalarTy)
  if isUnitDo && doUnitAlready env.teDyn then
    noteTypeErrorDetected mctx ()
  else
    pushTypeErrorHelpFixAt
      mctx
      TTypeMismatch
      (orElseLoc (appArgLoc appExpr) mctx.mcLoc)
      msg
      hint
      None
  if isUnitDo then each (doCtx => doCtx.doUnitReported := True) env.teDyn.dcDo
  poisonMismatchVars mctx ft xt

-- No statement of the block [doCtx] is a `Thenable`, as far as the calls it is made of
-- tell without inference: each calls a function whose result is a type without
-- arguments.
isPlainChain : TcEnv -> DoCtx -> Bool
isPlainChain env doCtx = go doCtx.doChain
  where
    go (ELoc _ e) = go e
    go (EDoOrigin _ e) = go e
    go (ELet _ _ _ _ rest) = go rest
    go (EApp (EApp bind statement) (ELam [PWild] rest))
      | isDoLoweredAndThenCalleeExpr bind = plainCall statement && go rest
    go e = plainCall e
    plainCall e = match appSpineName e
      None => False
      Some name => match lookupVar env name
        Some scheme =>
          isPlainResult (appSpineArgCount e) (normalize (schemeMono scheme))
        None => False

isPlainResult : Int -> Mono -> Bool
isPlainResult applied fn = match map normalize (resultAfterArrows applied fn)
  Some (TCon _ _) => True
  _ => False

-- [dyn] is at the bind a `do` statement lowers to, whose span its goals are posed at.
export
noteDoStatement : DynCtx -> Unit
noteDoStatement dyn = match (dyn.dcModule.mcLoc, dyn.dcDo)
  (Some at, Some block) => noteExprPart dyn.dcModule at block.doLoc
  _ => ()

-- A `do` block of `Unit` statements is one mistake, the `do`, however many it holds.
doUnitAlready : DynCtx -> Bool
doUnitAlready dyn = match dyn.dcDo
  Some doCtx => !doCtx.doUnitReported
  None => False

-- All callable eliminations recover the selected arrow's row unchanged.
-- Inference introduces a new row only while the callee's shape is unknown.
-- The caller decides whether invocation happens now or in a composed closure.
export
applicationRow : TcEnv -> Expr -> Mono -> Mono -> Mono -> EffRow
applicationRow env appExpr ft xt result = match normalize ft
  TFun dom row res =>
    let calleeDyn = { env.teDyn | dcCallee = calleeName env appExpr }
    let argEnv = { env |
      teDyn = { calleeDyn | dcArgument = Some (WholeArgument appExpr dom xt) },
    }
    argumentInto argEnv (appArgExpr appExpr) dom xt
    bindFrom calleeDyn result res
    recordCalleeBound env appExpr row
    row
  _ =>
    let unknown = openRow env.teDyn.dcModule ()
    unifyIn env.teDyn ft (TFun xt unknown result)
    recordCalleeBound env appExpr unknown
    unknown

recordCalleeBound : TcEnv -> Expr -> EffRow -> Unit
recordCalleeBound env appExpr row
  | not (rowMayBoundCall row) = ()
  | otherwise =
    each
      (callee =>
        recordCallFileBound
          env.teDyn.dcModule
          env.teDyn.dcForcing
          env.teDyn.dcBody
          callee
          row)
      (appCalleeExpr appExpr)

-- The context of a function's body [body].  A body with no parameters is
-- evaluated where it stands.
export
inBodyOf : List Pat -> Expr -> TcEnv -> TcEnv
inBodyOf [] _ env = env
inBodyOf _ body env =
  let dyn = env.teDyn
  { env | teDyn = { dyn | dcForcing = False, dcBody = Some body } }

-- The applied head is a ground non-function.  If the spine over-applies
-- a named function (callee name known AND at least one arg was consumed before
-- the type went non-arrow) use the arity-aware wording; otherwise fall back to
-- naming the non-function type.  No parameter will ever say what the argument's open
-- variables are, and no result what `r` is, so the error explains both.
inferAppNotFunction : ModuleCtx -> Expr -> Mono -> Mono -> Mono -> Mono
inferAppNotFunction mctx appExpr ft xt r =
  let applied = appSpineArgCount appExpr
  let takes = applied - 1
  -- Reported at the application, not at a construct around it.
  let loc = appSpanLoc mctx.mcLoc appExpr
  match map calleeSpelling (appSpineName appExpr)
    Some name =>
      if takes >= 1 then
        let msg = overAppliedMsg name takes applied
        match joinedStatementHelp appExpr
          None => pushTypeError (mctxAt loc mctx) TNotAFunction msg
          Some help =>
            pushTypeErrorHelpFixAt mctx TNotAFunction loc msg help None
      else
        pushTypeErrorHelpFixAt
          mctx
          TNotAFunction
          loc
          (notAFunctionMsgFor (Some name) (ppTypeHere mctx ft))
          (wordOperatorOf appExpr
            |> optionOrElse (_ => notAFunctionHint (Some name)))
          None
    None =>
      pushTypeErrorHelpFixAt
        mctx
        TNotAFunction
        loc
        (notAFunctionMsg (ppTypeHere mctx ft))
        (wordOperatorOf appExpr |> optionOrElse (_ => notAFunctionHint None))
        None
  poisonMismatchVars mctx r xt
  r

-- The help where the first argument [app] has too many is a name that begins a later
-- line, no deeper than the call: a statement that layout did not end the call before.
joinedStatementHelp : Expr -> Option String
joinedStatementHelp app = match stripLocE app
  EApp f x => match (appSpineName x, exprSpanLoc f, exprSpanLoc x)
    (Some name, Some (Loc _ _ calleeCol endLine _), Some (Loc _ line col _ _)) if line
        > endLine
      && col <= calleeCol
      && appSpineArgCount x == 0 =>
      Some (joinedStatementText (calleeSpelling name) line)
    _ => None
  _ => None

-- The help for `a and b`, which is `a` applied to the function `and`.
wordOperatorOf : Expr -> Option String
wordOperatorOf app = match stripLocE app
  EApp f x => match stripLocE x
    EVar name => orElseOpt (wordOperatorHint name) (wordOperatorOf f)
    _ => wordOperatorOf f
  _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_effects") ((mem "notePerformSite" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appSpineName" false) (mem "calleeSpelling" false) (mem "containerArgHint" false) (mem "containerArgMsg" false) (mem "doBindArgHint" false) (mem "doBindArgMsg" false) (mem "thenableArgHint" false) (mem "thenableArgMsg" false) (mem "lambdaCallMeantHelp" false) (mem "notAFunctionHint" false) (mem "wordOperatorHint" false) (mem "notAFunctionMsg" false) (mem "notAFunctionMsgFor" false) (mem "joinedStatementText" false) (mem "overAppliedMsg" false) (mem "plainDoHelp" false) (mem "renderCallArgs" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DoCtx" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "noteExprPart" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "appSpineArgCount" false) (mem "recordCallFileBound" false) (mem "rowMayBoundCall" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "envAtIfSome" false) (mem "mctxAt" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containerParamScalarArg" false) (mem "monoUnboundIds" false) (mem "containsI" false) (mem "domainIsTupleOfArity" false) (mem "funArity" false) (mem "headTyconNameMono" false) (mem "resultAfterArrows" false) (mem "schemeMono" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "calleeName" false) (mem "appArgExpr" false) (mem "appCalleeExpr" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "openRow" false) (mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "argumentInto" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "OpPlace" true) (mem "Pat" true) (mem "isPreludeSpelling" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "orElseOpt" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DTypeSig true "doChainIsDeferred" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "doChainIsDeferred" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "doChainIsDeferred") (EVar "f")))
(DFunDef false "doChainIsDeferred" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "doChainIsDeferred") (EVar "e")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" (PWild) (EVar "False"))
(DTypeSig false "appArgLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "appArgLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgLoc") (EVar "e")))
(DFunDef false "appArgLoc" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "exprSpanLoc") (EVar "x")))
(DFunDef false "appArgLoc" (PWild) (EVar "None"))
(DTypeSig false "appSpanLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "appSpanLoc" ((PVar "enclosing") (PVar "app")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "app")) (arm (PCon "None") () (EVar "enclosing")) (arm (PCon "Some" (PVar "own")) () (EIf (EApp (EApp (EVar "beginsWithSpan") (EVar "enclosing")) (EVar "own")) (EVar "enclosing") (EApp (EVar "Some") (EVar "own"))))))
(DTypeSig false "beginsWithSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "beginsWithSpan" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Loc" PWild (PVar "isl") (PVar "isc") (PVar "iel") (PVar "iec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "isl")) (EBinOp ">=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 0)))) (EBinOp "<=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 1)))) (EBinOp "||" (EBinOp ">" (EVar "el") (EVar "iel")) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "iel")) (EBinOp ">=" (EVar "ec") (EVar "iec"))))))
(DFunDef false "beginsWithSpan" ((PCon "None") PWild) (EVar "False"))
(DTypeSig true "plainParameters" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainParameters" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainParameters" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "plainParameters") (EVar "rest"))))
(DFunDef false "plainParameters" (PWild) (EVar "None"))
(DTypeSig true "callMeantHelp" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callMeantHelp" ((PVar "env") (PCons (PCon "PVar" (PVar "f") PWild PWild) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EVar "map") (EVar "functionScheme")) (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "f"))) (EApp (EVar "plainParameters") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PCons (PVar "p") (PVar "ps")))) () (EApp (EVar "Some") (EApp (EApp (EVar "lambdaCallMeantHelp") (EVar "f")) (EBinOp "::" (EVar "p") (EVar "ps"))))) (arm PWild () (EVar "None"))))
(DFunDef false "callMeantHelp" (PWild PWild) (EVar "None"))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PVar "s")) (EMatch (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "s"))) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "inferCall" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))
(DFunDef false "inferCall" ((PVar "env") (PVar "later") (PVar "f") (PVar "x") (PVar "ft") (PVar "xt")) (EMatch (EApp (EApp (EApp (EApp (EVar "tupleCallShapeHint") (EVar "later")) (EVar "f")) (EVar "x")) (EVar "ft")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "hinted") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix")))))))))) (DoLet false false (PTuple (PVar "erred") (PVar "res")) (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "hinted")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "explained")) (EVar "explained"))) (DoExpr (EVar "explained"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates")) (EBinOp "::" (ETuple (EVar "res") (EVar "help") (EVar "fix")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))) (DoExpr (EVar "res")))))))))
(DTypeSig false "isDoLoweredAndThenCallee" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCallee" ((PCon "EApp" (PVar "callee") PWild)) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "callee")))
(DFunDef false "isDoLoweredAndThenCallee" (PWild) (EVar "False"))
(DTypeSig true "isDoLoweredAndThenCalleeExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "e")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" (PWild) (EVar "False"))
(DTypeSig false "isDoBindMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoBindMethod" ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "andThen"))) (EVar "x")) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x"))))
(DTypeSig false "tupleArgElems" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "tupleArgElems" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "tupleArgElems") (EVar "e")))
(DFunDef false "tupleArgElems" ((PCon "ETuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "tupleArgElems" (PWild) (EVar "None"))
(DTypeSig false "tupleCallSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "tupleCallSpanLoc" ((PVar "f") (PVar "x")) (EMatch (ETuple (EApp (EVar "exprLoc") (EVar "f")) (EApp (EVar "exprLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))
(DTypeSig false "buildTupleCallHint" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "buildTupleCallHint" ((PVar "name") (PVar "es") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "renderCallArgs") (EVar "es")) (arm (PCon "Some" (PVar "parts")) () (EBlock (DoLet false false (PVar "argsCsv") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts"))) (DoLet false false (PVar "argsSpaced") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "parts"))) (DoLet false false (PVar "spread") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsSpaced"))) (ELit (LString "")))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")` passes the single tuple `("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")`; did you mean `"))) (EApp (EVar "$core.display") (EVar "spread"))) (ELit (LString "`?")))) (DoLet false false (PVar "fix") (EApp (EApp (EVar "map") (ELam ((PVar "span")) (ETuple (EVar "span") (EVar "spread")))) (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "x")))) (DoExpr (ETuple (EVar "help") (EVar "fix"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(...)` passes one "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "-tuple, not "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments; separate them with spaces, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x y`")))) (DoExpr (ETuple (EVar "help") (EVar "None")))))))
(DTypeSig false "tupleCallShapeHint" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))))
(DFunDef false "tupleCallShapeHint" ((PVar "later") (PVar "f") (PVar "x") (PVar "ft")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleArgElems") (EVar "x"))) (ELam ((PVar "es")) (ELet false (PVar "n") (EApp (EVar "listLen") (EVar "es")) (ELet false (PVar "arity") (EApp (EVar "funArity") (EVar "ft")) (ELet false (PVar "given") (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "later"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EBinOp "<" (EVar "arity") (EVar "given"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (EVar "given")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EVar "domainHeadName") (EVar "ft"))) (EApp (EVar "not") (EApp (EApp (EVar "touches") (EApp (EVar "exprLoc") (EVar "f"))) (EApp (EVar "exprLoc") (EVar "x")))))) (EVar "None") (EIf (EApp (EApp (EVar "domainIsTupleOfArity") (EVar "ft")) (EVar "n")) (EVar "None") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "buildTupleCallHint") (EVar "name")) (EVar "es")) (EVar "f")) (EVar "x")))) (EApp (EVar "appSpineName") (EVar "f"))))))))))))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "touches" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EVar "sc"))))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "argumentEnv" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "argumentEnv" ((PVar "env") (PVar "f") (PVar "x")) (EMatch (EApp (EApp (EVar "macroCallHint") (EVar "f")) (EVar "x")) (arm (PCon "None") () (EVar "env")) (arm (PVar "hint") () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EVar "hint"))))))))))
(DTypeSig false "macroCallHint" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "macroCallHint" ((PVar "f") (PVar "x")) (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EUnOp" (PLit (LString "!")) (PVar "e") (PCon "OpPlace" (PVar "at") PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isNamed") (EVar "f")) (EBinOp "||" (EApp (EApp (EVar "touches") (EApp (EVar "exprLoc") (EVar "f"))) (EApp (EVar "Some") (EVar "at"))) (EApp (EVar "isLiteral") (EVar "e")))))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "macroCallHelp") (EVar "name")) (EVar "f")) (EVar "e")))) (EApp (EVar "appSpineName") (EVar "f")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isNamed" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "f")) (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" PWild PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "isLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELit" PWild) (PCon "ETuple" PWild) (PCon "ENumLit" PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "macroCallHelp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "macroCallHelp" ((PVar "name") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "call") (EMatch (ETuple (EApp (EVar "tupleArgElems") (EVar "e")) (EApp (EVar "renderCallArgs") (EListLit (EVar "e")))) (arm (PTuple (PCon "None") (PCon "Some" (PList (PVar "arg")))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString ""))))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "remedy") (EMatch (ETuple (EVar "call") (EApp (EVar "tupleArgElems") (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "written")) PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`")))) (arm (PTuple (PCon "None") (PCon "Some" (PCons (PVar "first") PWild))) ((GBool (EApp (EVar "isStringLit") (EVar "first")))) (EBinOp "++" (EBinOp "++" (ELit (LString "write one string with the values inside it, as in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " \"x is \\{x}\"`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x`")))))) (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EVar "call")) (ELam ((PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "e"))) (ELam ((PVar "span")) (EApp (EVar "Some") (ETuple (EVar "span") (EVar "written")))))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no macros, and a `!` reads a `Ref`; ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))) (EVar "fix")))))
(DTypeSig false "isStringLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isStringLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "domainHeadName" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "domainHeadName" ((PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "headTyconNameMono") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "containerParamIsThenable" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "containerParamIsThenable" ((PVar "env") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TApp" (PVar "h") PWild) () (EBlock (DoLet false false (PVar "ids") (EApp (EVar "monoUnboundIds") (EVar "h"))) (DoLet false false (PVar "thenableIds") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Thenable"))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EListLit)))) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "thenableIds")))) (EVar "ids"))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "inferApp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferApp" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "headTyconNameMono") (EVar "ft")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "inferAppNotFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "containerParamScalarArg") (EVar "ft")) (EVar "xt")) (arm (PCon "Some" (PVar "scalarTy")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseScalarArgument") (EVar "env")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "scalarTy"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "r")) (EVar "r"))) (DoExpr (EVar "r")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EVar "env"))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "at")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "r"))))))))))
(DTypeSig false "refuseScalarArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "refuseScalarArgument" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "scalarTy")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "isDoBind") (EApp (EVar "isDoLoweredAndThenCallee") (EVar "appExpr"))) (DoLet false false (PVar "isUnitDo") (EBinOp "&&" (EVar "isDoBind") (EBinOp "==" (EVar "scalarTy") (ELit (LString "Unit"))))) (DoLet false false (PVar "callee") (EApp (EVar "appSpineName") (EVar "appExpr"))) (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EIf (EVar "isDoBind") (EBlock (DoLet false false (PVar "isDeferred") (EApp (EVar "doChainIsDeferred") (EVar "appExpr"))) (DoLet false false (PVar "hint") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "not") (EVar "isDeferred"))) (EApp (EApp (EVar "any") (EApp (EVar "isPlainChain") (EVar "env"))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo"))) (EVar "plainDoHelp") (EApp (EApp (EVar "doBindArgHint") (EVar "isDeferred")) (EVar "scalarTy")))) (DoExpr (ETuple (EApp (EApp (EVar "doBindArgMsg") (EVar "isDeferred")) (EVar "scalarTy")) (EVar "hint")))) (EIf (EApp (EApp (EVar "containerParamIsThenable") (EVar "env")) (EVar "ft")) (ETuple (EApp (EApp (EVar "thenableArgMsg") (EVar "callee")) (EVar "scalarTy")) (EApp (EVar "thenableArgHint") (EVar "scalarTy"))) (ETuple (EApp (EApp (EVar "containerArgMsg") (EVar "callee")) (EVar "scalarTy")) (EApp (EApp (EVar "containerArgHint") (EVar "callee")) (EVar "scalarTy")))))) (DoExpr (EIf (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "doUnitAlready") (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "hint")) (EVar "None")))) (DoExpr (EIf (EVar "isUnitDo") (EApp (EApp (EVar "each") (ELam ((PVar "doCtx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doUnitReported")) (EVar "True")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "ft")) (EVar "xt")))))
(DTypeSig false "isPlainChain" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoCtx") (TyCon "Bool"))))
(DFunDef false "isPlainChain" ((PVar "env") (PVar "doCtx")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELet" PWild PWild PWild PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))) (clause ((PCon "EApp" (PCon "EApp" (PVar "bind") (PVar "statement")) (PCon "ELam" (PList (PCon "PWild")) (PVar "rest")))) (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "bind")) (EBinOp "&&" (EApp (EVar "plainCall") (EVar "statement")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e")) (EApp (EVar "plainCall") (EVar "e")))) (lgb "plainCall" (clause ((PVar "e")) (EMatch (EApp (EVar "appSpineName") (EVar "e")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "scheme")) () (EApp (EApp (EVar "isPlainResult") (EApp (EVar "appSpineArgCount") (EVar "e"))) (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "scheme"))))) (arm (PCon "None") () (EVar "False")))))))) (EApp (EVar "go") (EFieldAccess (EVar "doCtx") "doChain"))))
(DTypeSig false "isPlainResult" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isPlainResult" ((PVar "applied") (PVar "fn")) (EMatch (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "resultAfterArrows") (EVar "applied")) (EVar "fn"))) (arm (PCon "Some" (PCon "TCon" PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "noteDoStatement" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "noteDoStatement" ((PVar "dyn")) (EMatch (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EFieldAccess (EVar "dyn") "dcDo")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "Some" (PVar "block"))) () (EApp (EApp (EApp (EVar "noteExprPart") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at")) (EFieldAccess (EVar "block") "doLoc"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "doUnitAlready" (TyFun (TyCon "DynCtx") (TyCon "Bool")))
(DFunDef false "doUnitAlready" ((PVar "dyn")) (EMatch (EFieldAccess (EVar "dyn") "dcDo") (arm (PCon "Some" (PVar "doCtx")) () (EUnOp "!" (EFieldAccess (EVar "doCtx") "doUnitReported"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "applicationRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow")))))))
(DFunDef false "applicationRow" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "calleeDyn") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appExpr")))))) (DoLet false false (PVar "argEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "calleeDyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "WholeArgument") (EVar "appExpr")) (EVar "dom")) (EVar "xt")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "argEnv")) (EApp (EVar "appArgExpr") (EVar "appExpr"))) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "calleeDyn")) (EVar "result")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "row"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "unknown"))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "recordCalleeBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordCalleeBound" ((PVar "env") (PVar "appExpr") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EVar "rowMayBoundCall") (EVar "row"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EVar "each") (ELam ((PVar "callee")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForcing")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBody")) (EVar "callee")) (EVar "row")))) (EApp (EVar "appCalleeExpr") (EVar "appExpr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "inBodyOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))))
(DFunDef false "inBodyOf" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "inBodyOf" (PWild (PVar "body") (PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "False")) (fa "dcBody" (EApp (EVar "Some") (EVar "body")))))))))))
(DTypeSig false "inferAppNotFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferAppNotFunction" ((PVar "mctx") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "r")) (EBlock (DoLet false false (PVar "applied") (EApp (EVar "appSpineArgCount") (EVar "appExpr"))) (DoLet false false (PVar "takes") (EBinOp "-" (EVar "applied") (ELit (LInt 1)))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "appSpanLoc") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "appExpr"))) (DoExpr (EMatch (EApp (EApp (EVar "map") (EVar "calleeSpelling")) (EApp (EVar "appSpineName") (EVar "appExpr"))) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp ">=" (EVar "takes") (ELit (LInt 1))) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "overAppliedMsg") (EVar "name")) (EVar "takes")) (EVar "applied"))) (DoExpr (EMatch (EApp (EVar "joinedStatementHelp") (EVar "appExpr")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "TNotAFunction")) (EVar "msg"))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EVar "msg")) (EVar "help")) (EVar "None")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EApp (EVar "notAFunctionMsgFor") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EApp (EVar "Some") (EVar "name"))))))) (EVar "None")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EVar "notAFunctionMsg") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EVar "None")))))) (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "r")) (EVar "xt"))) (DoExpr (EVar "r"))))
(DTypeSig false "joinedStatementHelp" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedStatementHelp" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (ETuple (EApp (EVar "appSpineName") (EVar "x")) (EApp (EVar "exprSpanLoc") (EVar "f")) (EApp (EVar "exprSpanLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PVar "name")) (PCon "Some" (PCon "Loc" PWild PWild (PVar "calleeCol") (PVar "endLine") PWild)) (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "line") (EVar "endLine")) (EBinOp "<=" (EVar "col") (EVar "calleeCol"))) (EBinOp "==" (EApp (EVar "appSpineArgCount") (EVar "x")) (ELit (LInt 0)))))) (EApp (EVar "Some") (EApp (EApp (EVar "joinedStatementText") (EApp (EVar "calleeSpelling") (EVar "name"))) (EVar "line")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "wordOperatorOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorOf" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PVar "name")) () (EApp (EApp (EVar "orElseOpt") (EApp (EVar "wordOperatorHint") (EVar "name"))) (EApp (EVar "wordOperatorOf") (EVar "f")))) (arm PWild () (EApp (EVar "wordOperatorOf") (EVar "f"))))) (arm PWild () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_effects") ((mem "notePerformSite" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "appSpineName" false) (mem "calleeSpelling" false) (mem "containerArgHint" false) (mem "containerArgMsg" false) (mem "doBindArgHint" false) (mem "doBindArgMsg" false) (mem "thenableArgHint" false) (mem "thenableArgMsg" false) (mem "lambdaCallMeantHelp" false) (mem "notAFunctionHint" false) (mem "wordOperatorHint" false) (mem "notAFunctionMsg" false) (mem "notAFunctionMsgFor" false) (mem "joinedStatementText" false) (mem "overAppliedMsg" false) (mem "plainDoHelp" false) (mem "renderCallArgs" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unifyIn" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ArgumentRead" true) (mem "DoCtx" true) (mem "DynCtx" true) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "erredDuring" false) (mem "noteExprPart" false) (mem "noteTypeErrorDetected" false) (mem "pushTypeError" false) (mem "pushTypeErrorHelpFixAt" false) (mem "ppTypeHere" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "appSpineArgCount" false) (mem "recordCallFileBound" false) (mem "rowMayBoundCall" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "performEffect" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "envAtIfSome" false) (mem "mctxAt" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "containerParamScalarArg" false) (mem "monoUnboundIds" false) (mem "containsI" false) (mem "domainIsTupleOfArity" false) (mem "funArity" false) (mem "headTyconNameMono" false) (mem "resultAfterArrows" false) (mem "schemeMono" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "calleeName" false) (mem "appArgExpr" false) (mem "appCalleeExpr" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshVar" false) (mem "openRow" false) (mem "poisonMismatchVars" false))))
(DUse false (UseGroup ("types" "tc_value_slots") ((mem "argumentInto" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "OpPlace" true) (mem "Pat" true) (mem "isPreludeSpelling" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "orElseOpt" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DTypeSig true "doChainIsDeferred" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "doChainIsDeferred" ((PCon "EApp" (PVar "f") PWild)) (EApp (EVar "doChainIsDeferred") (EVar "f")))
(DFunDef false "doChainIsDeferred" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "doChainIsDeferred") (EVar "e")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x")))
(DFunDef false "doChainIsDeferred" (PWild) (EVar "False"))
(DTypeSig false "appArgLoc" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "appArgLoc" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "appArgLoc") (EVar "e")))
(DFunDef false "appArgLoc" ((PCon "EApp" PWild (PVar "x"))) (EApp (EVar "exprSpanLoc") (EVar "x")))
(DFunDef false "appArgLoc" (PWild) (EVar "None"))
(DTypeSig false "appSpanLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "appSpanLoc" ((PVar "enclosing") (PVar "app")) (EMatch (EApp (EVar "exprSpanLoc") (EVar "app")) (arm (PCon "None") () (EVar "enclosing")) (arm (PCon "Some" (PVar "own")) () (EIf (EApp (EApp (EVar "beginsWithSpan") (EVar "enclosing")) (EVar "own")) (EVar "enclosing") (EApp (EVar "Some") (EVar "own"))))))
(DTypeSig false "beginsWithSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "beginsWithSpan" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PCon "Loc" PWild (PVar "isl") (PVar "isc") (PVar "iel") (PVar "iec"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "isl")) (EBinOp ">=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 0)))) (EBinOp "<=" (EBinOp "-" (EVar "isc") (EVar "sc")) (ELit (LInt 1)))) (EBinOp "||" (EBinOp ">" (EVar "el") (EVar "iel")) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "iel")) (EBinOp ">=" (EVar "ec") (EVar "iec"))))))
(DFunDef false "beginsWithSpan" ((PCon "None") PWild) (EVar "False"))
(DTypeSig true "plainParameters" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "plainParameters" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "plainParameters" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "plainParameters") (EVar "rest"))))
(DFunDef false "plainParameters" (PWild) (EVar "None"))
(DTypeSig true "callMeantHelp" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callMeantHelp" ((PVar "env") (PCons (PCon "PVar" (PVar "f") PWild PWild) (PVar "rest"))) (EMatch (ETuple (EApp (EApp (EMethodRef "map") (EVar "functionScheme")) (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "f"))) (EApp (EVar "plainParameters") (EVar "rest"))) (arm (PTuple (PCon "Some" (PCon "True")) (PCon "Some" (PCons (PVar "p") (PVar "ps")))) () (EApp (EVar "Some") (EApp (EApp (EVar "lambdaCallMeantHelp") (EVar "f")) (EBinOp "::" (EVar "p") (EVar "ps"))))) (arm PWild () (EVar "None"))))
(DFunDef false "callMeantHelp" (PWild PWild) (EVar "None"))
(DTypeSig false "functionScheme" (TyFun (TyCon "Scheme") (TyCon "Bool")))
(DFunDef false "functionScheme" ((PVar "s")) (EMatch (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "s"))) (arm (PCon "TFun" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "inferCall" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))))
(DFunDef false "inferCall" ((PVar "env") (PVar "later") (PVar "f") (PVar "x") (PVar "ft") (PVar "xt")) (EMatch (EApp (EApp (EApp (EApp (EVar "tupleCallShapeHint") (EVar "later")) (EVar "f")) (EVar "x")) (EVar "ft")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "env")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))) (arm (PCon "Some" (PTuple (PVar "help") (PVar "fix"))) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "hinted") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EApp (EVar "Some") (ETuple (EVar "help") (EVar "fix")))))))))) (DoLet false false (PTuple (PVar "erred") (PVar "res")) (EApp (EApp (EVar "erredDuring") (EVar "mctx")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "inferApp") (EVar "hinted")) (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))) (EVar "ft")) (EVar "xt"))))) (DoExpr (EIf (EVar "erred") (EBlock (DoLet false false (PVar "explained") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "explained")) (EVar "explained"))) (DoExpr (EVar "explained"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates")) (EBinOp "::" (ETuple (EVar "res") (EVar "help") (EVar "fix")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "tupleCallCandidates") "value")))) (DoExpr (EVar "res")))))))))
(DTypeSig false "isDoLoweredAndThenCallee" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCallee" ((PCon "EApp" (PVar "callee") PWild)) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "callee")))
(DFunDef false "isDoLoweredAndThenCallee" (PWild) (EVar "False"))
(DTypeSig true "isDoLoweredAndThenCalleeExpr" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "e")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EVar" (PVar "x")))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "ERef" (PVar "x") PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EMethodAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" ((PCon "EDoOrigin" PWild (PCon "EDictAt" (PVar "x") PWild PWild))) (EApp (EVar "isDoBindMethod") (EVar "x")))
(DFunDef false "isDoLoweredAndThenCalleeExpr" (PWild) (EVar "False"))
(DTypeSig false "isDoBindMethod" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDoBindMethod" ((PVar "x")) (EBinOp "||" (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "andThen"))) (EVar "x")) (EApp (EApp (EVar "isPreludeSpelling") (ELit (LString "deferThen"))) (EVar "x"))))
(DTypeSig false "tupleArgElems" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Expr")))))
(DFunDef false "tupleArgElems" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "tupleArgElems") (EVar "e")))
(DFunDef false "tupleArgElems" ((PCon "ETuple" (PVar "es"))) (EApp (EVar "Some") (EVar "es")))
(DFunDef false "tupleArgElems" (PWild) (EVar "None"))
(DTypeSig false "tupleCallSpanLoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "tupleCallSpanLoc" ((PVar "f") (PVar "x")) (EMatch (ETuple (EApp (EVar "exprLoc") (EVar "f")) (EApp (EVar "exprLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PCon "Loc" (PVar "file") (PVar "sl") (PVar "sc") PWild PWild)) (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))) (arm PWild () (EVar "None"))))
(DTypeSig false "buildTupleCallHint" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "buildTupleCallHint" ((PVar "name") (PVar "es") (PVar "f") (PVar "x")) (EMatch (EApp (EVar "renderCallArgs") (EVar "es")) (arm (PCon "Some" (PVar "parts")) () (EBlock (DoLet false false (PVar "argsCsv") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "parts"))) (DoLet false false (PVar "argsSpaced") (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "parts"))) (DoLet false false (PVar "spread") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "argsSpaced"))) (ELit (LString "")))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")` passes the single tuple `("))) (EApp (EVar "$core.display") (EVar "argsCsv"))) (ELit (LString ")`; did you mean `"))) (EApp (EVar "$core.display") (EVar "spread"))) (ELit (LString "`?")))) (DoLet false false (PVar "fix") (EApp (EApp (EMethodRef "map") (ELam ((PVar "span")) (ETuple (EVar "span") (EVar "spread")))) (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "x")))) (DoExpr (ETuple (EVar "help") (EVar "fix"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "help") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka calls functions with spaces, not parentheses: `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "(...)` passes one "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "-tuple, not "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " arguments; separate them with spaces, as in `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x y`")))) (DoExpr (ETuple (EVar "help") (EVar "None")))))))
(DTypeSig false "tupleCallShapeHint" (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))))
(DFunDef false "tupleCallShapeHint" ((PVar "later") (PVar "f") (PVar "x") (PVar "ft")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "tupleArgElems") (EVar "x"))) (ELam ((PVar "es")) (ELet false (PVar "n") (EApp (EVar "listLen") (EVar "es")) (ELet false (PVar "arity") (EApp (EVar "funArity") (EVar "ft")) (ELet false (PVar "given") (EBinOp "+" (EVar "n") (EApp (EVar "listLen") (EVar "later"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EBinOp "<" (EVar "arity") (EVar "given"))) (EVar "None") (EIf (EBinOp "&&" (EBinOp ">" (EVar "arity") (EVar "given")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EVar "domainHeadName") (EVar "ft"))) (EApp (EVar "not") (EApp (EApp (EVar "touches") (EApp (EVar "exprLoc") (EVar "f"))) (EApp (EVar "exprLoc") (EVar "x")))))) (EVar "None") (EIf (EApp (EApp (EVar "domainIsTupleOfArity") (EVar "ft")) (EVar "n")) (EVar "None") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EApp (EVar "buildTupleCallHint") (EVar "name")) (EVar "es")) (EVar "f")) (EVar "x")))) (EApp (EVar "appSpineName") (EVar "f"))))))))))))
(DTypeSig false "touches" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool"))))
(DFunDef false "touches" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec"))) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") PWild PWild))) (EBinOp "&&" (EBinOp "==" (EVar "el") (EVar "sl")) (EBinOp "==" (EVar "ec") (EVar "sc"))))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "argumentEnv" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "TcEnv")))))
(DFunDef false "argumentEnv" ((PVar "env") (PVar "f") (PVar "x")) (EMatch (EApp (EApp (EVar "macroCallHint") (EVar "f")) (EVar "x")) (arm (PCon "None") () (EVar "env")) (arm (PVar "hint") () (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcForeignCall" (EVar "hint"))))))))))
(DTypeSig false "macroCallHint" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "macroCallHint" ((PVar "f") (PVar "x")) (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EUnOp" (PLit (LString "!")) (PVar "e") (PCon "OpPlace" (PVar "at") PWild)) ((GBool (EBinOp "&&" (EApp (EVar "isNamed") (EVar "f")) (EBinOp "||" (EApp (EApp (EVar "touches") (EApp (EVar "exprLoc") (EVar "f"))) (EApp (EVar "Some") (EVar "at"))) (EApp (EVar "isLiteral") (EVar "e")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "macroCallHelp") (EVar "name")) (EVar "f")) (EVar "e")))) (EApp (EVar "appSpineName") (EVar "f")))) (arm PWild () (EVar "None"))))
(DTypeSig false "isNamed" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isNamed" ((PVar "f")) (EMatch (EApp (EVar "stripLocE") (EVar "f")) (arm (PCon "EApp" PWild PWild) () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "isLiteral" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLiteral" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (POr (PCon "ELit" PWild) (PCon "ETuple" PWild) (PCon "ENumLit" PWild PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "macroCallHelp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "macroCallHelp" ((PVar "name") (PVar "f") (PVar "e")) (EBlock (DoLet false false (PVar "call") (EMatch (ETuple (EApp (EVar "tupleArgElems") (EVar "e")) (EApp (EVar "renderCallArgs") (EListLit (EVar "e")))) (arm (PTuple (PCon "None") (PCon "Some" (PList (PVar "arg")))) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString ""))))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "remedy") (EMatch (ETuple (EVar "call") (EApp (EVar "tupleArgElems") (EVar "e"))) (arm (PTuple (PCon "Some" (PVar "written")) PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "`")))) (arm (PTuple (PCon "None") (PCon "Some" (PCons (PVar "first") PWild))) ((GBool (EApp (EVar "isStringLit") (EVar "first")))) (EBinOp "++" (EBinOp "++" (ELit (LString "write one string with the values inside it, as in `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " \"x is \\{x}\"`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "write `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " x`")))))) (DoLet false false (PVar "fix") (EApp (EApp (EVar "$core.andThen") (EVar "call")) (ELam ((PVar "written")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tupleCallSpanLoc") (EVar "f")) (EVar "e"))) (ELam ((PVar "span")) (EApp (EVar "Some") (ETuple (EVar "span") (EVar "written")))))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "Medaka has no macros, and a `!` reads a `Ref`; ")) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString ""))) (EVar "fix")))))
(DTypeSig false "isStringLit" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isStringLit" ((PVar "e")) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "ELit" (PCon "LString" PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "domainHeadName" (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "domainHeadName" ((PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EApp (EVar "headTyconNameMono") (EVar "dom"))) (arm PWild () (EVar "None"))))
(DTypeSig false "containerParamIsThenable" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "containerParamIsThenable" ((PVar "env") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") PWild PWild) () (EMatch (EApp (EVar "normalize") (EVar "dom")) (arm (PCon "TApp" (PVar "h") PWild) () (EBlock (DoLet false false (PVar "ids") (EApp (EVar "monoUnboundIds") (EVar "h"))) (DoLet false false (PVar "thenableIds") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") "irName") (ELit (LString "Thenable"))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EFieldAccess (EVar "o") "pred") "args")) (EListLit)))) (EApp (EApp (EVar "callUOblsWindow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EVar "anyList") (ELam ((PVar "i")) (EApp (EApp (EVar "containsI") (EVar "i")) (EVar "thenableIds")))) (EVar "ids"))))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "inferApp" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "inferApp" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "freshVar") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "headTyconNameMono") (EVar "ft")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "inferAppNotFunction") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "containerParamScalarArg") (EVar "ft")) (EVar "xt")) (arm (PCon "Some" (PVar "scalarTy")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refuseScalarArgument") (EVar "env")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "scalarTy"))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "r")) (EVar "r"))) (DoExpr (EVar "r")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "envAtIfSome") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EVar "env"))) (DoLet false false (PVar "eff") (EApp (EApp (EApp (EApp (EApp (EVar "applicationRow") (EVar "at")) (EVar "appExpr")) (EVar "ft")) (EVar "xt")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "performEffect") (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "at") "teDyn") "dcModule") "mcCells") "curEffect")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "notePerformSite") (EVar "env")) (EVar "eff"))) (DoExpr (EVar "r"))))))))))
(DTypeSig false "refuseScalarArgument" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "refuseScalarArgument" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "scalarTy")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "isDoBind") (EApp (EVar "isDoLoweredAndThenCallee") (EVar "appExpr"))) (DoLet false false (PVar "isUnitDo") (EBinOp "&&" (EVar "isDoBind") (EBinOp "==" (EVar "scalarTy") (ELit (LString "Unit"))))) (DoLet false false (PVar "callee") (EApp (EVar "appSpineName") (EVar "appExpr"))) (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EIf (EVar "isDoBind") (EBlock (DoLet false false (PVar "isDeferred") (EApp (EVar "doChainIsDeferred") (EVar "appExpr"))) (DoLet false false (PVar "hint") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "not") (EVar "isDeferred"))) (EApp (EApp (EDictApp "any") (EApp (EVar "isPlainChain") (EVar "env"))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo"))) (EVar "plainDoHelp") (EApp (EApp (EVar "doBindArgHint") (EVar "isDeferred")) (EVar "scalarTy")))) (DoExpr (ETuple (EApp (EApp (EVar "doBindArgMsg") (EVar "isDeferred")) (EVar "scalarTy")) (EVar "hint")))) (EIf (EApp (EApp (EVar "containerParamIsThenable") (EVar "env")) (EVar "ft")) (ETuple (EApp (EApp (EVar "thenableArgMsg") (EVar "callee")) (EVar "scalarTy")) (EApp (EVar "thenableArgHint") (EVar "scalarTy"))) (ETuple (EApp (EApp (EVar "containerArgMsg") (EVar "callee")) (EVar "scalarTy")) (EApp (EApp (EVar "containerArgHint") (EVar "callee")) (EVar "scalarTy")))))) (DoExpr (EIf (EBinOp "&&" (EVar "isUnitDo") (EApp (EVar "doUnitAlready") (EFieldAccess (EVar "env") "teDyn"))) (EApp (EApp (EVar "noteTypeErrorDetected") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TTypeMismatch")) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "appArgLoc") (EVar "appExpr"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "hint")) (EVar "None")))) (DoExpr (EIf (EVar "isUnitDo") (EApp (EApp (EDictApp "each") (ELam ((PVar "doCtx")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "doCtx") "doUnitReported")) (EVar "True")))) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcDo")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "ft")) (EVar "xt")))))
(DTypeSig false "isPlainChain" (TyFun (TyCon "TcEnv") (TyFun (TyCon "DoCtx") (TyCon "Bool"))))
(DFunDef false "isPlainChain" ((PVar "env") (PVar "doCtx")) (ELetGroup ((lgb "go" (clause ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "go") (EVar "e"))) (clause ((PCon "ELet" PWild PWild PWild PWild (PVar "rest"))) (EApp (EVar "go") (EVar "rest"))) (clause ((PCon "EApp" (PCon "EApp" (PVar "bind") (PVar "statement")) (PCon "ELam" (PList (PCon "PWild")) (PVar "rest")))) (EIf (EApp (EVar "isDoLoweredAndThenCalleeExpr") (EVar "bind")) (EBinOp "&&" (EApp (EVar "plainCall") (EVar "statement")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "e")) (EApp (EVar "plainCall") (EVar "e")))) (lgb "plainCall" (clause ((PVar "e")) (EMatch (EApp (EVar "appSpineName") (EVar "e")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "name")) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "scheme")) () (EApp (EApp (EVar "isPlainResult") (EApp (EVar "appSpineArgCount") (EVar "e"))) (EApp (EVar "normalize") (EApp (EVar "schemeMono") (EVar "scheme"))))) (arm (PCon "None") () (EVar "False")))))))) (EApp (EVar "go") (EFieldAccess (EVar "doCtx") "doChain"))))
(DTypeSig false "isPlainResult" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "isPlainResult" ((PVar "applied") (PVar "fn")) (EMatch (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "resultAfterArrows") (EVar "applied")) (EVar "fn"))) (arm (PCon "Some" (PCon "TCon" PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "noteDoStatement" (TyFun (TyCon "DynCtx") (TyCon "Unit")))
(DFunDef false "noteDoStatement" ((PVar "dyn")) (EMatch (ETuple (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc") (EFieldAccess (EVar "dyn") "dcDo")) (arm (PTuple (PCon "Some" (PVar "at")) (PCon "Some" (PVar "block"))) () (EApp (EApp (EApp (EVar "noteExprPart") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "at")) (EFieldAccess (EVar "block") "doLoc"))) (arm PWild () (ELit LUnit))))
(DTypeSig false "doUnitAlready" (TyFun (TyCon "DynCtx") (TyCon "Bool")))
(DFunDef false "doUnitAlready" ((PVar "dyn")) (EMatch (EFieldAccess (EVar "dyn") "dcDo") (arm (PCon "Some" (PVar "doCtx")) () (EUnOp "!" (EFieldAccess (EVar "doCtx") "doUnitReported"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "applicationRow" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "EffRow")))))))
(DFunDef false "applicationRow" ((PVar "env") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "result")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (EBlock (DoLet false false (PVar "calleeDyn") (ERecordUpdate (EFieldAccess (EVar "env") "teDyn") ((fa "dcCallee" (EApp (EApp (EVar "calleeName") (EVar "env")) (EVar "appExpr")))))) (DoLet false false (PVar "argEnv") (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "calleeDyn") ((fa "dcArgument" (EApp (EVar "Some") (EApp (EApp (EApp (EVar "WholeArgument") (EVar "appExpr")) (EVar "dom")) (EVar "xt")))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "argumentInto") (EVar "argEnv")) (EApp (EVar "appArgExpr") (EVar "appExpr"))) (EVar "dom")) (EVar "xt"))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EVar "calleeDyn")) (EVar "result")) (EVar "res"))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "row"))) (DoExpr (EVar "row")))) (arm PWild () (EBlock (DoLet false false (PVar "unknown") (EApp (EApp (EVar "openRow") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EFieldAccess (EVar "env") "teDyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "xt")) (EVar "unknown")) (EVar "result")))) (DoExpr (EApp (EApp (EApp (EVar "recordCalleeBound") (EVar "env")) (EVar "appExpr")) (EVar "unknown"))) (DoExpr (EVar "unknown"))))))
(DTypeSig false "recordCalleeBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "recordCalleeBound" ((PVar "env") (PVar "appExpr") (PVar "row")) (EIf (EApp (EVar "not") (EApp (EVar "rowMayBoundCall") (EVar "row"))) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "each") (ELam ((PVar "callee")) (EApp (EApp (EApp (EApp (EApp (EVar "recordCallFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcForcing")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcBody")) (EVar "callee")) (EVar "row")))) (EApp (EVar "appCalleeExpr") (EVar "appExpr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "inBodyOf" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyFun (TyCon "TcEnv") (TyCon "TcEnv")))))
(DFunDef false "inBodyOf" ((PList) PWild (PVar "env")) (EVar "env"))
(DFunDef false "inBodyOf" (PWild (PVar "body") (PVar "env")) (EBlock (DoLet false false (PVar "dyn") (EFieldAccess (EVar "env") "teDyn")) (DoExpr (ERecordUpdate (EVar "env") ((fa "teDyn" (ERecordUpdate (EVar "dyn") ((fa "dcForcing" (EVar "False")) (fa "dcBody" (EApp (EVar "Some") (EVar "body")))))))))))
(DTypeSig false "inferAppNotFunction" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Mono")))))))
(DFunDef false "inferAppNotFunction" ((PVar "mctx") (PVar "appExpr") (PVar "ft") (PVar "xt") (PVar "r")) (EBlock (DoLet false false (PVar "applied") (EApp (EVar "appSpineArgCount") (EVar "appExpr"))) (DoLet false false (PVar "takes") (EBinOp "-" (EVar "applied") (ELit (LInt 1)))) (DoLet false false (PVar "loc") (EApp (EApp (EVar "appSpanLoc") (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "appExpr"))) (DoExpr (EMatch (EApp (EApp (EMethodRef "map") (EVar "calleeSpelling")) (EApp (EVar "appSpineName") (EVar "appExpr"))) (arm (PCon "Some" (PVar "name")) () (EIf (EBinOp ">=" (EVar "takes") (ELit (LInt 1))) (EBlock (DoLet false false (PVar "msg") (EApp (EApp (EApp (EVar "overAppliedMsg") (EVar "name")) (EVar "takes")) (EVar "applied"))) (DoExpr (EMatch (EApp (EVar "joinedStatementHelp") (EVar "appExpr")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "pushTypeError") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "TNotAFunction")) (EVar "msg"))) (arm (PCon "Some" (PVar "help")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EVar "msg")) (EVar "help")) (EVar "None")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EApp (EVar "notAFunctionMsgFor") (EApp (EVar "Some") (EVar "name"))) (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EApp (EVar "Some") (EVar "name"))))))) (EVar "None")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorHelpFixAt") (EVar "mctx")) (EVar "TNotAFunction")) (EVar "loc")) (EApp (EVar "notAFunctionMsg") (EApp (EApp (EVar "ppTypeHere") (EVar "mctx")) (EVar "ft")))) (EBinOp "|>" (EApp (EVar "wordOperatorOf") (EVar "appExpr")) (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "notAFunctionHint") (EVar "None")))))) (EVar "None"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "r")) (EVar "xt"))) (DoExpr (EVar "r"))))
(DTypeSig false "joinedStatementHelp" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "joinedStatementHelp" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (ETuple (EApp (EVar "appSpineName") (EVar "x")) (EApp (EVar "exprSpanLoc") (EVar "f")) (EApp (EVar "exprSpanLoc") (EVar "x"))) (arm (PTuple (PCon "Some" (PVar "name")) (PCon "Some" (PCon "Loc" PWild PWild (PVar "calleeCol") (PVar "endLine") PWild)) (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "line") (EVar "endLine")) (EBinOp "<=" (EVar "col") (EVar "calleeCol"))) (EBinOp "==" (EApp (EVar "appSpineArgCount") (EVar "x")) (ELit (LInt 0)))))) (EApp (EVar "Some") (EApp (EApp (EVar "joinedStatementText") (EApp (EVar "calleeSpelling") (EVar "name"))) (EVar "line")))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig false "wordOperatorOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "wordOperatorOf" ((PVar "app")) (EMatch (EApp (EVar "stripLocE") (EVar "app")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EMatch (EApp (EVar "stripLocE") (EVar "x")) (arm (PCon "EVar" (PVar "name")) () (EApp (EApp (EVar "orElseOpt") (EApp (EVar "wordOperatorHint") (EVar "name"))) (EApp (EVar "wordOperatorOf") (EVar "f")))) (arm PWild () (EApp (EVar "wordOperatorOf") (EVar "f"))))) (arm PWild () (EVar "None"))))
