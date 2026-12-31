# META
source_lines=324
stages=DESUGAR,MARK
# SOURCE
-- The exhaustiveness and redundancy of a `match` and of a binder's patterns.  A check is
-- scheduled where the pattern is inferred and run at the module's end
-- (`checkDeferredMatches`), when the scrutinee's type is known.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_diag_text.{
  binderNonExhaustiveMsg, locKey, nonExhaustiveMatchWarning, tyOfMsg,
  unreachableAltWarning, unreachableArmWarning, writtenDiag
}
import types.tc_types.{TcEnv(..), ModuleCtx}
import types.tc_groups.{exprLoc}
import types.tc_state.{mctxAt}
import types.tc_mono.{matchCol0Type, tupleMono}
import types.tc_expr_shape.{patIsVar}
import types.tc_held.{CheckedArms(..)}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{
  isWildPat, patHasOr, patLoc, stripLocP, Arm(..), Expr(..), Guard(..), Lit(..),
  Loc(..), Pat(..), TabKey(..), orElseLoc
}
import types.repr.{Mono(..), normalize}
import support.ordmap.{
  omHasKey,
  omInsert,
  omSize,
  OrdMap,
}
import types.publish.{TcDiag(..), Behind(..)}
import support.util.{
  allList,
  listLen,
  filterList,
}
import frontend.exhaust.{
  HeadRows(..),
  desugarPat,
  Oracle,
  escapesHeads,
  headKey,
  noHeadRows,
  noteHeads,
  oGetCtors,
  oracleForPats,
  patHasRange,
  patUnreachable,
  renderWitness,
  respelledWitness,
  unreachableAlts,
  useful,
  usefulWitness,
}
import frontend.desugar.{exprSpanLoc}
import list.{findMap, last}

export
scheduleMatchChecks : TcEnv -> Mono -> CheckedArms -> Option Loc -> Unit
scheduleMatchChecks env scrutTy arms loc = match normalize scrutTy
  TVar _ =>
    env.teDyn.dcModule.mcCells.matchChecksDeferred :=
      (scrutTy, arms, loc)
        :: env.teDyn.dcModule.mcCells.matchChecksDeferred.value
  _ => checkMatchChecks (mctxAt loc env.teDyn.dcModule) scrutTy arms

-- A `let` pattern or lambda parameter is judged as the single arm of a match
-- on its own type, at the binding.  The parameters of one binding are judged as
-- one tuple pattern, so a binding with several refutable parameters warns once,
-- not once per parameter.
export
checkBinderPats : TcEnv -> List Mono -> List Pat -> Unit
checkBinderPats env [t] [p] = checkBinderPat env t p
checkBinderPats env ts ps
  | allList patIsVar ps = ()
  | otherwise = checkBinderPat env (tupleMono ts) (PTuple ps)

export
checkBinderPat : TcEnv -> Mono -> Pat -> Unit
checkBinderPat env ty pat =
  if patIsVar pat then
    ()
  else
    scheduleMatchChecks env ty (BinderPat pat) env.teDyn.dcModule.mcLoc

-- Where a binder's pattern is written: a parameter list, which no source writes as
-- one pattern, is at its first parameter that is no variable or wildcard.
binderPlace : Pat -> Option Loc
binderPlace (PTuple ps) =
  let tests p = not (patIsVar p || isWildPat (stripLocP p))
  findMap patLoc (filterList tests ps)
binderPlace pat = patLoc pat

-- A match's warnings are located at the match through its last arm.  The
-- match's own span runs on over any comment or blank line that follows, on the
-- last arm's line or after it, so it is cut at the end of the last arm.  On
-- that arm's own line the cut takes the body's own span (its `ELoc`): the
-- parts of an unwrapped body do not reach its end (a field access's name has
-- no span).
export
matchWarningLoc : Option Loc -> List Arm -> Option Loc
matchWarningLoc (Some (Loc f sl sc el ec)) arms = match last arms
  Some (Arm _ _ body) => match exprSpanLoc body
    Some (Loc _ _ _ bel bec) if bel < el => Some (Loc f sl sc bel bec)
    _ => match exprLoc body
      Some (Loc _ _ _ bel bec) if bel == el && bec < ec =>
        Some (Loc f sl sc bel bec)
      _ => Some (Loc f sl sc el ec)
  None => Some (Loc f sl sc el ec)
matchWarningLoc None _ = None

-- A scrutinee whose type is still unknown after its arms (only literal, variable
-- and wildcard patterns, e.g. a lambda's parameter matched against integer
-- literals) is checked at the module's end instead, once `settleDeferredPatLits`
-- has given it its type, so the warning names it (`non-exhaustive match on U8`).
checkMatchChecks : ModuleCtx -> Mono -> CheckedArms -> Unit
checkMatchChecks mctx scrutTy checked =
  checkMatchExhaustive mctx scrutTy checked
  checkMatchRedundant mctx scrutTy (armsOf checked)

-- A binder's pattern is an arm whose body nothing reads.
armsOf : CheckedArms -> List Arm
armsOf (MatchArms arms) = arms
armsOf (BinderPat pat) = [Arm pat [] (ELit LUnit)]

export
checkDeferredMatches : ModuleCtx -> List (Mono, CheckedArms, Option Loc) -> Unit
checkDeferredMatches mctx matches =
  each
    ((scrutTy, arms, loc) => checkMatchChecks (mctxAt loc mctx) scrutTy arms)
    matches

-- Warn if an all-wildcard query is still useful against the matrix of the
-- non-guarded arms — i.e. some scrutinee value escapes every arm.  Guarded arms
-- are excluded (their guard may fail at runtime), matching the reference.
--
-- `matchWarnings` is the channel for a typecheck-stage warning, so a push carries its own
-- `W-*` code: `diagOfTypeWarning` passes the code straight to `--json`, and `codeKind` derives
-- the JSON kind from its prefix.  A demoted error must not be pushed through `recordTypeError`
-- as a severity-2 diagnostic instead: that arms `typeErrorsSticky` and bumps `errorsDetected`
-- whatever the severity, so the warning would still abort `build` and `run`.
checkMatchExhaustive : ModuleCtx -> Mono -> CheckedArms -> Unit
checkMatchExhaustive mctx scrutTy checked =
  let arms = armsOf checked
  let rows = nonGuardedRows mctx arms
  let oracle = armsOracle mctx arms
  if useful oracle (matchCol0Type scrutTy) rows [PWild] then
    let binder = match checked
      BinderPat pat => Some pat
      MatchArms _ => None
    let (msg, help) = nonExhaustiveMsg mctx oracle scrutTy rows (isSome binder)
    -- A let-bound function is nested one-parameter lambdas that share the
    -- binding's location; the first refutable parameter's warning is the one.
    let key = if isSome binder then locKey mctx.mcLoc else ""
    if key /= "" && omHasKey key mctx.mcCells.bindersWarned.value then
      ()
    else
      if key /= "" then
        mctx.mcCells.bindersWarned :=
          omInsert key () mctx.mcCells.bindersWarned.value
      let at = andThen binder binderPlace
      let warning =
        TcDiag WNonexhaustive 2 (orElseLoc at mctx.mcLoc) msg help None TcAlone
      mctx.mcCells.matchWarnings :=
        writtenDiag warning :: mctx.mcCells.matchWarnings.value

checkMatchRedundant : ModuleCtx -> Mono -> List Arm -> Unit
checkMatchRedundant mctx scrutTy arms =
  let oracle = armsOracle mctx arms
  let col0 = matchCol0Type scrutTy
  checkRedundantGo
    mctx
    oracle
    col0
    (map (t => map listLen (oGetCtors oracle t)) col0)
    []
    noHeadRows
    arms

-- The match oracle, told whether these arms hold an or-pattern.
armsOracle : ModuleCtx -> List Arm -> Oracle
armsOracle mctx arms =
  oracleForPats mctx.mcCells.matchOracle.value (map ((Arm pat _ _) => pat) arms)

-- PERF: `prec` accumulates the preceding arms' patterns and is PREPENDED to, so
-- it holds them in REVERSE arm order.  Appending (`prec ++ [[dp]]`) would copy the
-- whole accumulator once per arm: O(N²) allocation on a match with many arms.
--
-- Reversing the rows is sound because `useful` is a predicate over the set of
-- matrix rows ("does some value match the query and no row?"): `specializeCon` /
-- `specializeLit` / `defaultMatrix` are row-wise filters, and the only decision
-- that reads rows in order is `columnCtors`, which just needs SOME column-0
-- constructor to name the column's type — and it is consulted only when `col0`
-- is `None`, i.e. when the scrutinee type has no concrete head, in which case no
-- arm carries a constructor pattern and there is no head constructor to find in
-- either order.
checkRedundantGo : ModuleCtx ->
  Oracle ->
  Option TabKey ->
  Option (Option Int) ->
  List (List Pat) ->
  HeadRows ->
  List Arm ->
  Unit
checkRedundantGo mctx oracle col0 width p0 h0 l0 = go p0 h0 l0
  where
    go _ _ [] = ()
    go prec heads ((Arm pat gs body) :: rest) =
      let dp = desugarPat mctx.mcCells.matchOracle.value pat
      let here = orElseLoc (patLoc pat) (orElseLoc (exprLoc body) mctx.mcLoc)
      let warn loc = pushMatchWarning mctx (orElseLoc loc here)
      let dead = armUnreachable oracle col0 width prec heads dp
      if dead then
        warn None WUnreachableArm unreachableArmWarning
      else if not (patHasRange pat)
        && (heads.hrUnkeyed || not (eachNewHead heads.hrKeys dp)) then
        -- A range is not in the covered matrix, so alternatives beside one cannot be
        -- judged against it.
        each
          ((alt, loc) => warn loc WUnreachableAlt (unreachableAltWarning alt))
          (unreachableAlts oracle col0 prec (armIsUnguarded gs) pat)
      -- Only UNGUARDED, range-free arms contribute to the covered set: a guarded arm
      -- may not fire, and a range covers part of its type that the matrix cannot name
      -- (patHasRange) — either would produce a false "redundant" on a later arm.  An
      -- unreachable arm covers nothing that the ones before it do not.
      let contributes = not dead && armIsUnguarded gs && not (patHasRange pat)
      let prec2 = if contributes then [dp] :: prec else prec
      let heads2 = if contributes then noteHeads dp heads else heads
      go prec2 heads2 rest

pushMatchWarning : ModuleCtx -> Option Loc -> DiagCode -> String -> Unit
pushMatchWarning mctx loc code msg =
  mctx.mcCells.matchWarnings :=
    TcDiag code 2 loc msg None None TcAlone :: mctx.mcCells.matchWarnings.value

-- PERF fast path.  `patUnreachable` runs the full Maranget `useful` recursion, which
-- re-scans EVERY preceding row — so the fold as a whole is O(arms²) on a wide match.
-- But an arm headed by a constructor or a literal can only be unreachable if some
-- preceding row matches a value of that head, and the only rows that can are the ones
-- with the same head and the ones whose head is no single constructor or literal.
-- When neither exists the arm is reachable, and the recursion is skipped; the same holds
-- at an argument of a constructor for the rows that constructor heads (`escapesHeads`).
--
-- [heads] are the head keys of the preceding contributing rows.  Erring towards
-- `patUnreachable` only costs the fast path and falls back to the exact check, never an
-- answer.
--
-- A wildcard arm is reachable while some constructor of the scrutinee's type heads no
-- preceding row.  [width] is the constructor count of that type, `Some None` for a
-- type with no constructor set, whose keyed rows (literals) never cover it, and `None`
-- where the scrutinee's type is unknown.
armUnreachable : Oracle ->
  Option TabKey ->
  Option (Option Int) ->
  List (List Pat) ->
  HeadRows ->
  Pat ->
  Bool
armUnreachable oracle col0 width prec heads dp = not (roomForWild heads dp || escapesHeads heads dp) && patUnreachable oracle col0 prec dp
  where
    roomForWild rows p =
      not rows.hrUnkeyed && isWildPat p && headsLeaveRoom width rows.hrKeys

-- [dp] is an or-pattern whose alternatives have head keys of their own, none in
-- [heads], and hold no or-pattern: a value reaches each of them.
eachNewHead : OrdMap (List HeadRows) -> Pat -> Bool
eachNewHead heads0 (POr alts0) = not (any patHasOr alts0) && go heads0 alts0
  where
    go _ [] = True
    go heads (alt :: alts) = match headKey alt
      Some key if not (omHasKey key heads) => go (omInsert key [] heads) alts
      _ => False
eachNewHead _ _ = False

headsLeaveRoom : Option (Option Int) -> OrdMap (List HeadRows) -> Bool
headsLeaveRoom (Some (Some n)) heads = omSize heads < n
headsLeaveRoom (Some None) _ = True
headsLeaveRoom None _ = False

-- Only UNGUARDED arms contribute to the covered set (a guarded arm may not fire).
armIsUnguarded : List Guard -> Bool
armIsUnguarded [] = True
armIsUnguarded (_ :: _) = False

-- Build the specialised warning: recover a concrete uncovered pattern (the
-- Maranget witness) and name it, plus the scrutinee type when it has a real
-- head name.  Without a witness the search gave up (`exhaust_search`), and the
-- warning says that instead of claiming a missing case.  Actionable-fix hint (F dimension): when a witness IS
-- recoverable, return a concrete-edit suggestion using the witness string
-- VERBATIM (so `Triangle _` reads as `Triangle _`, not `Triangle`) as the
-- `Some` help, which the message does not repeat.  #159: returns
-- `(message, Option help)` so the caller can stash both in the warning's TcDiag —
-- no more message-keyed help side channel.
nonExhaustiveMsg : ModuleCtx ->
  Oracle ->
  Mono ->
  List (List Pat) ->
  Bool ->
  (String, Option String)
nonExhaustiveMsg mctx oracle scrutTy rows binder =
  match usefulWitness oracle (matchCol0Type scrutTy) rows 1
    Some (w :: _) =>
      let witnessStr =
        renderWitness (respelledWitness mctx.mcCells.matchOracle.value w)
      if binder then
        let (msg, hint) =
          binderNonExhaustiveMsg (matchCol0Type scrutTy) witnessStr
        (msg, Some hint)
      else
        let hint =
          if witnessStr == "_" then
            "add a `_ => ...` arm"
          else
            "add a `\{witnessStr} => ...` arm or a `_` wildcard"
        let msg =
          "Warning: non-exhaustive match\{tyOfMsg (matchCol0Type scrutTy)}: missing `\{witnessStr}`"
        (msg, Some hint)
    _ => (nonExhaustiveMatchWarning, Some "add a `_ => ...` arm")

-- one single-column matrix row per non-guarded arm (its desugared pattern)
nonGuardedRows : ModuleCtx -> List Arm -> List (List Pat)
nonGuardedRows _mctx [] = []
nonGuardedRows mctx ((Arm pat [] _) :: rest) =
  [desugarPat mctx.mcCells.matchOracle.value pat] :: nonGuardedRows mctx rest
nonGuardedRows mctx ((Arm _ _ _) :: rest) = nonGuardedRows mctx rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "binderNonExhaustiveMsg" false) (mem "locKey" false) (mem "nonExhaustiveMatchWarning" false) (mem "tyOfMsg" false) (mem "unreachableAltWarning" false) (mem "unreachableArmWarning" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchCol0Type" false) (mem "tupleMono" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "patIsVar" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "CheckedArms" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "patHasOr" false) (mem "patLoc" false) (mem "stripLocP" false) (mem "Arm" true) (mem "Expr" true) (mem "Guard" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "TabKey" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "listLen" false) (mem "filterList" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "HeadRows" true) (mem "desugarPat" false) (mem "Oracle" false) (mem "escapesHeads" false) (mem "headKey" false) (mem "noHeadRows" false) (mem "noteHeads" false) (mem "oGetCtors" false) (mem "oracleForPats" false) (mem "patHasRange" false) (mem "patUnreachable" false) (mem "renderWitness" false) (mem "respelledWitness" false) (mem "unreachableAlts" false) (mem "useful" false) (mem "usefulWitness" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false))))
(DTypeSig true "scheduleMatchChecks" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "scheduleMatchChecks" ((PVar "env") (PVar "scrutTy") (PVar "arms") (PVar "loc")) (EMatch (EApp (EVar "normalize") (EVar "scrutTy")) (arm (PCon "TVar" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred")) (EBinOp "::" (ETuple (EVar "scrutTy") (EVar "arms") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred") "value")))) (arm PWild () (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig true "checkBinderPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "checkBinderPats" ((PVar "env") (PList (PVar "t")) (PList (PVar "p"))) (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EVar "t")) (EVar "p")))
(DFunDef false "checkBinderPats" ((PVar "env") (PVar "ts") (PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "patIsVar")) (EVar "ps")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "tupleMono") (EVar "ts"))) (EApp (EVar "PTuple") (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "checkBinderPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "checkBinderPat" ((PVar "env") (PVar "ty") (PVar "pat")) (EIf (EApp (EVar "patIsVar") (EVar "pat")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "ty")) (EApp (EVar "BinderPat") (EVar "pat"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))))
(DTypeSig false "binderPlace" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "binderPlace" ((PCon "PTuple" (PVar "ps"))) (EBlock (DoLet false true (PVar "tests") (ELam ((PVar "p")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "patIsVar") (EVar "p")) (EApp (EVar "isWildPat") (EApp (EVar "stripLocP") (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EApp (EApp (EVar "filterList") (EVar "tests")) (EVar "ps"))))))
(DFunDef false "binderPlace" ((PVar "pat")) (EApp (EVar "patLoc") (EVar "pat")))
(DTypeSig true "matchWarningLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "matchWarningLoc" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PVar "arms")) (EMatch (EApp (EVar "last") (EVar "arms")) (arm (PCon "Some" (PCon "Arm" PWild PWild (PVar "body"))) () (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "<" (EVar "bel") (EVar "el")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EMatch (EApp (EVar "exprLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "bel") (EVar "el")) (EBinOp "<" (EVar "bec") (EVar "ec"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))
(DFunDef false "matchWarningLoc" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "checkMatchChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyCon "Unit")))))
(DFunDef false "checkMatchChecks" ((PVar "mctx") (PVar "scrutTy") (PVar "checked")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchExhaustive") (EVar "mctx")) (EVar "scrutTy")) (EVar "checked"))) (DoExpr (EApp (EApp (EApp (EVar "checkMatchRedundant") (EVar "mctx")) (EVar "scrutTy")) (EApp (EVar "armsOf") (EVar "checked"))))))
(DTypeSig false "armsOf" (TyFun (TyCon "CheckedArms") (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "armsOf" ((PCon "MatchArms" (PVar "arms"))) (EVar "arms"))
(DFunDef false "armsOf" ((PCon "BinderPat" (PVar "pat"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit")))))
(DTypeSig true "checkDeferredMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "CheckedArms") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkDeferredMatches" ((PVar "mctx") (PVar "matches")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "scrutTy") (PVar "arms") (PVar "loc"))) (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "scrutTy")) (EVar "arms")))) (EVar "matches")))
(DTypeSig false "checkMatchExhaustive" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyCon "Unit")))))
(DFunDef false "checkMatchExhaustive" ((PVar "mctx") (PVar "scrutTy") (PVar "checked")) (EBlock (DoLet false false (PVar "arms") (EApp (EVar "armsOf") (EVar "checked"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (EListLit (EVar "PWild"))) (EBlock (DoLet false false (PVar "binder") (EMatch (EVar "checked") (arm (PCon "BinderPat" (PVar "pat")) () (EApp (EVar "Some") (EVar "pat"))) (arm (PCon "MatchArms" PWild) () (EVar "None")))) (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EVar "nonExhaustiveMsg") (EVar "mctx")) (EVar "oracle")) (EVar "scrutTy")) (EVar "rows")) (EApp (EVar "isSome") (EVar "binder")))) (DoLet false false (PVar "key") (EIf (EApp (EVar "isSome") (EVar "binder")) (EApp (EVar "locKey") (EFieldAccess (EVar "mctx") "mcLoc")) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit) (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit))) (DoLet false false (PVar "at") (EApp (EApp (EVar "andThen") (EVar "binder")) (EVar "binderPlace"))) (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WNonexhaustive")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EVar "writtenDiag") (EVar "warning")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))))))) (ELit LUnit)))))
(DTypeSig false "checkMatchRedundant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchRedundant" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "col0") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRedundantGo") (EVar "mctx")) (EVar "oracle")) (EVar "col0")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "map") (EVar "listLen")) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t"))))) (EVar "col0"))) (EListLit)) (EVar "noHeadRows")) (EVar "arms")))))
(DTypeSig false "armsOracle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Oracle"))))
(DFunDef false "armsOracle" ((PVar "mctx") (PVar "arms")) (EApp (EApp (EVar "oracleForPats") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EApp (EApp (EVar "map") (ELam ((PCon "Arm" (PVar "pat") PWild PWild)) (EVar "pat"))) (EVar "arms"))))
(DTypeSig false "checkRedundantGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))))))
(DFunDef false "checkRedundantGo" ((PVar "mctx") (PVar "oracle") (PVar "col0") (PVar "width") (PVar "p0") (PVar "h0") (PVar "l0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ELit LUnit)) (clause ((PVar "prec") (PVar "heads") (PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dp") (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "pat"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprLoc") (EVar "body"))) (EFieldAccess (EVar "mctx") "mcLoc")))) (DoLet false true (PVar "warn") (ELam ((PVar "loc")) (EApp (EApp (EVar "pushMatchWarning") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "here"))))) (DoLet false false (PVar "dead") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "width")) (EVar "prec")) (EVar "heads")) (EVar "dp"))) (DoExpr (EIf (EVar "dead") (EApp (EApp (EApp (EVar "warn") (EVar "None")) (EVar "WUnreachableArm")) (EVar "unreachableArmWarning")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))) (EBinOp "||" (EFieldAccess (EVar "heads") "hrUnkeyed") (EApp (EVar "not") (EApp (EApp (EVar "eachNewHead") (EFieldAccess (EVar "heads") "hrKeys")) (EVar "dp"))))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "alt") (PVar "loc"))) (EApp (EApp (EApp (EVar "warn") (EVar "loc")) (EVar "WUnreachableAlt")) (EApp (EVar "unreachableAltWarning") (EVar "alt"))))) (EApp (EApp (EApp (EApp (EApp (EVar "unreachableAlts") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EVar "pat"))) (ELit LUnit)))) (DoLet false false (PVar "contributes") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "dead")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))))) (DoLet false false (PVar "prec2") (EIf (EVar "contributes") (EBinOp "::" (EListLit (EVar "dp")) (EVar "prec")) (EVar "prec"))) (DoLet false false (PVar "heads2") (EIf (EVar "contributes") (EApp (EApp (EVar "noteHeads") (EVar "dp")) (EVar "heads")) (EVar "heads"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "prec2")) (EVar "heads2")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "p0")) (EVar "h0")) (EVar "l0"))))
(DTypeSig false "pushMatchWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushMatchWarning" ((PVar "mctx") (PVar "loc") (PVar "code") (PVar "msg")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 2))) (EVar "loc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))
(DTypeSig false "armUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))))))
(DFunDef false "armUnreachable" ((PVar "oracle") (PVar "col0") (PVar "width") (PVar "prec") (PVar "heads") (PVar "dp")) (ELetGroup ((lgb "roomForWild" (clause ((PVar "rows") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rows") "hrUnkeyed")) (EApp (EVar "isWildPat") (EVar "p"))) (EApp (EApp (EVar "headsLeaveRoom") (EVar "width")) (EFieldAccess (EVar "rows") "hrKeys")))))) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "roomForWild") (EVar "heads")) (EVar "dp")) (EApp (EApp (EVar "escapesHeads") (EVar "heads")) (EVar "dp")))) (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EVar "dp")))))
(DTypeSig false "eachNewHead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "eachNewHead" ((PVar "heads0") (PCon "POr" (PVar "alts0"))) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "heads") (PCons (PVar "alt") (PVar "alts"))) (EMatch (EApp (EVar "headKey") (EVar "alt")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "heads"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "heads"))) (EVar "alts"))) (arm PWild () (EVar "False")))))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "patHasOr")) (EVar "alts0"))) (EApp (EApp (EVar "go") (EVar "heads0")) (EVar "alts0")))))
(DFunDef false "eachNewHead" (PWild PWild) (EVar "False"))
(DTypeSig false "headsLeaveRoom" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyCon "Bool"))))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "Some" (PVar "n"))) (PVar "heads")) (EBinOp "<" (EApp (EVar "omSize") (EVar "heads")) (EVar "n")))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "None")) PWild) (EVar "True"))
(DFunDef false "headsLeaveRoom" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "armIsUnguarded" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))
(DFunDef false "armIsUnguarded" ((PList)) (EVar "True"))
(DFunDef false "armIsUnguarded" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "nonExhaustiveMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "nonExhaustiveMsg" ((PVar "mctx") (PVar "oracle") (PVar "scrutTy") (PVar "rows") (PVar "binder")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "witnessStr") (EApp (EVar "renderWitness") (EApp (EApp (EVar "respelledWitness") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "w")))) (DoExpr (EIf (EVar "binder") (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EApp (EApp (EVar "binderNonExhaustiveMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "witnessStr"))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))) (EBlock (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EVar "witnessStr") (ELit (LString "_"))) (ELit (LString "add a `_ => ...` arm")) (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString " => ...` arm or a `_` wildcard"))))) (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive match")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`")))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))))))) (arm PWild () (ETuple (EVar "nonExhaustiveMatchWarning") (EApp (EVar "Some") (ELit (LString "add a `_ => ...` arm")))))))
(DTypeSig false "nonGuardedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "nonGuardedRows" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" (PVar "pat") (PList) PWild) (PVar "rest"))) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest"))))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" PWild PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "binderNonExhaustiveMsg" false) (mem "locKey" false) (mem "nonExhaustiveMatchWarning" false) (mem "tyOfMsg" false) (mem "unreachableAltWarning" false) (mem "unreachableArmWarning" false) (mem "writtenDiag" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "exprLoc" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAt" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "matchCol0Type" false) (mem "tupleMono" false))))
(DUse false (UseGroup ("types" "tc_expr_shape") ((mem "patIsVar" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "CheckedArms" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "isWildPat" false) (mem "patHasOr" false) (mem "patLoc" false) (mem "stripLocP" false) (mem "Arm" true) (mem "Expr" true) (mem "Guard" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "TabKey" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omHasKey" false) (mem "omInsert" false) (mem "omSize" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" true) (mem "Behind" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "listLen" false) (mem "filterList" false))))
(DUse false (UseGroup ("frontend" "exhaust") ((mem "HeadRows" true) (mem "desugarPat" false) (mem "Oracle" false) (mem "escapesHeads" false) (mem "headKey" false) (mem "noHeadRows" false) (mem "noteHeads" false) (mem "oGetCtors" false) (mem "oracleForPats" false) (mem "patHasRange" false) (mem "patUnreachable" false) (mem "renderWitness" false) (mem "respelledWitness" false) (mem "unreachableAlts" false) (mem "useful" false) (mem "usefulWitness" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "last" false))))
(DTypeSig true "scheduleMatchChecks" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit"))))))
(DFunDef false "scheduleMatchChecks" ((PVar "env") (PVar "scrutTy") (PVar "arms") (PVar "loc")) (EMatch (EApp (EVar "normalize") (EVar "scrutTy")) (arm (PCon "TVar" PWild) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred")) (EBinOp "::" (ETuple (EVar "scrutTy") (EVar "arms") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcCells") "matchChecksDeferred") "value")))) (arm PWild () (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule"))) (EVar "scrutTy")) (EVar "arms")))))
(DTypeSig true "checkBinderPats" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Unit")))))
(DFunDef false "checkBinderPats" ((PVar "env") (PList (PVar "t")) (PList (PVar "p"))) (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EVar "t")) (EVar "p")))
(DFunDef false "checkBinderPats" ((PVar "env") (PVar "ts") (PVar "ps")) (EIf (EApp (EApp (EVar "allList") (EVar "patIsVar")) (EVar "ps")) (ELit LUnit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "checkBinderPat") (EVar "env")) (EApp (EVar "tupleMono") (EVar "ts"))) (EApp (EVar "PTuple") (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "checkBinderPat" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Mono") (TyFun (TyCon "Pat") (TyCon "Unit")))))
(DFunDef false "checkBinderPat" ((PVar "env") (PVar "ty") (PVar "pat")) (EIf (EApp (EVar "patIsVar") (EVar "pat")) (ELit LUnit) (EApp (EApp (EApp (EApp (EVar "scheduleMatchChecks") (EVar "env")) (EVar "ty")) (EApp (EVar "BinderPat") (EVar "pat"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc"))))
(DTypeSig false "binderPlace" (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "binderPlace" ((PCon "PTuple" (PVar "ps"))) (EBlock (DoLet false true (PVar "tests") (ELam ((PVar "p")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "patIsVar") (EVar "p")) (EApp (EVar "isWildPat") (EApp (EVar "stripLocP") (EVar "p"))))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "patLoc")) (EApp (EApp (EVar "filterList") (EVar "tests")) (EVar "ps"))))))
(DFunDef false "binderPlace" ((PVar "pat")) (EApp (EVar "patLoc") (EVar "pat")))
(DTypeSig true "matchWarningLoc" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "matchWarningLoc" ((PCon "Some" (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (PVar "arms")) (EMatch (EApp (EVar "last") (EVar "arms")) (arm (PCon "Some" (PCon "Arm" PWild PWild (PVar "body"))) () (EMatch (EApp (EVar "exprSpanLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "<" (EVar "bel") (EVar "el")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EMatch (EApp (EVar "exprLoc") (EVar "body")) (arm (PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "bel") (PVar "bec"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "bel") (EVar "el")) (EBinOp "<" (EVar "bec") (EVar "ec"))))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "bel")) (EVar "bec")))) (arm PWild () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec")))))))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EVar "ec"))))))
(DFunDef false "matchWarningLoc" ((PCon "None") PWild) (EVar "None"))
(DTypeSig false "checkMatchChecks" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyCon "Unit")))))
(DFunDef false "checkMatchChecks" ((PVar "mctx") (PVar "scrutTy") (PVar "checked")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "checkMatchExhaustive") (EVar "mctx")) (EVar "scrutTy")) (EVar "checked"))) (DoExpr (EApp (EApp (EApp (EVar "checkMatchRedundant") (EVar "mctx")) (EVar "scrutTy")) (EApp (EVar "armsOf") (EVar "checked"))))))
(DTypeSig false "armsOf" (TyFun (TyCon "CheckedArms") (TyApp (TyCon "List") (TyCon "Arm"))))
(DFunDef false "armsOf" ((PCon "MatchArms" (PVar "arms"))) (EVar "arms"))
(DFunDef false "armsOf" ((PCon "BinderPat" (PVar "pat"))) (EListLit (EApp (EApp (EApp (EVar "Arm") (EVar "pat")) (EListLit)) (EApp (EVar "ELit") (EVar "LUnit")))))
(DTypeSig true "checkDeferredMatches" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Mono") (TyCon "CheckedArms") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyCon "Unit"))))
(DFunDef false "checkDeferredMatches" ((PVar "mctx") (PVar "matches")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "scrutTy") (PVar "arms") (PVar "loc"))) (EApp (EApp (EApp (EVar "checkMatchChecks") (EApp (EApp (EVar "mctxAt") (EVar "loc")) (EVar "mctx"))) (EVar "scrutTy")) (EVar "arms")))) (EVar "matches")))
(DTypeSig false "checkMatchExhaustive" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "CheckedArms") (TyCon "Unit")))))
(DFunDef false "checkMatchExhaustive" ((PVar "mctx") (PVar "scrutTy") (PVar "checked")) (EBlock (DoLet false false (PVar "arms") (EApp (EVar "armsOf") (EVar "checked"))) (DoLet false false (PVar "rows") (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoExpr (EIf (EApp (EApp (EApp (EApp (EVar "useful") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (EListLit (EVar "PWild"))) (EBlock (DoLet false false (PVar "binder") (EMatch (EVar "checked") (arm (PCon "BinderPat" (PVar "pat")) () (EApp (EVar "Some") (EVar "pat"))) (arm (PCon "MatchArms" PWild) () (EVar "None")))) (DoLet false false (PTuple (PVar "msg") (PVar "help")) (EApp (EApp (EApp (EApp (EApp (EVar "nonExhaustiveMsg") (EVar "mctx")) (EVar "oracle")) (EVar "scrutTy")) (EVar "rows")) (EApp (EVar "isSome") (EVar "binder")))) (DoLet false false (PVar "key") (EIf (EApp (EVar "isSome") (EVar "binder")) (EApp (EVar "locKey") (EFieldAccess (EVar "mctx") "mcLoc")) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "omHasKey") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit) (EBlock (DoExpr (EIf (EBinOp "/=" (EVar "key") (ELit (LString ""))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bindersWarned") "value"))) (ELit LUnit))) (DoLet false false (PVar "at") (EApp (EApp (EMethodRef "andThen") (EVar "binder")) (EVar "binderPlace"))) (DoLet false false (PVar "warning") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "WNonexhaustive")) (ELit (LInt 2))) (EApp (EApp (EVar "orElseLoc") (EVar "at")) (EFieldAccess (EVar "mctx") "mcLoc"))) (EVar "msg")) (EVar "help")) (EVar "None")) (EVar "TcAlone"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EVar "writtenDiag") (EVar "warning")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value")))))))) (ELit LUnit)))))
(DTypeSig false "checkMatchRedundant" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))
(DFunDef false "checkMatchRedundant" ((PVar "mctx") (PVar "scrutTy") (PVar "arms")) (EBlock (DoLet false false (PVar "oracle") (EApp (EApp (EVar "armsOracle") (EVar "mctx")) (EVar "arms"))) (DoLet false false (PVar "col0") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkRedundantGo") (EVar "mctx")) (EVar "oracle")) (EVar "col0")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EMethodRef "map") (EVar "listLen")) (EApp (EApp (EVar "oGetCtors") (EVar "oracle")) (EVar "t"))))) (EVar "col0"))) (EListLit)) (EVar "noHeadRows")) (EVar "arms")))))
(DTypeSig false "armsOracle" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Oracle"))))
(DFunDef false "armsOracle" ((PVar "mctx") (PVar "arms")) (EApp (EApp (EVar "oracleForPats") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "Arm" (PVar "pat") PWild PWild)) (EVar "pat"))) (EVar "arms"))))
(DTypeSig false "checkRedundantGo" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Unit")))))))))
(DFunDef false "checkRedundantGo" ((PVar "mctx") (PVar "oracle") (PVar "col0") (PVar "width") (PVar "p0") (PVar "h0") (PVar "l0")) (ELetGroup ((lgb "go" (clause (PWild PWild (PList)) (ELit LUnit)) (clause ((PVar "prec") (PVar "heads") (PCons (PCon "Arm" (PVar "pat") (PVar "gs") (PVar "body")) (PVar "rest"))) (EBlock (DoLet false false (PVar "dp") (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "patLoc") (EVar "pat"))) (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprLoc") (EVar "body"))) (EFieldAccess (EVar "mctx") "mcLoc")))) (DoLet false true (PVar "warn") (ELam ((PVar "loc")) (EApp (EApp (EVar "pushMatchWarning") (EVar "mctx")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EVar "here"))))) (DoLet false false (PVar "dead") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "armUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "width")) (EVar "prec")) (EVar "heads")) (EVar "dp"))) (DoExpr (EIf (EVar "dead") (EApp (EApp (EApp (EVar "warn") (EVar "None")) (EVar "WUnreachableArm")) (EVar "unreachableArmWarning")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))) (EBinOp "||" (EFieldAccess (EVar "heads") "hrUnkeyed") (EApp (EVar "not") (EApp (EApp (EVar "eachNewHead") (EFieldAccess (EVar "heads") "hrKeys")) (EVar "dp"))))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "alt") (PVar "loc"))) (EApp (EApp (EApp (EVar "warn") (EVar "loc")) (EVar "WUnreachableAlt")) (EApp (EVar "unreachableAltWarning") (EVar "alt"))))) (EApp (EApp (EApp (EApp (EApp (EVar "unreachableAlts") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EVar "pat"))) (ELit LUnit)))) (DoLet false false (PVar "contributes") (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "dead")) (EApp (EVar "armIsUnguarded") (EVar "gs"))) (EApp (EVar "not") (EApp (EVar "patHasRange") (EVar "pat"))))) (DoLet false false (PVar "prec2") (EIf (EVar "contributes") (EBinOp "::" (EListLit (EVar "dp")) (EVar "prec")) (EVar "prec"))) (DoLet false false (PVar "heads2") (EIf (EVar "contributes") (EApp (EApp (EVar "noteHeads") (EVar "dp")) (EVar "heads")) (EVar "heads"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "prec2")) (EVar "heads2")) (EVar "rest"))))))) (EApp (EApp (EApp (EVar "go") (EVar "p0")) (EVar "h0")) (EVar "l0"))))
(DTypeSig false "pushMatchWarning" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "pushMatchWarning" ((PVar "mctx") (PVar "loc") (PVar "code") (PVar "msg")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "TcDiag") (EVar "code")) (ELit (LInt 2))) (EVar "loc")) (EVar "msg")) (EVar "None")) (EVar "None")) (EVar "TcAlone")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchWarnings") "value"))))
(DTypeSig false "armUnreachable" (TyFun (TyCon "Oracle") (TyFun (TyApp (TyCon "Option") (TyCon "TabKey")) (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "HeadRows") (TyFun (TyCon "Pat") (TyCon "Bool"))))))))
(DFunDef false "armUnreachable" ((PVar "oracle") (PVar "col0") (PVar "width") (PVar "prec") (PVar "heads") (PVar "dp")) (ELetGroup ((lgb "roomForWild" (clause ((PVar "rows") (PVar "p")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "rows") "hrUnkeyed")) (EApp (EVar "isWildPat") (EVar "p"))) (EApp (EApp (EVar "headsLeaveRoom") (EVar "width")) (EFieldAccess (EVar "rows") "hrKeys")))))) (EBinOp "&&" (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "roomForWild") (EVar "heads")) (EVar "dp")) (EApp (EApp (EVar "escapesHeads") (EVar "heads")) (EVar "dp")))) (EApp (EApp (EApp (EApp (EVar "patUnreachable") (EVar "oracle")) (EVar "col0")) (EVar "prec")) (EVar "dp")))))
(DTypeSig false "eachNewHead" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "eachNewHead" ((PVar "heads0") (PCon "POr" (PVar "alts0"))) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "True")) (clause ((PVar "heads") (PCons (PVar "alt") (PVar "alts"))) (EMatch (EApp (EVar "headKey") (EVar "alt")) (arm (PCon "Some" (PVar "key")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "key")) (EVar "heads"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EListLit)) (EVar "heads"))) (EVar "alts"))) (arm PWild () (EVar "False")))))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "patHasOr")) (EVar "alts0"))) (EApp (EApp (EVar "go") (EVar "heads0")) (EVar "alts0")))))
(DFunDef false "eachNewHead" (PWild PWild) (EVar "False"))
(DTypeSig false "headsLeaveRoom" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "HeadRows"))) (TyCon "Bool"))))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "Some" (PVar "n"))) (PVar "heads")) (EBinOp "<" (EApp (EVar "omSize") (EVar "heads")) (EVar "n")))
(DFunDef false "headsLeaveRoom" ((PCon "Some" (PCon "None")) PWild) (EVar "True"))
(DFunDef false "headsLeaveRoom" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "armIsUnguarded" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Bool")))
(DFunDef false "armIsUnguarded" ((PList)) (EVar "True"))
(DFunDef false "armIsUnguarded" ((PCons PWild PWild)) (EVar "False"))
(DTypeSig false "nonExhaustiveMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Oracle") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "nonExhaustiveMsg" ((PVar "mctx") (PVar "oracle") (PVar "scrutTy") (PVar "rows") (PVar "binder")) (EMatch (EApp (EApp (EApp (EApp (EVar "usefulWitness") (EVar "oracle")) (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PCons (PVar "w") PWild)) () (EBlock (DoLet false false (PVar "witnessStr") (EApp (EVar "renderWitness") (EApp (EApp (EVar "respelledWitness") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "w")))) (DoExpr (EIf (EVar "binder") (EBlock (DoLet false false (PTuple (PVar "msg") (PVar "hint")) (EApp (EApp (EVar "binderNonExhaustiveMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))) (EVar "witnessStr"))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))) (EBlock (DoLet false false (PVar "hint") (EIf (EBinOp "==" (EVar "witnessStr") (ELit (LString "_"))) (ELit (LString "add a `_ => ...` arm")) (EBinOp "++" (EBinOp "++" (ELit (LString "add a `")) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString " => ...` arm or a `_` wildcard"))))) (DoLet false false (PVar "msg") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Warning: non-exhaustive match")) (EApp (EVar "$core.display") (EApp (EVar "tyOfMsg") (EApp (EVar "matchCol0Type") (EVar "scrutTy"))))) (ELit (LString ": missing `"))) (EApp (EVar "$core.display") (EVar "witnessStr"))) (ELit (LString "`")))) (DoExpr (ETuple (EVar "msg") (EApp (EVar "Some") (EVar "hint"))))))))) (arm PWild () (ETuple (EVar "nonExhaustiveMatchWarning") (EApp (EVar "Some") (ELit (LString "add a `_ => ...` arm")))))))
(DTypeSig false "nonGuardedRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Pat"))))))
(DFunDef false "nonGuardedRows" ((PVar "_mctx") (PList)) (EListLit))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" (PVar "pat") (PList) PWild) (PVar "rest"))) (EBinOp "::" (EListLit (EApp (EApp (EVar "desugarPat") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "matchOracle") "value")) (EVar "pat"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest"))))
(DFunDef false "nonGuardedRows" ((PVar "mctx") (PCons (PCon "Arm" PWild PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "nonGuardedRows") (EVar "mctx")) (EVar "rest")))
