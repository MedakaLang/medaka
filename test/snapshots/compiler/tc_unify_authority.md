# META
source_lines=407
stages=DESUGAR,MARK
# SOURCE
-- tc_unify_authority: unification over authorities and the indices of a type: equating two,
-- requiring one to cover another, and widening or substituting an authority variable, with the
-- domain patterns of a path taken apart where a demand reaches one half.
--
-- Spec: EFFECTS section 5, section 6.6.
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{authorityOrderMsg, patternIndexMsg}
import types.tc_authority_report.{
  indexOrders, reportAuthorityFailure, reportIndexFailure
}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{pushTypeError}
import types.tc_goals.{ObligationSite(..)}
import types.tc_recording.{obligationSiteHere}
import types.tc_whole_labels.{keepWholeLabelCandidate}
import types.tc_mono.{newEffvarId, substAuth}
import types.tc_vars.{lowerAuthLevels, reportClosedVariable}
import support.diag_codes.{DiagCode(..)}
import types.effect_authority.{
  Authority(..), Authvar(..), authConsts, authDomainTop, authHasVars,
  authIsPattern, authIsTop, isClosedLevel, scopeLevel, authJoinAll, authNorm,
  authOrder, authRetag, authSplit, authSub, authHolds, authTop, authvarDomain,
  authvarId, authvarIsPattern, authvarLevel, authvarBinder, withoutBound,
  authvarName, authVars, linkAuthvar, linkRefusedAuthvar, markAuthvarPattern,
  authElements
}
import types.effect_domain.{Param(..)}
import support.util.{anyList, filterList, isEmptyL, orElseOpt}
import types.effect_solver as EffectSolver
import map as IdMap

-- An index slot is invariant.  A flexible variable on either side takes the
-- other side as its solution outright — a substitution, as an alias
-- parameter's or an impl head's variable is — so a match or an improvement
-- loop that unifies indices sees progress rather than a pair of pending
-- obligations; two determined terms (constants, rigids, joins) record the
-- equality as the pair of obligations the scope checks.
-- Two terms of different orders are never one authority, since one pattern
-- admits different strings in each (EFFECTS-SEMANTICS §4.1): the equation is
-- refused before a variable can take a solution its domain cannot read.
export
unifyIndex : ModuleCtx -> Authority -> Authority -> Unit
unifyIndex mctx qa qb = unifyIndexAt mctx None qa qb

-- [label]: the row label whose atoms the two authorities are, in two index
-- rows.  A row compares in its label's order alone, where an index that is an
-- authority is held as a path too (EFFECTS-SEMANTICS §2.3, §4.1).
export
unifyIndexAt : ModuleCtx -> Option String -> Authority -> Authority -> Unit
unifyIndexAt mctx label qa qb =
  let a = authNorm qa
  let b = authNorm qb
  match indexOrders a b
    Some orders =>
      pushTypeError mctx TAuthorityDomain (authorityOrderMsg a b orders)
    None => unifyIndexInOrder mctx label a b

unifyIndexInOrder : ModuleCtx -> Option String -> Authority -> Authority -> Unit
unifyIndexInOrder mctx label qa qb = match (qa, qb)
  (AVar a, b) if flexibleIndex mctx a b && not (keptBeside mctx a b) =>
    substituteIndex mctx a b
  (a, AVar b) if flexibleIndex mctx b a => substituteIndex mctx b a
  (a, b) =>
    wantIndexHalf mctx label False a b
    wantIndexHalf mctx label False b a

-- Of two flexible variables made one, the variable whose scope ended is the one kept:
-- the other may still take it, at the level its scope had.
keptBeside : ModuleCtx -> Ref Authvar -> Authority -> Bool
keptBeside mctx cell (AVar other) =
  isClosedLevel (authvarLevel cell)
    && not (isClosedLevel (authvarLevel other))
    && flexibleAuthvar mctx other
keptBeside _ _ _ = False

-- Two qualifiers in an invariant slot are one authority: each lies within the
-- other.  Two written bounds of different orders never are (`unifyIndex`),
-- and that refusal names both, where the half that failed would name one as
-- the bound of the other.  A variable is left to the solver, which gives each
-- side of such an equation its own domain's top (`linkAuthvar`).  A written
-- Product authority and a written pattern are the same case: neither half
-- holds, whatever the two spell.
export
unifyQualifiers : ModuleCtx -> Authority -> Authority -> Unit
unifyQualifiers mctx qa qb =
  let a = authNorm qa
  let b = authNorm qb
  let written t = not (authHasVars t) && not (authIsTop t)
  match orElseOpt (indexOrders a b) (axesBesidePattern a b)
    Some orders if written a && written b =>
      pushTypeError mctx TAuthorityDomain (authorityOrderMsg a b orders)
    _ =>
      keepWholeLabelCandidate mctx a b
      keepWholeLabelCandidate mctx b a
      wantAuthority mctx qa qb
      wantAuthority mctx qb qa

-- The same pair when one of [a] and [b] is a Product's authority, compared
-- axis by axis, and the other a pattern of one order.
axesBesidePattern : Authority -> Authority -> Option (String, String)
axesBesidePattern a b = match (
  authDomainTop a,
  authOrder a,
  authDomainTop b,
  authOrder b,
)
  (PProduct _, _, _, Some ob) => Some ("axes", ob)
  (_, Some oa, PProduct _, _) => Some (oa, "axes")
  _ => None

-- A pattern-ranging cell takes only a pattern-ranging term (EFFECTS-SEMANTICS
-- §4.1): the term's flexible variables are narrowed to patterns with it,
-- since the equation makes them one authority, but an exact element or a
-- variable a caller chooses over the whole domain cannot be, and the
-- equation is refused.
export
substituteIndex : ModuleCtx -> Ref Authvar -> Authority -> Unit
substituteIndex mctx cell term =
  if authvarIsPattern cell && not (authIsPattern term) then
    let fixed = indexOutsidePatterns mctx term
    if isEmptyL fixed then
      fold
        (_ v => if authvarIsPattern v then () else markAuthvarPattern v)
        ()
        (authVars term)
      substituteIndexLinked mctx linkAuthvar cell term
    else
      pushTypeError mctx TAuthorityPattern (patternIndexMsg term)
      substituteIndexLinked mctx linkRefusedAuthvar cell term
  else
    substituteIndexLinked mctx linkAuthvar cell term

-- The operands of [term] no narrowing brings into the pattern range: a
-- constant that is not a pattern, and a rigid variable that is not
-- pattern-ranging.
indexOutsidePatterns : ModuleCtx -> Authority -> List Authority
indexOutsidePatterns mctx term =
  filterList
    (m => match m
      AVar c =>
        not (authvarIsPattern c)
          && IdMap.has (authvarId c) mctx.mcCells.rigidAuthvarsRef.value
      other => not (authIsPattern other))
    (authElements term)

substituteIndexLinked : ModuleCtx ->
  (Ref Authvar -> Authority -> Unit) ->
  Ref Authvar ->
  Authority ->
  Unit
substituteIndexLinked mctx link cell term =
  let level = authvarLevel cell
  if isClosedLevel level then
    reportClosedVariable mctx (authvarId cell) (authvarName cell)
  lowerAuthLevels mctx level term
  if authHasVars term then
    ()
  else
    mctx.mcCells.indexSubstitutedRef :=
      IdMap.insert (authvarId cell) () mctx.mcCells.indexSubstitutedRef.value
  link cell term

export
flexibleIndex : ModuleCtx -> Ref Authvar -> Authority -> Bool
flexibleIndex mctx cell other =
  flexibleAuthvar mctx cell
    && not (anyList (c => authvarId c == authvarId cell) (authVars other))

export
flexibleAuthvar : ModuleCtx -> Ref Authvar -> Bool
flexibleAuthvar mctx cell =
  not (IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value)

export
equateAuthorities : ModuleCtx -> Authority -> Authority -> Unit
equateAuthorities mctx p q =
  let solves term other = match authNorm term
    AVar cell =>
      flexibleIndex mctx cell other && not (isClosedLevel (authvarLevel cell))
    _ => False
  if solves p (authNorm q) || solves q (authNorm p) then
    unifyIndex mctx p q
  else
    absorbElements mctx p q
    absorbElements mctx q p

-- Solves `v = (e | v)`, which holds where [v] covers `e`: [v] becomes `(e | w)`, `w` a new
-- variable, so it may still take more.  Two terms that are no such equation stay as they are.
absorbElements : ModuleCtx -> Authority -> Authority -> Unit
absorbElements mctx variable joined = match (authNorm variable, authNorm joined)
  (AVar cell, AJoin members) if flexibleAuthvar mctx cell
    && not (isClosedLevel (authvarLevel cell) || authvarIsPattern cell) =>
    let isCell m = match m
      AVar c => authvarId c == authvarId cell
      _ => False
    let others = filterList (m => not (isCell m)) members
    let rest =
      Ref
        (AUnbound
          (newEffvarId mctx.mcGraph ())
          (authvarLevel cell)
          (authvarDomain cell)
          False
          (map withoutBound (authvarBinder cell)))
    if anyList isCell members && isNone (indexOrders variable joined) then
      substituteIndexLinked
        mctx
        linkAuthvar
        cell
        (authJoinAll (AVar rest :: others))
  _ => ()

-- `lower ⊑ upper`, as an obligation of the open inference scope, or decided
-- on the spot outside one (an annotation checked at top level).
-- The terms are recorded normalised: a cell already linked when the
-- obligation is recorded (an alias parameter standing for a written index)
-- is the written term it stands for, and only a cell the scope solves
-- afterwards reads as a solved bound in a report (`esfWrittenUpper`).
export
wantAuthority : ModuleCtx -> Authority -> Authority -> Unit
wantAuthority mctx lower upper = wantAuthorityWith mctx False lower upper

-- A type with no bound equated with one qualified by [upper].  [invariant] says the two
-- are parts of a type in a slot that is not covariant, where a report at the whole says
-- which part it is about.
export
wantPlainWithin : ModuleCtx -> Bool -> Authority -> Unit
wantPlainWithin mctx invariant upper =
  let demand = if invariant then PlainPart else Inclusion
  each
    ((lower, hi) => wantAuthorityOne mctx None None None demand lower hi)
    (authSplit (authTop (authDomainTop upper)) upper)

-- [exact]: this obligation is one half of an index equality, so its failure
-- is reported as an index mismatch, once for both halves.
export
wantAuthorityWith : ModuleCtx -> Bool -> Authority -> Authority -> Unit
wantAuthorityWith mctx exact lower upper =
  wantAuthorityFrom mctx None None exact lower upper

-- [origin]: the binding whose scheme carried this obligation as a residual,
-- when it is one re-emitted at a use of that binding.  [reading]: the authority of the
-- value, where [lower] is the top it is read as in another order.
-- Against a Product tuple that holds variables the obligation is one per axis
-- (`authSplit`), so a variable on an axis is solved from its own axis.
export
wantAuthorityFrom : ModuleCtx ->
  Option String ->
  Option Authority ->
  Bool ->
  Authority ->
  Authority ->
  Unit
wantAuthorityFrom mctx origin reading exact lower upper =
  let demand = if exact then IndexMatch else Inclusion
  let want =
    pair =>
      wantAuthorityOne mctx None origin reading demand (fst pair) (snd pair)
  fold
    (_ pair =>
      want pair
      if not exact then each want (pathReading pair))
    ()
    (authSplit lower upper)

-- A qualifier written with no label can be read at a label that takes a path,
-- where `..` climbs, as well as at one that takes text, so a value lies within
-- its elements only when it does in both orders.  The path order's half, unless
-- the text order's already says as much.
pathReading : (Authority, Authority) -> List (Authority, Authority)
pathReading (lower, upper) =
  let asPath = authRetag (PPath None) upper
  let textAdmits = authSub lower upper || isNone (authConsts (authNorm lower))
  match authConsts (authNorm upper)
    Some ((PPrefix (Some _)) :: _) =>
      if textAdmits && not (authSub lower asPath) then [(lower, asPath)] else []
    _ => []

-- One half of an index equality, [label] its row label when the two sides
-- are atoms of two index rows.  [covering]: an index row's atom that its
-- other side must cover, having no tail to take it, which is an obligation in
-- one direction only, so a failure reads as the atom not covered rather than
-- as two indices that differ.
export
wantIndexHalf : ModuleCtx ->
  Option String ->
  Bool ->
  Authority ->
  Authority ->
  Unit
wantIndexHalf mctx label covering lower upper =
  let demand = if covering then IndexCover else IndexMatch
  fold
    (_ pair =>
      wantAuthorityOne mctx label None None demand (fst pair) (snd pair))
    ()
    (authSplit lower upper)

-- What an authority obligation asks: that the lower bound lie within the upper,
-- or one half of an index equality, which an uncovered row atom ([IndexCover])
-- states in one direction only.
-- [PlainPart] is an inclusion, of a type with no bound that must be one with the bound.
data AuthorityDemand = Inclusion | PlainPart | IndexMatch | IndexCover

isIndexHalf : AuthorityDemand -> Bool
isIndexHalf (Inclusion | PlainPart) = False
isIndexHalf (IndexMatch | IndexCover) = True

isPlainPart : AuthorityDemand -> Bool
isPlainPart PlainPart = True
isPlainPart _ = False

isCovering : AuthorityDemand -> Bool
isCovering IndexCover = True
isCovering _ = False

-- [label]: the row label the obligation is an atom's, which compares in the
-- label's order alone; a value's or an index authority's is held as a path
-- too.  A value's path half is its own obligation (`pathReading`); an index
-- equality's is decided with it.
wantAuthorityOne : ModuleCtx ->
  Option String ->
  Option String ->
  Option Authority ->
  AuthorityDemand ->
  Authority ->
  Authority ->
  Unit
wantAuthorityOne mctx label origin reading demand lower upper
  | EffectSolver.hasSummaryScope mctx.mcCells.effectSummaries =
    EffectSolver.recordAuthorityAt
      mctx.mcCells.effectSummaries
      label
      origin
      reading
      (isIndexHalf demand)
      { obligationSiteHere mctx (isCovering demand) |
        osPlainPart = isPlainPart demand,
      }
      (authNorm lower)
      (authNorm upper)
  | isNone label && isIndexHalf demand && authHolds lower upper = ()
  | (isSome label || not (isIndexHalf demand)) && authSub lower upper = ()
  | otherwise = match solveFlexibleUpper mctx lower upper
    True => ()
    False =>
      if isIndexHalf demand then
        reportIndexFailure mctx (isCovering demand) mctx.mcLoc lower upper
      else
        reportAuthorityFailure mctx mctx.mcLoc origin lower upper

-- Outside a scope, a flexible upper variable takes the lower bound as its
-- solution, widened as the scoped solver widens a solution
-- (`widenOpenedFor`).  Once solved it is no longer a variable, so a later
-- obligation is checked against that solution; a variable is never linked to
-- a join containing itself, which normalisation would follow forever.  A
-- rigid or concrete upper that does not cover fails.
solveFlexibleUpper : ModuleCtx -> Authority -> Authority -> Bool
solveFlexibleUpper mctx lower upper = match authNorm upper
  AVar cell =>
    if IdMap.has (authvarId cell) mctx.mcCells.rigidAuthvarsRef.value then
      False
    else match withoutVar cell lower
      [] => True
      rest =>
        linkAuthvar
          cell
          (widenOpenedFor mctx (authvarLevel cell) (authJoinAll rest))
        True
  _ => False

-- A term's join members other than [cell] (`κ ⊔ x ⊑ κ` asks only `x ⊑ κ`).
withoutVar : Ref Authvar -> Authority -> List Authority
withoutVar cell q =
  let members = match authNorm q
    AJoin ms => ms
    other => [other]
  filterList
    (m => match m
      AVar c => authvarId c /= authvarId cell
      _ => True)
    members

-- An existential a pattern opened is scoped to its arm or clause, which runs
-- one level deeper than anything older (`openExistentialScope`).  The arm's
-- own close checks what the arm's inference bound to it, but a relation between
-- authorities or rows is solved later, at the binding's close, and its solution can
-- name the opened authority for a variable older than the arm (a clause
-- parameter's index, a binding's row).  Such a solution is widened: the
-- opened authority becomes its domain's top, the §4 over-approximation a
-- sourceless opened authority publishes as.  A variable as young as the arm
-- keeps it, since it cannot leave the arm.
export
widenOpenedFor : ModuleCtx -> Int -> Authority -> Authority
widenOpenedFor mctx level q =
  let asub =
    flatMap
      (c =>
        if IdMap.has (authvarId c) mctx.mcCells.openedAuthvarsRef.value
          && scopeLevel (authvarLevel c) > level then
          [(authvarId c, authTop (authvarDomain c))]
        else
          [])
      (authVars q)
  substAuth asub q
# DESUGAR
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityOrderMsg" false) (mem "patternIndexMsg" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "indexOrders" false) (mem "reportAuthorityFailure" false) (mem "reportIndexFailure" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "ObligationSite" true))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "obligationSiteHere" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "keepWholeLabelCandidate" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "newEffvarId" false) (mem "substAuth" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "lowerAuthLevels" false) (mem "reportClosedVariable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsPattern" false) (mem "authIsTop" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authRetag" false) (mem "authSplit" false) (mem "authSub" false) (mem "authHolds" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "authvarBinder" false) (mem "withoutBound" false) (mem "authvarName" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "linkRefusedAuthvar" false) (mem "markAuthvarPattern" false) (mem "authElements" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "orElseOpt" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "unifyIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyIndex" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EVar "None")) (EVar "qa")) (EVar "qb")))
(DTypeSig true "unifyIndexAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexAt" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unifyIndexInOrder") (EVar "mctx")) (EVar "label")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "unifyIndexInOrder" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexInOrder" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EMatch (ETuple (EVar "qa") (EVar "qb")) (arm (PTuple (PCon "AVar" (PVar "a")) (PVar "b")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "a")) (EVar "b")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "keptBeside") (EVar "mctx")) (EVar "a")) (EVar "b")))))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "a")) (EVar "b"))) (arm (PTuple (PVar "a") (PCon "AVar" (PVar "b"))) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "b")) (EVar "a")))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "b")) (EVar "a"))) (arm (PTuple (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "keptBeside" ((PVar "mctx") (PVar "cell") (PCon "AVar" (PVar "other"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "other"))))) (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "other"))))
(DFunDef false "keptBeside" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "unifyQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyQualifiers" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoLet false true (PVar "written") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "t"))) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "t")))))) (DoExpr (EMatch (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "axesBesidePattern") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "orders")) ((GBool (EBinOp "&&" (EApp (EVar "written") (EVar "a")) (EApp (EVar "written") (EVar "b"))))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "b")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qb")) (EVar "qa")))))))))
(DTypeSig false "axesBesidePattern" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "axesBesidePattern" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authDomainTop") (EVar "a")) (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authDomainTop") (EVar "b")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "PProduct" PWild) PWild PWild (PCon "Some" (PVar "ob"))) () (EApp (EVar "Some") (ETuple (ELit (LString "axes")) (EVar "ob")))) (arm (PTuple PWild (PCon "Some" (PVar "oa")) (PCon "PProduct" PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "oa") (ELit (LString "axes"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "substituteIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndex" ((PVar "mctx") (PVar "cell") (PVar "term")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "term")))) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "indexOutsidePatterns") (EVar "mctx")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "fixed")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "v")) (EIf (EApp (EVar "authvarIsPattern") (EVar "v")) (ELit LUnit) (EApp (EVar "markAuthvarPattern") (EVar "v"))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "term")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EVar "term")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "patternIndexMsg") (EVar "term")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkRefusedAuthvar")) (EVar "cell")) (EVar "term"))))))) (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EVar "term"))))
(DTypeSig false "indexOutsidePatterns" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "indexOutsidePatterns" ((PVar "mctx") (PVar "term")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "c"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))) (arm (PVar "other") () (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "other"))))))) (EApp (EVar "authElements") (EVar "term"))))
(DTypeSig false "substituteIndexLinked" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "substituteIndexLinked" ((PVar "mctx") (PVar "link") (PVar "cell") (PVar "term")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "authvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarName") (EVar "cell"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "authHasVars") (EVar "term")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))))) (DoExpr (EApp (EApp (EVar "link") (EVar "cell")) (EVar "term")))))
(DTypeSig true "flexibleIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "flexibleIndex" ((PVar "mctx") (PVar "cell") (PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell"))))) (EApp (EVar "authVars") (EVar "other"))))))
(DTypeSig true "flexibleAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "flexibleAuthvar" ((PVar "mctx") (PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value"))))
(DTypeSig true "equateAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "equateAuthorities" ((PVar "mctx") (PVar "p") (PVar "q")) (EBlock (DoLet false true (PVar "solves") (ELam ((PVar "term")) (ELam ((PVar "other")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "other")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell")))))) (arm PWild () (EVar "False")))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "solves") (EVar "p")) (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "solves") (EVar "q")) (EApp (EVar "authNorm") (EVar "p")))) (EApp (EApp (EApp (EVar "unifyIndex") (EVar "mctx")) (EVar "p")) (EVar "q")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "q")) (EVar "p"))))))))
(DTypeSig false "absorbElements" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "absorbElements" ((PVar "mctx") (PVar "variable") (PVar "joined")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "variable")) (EApp (EVar "authNorm") (EVar "joined"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PCon "AJoin" (PVar "members"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarIsPattern") (EVar "cell"))))))) (EBlock (DoLet false true (PVar "isCell") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isCell") (EVar "m"))))) (EVar "members"))) (DoLet false false (PVar "rest") (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "False")) (EApp (EApp (EVar "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "cell")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isCell")) (EVar "members")) (EApp (EVar "isNone") (EApp (EApp (EVar "indexOrders") (EVar "variable")) (EVar "joined")))) (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EApp (EVar "authJoinAll") (EBinOp "::" (EApp (EVar "AVar") (EVar "rest")) (EVar "others")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "wantAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantAuthority" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EVar "mctx")) (EVar "False")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantPlainWithin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantPlainWithin" ((PVar "mctx") (PVar "invariant") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "invariant") (EVar "PlainPart") (EVar "Inclusion"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "lower") (PVar "hi"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "None")) (EVar "None")) (EVar "demand")) (EVar "lower")) (EVar "hi")))) (EApp (EApp (EVar "authSplit") (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "upper")))) (EVar "upper"))))))
(DTypeSig true "wantAuthorityWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantAuthorityWith" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EVar "None")) (EVar "exact")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantAuthorityFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))))
(DFunDef false "wantAuthorityFrom" ((PVar "mctx") (PVar "origin") (PVar "reading") (PVar "exact") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "exact") (EVar "IndexMatch") (EVar "Inclusion"))) (DoLet false false (PVar "want") (ELam ((PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "origin")) (EVar "reading")) (EVar "demand")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pair")) (EBlock (DoExpr (EApp (EVar "want") (EVar "pair"))) (DoExpr (EIf (EApp (EVar "not") (EVar "exact")) (EApp (EApp (EVar "each") (EVar "want")) (EApp (EVar "pathReading") (EVar "pair"))) (ELit LUnit)))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "pathReading" (TyFun (TyTuple (TyCon "Authority") (TyCon "Authority")) (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "pathReading" ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "upper"))) (DoLet false false (PVar "textAdmits") (EBinOp "||" (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper")) (EApp (EVar "isNone") (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "lower")))))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "upper"))) (arm (PCon "Some" (PCons (PCon "PPrefix" (PCon "Some" PWild)) PWild)) () (EIf (EBinOp "&&" (EVar "textAdmits") (EApp (EVar "not") (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "asPath")))) (EListLit (ETuple (EVar "lower") (EVar "asPath"))) (EListLit))) (arm PWild () (EListLit))))))
(DTypeSig true "wantIndexHalf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantIndexHalf" ((PVar "mctx") (PVar "label") (PVar "covering") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "covering") (EVar "IndexCover") (EVar "IndexMatch"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "label")) (EVar "None")) (EVar "None")) (EVar "demand")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DData Private "AuthorityDemand" () ((variant "Inclusion" (ConPos)) (variant "PlainPart" (ConPos)) (variant "IndexMatch" (ConPos)) (variant "IndexCover" (ConPos))) ())
(DTypeSig false "isIndexHalf" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isIndexHalf" ((POr (PCon "Inclusion") (PCon "PlainPart"))) (EVar "False"))
(DFunDef false "isIndexHalf" ((POr (PCon "IndexMatch") (PCon "IndexCover"))) (EVar "True"))
(DTypeSig false "isPlainPart" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isPlainPart" ((PCon "PlainPart")) (EVar "True"))
(DFunDef false "isPlainPart" (PWild) (EVar "False"))
(DTypeSig false "isCovering" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isCovering" ((PCon "IndexCover")) (EVar "True"))
(DFunDef false "isCovering" (PWild) (EVar "False"))
(DTypeSig false "wantAuthorityOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "AuthorityDemand") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))))
(DFunDef false "wantAuthorityOne" ((PVar "mctx") (PVar "label") (PVar "origin") (PVar "reading") (PVar "demand") (PVar "lower") (PVar "upper")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordAuthorityAt") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "label")) (EVar "origin")) (EVar "reading")) (EApp (EVar "isIndexHalf") (EVar "demand"))) (ERecordUpdate (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EApp (EVar "isCovering") (EVar "demand"))) ((fa "osPlainPart" (EApp (EVar "isPlainPart") (EVar "demand")))))) (EApp (EVar "authNorm") (EVar "lower"))) (EApp (EVar "authNorm") (EVar "upper"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "label")) (EApp (EVar "isIndexHalf") (EVar "demand"))) (EApp (EApp (EVar "authHolds") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "label")) (EApp (EVar "not") (EApp (EVar "isIndexHalf") (EVar "demand")))) (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "solveFlexibleUpper") (EVar "mctx")) (EVar "lower")) (EVar "upper")) (arm (PCon "True") () (ELit LUnit)) (arm (PCon "False") () (EIf (EApp (EVar "isIndexHalf") (EVar "demand")) (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EApp (EVar "isCovering") (EVar "demand"))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityFailure") (EVar "mctx")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "origin")) (EVar "lower")) (EVar "upper"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "solveFlexibleUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "solveFlexibleUpper" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EMatch (EApp (EVar "authNorm") (EVar "upper")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "False") (EMatch (EApp (EApp (EVar "withoutVar") (EVar "cell")) (EVar "lower")) (arm (PList) () (EVar "True")) (arm (PVar "rest") () (EBlock (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EVar "widenOpenedFor") (EVar "mctx")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authJoinAll") (EVar "rest"))))) (DoExpr (EVar "True"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutVar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "withoutVar" ((PVar "cell") (PVar "q")) (EBlock (DoLet false false (PVar "members") (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "other") () (EListLit (EVar "other"))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "/=" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "True"))))) (EVar "members")))))
(DTypeSig true "widenOpenedFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "widenOpenedFor" ((PVar "mctx") (PVar "level") (PVar "q")) (EBlock (DoLet false false (PVar "asub") (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBinOp ">" (EApp (EVar "scopeLevel") (EApp (EVar "authvarLevel") (EVar "c"))) (EVar "level"))) (EListLit (ETuple (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "c"))))) (EListLit)))) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "substAuth") (EVar "asub")) (EVar "q")))))
# MARK
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityOrderMsg" false) (mem "patternIndexMsg" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "indexOrders" false) (mem "reportAuthorityFailure" false) (mem "reportIndexFailure" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "ObligationSite" true))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "obligationSiteHere" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "keepWholeLabelCandidate" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "newEffvarId" false) (mem "substAuth" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "lowerAuthLevels" false) (mem "reportClosedVariable" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsPattern" false) (mem "authIsTop" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authJoinAll" false) (mem "authNorm" false) (mem "authOrder" false) (mem "authRetag" false) (mem "authSplit" false) (mem "authSub" false) (mem "authHolds" false) (mem "authTop" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarLevel" false) (mem "authvarBinder" false) (mem "withoutBound" false) (mem "authvarName" false) (mem "authVars" false) (mem "linkAuthvar" false) (mem "linkRefusedAuthvar" false) (mem "markAuthvarPattern" false) (mem "authElements" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "orElseOpt" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "unifyIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyIndex" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EApp (EApp (EApp (EApp (EVar "unifyIndexAt") (EVar "mctx")) (EVar "None")) (EVar "qa")) (EVar "qb")))
(DTypeSig true "unifyIndexAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexAt" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "unifyIndexInOrder") (EVar "mctx")) (EVar "label")) (EVar "a")) (EVar "b")))))))
(DTypeSig false "unifyIndexInOrder" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "unifyIndexInOrder" ((PVar "mctx") (PVar "label") (PVar "qa") (PVar "qb")) (EMatch (ETuple (EVar "qa") (EVar "qb")) (arm (PTuple (PCon "AVar" (PVar "a")) (PVar "b")) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "a")) (EVar "b")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "keptBeside") (EVar "mctx")) (EVar "a")) (EVar "b")))))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "a")) (EVar "b"))) (arm (PTuple (PVar "a") (PCon "AVar" (PVar "b"))) ((GBool (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "b")) (EVar "a")))) (EApp (EApp (EApp (EVar "substituteIndex") (EVar "mctx")) (EVar "b")) (EVar "a"))) (arm (PTuple (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "wantIndexHalf") (EVar "mctx")) (EVar "label")) (EVar "False")) (EVar "b")) (EVar "a")))))))
(DTypeSig false "keptBeside" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "keptBeside" ((PVar "mctx") (PVar "cell") (PCon "AVar" (PVar "other"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "other"))))) (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "other"))))
(DFunDef false "keptBeside" (PWild PWild PWild) (EVar "False"))
(DTypeSig true "unifyQualifiers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "unifyQualifiers" ((PVar "mctx") (PVar "qa") (PVar "qb")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "authNorm") (EVar "qa"))) (DoLet false false (PVar "b") (EApp (EVar "authNorm") (EVar "qb"))) (DoLet false true (PVar "written") (ELam ((PVar "t")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "t"))) (EApp (EVar "not") (EApp (EVar "authIsTop") (EVar "t")))))) (DoExpr (EMatch (EApp (EApp (EVar "orElseOpt") (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "axesBesidePattern") (EVar "a")) (EVar "b"))) (arm (PCon "Some" (PVar "orders")) ((GBool (EBinOp "&&" (EApp (EVar "written") (EVar "a")) (EApp (EVar "written") (EVar "b"))))) (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityDomain")) (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders")))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "keepWholeLabelCandidate") (EVar "mctx")) (EVar "b")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EVar "mctx")) (EVar "qb")) (EVar "qa")))))))))
(DTypeSig false "axesBesidePattern" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "axesBesidePattern" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authDomainTop") (EVar "a")) (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authDomainTop") (EVar "b")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "PProduct" PWild) PWild PWild (PCon "Some" (PVar "ob"))) () (EApp (EVar "Some") (ETuple (ELit (LString "axes")) (EVar "ob")))) (arm (PTuple PWild (PCon "Some" (PVar "oa")) (PCon "PProduct" PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "oa") (ELit (LString "axes"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "substituteIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "substituteIndex" ((PVar "mctx") (PVar "cell") (PVar "term")) (EIf (EBinOp "&&" (EApp (EVar "authvarIsPattern") (EVar "cell")) (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "term")))) (EBlock (DoLet false false (PVar "fixed") (EApp (EApp (EVar "indexOutsidePatterns") (EVar "mctx")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "fixed")) (EBlock (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "v")) (EIf (EApp (EVar "authvarIsPattern") (EVar "v")) (ELit LUnit) (EApp (EVar "markAuthvarPattern") (EVar "v"))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "term")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EVar "term")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TAuthorityPattern")) (EApp (EVar "patternIndexMsg") (EVar "term")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkRefusedAuthvar")) (EVar "cell")) (EVar "term"))))))) (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EVar "term"))))
(DTypeSig false "indexOutsidePatterns" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "indexOutsidePatterns" ((PVar "mctx") (PVar "term")) (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "authvarIsPattern") (EVar "c"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")))) (arm (PVar "other") () (EApp (EVar "not") (EApp (EVar "authIsPattern") (EVar "other"))))))) (EApp (EVar "authElements") (EVar "term"))))
(DTypeSig false "substituteIndexLinked" (TyFun (TyCon "ModuleCtx") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "substituteIndexLinked" ((PVar "mctx") (PVar "link") (PVar "cell") (PVar "term")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "authvarLevel") (EVar "cell"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EApp (EVar "authvarId") (EVar "cell"))) (EApp (EVar "authvarName") (EVar "cell"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "term"))) (DoExpr (EIf (EApp (EVar "authHasVars") (EVar "term")) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "authvarId") (EVar "cell"))) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))))) (DoExpr (EApp (EApp (EVar "link") (EVar "cell")) (EVar "term")))))
(DTypeSig true "flexibleIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "flexibleIndex" ((PVar "mctx") (PVar "cell") (PVar "other")) (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell"))))) (EApp (EVar "authVars") (EVar "other"))))))
(DTypeSig true "flexibleAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Bool"))))
(DFunDef false "flexibleAuthvar" ((PVar "mctx") (PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value"))))
(DTypeSig true "equateAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "equateAuthorities" ((PVar "mctx") (PVar "p") (PVar "q")) (EBlock (DoLet false true (PVar "solves") (ELam ((PVar "term")) (ELam ((PVar "other")) (EMatch (EApp (EVar "authNorm") (EVar "term")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "&&" (EApp (EApp (EApp (EVar "flexibleIndex") (EVar "mctx")) (EVar "cell")) (EVar "other")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell")))))) (arm PWild () (EVar "False")))))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "solves") (EVar "p")) (EApp (EVar "authNorm") (EVar "q"))) (EApp (EApp (EVar "solves") (EVar "q")) (EApp (EVar "authNorm") (EVar "p")))) (EApp (EApp (EApp (EVar "unifyIndex") (EVar "mctx")) (EVar "p")) (EVar "q")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "p")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EVar "absorbElements") (EVar "mctx")) (EVar "q")) (EVar "p"))))))))
(DTypeSig false "absorbElements" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "absorbElements" ((PVar "mctx") (PVar "variable") (PVar "joined")) (EMatch (ETuple (EApp (EVar "authNorm") (EVar "variable")) (EApp (EVar "authNorm") (EVar "joined"))) (arm (PTuple (PCon "AVar" (PVar "cell")) (PCon "AJoin" (PVar "members"))) ((GBool (EBinOp "&&" (EApp (EApp (EVar "flexibleAuthvar") (EVar "mctx")) (EVar "cell")) (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isClosedLevel") (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarIsPattern") (EVar "cell"))))))) (EBlock (DoLet false true (PVar "isCell") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "False"))))) (DoLet false false (PVar "others") (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EApp (EVar "not") (EApp (EVar "isCell") (EVar "m"))))) (EVar "members"))) (DoLet false false (PVar "rest") (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "withoutBound")) (EApp (EVar "authvarBinder") (EVar "cell")))))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EVar "isCell")) (EVar "members")) (EApp (EVar "isNone") (EApp (EApp (EVar "indexOrders") (EVar "variable")) (EVar "joined")))) (EApp (EApp (EApp (EApp (EVar "substituteIndexLinked") (EVar "mctx")) (EVar "linkAuthvar")) (EVar "cell")) (EApp (EVar "authJoinAll") (EBinOp "::" (EApp (EVar "AVar") (EVar "rest")) (EVar "others")))) (ELit LUnit))))) (arm PWild () (ELit LUnit))))
(DTypeSig true "wantAuthority" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantAuthority" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "wantAuthorityWith") (EVar "mctx")) (EVar "False")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantPlainWithin" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "wantPlainWithin" ((PVar "mctx") (PVar "invariant") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "invariant") (EVar "PlainPart") (EVar "Inclusion"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "lower") (PVar "hi"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "None")) (EVar "None")) (EVar "demand")) (EVar "lower")) (EVar "hi")))) (EApp (EApp (EVar "authSplit") (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "upper")))) (EVar "upper"))))))
(DTypeSig true "wantAuthorityWith" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "wantAuthorityWith" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityFrom") (EVar "mctx")) (EVar "None")) (EVar "None")) (EVar "exact")) (EVar "lower")) (EVar "upper")))
(DTypeSig true "wantAuthorityFrom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit"))))))))
(DFunDef false "wantAuthorityFrom" ((PVar "mctx") (PVar "origin") (PVar "reading") (PVar "exact") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "exact") (EVar "IndexMatch") (EVar "Inclusion"))) (DoLet false false (PVar "want") (ELam ((PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "None")) (EVar "origin")) (EVar "reading")) (EVar "demand")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pair")) (EBlock (DoExpr (EApp (EVar "want") (EVar "pair"))) (DoExpr (EIf (EApp (EVar "not") (EVar "exact")) (EApp (EApp (EDictApp "each") (EVar "want")) (EApp (EVar "pathReading") (EVar "pair"))) (ELit LUnit)))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "pathReading" (TyFun (TyTuple (TyCon "Authority") (TyCon "Authority")) (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "pathReading" ((PTuple (PVar "lower") (PVar "upper"))) (EBlock (DoLet false false (PVar "asPath") (EApp (EApp (EVar "authRetag") (EApp (EVar "PPath") (EVar "None"))) (EVar "upper"))) (DoLet false false (PVar "textAdmits") (EBinOp "||" (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper")) (EApp (EVar "isNone") (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "lower")))))) (DoExpr (EMatch (EApp (EVar "authConsts") (EApp (EVar "authNorm") (EVar "upper"))) (arm (PCon "Some" (PCons (PCon "PPrefix" (PCon "Some" PWild)) PWild)) () (EIf (EBinOp "&&" (EVar "textAdmits") (EApp (EVar "not") (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "asPath")))) (EListLit (ETuple (EVar "lower") (EVar "asPath"))) (EListLit))) (arm PWild () (EListLit))))))
(DTypeSig true "wantIndexHalf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "wantIndexHalf" ((PVar "mctx") (PVar "label") (PVar "covering") (PVar "lower") (PVar "upper")) (EBlock (DoLet false false (PVar "demand") (EIf (EVar "covering") (EVar "IndexCover") (EVar "IndexMatch"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pair")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wantAuthorityOne") (EVar "mctx")) (EVar "label")) (EVar "None")) (EVar "None")) (EVar "demand")) (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (ELit LUnit)) (EApp (EApp (EVar "authSplit") (EVar "lower")) (EVar "upper"))))))
(DData Private "AuthorityDemand" () ((variant "Inclusion" (ConPos)) (variant "PlainPart" (ConPos)) (variant "IndexMatch" (ConPos)) (variant "IndexCover" (ConPos))) ())
(DTypeSig false "isIndexHalf" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isIndexHalf" ((POr (PCon "Inclusion") (PCon "PlainPart"))) (EVar "False"))
(DFunDef false "isIndexHalf" ((POr (PCon "IndexMatch") (PCon "IndexCover"))) (EVar "True"))
(DTypeSig false "isPlainPart" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isPlainPart" ((PCon "PlainPart")) (EVar "True"))
(DFunDef false "isPlainPart" (PWild) (EVar "False"))
(DTypeSig false "isCovering" (TyFun (TyCon "AuthorityDemand") (TyCon "Bool")))
(DFunDef false "isCovering" ((PCon "IndexCover")) (EVar "True"))
(DFunDef false "isCovering" (PWild) (EVar "False"))
(DTypeSig false "wantAuthorityOne" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyFun (TyCon "AuthorityDemand") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))))
(DFunDef false "wantAuthorityOne" ((PVar "mctx") (PVar "label") (PVar "origin") (PVar "reading") (PVar "demand") (PVar "lower") (PVar "upper")) (EIf (EApp (EVar "EffectSolver.hasSummaryScope") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordAuthorityAt") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "label")) (EVar "origin")) (EVar "reading")) (EApp (EVar "isIndexHalf") (EVar "demand"))) (ERecordUpdate (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EApp (EVar "isCovering") (EVar "demand"))) ((fa "osPlainPart" (EApp (EVar "isPlainPart") (EVar "demand")))))) (EApp (EVar "authNorm") (EVar "lower"))) (EApp (EVar "authNorm") (EVar "upper"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EVar "label")) (EApp (EVar "isIndexHalf") (EVar "demand"))) (EApp (EApp (EVar "authHolds") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isSome") (EVar "label")) (EApp (EVar "not") (EApp (EVar "isIndexHalf") (EVar "demand")))) (EApp (EApp (EVar "authSub") (EVar "lower")) (EVar "upper"))) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "solveFlexibleUpper") (EVar "mctx")) (EVar "lower")) (EVar "upper")) (arm (PCon "True") () (ELit LUnit)) (arm (PCon "False") () (EIf (EApp (EVar "isIndexHalf") (EVar "demand")) (EApp (EApp (EApp (EApp (EApp (EVar "reportIndexFailure") (EVar "mctx")) (EApp (EVar "isCovering") (EVar "demand"))) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityFailure") (EVar "mctx")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "origin")) (EVar "lower")) (EVar "upper"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "solveFlexibleUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool")))))
(DFunDef false "solveFlexibleUpper" ((PVar "mctx") (PVar "lower") (PVar "upper")) (EMatch (EApp (EVar "authNorm") (EVar "upper")) (arm (PCon "AVar" (PVar "cell")) () (EIf (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidAuthvarsRef") "value")) (EVar "False") (EMatch (EApp (EApp (EVar "withoutVar") (EVar "cell")) (EVar "lower")) (arm (PList) () (EVar "True")) (arm (PVar "rest") () (EBlock (DoExpr (EApp (EApp (EVar "linkAuthvar") (EVar "cell")) (EApp (EApp (EApp (EVar "widenOpenedFor") (EVar "mctx")) (EApp (EVar "authvarLevel") (EVar "cell"))) (EApp (EVar "authJoinAll") (EVar "rest"))))) (DoExpr (EVar "True"))))))) (arm PWild () (EVar "False"))))
(DTypeSig false "withoutVar" (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyFun (TyCon "Authority") (TyApp (TyCon "List") (TyCon "Authority")))))
(DFunDef false "withoutVar" ((PVar "cell") (PVar "q")) (EBlock (DoLet false false (PVar "members") (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AJoin" (PVar "ms")) () (EVar "ms")) (arm (PVar "other") () (EListLit (EVar "other"))))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PCon "AVar" (PVar "c")) () (EBinOp "/=" (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authvarId") (EVar "cell")))) (arm PWild () (EVar "True"))))) (EVar "members")))))
(DTypeSig true "widenOpenedFor" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Authority")))))
(DFunDef false "widenOpenedFor" ((PVar "mctx") (PVar "level") (PVar "q")) (EBlock (DoLet false false (PVar "asub") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EIf (EBinOp "&&" (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBinOp ">" (EApp (EVar "scopeLevel") (EApp (EVar "authvarLevel") (EVar "c"))) (EVar "level"))) (EListLit (ETuple (EApp (EVar "authvarId") (EVar "c")) (EApp (EVar "authTop") (EApp (EVar "authvarDomain") (EVar "c"))))) (EListLit)))) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EApp (EVar "substAuth") (EVar "asub")) (EVar "q")))))
