# META
source_lines=484
stages=DESUGAR,MARK
# SOURCE
-- tc_authority_report: the report of an authority a bound does not cover, or an index two uses
-- fix apart: which binder of the signature is meant, the bound as it was written, and the advice
-- that fits.  Text that needs no checker context is `tc_diag_text`'s.
--
-- Spec: EFFECTS section 5, section 6.6.
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{
  authorityCoverMsg, authorityIndexMsg, authorityOrderMsg, authorityPathRefusal,
  pastRootHelp, orderRefusal, orderRefusalMsg, namePatternRefusal,
  namePatternRefusalMsg, refusalSubject, authorityTermTextIn, pathRefusalText,
  residualFailureMsg, residualOrderMsg, starBoundMsg, starSpelling,
  plainPartMsg, textBoundRefusalText
}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{pushTypeErrorAt, pushTypeErrorBehind, typeScopeHere}
import types.type_spelling.{labelIn}
import types.publish.{Behind(..)}
import types.tc_param_kinds.{appliedKinds}
import types.tc_whole_labels.{labelKeyName}
import types.tc_decl_envs.{Kind(..)}
import types.tc_mono.{tyAppSpine}
import types.tc_env.{domainHasPatterns, tyTabKey}
import support.diag_codes.{DiagCode(..)}
import types.effect_domain.{Param, PathRefusal(..), isStarPattern, orderKey}
import types.effect_authority.{
  Authority(..), Authvar(..), authConsts, authDomainTop, authHasVars, authIsTop,
  authOrder, authvarDomain, authvarId, authvarIsPattern, authvarBound,
  renderQualifierWith, authvarName, authVars
}
import types.effect_rows.{EffLabel(..), effLabelName}
import types.repr.{noTypeNames, ppAuthority}
import frontend.ast.{
  EffAtomTy(..), authTermNames, writtenTerms, EffParamTy(..), Loc(..), Ty(..)
}
import map.{Map}
import support.util.{
  allList, anyList, filterList, isNonEmptyL, listLen, lookupAssoc, orElseOpt
}
import list.{head}
import support.ordmap.{omLookup}
import map as IdMap

-- The two orders of [a] and [b] when they differ.
export
indexOrders : Authority -> Authority -> Option (String, String)
indexOrders a b = match (authOrder a, authOrder b)
  (Some oa, Some ob) if oa /= ob => Some (oa, ob)
  _ => None

export
reportAuthorityFailure : ModuleCtx ->
  Option Loc ->
  Option String ->
  Authority ->
  Authority ->
  Unit
reportAuthorityFailure mctx loc origin lower upper =
  reportAuthorityPast
    mctx
    loc
    mctx.mcCells.currentFn.value
    None
    origin
    lower
    upper
    (Some upper)

-- A part of a type with no bound, in the binding [name], where the other type's part has
-- the bound [upper].
export
reportPlainPart : ModuleCtx -> Option Loc -> String -> Authority -> Unit
reportPlainPart mctx loc name upper =
  pushTypeErrorAt
    mctx
    TAuthority
    loc
    (plainPartMsg name (ppAuthority (Ref noTypeNames) (Ref 0) upper))

-- Both halves of one index equality render the same message (the two terms
-- in one order), so the second is the same (code, span, message) and is
-- recorded once.  [covering]: the obligation is an index row's coverage of
-- an atom, which has one direction.
export
reportIndexFailure : ModuleCtx ->
  Bool ->
  Option Loc ->
  Authority ->
  Authority ->
  Unit
reportIndexFailure mctx covering loc a b = pushTypeErrorAt
  mctx
  TAuthorityIndexMismatch
  loc
  (if covering then
    authorityCoverMsg a b
  else match indexOrders a b
    Some orders => authorityOrderMsg a b orders
    None => authorityIndexMsg a b)

-- Against a named authority the remedy is to derive the value from the
-- argument; against a written bound it is to stay within, or widen, the
-- bound; against a bound the scope SOLVED — an upper term recorded as a
-- flexible variable that this binding's other uses determined — the remedy
-- is to make every use lie within one bound, since nothing was written.
-- [label]: the key of the label the obligation came from, when it came from
-- a row's atom.
export
reportAuthorityPast : ModuleCtx ->
  Option Loc ->
  String ->
  Option String ->
  Option String ->
  Authority ->
  Authority ->
  Option Authority ->
  Unit
reportAuthorityPast mctx loc name label origin lower upper written =
  let ctx = Ref noTypeNames
  let cnt = Ref 0
  let lo = authorityTermTextIn ctx cnt lower
  let hi = ppAuthority ctx cnt (boundAsWritten upper written)
  match origin
    Some callee =>
      let message = match (orderRefusal lower upper, authConsts upper)
        (Some p, Some (bound :: _)) =>
          residualOrderMsg callee hi (labelHere mctx p) bound p
        _ => residualFailureMsg callee lo hi (refusalClause lower upper written)
      pushTypeErrorAt mctx TAuthority loc message
    None if pastPatternBinder mctx upper =>
      pushTypeErrorBehind
        mctx
        TAuthority
        loc
        "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, a pattern-ranging authority the caller chooses"
        (pastRootHelp (patternExtendAdvice upper))
        (pastRoots lower upper)
    None =>
      pushTypeErrorAt
        mctx
        TAuthority
        loc
        (boundFailureMsg mctx name label lower lo hi upper written)

-- Whether the bound is one the caller chooses for a pattern-ranging binder, and nothing
-- nearer explains the refusal.
pastPatternBinder : ModuleCtx -> Authority -> Bool
pastPatternBinder mctx upper =
  authHasVars upper
    && allList authvarIsPattern (authVars upper)
    && not (mentionsOpened mctx upper)
    && not (binderIn mctx.mcCells.displayHiddenBindersRef upper)

-- The path binders a value of the whole domain is refused under: what a text built from
-- one reaches where its bound is lost on the way.
pastRoots : Authority -> Authority -> Behind
pastRoots lower upper =
  if authIsTop lower && orderKey (authDomainTop upper) == "path" then
    TcPastRoots (filterMap authvarName (authVars upper))
  else
    TcAlone

-- The bound a refusal prints.  [upper] may be a written text bound as a path
-- reads it (`unprovenFailure`, compiler/types/effect_solver.mdk), which is not
-- what the program wrote: as a path, `"https://a.com/*"` has one slash.
boundAsWritten : Authority -> Option Authority -> Authority
boundAsWritten upper (Some bound)
  | isTextReadAsPath upper bound && not (authHasVars bound) = bound
boundAsWritten upper _ = upper

isTextReadAsPath : Authority -> Authority -> Bool
isTextReadAsPath upper bound =
  authOrder upper == Some "path" && authOrder bound == Some ""

-- Why [lower] is not within the bound [upper], recorded as [written], when the two print
-- as if it were.
refusalReason : Authority -> Authority -> Option Authority -> Option String
refusalReason lower upper written =
  let reasonText =
    if option False (isTextReadAsPath upper) written then
      textBoundRefusalText
    else
      pathRefusalText
  map reasonText (authorityPathRefusal lower upper)

refusalClause : Authority -> Authority -> Option Authority -> String
refusalClause lower upper written =
  option "" (why => "; \{why}") (refusalReason lower upper written)

-- What keeps a value within the pattern-ranging binder it was read through.
-- A path's may be a directory spelled with no `/` at its end, so only a text
-- that begins with one extends it; a program's pattern may be a name's or a
-- directory's, and no text extends both.
patternExtendAdvice : Authority -> String
patternExtendAdvice upper =
  let order = orderKey (authDomainTop upper)
  if order == "path" then
    "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end"
  else if order == "program" then
    "use the named argument as it is, since a text appended to it may leave a program's name or a directory"
  else
    "build the value by appending to the named argument a text that holds no `..`, `root ++ suffix`, since a path may be made of it"

-- A bound over binders the caller chooses says what a body may do with
-- them.  A `*` is offered only where it would help: the body extends a
-- binder on the right, reaching the whole domain, and the binder's domain has
-- patterns.  An interpolation through a `display` other than the prelude's
-- is named as the cause, since the value is built as the advice says.
boundFailureMsg : ModuleCtx ->
  String ->
  Option String ->
  Authority ->
  String ->
  String ->
  Authority ->
  Option Authority ->
  String
boundFailureMsg mctx name label lower lo hi upper written =
  if mentionsOpened mctx upper then
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"
  else if authHasVars upper
    && binderIn mctx.mcCells.displayHiddenBindersRef upper then
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from \{hi}; build it with `++` from the named argument"
  else if authHasVars upper then
    ordinaryBoundFailureMsg mctx name label lower lo hi upper
  else if solvedUpper mctx written then match (
    authorityPathRefusal lower upper,
    refusalReason lower upper written,
  )
    (Some why, Some reason) =>
      let remedy = match why
        ClimbsOut => "write the path without the `..`"
        FinalDots _ => "end the path with a `/`"
        NoSeparator => "begin what is appended to the directory with a `/`"
      "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted; \{reason}, so \{remedy}"
    _ =>
      "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"
  else match (
    orderRefusal lower upper,
    authConsts upper,
    namePatternRefusal lower upper,
  )
    (Some p, Some (bound :: _), _) =>
      orderRefusalMsg name hi (labelHere mctx p) bound p
    (_, _, Some p) => namePatternRefusalMsg name hi p
    _ =>
      let why = refusalClause lower upper written
      let isInferredIndex =
        indexFixedUpper mctx written && not (signatureWritesIndex mctx name)
      if authIsTop lower
        && anyList isStarPattern (optionOr [] (authConsts upper)) then
        starBoundMsg name hi (indexFixedUpper mctx written)
      else if isInferredIndex then
        "\{refusalSubject name} reaches \{lo} where the value's type has the index \{hi}; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from\{why}"
      else match boundedBinderIn mctx lower
        Some (binder, bound) =>
          "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, and its signature bounds `\{binder}` by `@\{bound}`, which is wider; narrow the bound written on `\{binder}`, or widen the bound it is passed to\{why}"
        None =>
          "\{refusalSubject name} reaches \{lo} where its declared bound admits only \{hi}; stay within the bound, or widen it\{why}"

-- The label that reads a literal in the domain of [p] in the module being checked.
export
labelHere : ModuleCtx -> Param -> Option String
labelHere mctx = labelIn (typeScopeHere mctx)

-- The first binder of [lower] that its signature writes a bound on, by name,
-- with the bound as a qualifier spells it.
boundedBinderIn : ModuleCtx -> Authority -> Option (String, String)
boundedBinderIn mctx lower =
  head
    (filterMap
      (cell => match (authvarName cell, authvarBound cell)
        (Some n, Some bound) =>
          Some (n, renderQualifierWith (labelHere mctx) (_ => "_") bound)
        _ => None)
      (authVars lower))

-- An ordinary binder: an extension of it is the whole domain.  The `*` is
-- offered, spelled with the program's own label, only when the body
-- extended one whose domain has patterns.
ordinaryBoundFailureMsg : ModuleCtx ->
  String ->
  Option String ->
  Authority ->
  String ->
  String ->
  Authority ->
  String
ordinaryBoundFailureMsg mctx name label lower lo hi upper =
  let head =
    "\{refusalSubject name} reaches \{lo} where only \{hi} is admitted, an authority the caller chooses"
  let extended =
    filterList
      (c => IdMap.has (authvarId c) mctx.mcCells.extendedBindersRef.value)
      (authVars upper)
  if authIsTop lower && isNonEmptyL extended then
    let tail = "; an extension of it is the whole domain, so "
    match filterList (c => domainHasPatterns (authvarDomain c)) extended
      c :: _ =>
        let n = optionOr hi (authvarName c)
        let star = starSpelling n (binderLabel mctx name n label)
        "\{head}\{tail}declare \{star}"
      [] =>
        "\{head}\{tail}perform the operation on the named argument and extend the value at the call site"
  else
    "\{head}; perform the operation on the named argument, or widen the declared row to the label bare"

-- The label binder [n] of binding [fn] is written under: the binding's
-- signature says, else the label of the atom the failed obligation came from
-- ([key]).
binderLabel : ModuleCtx -> String -> String -> Option String -> Option String
binderLabel mctx fn n key =
  let written = do
    ty <- omLookup fn mctx.mcCells.sigTyMapRef.value
    binderLabelIn mctx n ty
  orElseOpt written (map labelKeyName key)

-- The label a signature writes binder [n] under: its written domain
-- (`(n : String @L)`), else the first atom naming it (`<L n>`), else the
-- first `Authority L` index slot it fills.
binderLabelIn : ModuleCtx -> String -> Ty -> Option String
binderLabelIn mctx n ty = match lookupAssoc n (namedArgDomains ty)
  Some (Some d) => Some d.eatLabel
  _ =>
    match (atomBindersIn (a => atomNaming n a) ty
      ++ authSlotNamesIn mctx [] (slotLabelsNaming n) ty)
      l :: _ => Some l
      [] => None

slotLabelsNaming : String -> List Kind -> List Ty -> List String
slotLabelsNaming n ((KAuth l _) :: ks) ((TyVar m) :: as2) =
  if m == n then
    effLabelName l :: slotLabelsNaming n ks as2
  else
    slotLabelsNaming n ks as2
slotLabelsNaming n (_ :: ks) (_ :: as2) = slotLabelsNaming n ks as2
slotLabelsNaming _ _ _ = []

atomNaming : String -> EffAtomTy -> List String
atomNaming n a = match a.eatParam
  EPName m => if m == n then [a.eatLabel] else []
  _ => []

binderIn : Ref (Map Int Unit) -> Authority -> Bool
binderIn table q =
  anyList (c => IdMap.has (authvarId c) table.value) (authVars q)

mentionsOpened : ModuleCtx -> Authority -> Bool
mentionsOpened mctx q =
  anyList
    (cell => IdMap.has (authvarId cell) mctx.mcCells.openedAuthvarsRef.value)
    (authVars q)

-- The upper term was recorded as a variable and has since been solved by
-- the scope — not substituted by an index equality with a written term,
-- which reads as the written bound it is.
solvedUpper : ModuleCtx -> Option Authority -> Bool
solvedUpper mctx (Some (AVar cell)) = match !cell
  ALink _ _ _ _ =>
    not (IdMap.has (authvarId cell) mctx.mcCells.indexSubstitutedRef.value)
  AUnbound _ _ _ _ _ => False
solvedUpper _mctx _ = False

-- The upper term was recorded as a variable and an index equality has since
-- given it a determined term: the bound is the index of the type the value is
-- used at, written there or inferred for another value of that type.
indexFixedUpper : ModuleCtx -> Option Authority -> Bool
indexFixedUpper mctx (Some (AVar cell)) = match !cell
  ALink _ _ _ _ =>
    IdMap.has (authvarId cell) mctx.mcCells.indexSubstitutedRef.value
  AUnbound _ _ _ _ _ => False
indexFixedUpper _mctx _ = False

-- Whether the signature of [fn] writes a constant in an `Authority` index
-- slot: an index that failed under it is then read as the bound [fn] declared.
signatureWritesIndex : ModuleCtx -> String -> Bool
signatureWritesIndex mctx fn = match omLookup fn mctx.mcCells.sigTyMapRef.value
  Some ty => isNonEmptyL (authSlotNamesIn mctx [] writtenIndexSlots ty)
  None => False

writtenIndexSlots : List Kind -> List Ty -> List Unit
writtenIndexSlots ((KAuth _ _) :: ks) ((TyAuth ps _) :: as2) =
  let terms = writtenTerms ps
  if listLen (authTermNames terms) < listLen terms then
    () :: writtenIndexSlots ks as2
  else
    writtenIndexSlots ks as2
writtenIndexSlots (_ :: ks) (_ :: as2) = writtenIndexSlots ks as2
writtenIndexSlots _ _ = []

-- Every named argument with its written domain, if any.
export
namedArgDomains : Ty -> List (String, Option EffAtomTy)
namedArgDomains (TyFun (TyNamed n _ d) b) = (n, d) :: namedArgDomains b
namedArgDomains (TyFun _ b) = namedArgDomains b
namedArgDomains (TyConstrained _ t) = namedArgDomains t
namedArgDomains _ = []

-- What [readSlots] reads off the argument list of every registered head, given its
-- declared kinds, and of every abstract head [scope] gives kinds to.  The argument of an
-- alias's `Authority` parameter fills that parameter's slot, wherever the expansion
-- put it.
export
authSlotNamesIn : ModuleCtx ->
  List (String, List Kind) ->
  (List Kind -> List Ty -> List a) ->
  Ty ->
  List a
-- Bound: recurses once per level of a type on a path Wasm runs, where a where-local go can cost a stack frame per level.
-- lint-disable-next-line rule-threaded-invariant
authSlotNamesIn mctx scope readSlots (TyApp a b) = match tyAppSpine (TyApp a b)
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    match (appliedKinds
      mctx.mcCells.dataParamNameIndexRef.value
      (tyTabKey o n)
      args)
      Some kinds =>
        readSlots kinds args
          ++ flatMap (authSlotNamesIn mctx scope readSlots) args
      _ =>
        authSlotNamesIn mctx scope readSlots a
          ++ authSlotNamesIn mctx scope readSlots b
  (TyVar h, args) => match lookupAssoc h scope
    Some kinds =>
      readSlots kinds args
        ++ flatMap (authSlotNamesIn mctx scope readSlots) args
    None =>
      authSlotNamesIn mctx scope readSlots a
        ++ authSlotNamesIn mctx scope readSlots b
  _ =>
    authSlotNamesIn mctx scope readSlots a
      ++ authSlotNamesIn mctx scope readSlots b
authSlotNamesIn mctx scope readSlots (TyFun a b) =
  authSlotNamesIn mctx scope readSlots a
    ++ authSlotNamesIn mctx scope readSlots b
authSlotNamesIn mctx scope readSlots (TyTuple ts) =
  flatMap (authSlotNamesIn mctx scope readSlots) ts
authSlotNamesIn mctx scope readSlots (TyEffect atoms _ t) =
  flatMap (atom => argumentSlotsIn mctx scope readSlots atom.eatParam) atoms
    ++ authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyConstrained _ t) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyNamed _ t _) =
  authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyQual t terms _) =
  flatMap (argumentSlotsIn mctx scope readSlots) terms
    ++ authSlotNamesIn mctx scope readSlots t
authSlotNamesIn mctx scope readSlots (TyRow atoms _ _) =
  flatMap (atom => argumentSlotsIn mctx scope readSlots atom.eatParam) atoms
authSlotNamesIn mctx scope readSlots (TyAuth terms _) =
  flatMap (argumentSlotsIn mctx scope readSlots) terms
authSlotNamesIn _mctx _ _ (TyCon {} | TyVar _) = []

-- What [readSlots] reads off the slot of each alias argument in a term.
argumentSlotsIn : ModuleCtx ->
  List (String, List Kind) ->
  (List Kind -> List Ty -> List a) ->
  EffParamTy ->
  List a
argumentSlotsIn mctx scope readSlots (EPArg l o pat arg) =
  readSlots [KAuth (EffLabel l o) pat] [arg]
    ++ authSlotNamesIn mctx scope readSlots arg
argumentSlotsIn mctx scope readSlots (EPProduct axes) =
  flatMap (snd >> argumentSlotsIn mctx scope readSlots) axes
argumentSlotsIn _ _ _ (EPTop | EPLit _ | EPName _ | EPSet _ | EPIn _ _ _) = []

-- What [readAtom] reads off every effect atom a written type holds.
export
atomBindersIn : (EffAtomTy -> List a) -> Ty -> List a
atomBindersIn _ (TyVar _) = []
atomBindersIn _ (TyCon { tyConName = _ }) = []
atomBindersIn readAtom (TyApp a b) =
  atomBindersIn readAtom a ++ atomBindersIn readAtom b
atomBindersIn readAtom (TyFun a b) =
  atomBindersIn readAtom a ++ atomBindersIn readAtom b
atomBindersIn readAtom (TyTuple ts) = flatMap (atomBindersIn readAtom) ts
atomBindersIn readAtom (TyEffect atoms _ t) =
  flatMap readAtom atoms ++ atomBindersIn readAtom t
atomBindersIn readAtom (TyRow atoms _ _) = flatMap readAtom atoms
atomBindersIn _ (TyAuth _ _) = []
atomBindersIn readAtom (TyConstrained _ t) = atomBindersIn readAtom t
atomBindersIn readAtom (TyNamed _ t _) = atomBindersIn readAtom t
atomBindersIn readAtom (TyQual t _ _) = atomBindersIn readAtom t
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityCoverMsg" false) (mem "authorityIndexMsg" false) (mem "authorityOrderMsg" false) (mem "authorityPathRefusal" false) (mem "pastRootHelp" false) (mem "orderRefusal" false) (mem "orderRefusalMsg" false) (mem "namePatternRefusal" false) (mem "namePatternRefusalMsg" false) (mem "refusalSubject" false) (mem "authorityTermTextIn" false) (mem "pathRefusalText" false) (mem "residualFailureMsg" false) (mem "residualOrderMsg" false) (mem "starBoundMsg" false) (mem "starSpelling" false) (mem "plainPartMsg" false) (mem "textBoundRefusalText" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false) (mem "pushTypeErrorBehind" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "labelIn" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "appliedKinds" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "labelKeyName" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "domainHasPatterns" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false) (mem "PathRefusal" true) (mem "isStarPattern" false) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsTop" false) (mem "authOrder" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarBound" false) (mem "renderQualifierWith" false) (mem "authvarName" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "effLabelName" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "ppAuthority" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "authTermNames" false) (mem "writtenTerms" false) (mem "EffParamTy" true) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "indexOrders" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "indexOrders" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "oa")) (PCon "Some" (PVar "ob"))) ((GBool (EBinOp "/=" (EVar "oa") (EVar "ob")))) (EApp (EVar "Some") (ETuple (EVar "oa") (EVar "ob")))) (arm PWild () (EVar "None"))))
(DTypeSig true "reportAuthorityFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportAuthorityFailure" ((PVar "mctx") (PVar "loc") (PVar "origin") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityPast") (EVar "mctx")) (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "None")) (EVar "origin")) (EVar "lower")) (EVar "upper")) (EApp (EVar "Some") (EVar "upper"))))
(DTypeSig true "reportPlainPart" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "reportPlainPart" ((PVar "mctx") (PVar "loc") (PVar "name") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EVar "plainPartMsg") (EVar "name")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "upper")))))
(DTypeSig true "reportIndexFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportIndexFailure" ((PVar "mctx") (PVar "covering") (PVar "loc") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityIndexMismatch")) (EVar "loc")) (EIf (EVar "covering") (EApp (EApp (EVar "authorityCoverMsg") (EVar "a")) (EVar "b")) (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders"))) (arm (PCon "None") () (EApp (EApp (EVar "authorityIndexMsg") (EVar "a")) (EVar "b")))))))
(DTypeSig true "reportAuthorityPast" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Unit"))))))))))
(DFunDef false "reportAuthorityPast" ((PVar "mctx") (PVar "loc") (PVar "name") (PVar "label") (PVar "origin") (PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "boundAsWritten") (EVar "upper")) (EVar "written")))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PVar "callee")) () (EBlock (DoLet false false (PVar "message") (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "residualOrderMsg") (EVar "callee")) (EVar "hi")) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "residualFailureMsg") (EVar "callee")) (EVar "lo")) (EVar "hi")) (EApp (EApp (EApp (EVar "refusalClause") (EVar "lower")) (EVar "upper")) (EVar "written")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EVar "message"))))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "pastPatternBinder") (EVar "mctx")) (EVar "upper")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, a pattern-ranging authority the caller chooses")))) (EApp (EVar "pastRootHelp") (EApp (EVar "patternExtendAdvice") (EVar "upper")))) (EApp (EApp (EVar "pastRoots") (EVar "lower")) (EVar "upper")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EVar "written"))))))))
(DTypeSig false "pastPatternBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "pastPatternBinder" ((PVar "mctx") (PVar "upper")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "allList") (EVar "authvarIsPattern")) (EApp (EVar "authVars") (EVar "upper")))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")))) (EApp (EVar "not") (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper")))))
(DTypeSig false "pastRoots" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Behind"))))
(DFunDef false "pastRoots" ((PVar "lower") (PVar "upper")) (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EBinOp "==" (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper"))) (ELit (LString "path")))) (EApp (EVar "TcPastRoots") (EApp (EApp (EVar "filterMap") (EVar "authvarName")) (EApp (EVar "authVars") (EVar "upper")))) (EVar "TcAlone")))
(DTypeSig false "boundAsWritten" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "boundAsWritten" ((PVar "upper") (PCon "Some" (PVar "bound"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isTextReadAsPath") (EVar "upper")) (EVar "bound")) (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "bound")))) (EVar "bound") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boundAsWritten" ((PVar "upper") PWild) (EVar "upper"))
(DTypeSig false "isTextReadAsPath" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "isTextReadAsPath" ((PVar "upper") (PVar "bound")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EVar "upper")) (EApp (EVar "Some") (ELit (LString "path")))) (EBinOp "==" (EApp (EVar "authOrder") (EVar "bound")) (EApp (EVar "Some") (ELit (LString ""))))))
(DTypeSig false "refusalReason" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "refusalReason" ((PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "reasonText") (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "isTextReadAsPath") (EVar "upper"))) (EVar "written")) (EVar "textBoundRefusalText") (EVar "pathRefusalText"))) (DoExpr (EApp (EApp (EVar "map") (EVar "reasonText")) (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "refusalClause" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String")))))
(DFunDef false "refusalClause" ((PVar "lower") (PVar "upper") (PVar "written")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "refusalReason") (EVar "lower")) (EVar "upper")) (EVar "written"))))
(DTypeSig false "patternExtendAdvice" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternExtendAdvice" ((PVar "upper")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper")))) (DoExpr (EIf (EBinOp "==" (EVar "order") (ELit (LString "path"))) (ELit (LString "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end")) (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "use the named argument as it is, since a text appended to it may leave a program's name or a directory")) (ELit (LString "build the value by appending to the named argument a text that holds no `..`, `root ++ suffix`, since a path may be made of it")))))))
(DTypeSig false "boundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String"))))))))))
(DFunDef false "boundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper") (PVar "written")) (EIf (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; build it with `++` from the named argument"))) (EIf (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ordinaryBoundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EIf (EApp (EApp (EVar "solvedUpper") (EVar "mctx")) (EVar "written")) (EMatch (ETuple (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EVar "refusalReason") (EVar "lower")) (EVar "upper")) (EVar "written"))) (arm (PTuple (PCon "Some" (PVar "why")) (PCon "Some" (PVar "reason"))) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "why") (arm (PCon "ClimbsOut") () (ELit (LString "write the path without the `..`"))) (arm (PCon "FinalDots" PWild) () (ELit (LString "end the path with a `/`"))) (arm (PCon "NoSeparator") () (ELit (LString "begin what is appended to the directory with a `/`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted; "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString "")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"))))) (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper")) (EApp (EApp (EVar "namePatternRefusal") (EVar "lower")) (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild)) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EVar "name")) (EVar "hi")) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p"))) (arm (PTuple PWild PWild (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "namePatternRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "p"))) (arm PWild () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EApp (EVar "refusalClause") (EVar "lower")) (EVar "upper")) (EVar "written"))) (DoLet false false (PVar "isInferredIndex") (EBinOp "&&" (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written")) (EApp (EVar "not") (EApp (EApp (EVar "signatureWritesIndex") (EVar "mctx")) (EVar "name"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EApp (EVar "anyList") (EVar "isStarPattern")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "authConsts") (EVar "upper"))))) (EApp (EApp (EApp (EVar "starBoundMsg") (EVar "name")) (EVar "hi")) (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written"))) (EIf (EVar "isInferredIndex") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where the value's type has the index "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EMatch (EApp (EApp (EVar "boundedBinderIn") (EVar "mctx")) (EVar "lower")) (arm (PCon "Some" (PTuple (PVar "binder") (PVar "bound"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, and its signature bounds `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "` by `@"))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString "`, which is wider; narrow the bound written on `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`, or widen the bound it is passed to"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where its declared bound admits only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within the bound, or widen it"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))))))))))
(DTypeSig true "labelHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelHere" ((PVar "mctx")) (EApp (EVar "labelIn") (EApp (EVar "typeScopeHere") (EVar "mctx"))))
(DTypeSig false "boundedBinderIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "boundedBinderIn" ((PVar "mctx") (PVar "lower")) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "cell")) (EMatch (ETuple (EApp (EVar "authvarName") (EVar "cell")) (EApp (EVar "authvarBound") (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "bound"))) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EApp (EVar "renderQualifierWith") (EApp (EVar "labelHere") (EVar "mctx"))) (ELam (PWild) (ELit (LString "_")))) (EVar "bound"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "authVars") (EVar "lower")))))
(DTypeSig false "ordinaryBoundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "String")))))))))
(DFunDef false "ordinaryBoundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper")) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, an authority the caller chooses")))) (DoLet false false (PVar "extended") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "extendedBindersRef") "value")))) (EApp (EVar "authVars") (EVar "upper")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "isNonEmptyL") (EVar "extended"))) (EBlock (DoLet false false (PVar "tail") (ELit (LString "; an extension of it is the whole domain, so "))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "domainHasPatterns") (EApp (EVar "authvarDomain") (EVar "c"))))) (EVar "extended")) (arm (PCons (PVar "c") PWild) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EVar "hi")) (EApp (EVar "authvarName") (EVar "c")))) (DoLet false false (PVar "star") (EApp (EApp (EVar "starSpelling") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "binderLabel") (EVar "mctx")) (EVar "name")) (EVar "n")) (EVar "label")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "declare "))) (EApp (EVar "$core.display") (EVar "star"))) (ELit (LString "")))))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "perform the operation on the named argument and extend the value at the call site"))))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; perform the operation on the named argument, or widen the declared row to the label bare")))))))
(DTypeSig false "binderLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderLabel" ((PVar "mctx") (PVar "fn") (PVar "n") (PVar "key")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "binderLabelIn") (EVar "mctx")) (EVar "n")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EVar "written")) (EApp (EApp (EVar "map") (EVar "labelKeyName")) (EVar "key"))))))
(DTypeSig false "binderLabelIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "binderLabelIn" ((PVar "mctx") (PVar "n") (PVar "ty")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EVar "namedArgDomains") (EVar "ty"))) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EFieldAccess (EVar "d") "eatLabel"))) (arm PWild () (EMatch (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (ELam ((PVar "a")) (EApp (EApp (EVar "atomNaming") (EVar "n")) (EVar "a")))) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EApp (EVar "slotLabelsNaming") (EVar "n"))) (EVar "ty"))) (arm (PCons (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EVar "None"))))))
(DTypeSig false "slotLabelsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "m")) (PVar "as2"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EBinOp "::" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2")))
(DFunDef false "slotLabelsNaming" (PWild PWild PWild) (EListLit))
(DTypeSig false "atomNaming" (TyFun (TyCon "String") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "atomNaming" ((PVar "n") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "m")) () (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EListLit (EFieldAccess (EVar "a") "eatLabel")) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "binderIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "binderIn" ((PVar "table") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EVar "table") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "mentionsOpened" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsOpened" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "solvedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "solvedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "solvedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "indexFixedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "indexFixedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "indexFixedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "signatureWritesIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "signatureWritesIndex" ((PVar "mctx") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "writtenIndexSlots")) (EVar "ty")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "writtenIndexSlots" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Unit")))))
(DFunDef false "writtenIndexSlots" ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBlock (DoLet false false (PVar "terms") (EApp (EVar "writtenTerms") (EVar "ps"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EApp (EVar "authTermNames") (EVar "terms"))) (EApp (EVar "listLen") (EVar "terms"))) (EBinOp "::" (ELit LUnit) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))))))
(DFunDef false "writtenIndexSlots" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2")))
(DFunDef false "writtenIndexSlots" (PWild PWild) (EListLit))
(DTypeSig true "namedArgDomains" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") PWild (PVar "d")) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "d")) (EApp (EVar "namedArgDomains") (EVar "b"))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgDomains") (EVar "b")))
(DFunDef false "namedArgDomains" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgDomains") (EVar "t")))
(DFunDef false "namedArgDomains" (PWild) (EListLit))
(DTypeSig true "authSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "ts")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "atom")) (EApp (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EFieldAccess (EVar "atom") "eatParam")))) (EVar "atoms")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "terms")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EVar "flatMap") (ELam ((PVar "atom")) (EApp (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EFieldAccess (EVar "atom") "eatParam")))) (EVar "atoms")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "terms")))
(DFunDef false "authSlotNamesIn" ((PVar "_mctx") PWild PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "argumentSlotsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "argumentSlotsIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "EPArg" (PVar "l") (PVar "o") (PVar "pat") (PVar "arg"))) (EBinOp "++" (EApp (EApp (EVar "readSlots") (EListLit (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat")))) (EListLit (EVar "arg"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "arg"))))
(DFunDef false "argumentSlotsIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EVar "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")))) (EVar "axes")))
(DFunDef false "argumentSlotsIn" (PWild PWild PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPName" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig true "atomBindersIn" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "atomBindersIn" (PWild (PCon "TyVar" PWild)) (EListLit))
(DFunDef false "atomBindersIn" (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "atomBindersIn") (EVar "readAtom"))) (EVar "ts")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "readAtom")) (EVar "atoms")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "readAtom")) (EVar "atoms")))
(DFunDef false "atomBindersIn" (PWild (PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "authorityCoverMsg" false) (mem "authorityIndexMsg" false) (mem "authorityOrderMsg" false) (mem "authorityPathRefusal" false) (mem "pastRootHelp" false) (mem "orderRefusal" false) (mem "orderRefusalMsg" false) (mem "namePatternRefusal" false) (mem "namePatternRefusalMsg" false) (mem "refusalSubject" false) (mem "authorityTermTextIn" false) (mem "pathRefusalText" false) (mem "residualFailureMsg" false) (mem "residualOrderMsg" false) (mem "starBoundMsg" false) (mem "starSpelling" false) (mem "plainPartMsg" false) (mem "textBoundRefusalText" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false) (mem "pushTypeErrorBehind" false) (mem "typeScopeHere" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "labelIn" false))))
(DUse false (UseGroup ("types" "publish") ((mem "Behind" true))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "appliedKinds" false))))
(DUse false (UseGroup ("types" "tc_whole_labels") ((mem "labelKeyName" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "domainHasPatterns" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false) (mem "PathRefusal" true) (mem "isStarPattern" false) (mem "orderKey" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "Authvar" true) (mem "authConsts" false) (mem "authDomainTop" false) (mem "authHasVars" false) (mem "authIsTop" false) (mem "authOrder" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarIsPattern" false) (mem "authvarBound" false) (mem "renderQualifierWith" false) (mem "authvarName" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "effLabelName" false))))
(DUse false (UseGroup ("types" "repr") ((mem "noTypeNames" false) (mem "ppAuthority" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "authTermNames" false) (mem "writtenTerms" false) (mem "EffParamTy" true) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "orElseOpt" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "indexOrders" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "indexOrders" ((PVar "a") (PVar "b")) (EMatch (ETuple (EApp (EVar "authOrder") (EVar "a")) (EApp (EVar "authOrder") (EVar "b"))) (arm (PTuple (PCon "Some" (PVar "oa")) (PCon "Some" (PVar "ob"))) ((GBool (EBinOp "/=" (EVar "oa") (EVar "ob")))) (EApp (EVar "Some") (ETuple (EVar "oa") (EVar "ob")))) (arm PWild () (EVar "None"))))
(DTypeSig true "reportAuthorityFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportAuthorityFailure" ((PVar "mctx") (PVar "loc") (PVar "origin") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityPast") (EVar "mctx")) (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EVar "None")) (EVar "origin")) (EVar "lower")) (EVar "upper")) (EApp (EVar "Some") (EVar "upper"))))
(DTypeSig true "reportPlainPart" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "Unit"))))))
(DFunDef false "reportPlainPart" ((PVar "mctx") (PVar "loc") (PVar "name") (PVar "upper")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EVar "plainPartMsg") (EVar "name")) (EApp (EApp (EApp (EVar "ppAuthority") (EApp (EVar "Ref") (EVar "noTypeNames"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "upper")))))
(DTypeSig true "reportIndexFailure" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Unit")))))))
(DFunDef false "reportIndexFailure" ((PVar "mctx") (PVar "covering") (PVar "loc") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthorityIndexMismatch")) (EVar "loc")) (EIf (EVar "covering") (EApp (EApp (EVar "authorityCoverMsg") (EVar "a")) (EVar "b")) (EMatch (EApp (EApp (EVar "indexOrders") (EVar "a")) (EVar "b")) (arm (PCon "Some" (PVar "orders")) () (EApp (EApp (EApp (EVar "authorityOrderMsg") (EVar "a")) (EVar "b")) (EVar "orders"))) (arm (PCon "None") () (EApp (EApp (EVar "authorityIndexMsg") (EVar "a")) (EVar "b")))))))
(DTypeSig true "reportAuthorityPast" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Unit"))))))))))
(DFunDef false "reportAuthorityPast" ((PVar "mctx") (PVar "loc") (PVar "name") (PVar "label") (PVar "origin") (PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "ctx") (EApp (EVar "Ref") (EVar "noTypeNames"))) (DoLet false false (PVar "cnt") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EVar "authorityTermTextIn") (EVar "ctx")) (EVar "cnt")) (EVar "lower"))) (DoLet false false (PVar "hi") (EApp (EApp (EApp (EVar "ppAuthority") (EVar "ctx")) (EVar "cnt")) (EApp (EApp (EVar "boundAsWritten") (EVar "upper")) (EVar "written")))) (DoExpr (EMatch (EVar "origin") (arm (PCon "Some" (PVar "callee")) () (EBlock (DoLet false false (PVar "message") (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild))) () (EApp (EApp (EApp (EApp (EApp (EVar "residualOrderMsg") (EVar "callee")) (EVar "hi")) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "residualFailureMsg") (EVar "callee")) (EVar "lo")) (EVar "hi")) (EApp (EApp (EApp (EVar "refusalClause") (EVar "lower")) (EVar "upper")) (EVar "written")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EVar "message"))))) (arm (PCon "None") ((GBool (EApp (EApp (EVar "pastPatternBinder") (EVar "mctx")) (EVar "upper")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushTypeErrorBehind") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, a pattern-ranging authority the caller chooses")))) (EApp (EVar "pastRootHelp") (EApp (EVar "patternExtendAdvice") (EVar "upper")))) (EApp (EApp (EVar "pastRoots") (EVar "lower")) (EVar "upper")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TAuthority")) (EVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EVar "written"))))))))
(DTypeSig false "pastPatternBinder" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "pastPatternBinder" ((PVar "mctx") (PVar "upper")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "allList") (EVar "authvarIsPattern")) (EApp (EVar "authVars") (EVar "upper")))) (EApp (EVar "not") (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")))) (EApp (EVar "not") (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper")))))
(DTypeSig false "pastRoots" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Behind"))))
(DFunDef false "pastRoots" ((PVar "lower") (PVar "upper")) (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EBinOp "==" (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper"))) (ELit (LString "path")))) (EApp (EVar "TcPastRoots") (EApp (EApp (EMethodRef "filterMap") (EVar "authvarName")) (EApp (EVar "authVars") (EVar "upper")))) (EVar "TcAlone")))
(DTypeSig false "boundAsWritten" (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Authority"))))
(DFunDef false "boundAsWritten" ((PVar "upper") (PCon "Some" (PVar "bound"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isTextReadAsPath") (EVar "upper")) (EVar "bound")) (EApp (EVar "not") (EApp (EVar "authHasVars") (EVar "bound")))) (EVar "bound") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boundAsWritten" ((PVar "upper") PWild) (EVar "upper"))
(DTypeSig false "isTextReadAsPath" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "isTextReadAsPath" ((PVar "upper") (PVar "bound")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "authOrder") (EVar "upper")) (EApp (EVar "Some") (ELit (LString "path")))) (EBinOp "==" (EApp (EVar "authOrder") (EVar "bound")) (EApp (EVar "Some") (ELit (LString ""))))))
(DTypeSig false "refusalReason" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "refusalReason" ((PVar "lower") (PVar "upper") (PVar "written")) (EBlock (DoLet false false (PVar "reasonText") (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EApp (EVar "isTextReadAsPath") (EVar "upper"))) (EVar "written")) (EVar "textBoundRefusalText") (EVar "pathRefusalText"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "reasonText")) (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper"))))))
(DTypeSig false "refusalClause" (TyFun (TyCon "Authority") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String")))))
(DFunDef false "refusalClause" ((PVar "lower") (PVar "upper") (PVar "written")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (ELam ((PVar "why")) (EBinOp "++" (EBinOp "++" (ELit (LString "; ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EApp (EApp (EVar "refusalReason") (EVar "lower")) (EVar "upper")) (EVar "written"))))
(DTypeSig false "patternExtendAdvice" (TyFun (TyCon "Authority") (TyCon "String")))
(DFunDef false "patternExtendAdvice" ((PVar "upper")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "orderKey") (EApp (EVar "authDomainTop") (EVar "upper")))) (DoExpr (EIf (EBinOp "==" (EVar "order") (ELit (LString "path"))) (ELit (LString "build the value from the named argument and a text that begins with a `/` written at the append and holds no `..`, `root ++ \"/\" ++ name`, since the argument may be a directory spelled with no `/` at its end")) (EIf (EBinOp "==" (EVar "order") (ELit (LString "program"))) (ELit (LString "use the named argument as it is, since a text appended to it may leave a program's name or a directory")) (ELit (LString "build the value by appending to the named argument a text that holds no `..`, `root ++ suffix`, since a path may be made of it")))))))
(DTypeSig false "boundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "String"))))))))))
(DFunDef false "boundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper") (PVar "written")) (EIf (EApp (EApp (EVar "mentionsOpened") (EVar "mctx")) (EVar "upper")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the authority of the value this arm or clause opened; derive the operation from the opened value, or widen the declared row to the label bare"))) (EIf (EBinOp "&&" (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EVar "binderIn") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "displayHiddenBindersRef")) (EVar "upper"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted: the `display` call written here is this module's own, not the prelude's, so the string is not known to derive from "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; build it with `++` from the named argument"))) (EIf (EApp (EVar "authHasVars") (EVar "upper")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "ordinaryBoundFailureMsg") (EVar "mctx")) (EVar "name")) (EVar "label")) (EVar "lower")) (EVar "lo")) (EVar "hi")) (EVar "upper")) (EIf (EApp (EApp (EVar "solvedUpper") (EVar "mctx")) (EVar "written")) (EMatch (ETuple (EApp (EApp (EVar "authorityPathRefusal") (EVar "lower")) (EVar "upper")) (EApp (EApp (EApp (EVar "refusalReason") (EVar "lower")) (EVar "upper")) (EVar "written"))) (arm (PTuple (PCon "Some" (PVar "why")) (PCon "Some" (PVar "reason"))) () (EBlock (DoLet false false (PVar "remedy") (EMatch (EVar "why") (arm (PCon "ClimbsOut") () (ELit (LString "write the path without the `..`"))) (arm (PCon "FinalDots" PWild) () (ELit (LString "end the path with a `/`"))) (arm (PCon "NoSeparator") () (ELit (LString "begin what is appended to the directory with a `/`"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted; "))) (EApp (EVar "$core.display") (EVar "reason"))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "remedy"))) (ELit (LString "")))))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, the bound this binding's other uses of the same authority determined; make every use lie within one bound, or write the bound"))))) (EMatch (ETuple (EApp (EApp (EVar "orderRefusal") (EVar "lower")) (EVar "upper")) (EApp (EVar "authConsts") (EVar "upper")) (EApp (EApp (EVar "namePatternRefusal") (EVar "lower")) (EVar "upper"))) (arm (PTuple (PCon "Some" (PVar "p")) (PCon "Some" (PCons (PVar "bound") PWild)) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "orderRefusalMsg") (EVar "name")) (EVar "hi")) (EApp (EApp (EVar "labelHere") (EVar "mctx")) (EVar "p"))) (EVar "bound")) (EVar "p"))) (arm (PTuple PWild PWild (PCon "Some" (PVar "p"))) () (EApp (EApp (EApp (EVar "namePatternRefusalMsg") (EVar "name")) (EVar "hi")) (EVar "p"))) (arm PWild () (EBlock (DoLet false false (PVar "why") (EApp (EApp (EApp (EVar "refusalClause") (EVar "lower")) (EVar "upper")) (EVar "written"))) (DoLet false false (PVar "isInferredIndex") (EBinOp "&&" (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written")) (EApp (EVar "not") (EApp (EApp (EVar "signatureWritesIndex") (EVar "mctx")) (EVar "name"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EApp (EVar "anyList") (EVar "isStarPattern")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "authConsts") (EVar "upper"))))) (EApp (EApp (EApp (EVar "starBoundMsg") (EVar "name")) (EVar "hi")) (EApp (EApp (EVar "indexFixedUpper") (EVar "mctx")) (EVar "written"))) (EIf (EVar "isInferredIndex") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where the value's type has the index "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; an authority in a type argument is invariant, so write an index that holds both where the type is written, or on a signature for the binding it was inferred from"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))) (EMatch (EApp (EApp (EVar "boundedBinderIn") (EVar "mctx")) (EVar "lower")) (arm (PCon "Some" (PTuple (PVar "binder") (PVar "bound"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, and its signature bounds `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "` by `@"))) (EApp (EVar "$core.display") (EVar "bound"))) (ELit (LString "`, which is wider; narrow the bound written on `"))) (EApp (EVar "$core.display") (EVar "binder"))) (ELit (LString "`, or widen the bound it is passed to"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where its declared bound admits only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString "; stay within the bound, or widen it"))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))))))))))
(DTypeSig true "labelHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelHere" ((PVar "mctx")) (EApp (EVar "labelIn") (EApp (EVar "typeScopeHere") (EVar "mctx"))))
(DTypeSig false "boundedBinderIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "boundedBinderIn" ((PVar "mctx") (PVar "lower")) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "cell")) (EMatch (ETuple (EApp (EVar "authvarName") (EVar "cell")) (EApp (EVar "authvarBound") (EVar "cell"))) (arm (PTuple (PCon "Some" (PVar "n")) (PCon "Some" (PVar "bound"))) () (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EApp (EApp (EVar "renderQualifierWith") (EApp (EVar "labelHere") (EVar "mctx"))) (ELam (PWild) (ELit (LString "_")))) (EVar "bound"))))) (arm PWild () (EVar "None"))))) (EApp (EVar "authVars") (EVar "lower")))))
(DTypeSig false "ordinaryBoundFailureMsg" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Authority") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Authority") (TyCon "String")))))))))
(DFunDef false "ordinaryBoundFailureMsg" ((PVar "mctx") (PVar "name") (PVar "label") (PVar "lower") (PVar "lo") (PVar "hi") (PVar "upper")) (EBlock (DoLet false false (PVar "head") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "refusalSubject") (EVar "name")))) (ELit (LString " reaches "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " where only "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " is admitted, an authority the caller chooses")))) (DoLet false false (PVar "extended") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "extendedBindersRef") "value")))) (EApp (EVar "authVars") (EVar "upper")))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "authIsTop") (EVar "lower")) (EApp (EVar "isNonEmptyL") (EVar "extended"))) (EBlock (DoLet false false (PVar "tail") (ELit (LString "; an extension of it is the whole domain, so "))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EVar "domainHasPatterns") (EApp (EVar "authvarDomain") (EVar "c"))))) (EVar "extended")) (arm (PCons (PVar "c") PWild) () (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EVar "hi")) (EApp (EVar "authvarName") (EVar "c")))) (DoLet false false (PVar "star") (EApp (EApp (EVar "starSpelling") (EVar "n")) (EApp (EApp (EApp (EApp (EVar "binderLabel") (EVar "mctx")) (EVar "name")) (EVar "n")) (EVar "label")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "declare "))) (EApp (EVar "$core.display") (EVar "star"))) (ELit (LString "")))))) (arm (PList) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "perform the operation on the named argument and extend the value at the call site"))))))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString "; perform the operation on the named argument, or widen the declared row to the label bare")))))))
(DTypeSig false "binderLabel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "binderLabel" ((PVar "mctx") (PVar "fn") (PVar "n") (PVar "key")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value"))) (ELam ((PVar "ty")) (EApp (EApp (EApp (EVar "binderLabelIn") (EVar "mctx")) (EVar "n")) (EVar "ty"))))) (DoExpr (EApp (EApp (EVar "orElseOpt") (EVar "written")) (EApp (EApp (EMethodRef "map") (EVar "labelKeyName")) (EVar "key"))))))
(DTypeSig false "binderLabelIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "binderLabelIn" ((PVar "mctx") (PVar "n") (PVar "ty")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EApp (EVar "namedArgDomains") (EVar "ty"))) (arm (PCon "Some" (PCon "Some" (PVar "d"))) () (EApp (EVar "Some") (EFieldAccess (EVar "d") "eatLabel"))) (arm PWild () (EMatch (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (ELam ((PVar "a")) (EApp (EApp (EVar "atomNaming") (EVar "n")) (EVar "a")))) (EVar "ty")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EApp (EVar "slotLabelsNaming") (EVar "n"))) (EVar "ty"))) (arm (PCons (PVar "l") PWild) () (EApp (EVar "Some") (EVar "l"))) (arm (PList) () (EVar "None"))))))
(DTypeSig false "slotLabelsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons (PCon "KAuth" (PVar "l") PWild) (PVar "ks")) (PCons (PCon "TyVar" (PVar "m")) (PVar "as2"))) (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EBinOp "::" (EApp (EVar "effLabelName") (EVar "l")) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2"))))
(DFunDef false "slotLabelsNaming" ((PVar "n") (PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EApp (EVar "slotLabelsNaming") (EVar "n")) (EVar "ks")) (EVar "as2")))
(DFunDef false "slotLabelsNaming" (PWild PWild PWild) (EListLit))
(DTypeSig false "atomNaming" (TyFun (TyCon "String") (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "atomNaming" ((PVar "n") (PVar "a")) (EMatch (EFieldAccess (EVar "a") "eatParam") (arm (PCon "EPName" (PVar "m")) () (EIf (EBinOp "==" (EVar "m") (EVar "n")) (EListLit (EFieldAccess (EVar "a") "eatLabel")) (EListLit))) (arm PWild () (EListLit))))
(DTypeSig false "binderIn" (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "binderIn" ((PVar "table") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "c")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "c"))) (EFieldAccess (EVar "table") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "mentionsOpened" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Authority") (TyCon "Bool"))))
(DFunDef false "mentionsOpened" ((PVar "mctx") (PVar "q")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")))) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig false "solvedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "solvedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value")))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "solvedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "indexFixedUpper" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Authority")) (TyCon "Bool"))))
(DFunDef false "indexFixedUpper" ((PVar "mctx") (PCon "Some" (PCon "AVar" (PVar "cell")))) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ALink" PWild PWild PWild PWild) () (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "indexSubstitutedRef") "value"))) (arm (PCon "AUnbound" PWild PWild PWild PWild PWild) () (EVar "False"))))
(DFunDef false "indexFixedUpper" ((PVar "_mctx") PWild) (EVar "False"))
(DTypeSig false "signatureWritesIndex" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "signatureWritesIndex" ((PVar "mctx") (PVar "fn")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EApp (EVar "isNonEmptyL") (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EListLit)) (EVar "writtenIndexSlots")) (EVar "ty")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "writtenIndexSlots" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "Unit")))))
(DFunDef false "writtenIndexSlots" ((PCons (PCon "KAuth" PWild PWild) (PVar "ks")) (PCons (PCon "TyAuth" (PVar "ps") PWild) (PVar "as2"))) (EBlock (DoLet false false (PVar "terms") (EApp (EVar "writtenTerms") (EVar "ps"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "listLen") (EApp (EVar "authTermNames") (EVar "terms"))) (EApp (EVar "listLen") (EVar "terms"))) (EBinOp "::" (ELit LUnit) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2"))))))
(DFunDef false "writtenIndexSlots" ((PCons PWild (PVar "ks")) (PCons PWild (PVar "as2"))) (EApp (EApp (EVar "writtenIndexSlots") (EVar "ks")) (EVar "as2")))
(DFunDef false "writtenIndexSlots" (PWild PWild) (EListLit))
(DTypeSig true "namedArgDomains" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy"))))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" (PCon "TyNamed" (PVar "n") PWild (PVar "d")) (PVar "b"))) (EBinOp "::" (ETuple (EVar "n") (EVar "d")) (EApp (EVar "namedArgDomains") (EVar "b"))))
(DFunDef false "namedArgDomains" ((PCon "TyFun" PWild (PVar "b"))) (EApp (EVar "namedArgDomains") (EVar "b")))
(DFunDef false "namedArgDomains" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "namedArgDomains") (EVar "t")))
(DFunDef false "namedArgDomains" (PWild) (EListLit))
(DTypeSig true "authSlotNamesIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyApp" (PVar "a") (PVar "b"))) (EMatch (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b"))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EVar "appliedKinds") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (EVar "args")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm (PTuple (PCon "TyVar" (PVar "h")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "h")) (EVar "scope")) (arm (PCon "Some" (PVar "kinds")) () (EBinOp "++" (EApp (EApp (EVar "readSlots") (EVar "kinds")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "args")))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b")))))) (arm PWild () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "b"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "ts")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "atom")) (EApp (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EFieldAccess (EVar "atom") "eatParam")))) (EVar "atoms")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyQual" (PVar "t") (PVar "terms") PWild)) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "terms")) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "t"))))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "atom")) (EApp (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EFieldAccess (EVar "atom") "eatParam")))) (EVar "atoms")))
(DFunDef false "authSlotNamesIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "TyAuth" (PVar "terms") PWild)) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots"))) (EVar "terms")))
(DFunDef false "authSlotNamesIn" ((PVar "_mctx") PWild PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "argumentSlotsIn" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyVar "a")))) (TyFun (TyCon "EffParamTy") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "argumentSlotsIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "EPArg" (PVar "l") (PVar "o") (PVar "pat") (PVar "arg"))) (EBinOp "++" (EApp (EApp (EVar "readSlots") (EListLit (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat")))) (EListLit (EVar "arg"))) (EApp (EApp (EApp (EApp (EVar "authSlotNamesIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")) (EVar "arg"))))
(DFunDef false "argumentSlotsIn" ((PVar "mctx") (PVar "scope") (PVar "readSlots") (PCon "EPProduct" (PVar "axes"))) (EApp (EApp (EDictApp "flatMap") (EBinOp ">>" (EVar "snd") (EApp (EApp (EApp (EVar "argumentSlotsIn") (EVar "mctx")) (EVar "scope")) (EVar "readSlots")))) (EVar "axes")))
(DFunDef false "argumentSlotsIn" (PWild PWild PWild (POr (PCon "EPTop") (PCon "EPLit" PWild) (PCon "EPName" PWild) (PCon "EPSet" PWild) (PCon "EPIn" PWild PWild PWild))) (EListLit))
(DTypeSig true "atomBindersIn" (TyFun (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "atomBindersIn" (PWild (PCon "TyVar" PWild)) (EListLit))
(DFunDef false "atomBindersIn" (PWild (PRec "TyCon" ((rf "tyConName" PWild)) false)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "a")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "b"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "atomBindersIn") (EVar "readAtom"))) (EVar "ts")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "readAtom")) (EVar "atoms")) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t"))))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "readAtom")) (EVar "atoms")))
(DFunDef false "atomBindersIn" (PWild (PCon "TyAuth" PWild PWild)) (EListLit))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
(DFunDef false "atomBindersIn" ((PVar "readAtom") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "atomBindersIn") (EVar "readAtom")) (EVar "t")))
