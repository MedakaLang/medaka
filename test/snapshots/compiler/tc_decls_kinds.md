# META
source_lines=650
stages=DESUGAR,MARK
# SOURCE
-- tc_decls_kinds: the judgment of a written type's kinds: every head applied to arguments of its
-- parameters' kinds, every constraint to as many as its interface declares (`reportWrittenKinds`,
-- `reportIfaceArity`), and the type a rejected one is read as, so that one mistake has one
-- report (`recoveredScope`, `recoveredVariants`).
--
-- Spec: EFFECTS sections 6.2 and 6.4 (declaration sites, kind consistency); SYNTAX Declared
-- parameter kinds.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.

import types.tc_decls_variance.{payloadAstTypes, variantPayload}
import types.tc_diag_text.{
  aliasArityMsg, typeInRowSlotMsg, writtenKindArityMsg, writtenKindMismatchMsg
}
import types.tc_types.{ModuleCtx}
import types.tc_diag.{pushTypeErrorOncePerSite, typeErrorsArmed}
import types.tc_param_kinds.{
  KindReads(..), headKindsIn, kindClashes, kindEq, kindOfParams, kindParams,
  kindTypeOnly, varKindsOf
}
import types.tc_class_env.{ceParamKindsAt}
import types.tc_decl_envs.{Kind(..)}
import types.tc_mono.{tyAppSpine, tyVarNames}
import types.tc_env.{aliasRow, declEnvsOrdOf, tyTabKey}
import types.tc_vars.{refusedTvMap}
import frontend.ast.{
  ConPayload(..), Constraint(..), Decl(..), Field(..), Loc(..), Ty(..),
  TyConOrigin, Variant(..), firstTyLoc, firstTyLocList, orElseLoc
}
import list.{drop, filterMap, findMap, get, mapWithIndex, zipWith}
import support.diag_codes.{DiagCode(..)}
import support.util.{
  anyList, contains, dedup, filterList, isEmptyL, isNonEmptyL, listLen,
  lookupAssoc, reverseL, zipL
}
import types.repr.{Mono, ppConName, ppTy}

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
export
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
    match headAppAt kj o n loc args
      Some app => headKindError kj True want app
      None => argKindErrors kj [] args
  (TyVar v, args) =>
    varKindError kj want v (optionOr KType (lookupAssoc v kj.kjVars)) args
  (hd, []) => formKindError kj want hd
  (hd, args) =>
    orElseWith (formKindError kj None hd) (_ => argKindErrors kj [] args)

-- A type constructor written with arguments, and the kinds of its parameters.
data HeadApp = HeadApp {
  haOrigin : TyConOrigin,
  haName : String,
  haLoc : Option Loc,
  haParams : List Kind,
  haArgs : List Ty,
}

-- The head [o]/[n], written at [loc] with [args]; nothing for one whose kinds are not
-- known here.
headAppAt : KindJudge ->
  TyConOrigin ->
  String ->
  Option Loc ->
  List Ty ->
  Option HeadApp
headAppAt kj o n loc args =
  map
    (params => HeadApp {
      haOrigin = o,
      haName = n,
      haLoc = loc,
      haParams = params,
      haArgs = args,
    })
    (kj.kjScope.ksHeads o n)

-- Whether [app] is an alias applied at other than its arity, the one case where being
-- an alias changes the judgement.
aliasMisapplied : KindJudge -> HeadApp -> Bool
aliasMisapplied kj app =
  listLen app.haArgs /= listLen app.haParams
    && kj.kjScope.ksAlias app.haOrigin app.haName

-- The first error of [app]: too many arguments, an argument of the wrong kind, or what
-- is left unapplied disagreeing with [want].  An alias at the wrong arity is
-- `T-ALIAS-ARITY`'s, so its arguments are judged before it.  [counts] says whether a
-- head left wanting arguments may be told to supply them, which only a head's own
-- parameter kinds justify.
headKindError : KindJudge -> Bool -> Option Kind -> HeadApp -> Option KindError
headKindError kj counts want app
  | listLen app.haArgs > listLen app.haParams && not (aliasMisapplied kj app) =
    appKindError kj counts want app
  | otherwise = orElseWith (argKindErrors kj app.haParams app.haArgs) (_ =>
    appKindError kj counts want app)

-- The error of a head's own application, its arguments aside (`headKindError`).
appKindError : KindJudge -> Bool -> Option Kind -> HeadApp -> Option KindError
appKindError kj counts want app
  | aliasMisapplied kj app =
    Some
      (KindError TAliasArity app.haLoc (aliasArityMsg app.haName wanted given))
  | given > wanted =
    Some
      (KindError
        TWrittenKindMismatch
        app.haLoc
        (writtenKindArityMsg app.haName wanted given kj.kjNames))
  | otherwise =
    kindAgainst
      kj
      counts
      app.haLoc
      (_ => ppConName app.haName)
      given
      (kindOfParams (drop given app.haParams))
      want
  where
    wanted = listLen app.haParams
    given = listLen app.haArgs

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
      match headAppAt kj o n loc args
        Some app => headKindError kj False (Some k) app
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
  orElseWith
    (ifaceArityError
      kj.kjScope
      c.constraintOrigin
      c.constraintHead
      c.constraintLoc
      (listLen c.constraintArgs))
    (_ => findMap judge (constraintArgKinds kj c))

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
implHeadStands sc (DAttrib _ d) = implHeadStands sc d
implHeadStands sc (DImpl { iface, tys, implOrigin, ... }) =
  ifaceTakes sc implOrigin iface (listLen tys)
implHeadStands _ _ = True

export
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
      match headAppAt kj o c loc args
        Some app =>
          if isSome (appKindError kj True want app)
            || rejectedAlias mctx kj app then
            (TyVar (recoveredName n), n + 1)
          else
            recoverArgs mctx kj hd (map Some app.haParams) n args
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

-- Whether [app] is an alias applied at its arity whose right-hand side the check of its
-- declaration rejects.
rejectedAlias : ModuleCtx -> KindJudge -> HeadApp -> Bool
rejectedAlias mctx kj app =
  kj.kjScope.ksAlias app.haOrigin app.haName
    && listLen app.haParams == listLen app.haArgs
    && (match (aliasRow
      mctx.mcCells.aliasTableRef.value
      (tyTabKey app.haOrigin app.haName))
      Some (ps, rhs) =>
        let items = [(Some KType, rhs)]
        let judge = kindJudgeOf kj.kjScope (zipL ps app.haParams) items
        isSome (kindErrorIn judge (Some KType) rhs)
      None => False)

-- The kinds a head of [o]/[n] gives its parameters [ps], as registered.
export
headParamKinds : KindScope ->
  TyConOrigin ->
  String ->
  List String ->
  List (String, Kind)
headParamKinds sc o n ps = zipL ps (optionOr [] (sc.ksHeads o n))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "payloadAstTypes" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "aliasArityMsg" false) (mem "typeInRowSlotMsg" false) (mem "writtenKindArityMsg" false) (mem "writtenKindMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false) (mem "typeErrorsArmed" false))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "KindReads" true) (mem "headKindsIn" false) (mem "kindClashes" false) (mem "kindEq" false) (mem "kindOfParams" false) (mem "kindParams" false) (mem "kindTypeOnly" false) (mem "varKindsOf" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceParamKindsAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "declEnvsOrdOf" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "refusedTvMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Constraint" true) (mem "Decl" true) (mem "Field" true) (mem "Loc" true) (mem "Ty" true) (mem "TyConOrigin" false) (mem "Variant" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false) (mem "ppConName" false) (mem "ppTy" false))))
(DData Public "KindScope" () ((variant "KindScope" (ConNamed (field "ksHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "kindReadsOf" (TyFun (TyCon "KindScope") (TyCon "KindReads")))
(DFunDef false "kindReadsOf" ((PVar "sc")) (ERecordCreate "KindReads" ((fa "krSlots" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krHeads" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krIfaces" (EFieldAccess (EVar "sc") "ksIfaces")))))
(DTypeSig true "kindScopeOf" (TyFun (TyCon "ModuleCtx") (TyCon "KindScope")))
(DFunDef false "kindScopeOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "heads") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (ERecordCreate "KindScope" ((fa "ksHeads" (EApp (EVar "headKindsIn") (EVar "heads"))) (fa "ksIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (EFieldAccess (EVar "envs") "deIfaces"))) (fa "ksAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))))
(DTypeSig true "reportWrittenKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "Unit")))))))
(DFunDef false "reportWrittenKinds" ((PVar "mctx") (PVar "sc") (PVar "declared") (PVar "site") (PVar "items")) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EVar "declared")) (EVar "items"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "it")) (EMatch (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "loc") (PVar "msg"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EApp (EVar "writtenTypeSpan") (EVar "site")) (EApp (EVar "snd") (EVar "it"))))) (EVar "msg"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "items")))))
(DTypeSig true "writtenTypeSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc")))))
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
(DFunDef false "spineKindError" ((PVar "kj") (PVar "want") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "app"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args"))))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "varKindError") (EVar "kj")) (EVar "want")) (EVar "v")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (EVar "args"))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "want")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "None")) (EVar "hd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))))))
(DData Private "HeadApp" () ((variant "HeadApp" (ConNamed (field "haOrigin" (TyCon "TyConOrigin")) (field "haName" (TyCon "String")) (field "haLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "haParams" (TyApp (TyCon "List") (TyCon "Kind"))) (field "haArgs" (TyApp (TyCon "List") (TyCon "Ty")))))) ())
(DTypeSig false "headAppAt" (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadApp"))))))))
(DFunDef false "headAppAt" ((PVar "kj") (PVar "o") (PVar "n") (PVar "loc") (PVar "args")) (EApp (EApp (EVar "map") (ELam ((PVar "params")) (ERecordCreate "HeadApp" ((fa "haOrigin" (EVar "o")) (fa "haName" (EVar "n")) (fa "haLoc" (EVar "loc")) (fa "haParams" (EVar "params")) (fa "haArgs" (EVar "args")))))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n"))))
(DTypeSig false "aliasMisapplied" (TyFun (TyCon "KindJudge") (TyFun (TyCon "HeadApp") (TyCon "Bool"))))
(DFunDef false "aliasMisapplied" ((PVar "kj") (PVar "app")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams"))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName"))))
(DTypeSig false "headKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "HeadApp") (TyApp (TyCon "Option") (TyCon "KindError")))))))
(DFunDef false "headKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "app")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams"))) (EApp (EVar "not") (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "app")))) (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "app")) (EIf (EVar "otherwise") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EFieldAccess (EVar "app") "haParams")) (EFieldAccess (EVar "app") "haArgs"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "app")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "HeadApp") (TyApp (TyCon "Option") (TyCon "KindError")))))))
(DFunDef false "appKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "app")) (ELetGroup ((lgb "wanted" (clause () (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams")))) (lgb "given" (clause () (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs"))))) (EIf (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "app")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TAliasArity")) (EFieldAccess (EVar "app") "haLoc")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EFieldAccess (EVar "app") "haName")) (EVar "wanted")) (EVar "given")))) (EIf (EBinOp ">" (EVar "given") (EVar "wanted")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EFieldAccess (EVar "app") "haLoc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EFieldAccess (EVar "app") "haName")) (EVar "wanted")) (EVar "given")) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "counts")) (EFieldAccess (EVar "app") "haLoc")) (ELam (PWild) (EApp (EVar "ppConName") (EFieldAccess (EVar "app") "haName")))) (EVar "given")) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "given")) (EFieldAccess (EVar "app") "haParams")))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "varKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "varKindError" ((PVar "kj") (PVar "want") (PVar "v") (PVar "k") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "v")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "orElseWith") (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EApp (EVar "kindParams") (EVar "k"))) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EVar "None")) (ELam (PWild) (EVar "v"))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindParams") (EVar "k"))))) (EVar "want")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varArgKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "varArgKindErrors" (PWild (PCons (PCon "KRow") PWild) (PCons (PVar "a") PWild)) (EIf (EApp (EVar "isTypeNotRow") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "a"))) (EApp (EVar "typeInRowSlotMsg") (EVar "a")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "tyAppSpine") (EVar "a")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "False")) (EApp (EVar "Some") (EVar "k"))) (EVar "app"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (DoExpr (EApp (EApp (EVar "orElseWith") (EVar "here")) (ELam (PWild) (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))))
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
(DFunDef false "implHeadStands" ((PVar "sc") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "implHeadStands") (EVar "sc")) (EVar "d")))
(DFunDef false "implHeadStands" ((PVar "sc") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "implOrigin" None)) true)) (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EVar "implOrigin")) (EVar "iface")) (EApp (EVar "listLen") (EVar "tys"))))
(DFunDef false "implHeadStands" (PWild PWild) (EVar "True"))
(DTypeSig true "ifaceTakes" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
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
(DFunDef false "recoverIn" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PVar "ty")) (EIf (EApp (EVar "not") (EApp (EVar "judgedAt") (EVar "want"))) (ETuple (EVar "ty") (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "c")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false)) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "app"))) (EApp (EApp (EApp (EVar "rejectedAlias") (EVar "mctx")) (EVar "kj")) (EVar "app"))) (ETuple (EApp (EVar "TyVar") (EApp (EVar "recoveredName") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EApp (EApp (EVar "map") (EVar "Some")) (EFieldAccess (EVar "app") "haParams"))) (EVar "n")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args"))))) (arm (PTuple (PAs "hd" (PCon "TyVar" (PVar "v"))) (PVar "args")) () (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (DoLet false false (PVar "kinds") (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EVar "kindParams") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EVar "kinds")) (EVar "n")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EApp (EVar "recoverForm") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "rejectedAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "HeadApp") (TyCon "Bool")))))
(DFunDef false "rejectedAlias" ((PVar "mctx") (PVar "kj") (PVar "app")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName")) (EBinOp "==" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")))) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName"))) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "items") (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs")))) (DoLet false false (PVar "judge") (EApp (EApp (EApp (EVar "kindJudgeOf") (EFieldAccess (EVar "kj") "kjScope")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EFieldAccess (EVar "app") "haParams"))) (EVar "items"))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "judge")) (EApp (EVar "Some") (EVar "KType"))) (EVar "rhs")))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig true "headParamKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "headParamKinds" ((PVar "sc") (PVar "o") (PVar "n") (PVar "ps")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksHeads") (EVar "o")) (EVar "n")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_decls_variance") ((mem "payloadAstTypes" false) (mem "variantPayload" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "aliasArityMsg" false) (mem "typeInRowSlotMsg" false) (mem "writtenKindArityMsg" false) (mem "writtenKindMismatchMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorOncePerSite" false) (mem "typeErrorsArmed" false))))
(DUse false (UseGroup ("types" "tc_param_kinds") ((mem "KindReads" true) (mem "headKindsIn" false) (mem "kindClashes" false) (mem "kindEq" false) (mem "kindOfParams" false) (mem "kindParams" false) (mem "kindTypeOnly" false) (mem "varKindsOf" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "ceParamKindsAt" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "tyAppSpine" false) (mem "tyVarNames" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "aliasRow" false) (mem "declEnvsOrdOf" false) (mem "tyTabKey" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "refusedTvMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "ConPayload" true) (mem "Constraint" true) (mem "Decl" true) (mem "Field" true) (mem "Loc" true) (mem "Ty" true) (mem "TyConOrigin" false) (mem "Variant" true) (mem "firstTyLoc" false) (mem "firstTyLocList" false) (mem "orElseLoc" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "findMap" false) (mem "get" false) (mem "mapWithIndex" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "zipL" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" false) (mem "ppConName" false) (mem "ppTy" false))))
(DData Public "KindScope" () ((variant "KindScope" (ConNamed (field "ksHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "ksAlias" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyCon "Bool"))))))) ())
(DTypeSig false "kindReadsOf" (TyFun (TyCon "KindScope") (TyCon "KindReads")))
(DFunDef false "kindReadsOf" ((PVar "sc")) (ERecordCreate "KindReads" ((fa "krSlots" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krHeads" (EFieldAccess (EVar "sc") "ksHeads")) (fa "krIfaces" (EFieldAccess (EVar "sc") "ksIfaces")))))
(DTypeSig true "kindScopeOf" (TyFun (TyCon "ModuleCtx") (TyCon "KindScope")))
(DFunDef false "kindScopeOf" ((PVar "mctx")) (EBlock (DoLet false false (PVar "envs") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "declEnvsRef") "value")) (DoLet false false (PVar "heads") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "dataParamNameIndexRef") "value")) (DoLet false false (PVar "aliases") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (DoExpr (ERecordCreate "KindScope" ((fa "ksHeads" (EApp (EVar "headKindsIn") (EVar "heads"))) (fa "ksIfaces" (EApp (EApp (EVar "ceParamKindsAt") (EApp (EApp (EVar "declEnvsOrdOf") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (EVar "envs"))) (EFieldAccess (EVar "envs") "deIfaces"))) (fa "ksAlias" (ELam ((PVar "o") (PVar "n")) (EApp (EVar "isSome") (EApp (EApp (EVar "aliasRow") (EVar "aliases")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n")))))))))))
(DTypeSig true "reportWrittenKinds" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyCon "Unit")))))))
(DFunDef false "reportWrittenKinds" ((PVar "mctx") (PVar "sc") (PVar "declared") (PVar "site") (PVar "items")) (EBlock (DoLet false false (PVar "kj") (EApp (EApp (EApp (EVar "kindJudgeOf") (EVar "sc")) (EVar "declared")) (EVar "items"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "it")) (EMatch (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))) (arm (PCon "Some" (PCon "KindError" (PVar "code") (PVar "loc") (PVar "msg"))) () (EApp (EApp (EApp (EApp (EVar "pushTypeErrorOncePerSite") (EVar "mctx")) (EVar "code")) (EApp (EApp (EVar "orElseLoc") (EVar "loc")) (EApp (EApp (EVar "writtenTypeSpan") (EVar "site")) (EApp (EVar "snd") (EVar "it"))))) (EVar "msg"))) (arm (PCon "None") () (ELit LUnit))))) (EVar "items")))))
(DTypeSig true "writtenTypeSpan" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "Loc")))))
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
(DFunDef false "spineKindError" ((PVar "kj") (PVar "want") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "app"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args"))))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EVar "varKindError") (EVar "kj")) (EVar "want")) (EVar "v")) (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (EVar "args"))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "want")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "formKindError") (EVar "kj")) (EVar "None")) (EVar "hd"))) (ELam (PWild) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")))))))
(DData Private "HeadApp" () ((variant "HeadApp" (ConNamed (field "haOrigin" (TyCon "TyConOrigin")) (field "haName" (TyCon "String")) (field "haLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "haParams" (TyApp (TyCon "List") (TyCon "Kind"))) (field "haArgs" (TyApp (TyCon "List") (TyCon "Ty")))))) ())
(DTypeSig false "headAppAt" (TyFun (TyCon "KindJudge") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "HeadApp"))))))))
(DFunDef false "headAppAt" ((PVar "kj") (PVar "o") (PVar "n") (PVar "loc") (PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "params")) (ERecordCreate "HeadApp" ((fa "haOrigin" (EVar "o")) (fa "haName" (EVar "n")) (fa "haLoc" (EVar "loc")) (fa "haParams" (EVar "params")) (fa "haArgs" (EVar "args")))))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksHeads") (EVar "o")) (EVar "n"))))
(DTypeSig false "aliasMisapplied" (TyFun (TyCon "KindJudge") (TyFun (TyCon "HeadApp") (TyCon "Bool"))))
(DFunDef false "aliasMisapplied" ((PVar "kj") (PVar "app")) (EBinOp "&&" (EBinOp "/=" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams"))) (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName"))))
(DTypeSig false "headKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "HeadApp") (TyApp (TyCon "Option") (TyCon "KindError")))))))
(DFunDef false "headKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "app")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams"))) (EApp (EVar "not") (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "app")))) (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "app")) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EFieldAccess (EVar "app") "haParams")) (EFieldAccess (EVar "app") "haArgs"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "counts")) (EVar "want")) (EVar "app")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "appKindError" (TyFun (TyCon "KindJudge") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "HeadApp") (TyApp (TyCon "Option") (TyCon "KindError")))))))
(DFunDef false "appKindError" ((PVar "kj") (PVar "counts") (PVar "want") (PVar "app")) (ELetGroup ((lgb "wanted" (clause () (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams")))) (lgb "given" (clause () (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs"))))) (EIf (EApp (EApp (EVar "aliasMisapplied") (EVar "kj")) (EVar "app")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TAliasArity")) (EFieldAccess (EVar "app") "haLoc")) (EApp (EApp (EApp (EVar "aliasArityMsg") (EFieldAccess (EVar "app") "haName")) (EVar "wanted")) (EVar "given")))) (EIf (EBinOp ">" (EVar "given") (EVar "wanted")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EFieldAccess (EVar "app") "haLoc")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EFieldAccess (EVar "app") "haName")) (EVar "wanted")) (EVar "given")) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "counts")) (EFieldAccess (EVar "app") "haLoc")) (ELam (PWild) (EApp (EVar "ppConName") (EFieldAccess (EVar "app") "haName")))) (EVar "given")) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "given")) (EFieldAccess (EVar "app") "haParams")))) (EVar "want")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "varKindError" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "String") (TyFun (TyCon "Kind") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))))
(DFunDef false "varKindError" ((PVar "kj") (PVar "want") (PVar "v") (PVar "k") (PVar "args")) (EIf (EBinOp "&&" (EApp (EVar "isEmptyL") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EApp (EApp (EVar "argKindErrors") (EVar "kj")) (EListLit)) (EVar "args")) (EIf (EBinOp ">" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EVar "None")) (EApp (EApp (EApp (EApp (EVar "writtenKindArityMsg") (EVar "v")) (EApp (EVar "listLen") (EApp (EVar "kindParams") (EVar "k")))) (EApp (EVar "listLen") (EVar "args"))) (EFieldAccess (EVar "kj") "kjNames")))) (EIf (EVar "otherwise") (EApp (EApp (EMethodRef "orElseWith") (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EApp (EVar "kindParams") (EVar "k"))) (EVar "args"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "kindAgainst") (EVar "kj")) (EVar "True")) (EVar "None")) (ELam (PWild) (EVar "v"))) (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EApp (EVar "listLen") (EVar "args"))) (EApp (EVar "kindParams") (EVar "k"))))) (EVar "want")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "varArgKindErrors" (TyFun (TyCon "KindJudge") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "KindError"))))))
(DFunDef false "varArgKindErrors" (PWild (PCons (PCon "KRow") PWild) (PCons (PVar "a") PWild)) (EIf (EApp (EVar "isTypeNotRow") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "KindError") (EVar "TWrittenKindMismatch")) (EApp (EVar "firstTyLoc") (EVar "a"))) (EApp (EVar "typeInRowSlotMsg") (EVar "a")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "varArgKindErrors" ((PVar "kj") (PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "tyAppSpine") (EVar "a")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "n")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "headKindError") (EVar "kj")) (EVar "False")) (EApp (EVar "Some") (EVar "k"))) (EVar "app"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (arm PWild () (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "kj")) (EApp (EVar "Some") (EVar "k"))) (EVar "a"))))) (DoExpr (EApp (EApp (EMethodRef "orElseWith") (EVar "here")) (ELam (PWild) (EApp (EApp (EApp (EVar "varArgKindErrors") (EVar "kj")) (EVar "ks")) (EVar "as2")))))))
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
(DFunDef false "implHeadStands" ((PVar "sc") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "implHeadStands") (EVar "sc")) (EVar "d")))
(DFunDef false "implHeadStands" ((PVar "sc") (PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "implOrigin" None)) true)) (EApp (EApp (EApp (EApp (EVar "ifaceTakes") (EVar "sc")) (EVar "implOrigin")) (EVar "iface")) (EApp (EVar "listLen") (EVar "tys"))))
(DFunDef false "implHeadStands" (PWild PWild) (EVar "True"))
(DTypeSig true "ifaceTakes" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))))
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
(DFunDef false "recoverIn" ((PVar "mctx") (PVar "kj") (PVar "want") (PVar "n") (PVar "ty")) (EIf (EApp (EVar "not") (EApp (EVar "judgedAt") (EVar "want"))) (ETuple (EVar "ty") (EVar "n")) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PAs "hd" (PRec "TyCon" ((rf "tyConName" (PVar "c")) (rf "tyConOrigin" (PVar "o")) (rf "tyConLoc" (PVar "loc"))) false)) (PVar "args")) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headAppAt") (EVar "kj")) (EVar "o")) (EVar "c")) (EVar "loc")) (EVar "args")) (arm (PCon "Some" (PVar "app")) () (EIf (EBinOp "||" (EApp (EVar "isSome") (EApp (EApp (EApp (EApp (EVar "appKindError") (EVar "kj")) (EVar "True")) (EVar "want")) (EVar "app"))) (EApp (EApp (EApp (EVar "rejectedAlias") (EVar "mctx")) (EVar "kj")) (EVar "app"))) (ETuple (EApp (EVar "TyVar") (EApp (EVar "recoveredName") (EVar "n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EFieldAccess (EVar "app") "haParams"))) (EVar "n")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args"))))) (arm (PTuple (PAs "hd" (PCon "TyVar" (PVar "v"))) (PVar "args")) () (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EFieldAccess (EVar "kj") "kjVars")))) (DoLet false false (PVar "kinds") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EVar "kindParams") (EVar "k")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EVar "kinds")) (EVar "n")) (EVar "args"))))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EApp (EVar "recoverForm") (EVar "mctx")) (EVar "kj")) (EVar "want")) (EVar "n")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recoverArgs") (EVar "mctx")) (EVar "kj")) (EVar "hd")) (EListLit)) (EVar "n")) (EVar "args")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "rejectedAlias" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "KindJudge") (TyFun (TyCon "HeadApp") (TyCon "Bool")))))
(DFunDef false "rejectedAlias" ((PVar "mctx") (PVar "kj") (PVar "app")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EFieldAccess (EFieldAccess (EVar "kj") "kjScope") "ksAlias") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName")) (EBinOp "==" (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haParams")) (EApp (EVar "listLen") (EFieldAccess (EVar "app") "haArgs")))) (EMatch (EApp (EApp (EVar "aliasRow") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "aliasTableRef") "value")) (EApp (EApp (EVar "tyTabKey") (EFieldAccess (EVar "app") "haOrigin")) (EFieldAccess (EVar "app") "haName"))) (arm (PCon "Some" (PTuple (PVar "ps") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "items") (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "rhs")))) (DoLet false false (PVar "judge") (EApp (EApp (EApp (EVar "kindJudgeOf") (EFieldAccess (EVar "kj") "kjScope")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EFieldAccess (EVar "app") "haParams"))) (EVar "items"))) (DoExpr (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "kindErrorIn") (EVar "judge")) (EApp (EVar "Some") (EVar "KType"))) (EVar "rhs")))))) (arm (PCon "None") () (EVar "False")))))
(DTypeSig true "headParamKinds" (TyFun (TyCon "KindScope") (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "headParamKinds" ((PVar "sc") (PVar "o") (PVar "n") (PVar "ps")) (EApp (EApp (EVar "zipL") (EVar "ps")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "sc") "ksHeads") (EVar "o")) (EVar "n")))))
