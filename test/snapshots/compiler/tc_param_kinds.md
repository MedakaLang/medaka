# META
source_lines=776
stages=DESUGAR,MARK
# SOURCE
-- The kinds of the parameters of types and interfaces: the kind a parameter's annotation
-- writes, the kind an unannotated one takes from its uses (a fixpoint over the declarations
-- of a module, `kindsFixpoint`), and the slots of an interface that are effect rows.
--
-- Spec: EFFECTS section 6.3 and 6.4.  A written type is held to these kinds in `tc_decls_kinds`.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_diag` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_types.{GraphCtx(..)}
import types.tc_decl_envs.{Kind(..)}
import types.tc_mono.{nthTy, tyAppSpine}
import types.tc_env.{
  rangedOver, tyTabKey, effTailNames, tabNameIndex, tabNameLookup,
  kindPublicDataDecl
}
import frontend.ast.{
  Constraint(..), Decl(..), IfaceMethod(..), KindAnn(..), Super(..), TabKey(..),
  Ty(..), TyConOrigin(..), variantFieldTys
}
import types.repr.{tupleTagArity}
import types.effect_rows.{EffLabel(..), labelKey}
import support.ordmap.{
  omEmpty,
  OrdMap,
}
import list.{
  drop,
  filterMap,
  partition,
  somes,
}
import support.util.{
  anyList,
  contains,
  dedup,
  filterList,
  isNonEmptyL,
  listLen,
  lookupAssoc,
  zipL,
}

-- ── Declared kinds (EFFECTS-SEMANTICS §6.1–§6.3, §6.8) ──────────────────
-- A data / newtype / alias parameter is `Effect`-kinded (KRow) iff its head
-- DECLARES it so — `data Async (e : Effect) a`.  The inference rule this
-- replaces ("KRow iff the name appears in some field's effect tail") is
-- retired, per §6.3's surgical rule: an UNANNOTATED parameter may be inferred
-- at any kind that contains no `Effect`: `Type`, or an arrow over `Type`
-- (`declKindsIn`).  An unannotated parameter used as a row is a kind error,
-- reported by `checkDeclaredKinds` at the field that demands the kind; here it
-- is simply KType, so elaboration continues.
export
declParamKinds : GraphCtx -> List String -> List (Option KindAnn) -> List Kind
declParamKinds gctx params anns = map (kindOfAnn gctx) (padAnns params anns)

-- the annotation list is positional and the same length as the parameter
-- list; pad defensively so a short list never truncates the kinds.
export
padAnns : List String -> List (Option KindAnn) -> List (Option KindAnn)
padAnns [] _ = []
padAnns (_ :: ps) (a :: rest) = a :: padAnns ps rest
padAnns (_ :: ps) [] = None :: padAnns ps []

kindOfAnn : GraphCtx -> Option KindAnn -> Kind
kindOfAnn gctx (Some a) = kindAnnAtom gctx a
kindOfAnn _gctx None = KType

-- an INTERFACE parameter's slot kinds from its declared arrow kind: `Effect ->
-- Type -> Type` is `[KRow, KType]` (the final `Type` is the result, not a
-- slot).  An atomic annotation has no slots.
export
kindAnnSlots : GraphCtx -> KindAnn -> List Kind
kindAnnSlots gctx (KindArrow a b) = kindAnnAtom gctx a :: kindAnnSlots gctx b
kindAnnSlots _gctx _ = []

kindAnnAtom : GraphCtx -> KindAnn -> Kind
kindAnnAtom _gctx KindType = KType
kindAnnAtom _gctx KindEffect = KRow
kindAnnAtom gctx (KindAuthority l o pat _) =
  KAuth (EffLabel l o) (rangedOver gctx (EffLabel l o) pat)
kindAnnAtom gctx (KindArrow a b) =
  KArrow (kindAnnAtom gctx a) (kindAnnAtom gctx b)

-- ── Inferred parameter kinds (EFFECTS-SEMANTICS §6.3, §6.4) ─────────────
-- An unannotated parameter takes the first constructor kind its uses fix, in
-- written order: applied to arguments it is the arrow from their kinds to
-- `Type`, each argument's kind its own (a head's parameters it leaves
-- unapplied, a variable's kind, `Type` otherwise), and written bare where a
-- head's parameter (or an interface's) is a constructor it takes that
-- parameter's kind.  Any other use fixes nothing, so a parameter with no such
-- use is `Type`, a phantom included.  A use that disagrees with the kind is
-- the written type's error (`reportWrittenKinds`).

-- `k1 -> … -> kn -> Type` for a head whose parameters have kinds [ks].
export
kindOfParams : List Kind -> Kind
kindOfParams [] = KType
kindOfParams (k :: ks) = KArrow k (kindOfParams ks)

-- The parameter kinds `kindOfParams` builds an arrow from.
export
kindParams : Kind -> List Kind
kindParams (KArrow d r) = d :: kindParams r
kindParams _ = []

-- A kind of `Type` and arrows alone, the kinds inference may fix (§6.3).
export
kindTypeOnly : Kind -> Bool
kindTypeOnly KType = True
kindTypeOnly (KArrow d r) = kindTypeOnly d && kindTypeOnly r
kindTypeOnly (KRow | KAuth _ _) = False

-- Two `Authority` kinds agree only on one label and one `*` (§6.1).
export
kindEq : Kind -> Kind -> Bool
kindEq KType KType = True
kindEq KRow KRow = True
kindEq (KAuth l1 p1) (KAuth l2 p2) = labelKey l1 == labelKey l2 && p1 == p2
kindEq (KArrow d1 r1) (KArrow d2 r2) = kindEq d1 d2 && kindEq r1 r2
kindEq _ _ = False

-- Whether what has kind [got] is refused at a position of kind [want].  Only a
-- position of a kind of `Type` and arrows is judged, and what is there may not be a lone
-- row or authority, which the checks of those kinds judge.
export
kindClashes : Kind -> Kind -> Bool
kindClashes got want =
  (kindTypeOnly got || isNonEmptyL (kindParams got))
    && kindTypeOnly want
    && not (kindEq got want)

-- What judging a written type's kinds reads, each answer `None` for a name
-- not known: the parameter kinds of a head as positions that fix a variable
-- written there ([krSlots]), of a head written as an argument ([krHeads]),
-- and of an interface ([krIfaces]).  A judge of one type passes one head
-- table as both; inference of a declaration's own heads asks [krSlots] only
-- for heads that have a constructor parameter, the only ones whose positions
-- can fix a constructor kind.
public export data KindReads = KindReads {
  krSlots : TyConOrigin -> String -> Option (List Kind),
  krHeads : TyConOrigin -> String -> Option (List Kind),
  krIfaces : TyConOrigin -> String -> Option (List Kind),
}

-- The kind other than `Type` each variable occurrence of [ty] fixes, in
-- written order, an `Effect` or `Authority` one included, with [vars] the
-- kinds of variables known so far and [pos] the kind the position of [ty]
-- takes (`None` where it is unknown).  A variable applied to arguments has
-- the kind built from theirs (`argKindOf`), so `f Option` fixes
-- `f : (Type -> Type) -> Type`; and its arguments sit at the parameter kinds
-- its known kind gives (`varSlots`), so `f h` then fixes `h : Type -> Type`.
kindUses : KindReads ->
  List (String, Kind) ->
  Option Kind ->
  Ty ->
  List (String, Kind)
kindUses reads vars pos ty = match tyAppSpine ty
  (TyVar v, []) => match pos
    Some KType => []
    Some k => [(v, k)]
    None => []
  (TyVar v, args) =>
    (v, kindOfParams (map (argKindOf reads.krHeads vars) args))
      :: kindUsesAt reads vars (varSlots vars v) args
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    if anyList takesPosition args then
      kindUsesAt reads vars (optionOr [] (reads.krSlots o n)) args
    else
      flatMap (kindUses reads vars None) args
  (hd, []) => kindUsesIn reads vars pos hd
  (hd, args) =>
    kindUsesIn reads vars None hd ++ flatMap (kindUses reads vars None) args

-- The parameter kinds of [v]'s known kind, where it is over `Type` alone.
varSlots : List (String, Kind) -> String -> List Kind
varSlots vars v = match lookupAssoc v vars
  Some k if kindTypeOnly k => kindParams k
  _ => []

-- The kind of [ty] written as an argument: what a head or a variable of
-- constructor kind leaves unapplied, and `Type` for any other type.
argKindOf : (TyConOrigin -> String -> Option (List Kind)) ->
  List (String, Kind) ->
  Ty ->
  Kind
argKindOf heads vars ty = match tyAppSpine ty
  (TyCon { tyConName = n, tyConOrigin = o }, args) =>
    leftUnapplied (optionOr [] (heads o n)) (listLen args)
  (TyVar v, args) => match lookupAssoc v vars
    Some k => leftUnapplied (kindParams k) (listLen args)
    None => KType
  _ => KType

-- The kind of a head of parameter kinds [params] applied to [n] arguments,
-- where that is an arrow over `Type` (`Type` otherwise).
leftUnapplied : List Kind -> Int -> Kind
leftUnapplied params n =
  let k = kindOfParams (drop n params)
  if n <= listLen params && kindTypeOnly k then k else KType

-- Only a variable written bare (under any wrapper `kindUsesIn` passes its
-- position through) takes its kind from its position, so a head whose
-- arguments hold none is not looked up.
takesPosition : Ty -> Bool
takesPosition (TyVar _) = True
takesPosition (TyEffect _ _ t) = takesPosition t
takesPosition (TyConstrained _ t) = takesPosition t
takesPosition (TyNamed _ t _) = takesPosition t
takesPosition (TyQual t _ _) = takesPosition t
takesPosition _ = False

-- The forms `tyAppSpine` leaves whole.  A row or an authority term writes no
-- type variable at a kind of `Type`'s family.
kindUsesIn : KindReads ->
  List (String, Kind) ->
  Option Kind ->
  Ty ->
  List (String, Kind)
kindUsesIn reads vars _ (TyFun a b) =
  kindUses reads vars (Some KType) a ++ kindUses reads vars (Some KType) b
kindUsesIn reads vars _ (TyTuple ts) =
  flatMap (kindUses reads vars (Some KType)) ts
kindUsesIn reads vars pos (TyEffect _ _ t) = kindUses reads vars pos t
kindUsesIn reads vars pos (TyConstrained cs t) =
  flatMap (constraintKindUses reads vars) cs ++ kindUses reads vars pos t
kindUsesIn reads vars pos (TyNamed _ t _) = kindUses reads vars pos t
kindUsesIn reads vars pos (TyQual t _ _) = kindUses reads vars pos t
kindUsesIn _ _ _ _ = []

constraintKindUses : KindReads ->
  List (String, Kind) ->
  Constraint ->
  List (String, Kind)
constraintKindUses reads vars (Constraint { constraintHead = n, constraintOrigin = o, constraintArgs = args }) =
  kindUsesAt reads vars (optionOr [] (reads.krIfaces o n)) args

-- Argument i at the i-th of [slots]; an argument past them is at no known kind.
kindUsesAt : KindReads ->
  List (String, Kind) ->
  List Kind ->
  List Ty ->
  List (String, Kind)
kindUsesAt reads vars xs0 xs1 = go xs0 xs1
  where
    go _ [] = []
    go (k :: ks) (a :: as2) = kindUses reads vars (Some k) a ++ go ks as2
    go [] (a :: as2) = kindUses reads vars None a ++ go [] as2

-- The kind of each variable [items] write, each item a type with the kind
-- its position takes: [declared] first, then a kind involving `Effect` or
-- `Authority` (left to the checks of those kinds), then every other use
-- joined (`kindJoin`), so the order of the uses decides nothing (§6.2: every
-- use must agree).  A variable passed as an argument of another gives that
-- one its kind and takes from it the kind of that parameter, so the uses are
-- read again until no kind changes; a chain of variables each passed to the
-- next bounds the rounds.  Only a passed variable of known kind or a
-- parameter of constructor kind has anything to carry.
export
varKindsOf : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  List (String, Kind)
varKindsOf reads declared items =
  let first = varKindsRound reads declared items declared
  if isNonEmptyL first
    && carriesKind first (flatMap (it => varArgNames (snd it)) items) then
    varKindsFix reads declared items (listLen first) first
  else
    first

-- Whether a variable passed to another, [passed], is of a kind [vars] know,
-- or a known kind takes a constructor, so another round can change a kind.
carriesKind : List (String, Kind) -> List String -> Bool
carriesKind vars passed =
  anyList (v => isSome (lookupAssoc v vars)) passed
    || isNonEmptyL passed && anyList (e => takesConstructor (snd e)) vars

takesConstructor : Kind -> Bool
takesConstructor k = anyList kindHasArrow (kindParams k)

varKindsFix : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  Int ->
  List (String, Kind) ->
  List (String, Kind)
varKindsFix reads declared items fuel0 cur0 = go fuel0 cur0
  where
    go fuel cur =
      let next = varKindsRound reads declared items cur
      if fuel <= 0 || sameVarKinds cur next then next else go (fuel - 1) next

varKindsRound : KindReads ->
  List (String, Kind) ->
  List (Option Kind, Ty) ->
  List (String, Kind) ->
  List (String, Kind)
varKindsRound reads declared items vars =
  let used = flatMap (it => kindUses reads vars (fst it) (snd it)) items
  declared
    ++ filterList (u => not (kindTypeOnly (snd u))) used
    ++ joinedKinds (filterList (u => kindTypeOnly (snd u)) used)

-- One entry per variable of [uses], its kinds joined, in first-use order.
joinedKinds : List (String, Kind) -> List (String, Kind)
joinedKinds [] = []
joinedKinds ((v, k) :: rest) =
  let (mine, others) = partition (u => fst u == v) rest
  (v, fold kindJoin k (map snd mine)) :: joinedKinds others

-- The kind over `Type` and arrows that both [a] and [b] agree with, `Type`
-- read as what a use leaves unknown: `f h` (`h` not yet known) and
-- `f Option` join to `(Type -> Type) -> Type`.  Uses that do not agree join
-- too, and the check then reports the one the joined kind rejects.
kindJoin : Kind -> Kind -> Kind
kindJoin (KArrow d1 r1) (KArrow d2 r2) =
  KArrow (kindJoin d1 d2) (kindJoin r1 r2)
kindJoin KType b = b
kindJoin (a@(KRow | KAuth _ _ | KArrow _ _)) _ = a

sameVarKinds : List (String, Kind) -> List (String, Kind) -> Bool
sameVarKinds ((a, ka) :: as2) ((b, kb) :: bs) =
  a == b && kindEq ka kb && sameVarKinds as2 bs
sameVarKinds [] [] = True
sameVarKinds _ _ = False

-- The variables [ty] passes as an argument of a variable, the only uses whose
-- kind feeds another's (`argKindOf`).
varArgNames : Ty -> List String
varArgNames ty = match tyAppSpine ty
  (TyVar _, args) => flatMap argHeadVar args ++ flatMap varArgNames args
  (_, []) => varArgNamesIn ty
  (hd, args) => varArgNamesIn hd ++ flatMap varArgNames args

argHeadVar : Ty -> List String
argHeadVar ty = match tyAppSpine ty
  (TyVar v, _) => [v]
  _ => []

varArgNamesIn : Ty -> List String
varArgNamesIn (TyFun a b) = varArgNames a ++ varArgNames b
varArgNamesIn (TyTuple ts) = flatMap varArgNames ts
varArgNamesIn (TyEffect _ _ t) = varArgNames t
varArgNamesIn (TyConstrained _ t) = varArgNames t
varArgNamesIn (TyNamed _ t _) = varArgNames t
varArgNamesIn (TyQual t _ _) = varArgNames t
varArgNamesIn _ = []

-- The interface of each constraint [ty] writes.
export
constraintHeadsIn : Ty -> List String
constraintHeadsIn (TyConstrained cs t) =
  map (c => c.constraintHead) cs ++ constraintHeadsIn t
constraintHeadsIn (TyApp a b) = constraintHeadsIn a ++ constraintHeadsIn b
constraintHeadsIn (TyFun a b) = constraintHeadsIn a ++ constraintHeadsIn b
constraintHeadsIn (TyTuple ts) = flatMap constraintHeadsIn ts
constraintHeadsIn (TyEffect _ _ t) = constraintHeadsIn t
constraintHeadsIn (TyNamed _ t _) = constraintHeadsIn t
constraintHeadsIn (TyQual t _ _) = constraintHeadsIn t
constraintHeadsIn (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

-- A constructor kind: an arrow over `Type`.
export
kindHasArrow : Kind -> Bool
kindHasArrow (KArrow d r) = kindTypeOnly (KArrow d r)
kindHasArrow _ = False

-- One kind-bearing head of a declaration list: its key, whether its kinds
-- leave the module (`kindPublicDataDecl`), its parameters with their declared
-- kinds (`None` where unannotated), and every type its body writes.
data KindHead = KindHead {
  khKey : TabKey,
  khPublic : Bool,
  khParams : List String,
  khDeclared : List (Option Kind),
  khUses : List Ty,
}

-- One entry per declaration of [ds], `None` for one that declares no head.
kindHeadsOf : GraphCtx -> List Decl -> List (Option KindHead)
kindHeadsOf gctx ds = map (d => kindHeadOf gctx (kindPublicDataDecl d) d) ds

-- mirrors `registerData` arm for arm, `DAttrib` unwrapped
export
kindHeadOf : GraphCtx -> Bool -> Decl -> Option KindHead
kindHeadOf gctx pub x0 = go x0
  where
    head o n ps ks uses = Some KindHead {
      khKey = tyTabKey o n,
      khPublic = pub,
      khParams = ps,
      khDeclared = declaredParamKinds gctx ps ks,
      khUses = uses,
    }
    go (DAttrib _ d) = go d
    go (DData { dataName = n, dataParams = ps, dataParamKinds = ks, dataCtors = vs, dataOrigin = o }) =
      head o n ps ks (flatMap variantFieldTys vs)
    go (DNewtype { newtypeName = n, newtypeParams = ps, newtypeParamKinds = ks, newtypeFieldTy = fty, newtypeOrigin = o }) =
      head o n ps ks [fty]
    go (DTypeAlias { tyAliasName = n, tyAliasParams = ps, tyAliasParamKinds = ks, tyAliasRhs = rhs, tyAliasOrigin = o }) =
      head o n ps ks [rhs]
    go _ = None

declaredParamKinds : GraphCtx ->
  List String ->
  List (Option KindAnn) ->
  List (Option Kind)
declaredParamKinds gctx ps ks = map (map (kindAnnAtom gctx)) (padAnns ps ks)

-- The resolved parameter kinds of every head of [ds], one entry per
-- declaration (`None` for a declaration that declares no head).  [known]
-- answers for the heads outside [ds]; the heads of [ds] are iterated to a
-- fixpoint, so a head may pass a parameter on to one declared after it.
export
declKindsIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (Option (TabKey, List Kind))
declKindsIn gctx known ds = map (map snd) (declKindsSolved gctx known ds)

-- [declKindsIn]'s heads as a table.
export
declKindEntriesIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (TabKey, List Kind)
declKindEntriesIn gctx known ds = somes (declKindsIn gctx known ds)

-- The entries of the heads of [ds] whose kinds leave the module, solved over
-- all of [ds]: a public head may pass a parameter to a private one.
export
declKindEntriesPublicIn : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (TabKey, List Kind)
declKindEntriesPublicIn gctx known ds =
  filterMap
    (s => match s
      Some (True, entry) => Some entry
      _ => None)
    (declKindsSolved gctx known ds)

-- Only a head with a constructor parameter can fix another head's parameter
-- at its positions, so only those rows of [known] are indexed for that; the
-- whole of [known] is indexed only when a head is passed to a variable.
declKindsSolved : GraphCtx ->
  List (TabKey, List Kind) ->
  List Decl ->
  List (Option (Bool, (TabKey, List Kind)))
declKindsSolved gctx known ds =
  let heads = kindHeadsOf gctx ds
  let arrows =
    if anyList kindHeadInfers heads then
      filterList (e => anyList kindHasArrow (snd e)) known
    else
      []
  let others = if kindHeadsPassHeads heads then tabNameIndex known else omEmpty
  let start = map (map kindHeadStart) heads
  let solved = kindsFixpoint arrows others heads (listLen ds) start
  withPublicity heads solved

-- Whether the kinds of the heads of [ds] read the heads they are solved
-- against beyond those with a constructor parameter (`declKindsSolved`).
export
declKindsReadKnown : GraphCtx -> List Decl -> Bool
declKindsReadKnown gctx ds = kindHeadsPassHeads (kindHeadsOf gctx ds)

kindHeadsPassHeads : List (Option KindHead) -> Bool
kindHeadsPassHeads heads =
  anyList (h => anyList passesHead h.khUses) (somes heads)

-- Whether [ty] passes a head to a variable (`f Option`), the one use whose
-- kind reads the head's own (`argKindOf`).
passesHead : Ty -> Bool
passesHead ty = match tyAppSpine ty
  (TyVar _, args) => anyList isHeadArg args || anyList passesHead args
  (_, []) => passesHeadIn ty
  (hd, args) => passesHeadIn hd || anyList passesHead args

isHeadArg : Ty -> Bool
isHeadArg ty = match tyAppSpine ty
  (TyCon { tyConName = _ }, _) => True
  _ => False

passesHeadIn : Ty -> Bool
passesHeadIn (TyFun a b) = passesHead a || passesHead b
passesHeadIn (TyTuple ts) = anyList passesHead ts
passesHeadIn (TyEffect _ _ t) = passesHead t
passesHeadIn (TyConstrained _ t) = passesHead t
passesHeadIn (TyNamed _ t _) = passesHead t
passesHeadIn (TyQual t _ _) = passesHead t
passesHeadIn _ = False

kindHeadStart : KindHead -> (TabKey, List Kind)
kindHeadStart h = (h.khKey, map (optionOr KType) h.khDeclared)

withPublicity : List (Option KindHead) ->
  List (Option (TabKey, List Kind)) ->
  List (Option (Bool, (TabKey, List Kind)))
withPublicity ((Some h) :: hs) ((Some e) :: es) =
  Some (h.khPublic, e) :: withPublicity hs es
withPublicity (_ :: hs) (_ :: es) = None :: withPublicity hs es
withPublicity _ _ = []

-- A round can carry a constructor kind one head further along a chain of
-- heads passing a parameter on, so one round per declaration bounds it.
kindsFixpoint : List (TabKey, List Kind) ->
  OrdMap (List (TabKey, List Kind)) ->
  List (Option KindHead) ->
  Int ->
  List (Option (TabKey, List Kind)) ->
  List (Option (TabKey, List Kind))
kindsFixpoint arrows others heads fuel0 cur0 = go fuel0 cur0
  where
    go fuel cur =
      let table = tabNameIndex (somes cur ++ arrows)
      let reads = KindReads {
        krSlots = headKindsIn table,
        krHeads =
          o n => match tabNameLookup table (tyTabKey o n)
            Some kinds => Some kinds
            None => headKindsIn others o n,
        krIfaces = _ _ => None,
      }
      let next = map (map (kindHeadRound reads)) heads
      if fuel <= 0 || sameKindRows cur next then next else go (fuel - 1) next

kindHeadInfers : Option KindHead -> Bool
kindHeadInfers None = False
kindHeadInfers (Some h) = anyList isNone h.khDeclared

-- A head whose parameters are all declared has nothing to infer.
kindHeadRound : KindReads -> KindHead -> (TabKey, List Kind)
kindHeadRound reads h =
  let evidence =
    if anyList isNone h.khDeclared then kindEvidence reads h else []
  (h.khKey, paramKindsFrom evidence h.khParams h.khDeclared)

-- The constructor kinds the uses of a head's parameters fix, its declared
-- kinds known.
kindEvidence : KindReads -> KindHead -> List (String, Kind)
kindEvidence reads h =
  filterList
    (e => kindHasArrow (snd e))
    (varKindsOf
      reads
      (declaredPairs h.khParams h.khDeclared)
      (map (t => (Some KType, t)) h.khUses))

declaredPairs : List String -> List (Option Kind) -> List (String, Kind)
declaredPairs (p :: ps) ((Some k) :: ds) = (p, k) :: declaredPairs ps ds
declaredPairs (_ :: ps) (None :: ds) = declaredPairs ps ds
declaredPairs _ _ = []

-- A head's parameter kinds from a name index (`tabNameIndex`), a builtin's
-- where the index has none.
export
headKindsIn : OrdMap (List (TabKey, List Kind)) ->
  TyConOrigin ->
  String ->
  Option (List Kind)
headKindsIn index o n = match tabNameLookup index (tyTabKey o n)
  Some kinds => Some kinds
  None => builtinParamKinds o n

-- A builtin head's parameter kinds: a tuple takes a `Type` per component,
-- `List`, `Ref` and `Array` take one, and every other primitive none.  A head
-- the language provides carries `OriginBuiltin`, and only such a head does.
builtinParamKinds : TyConOrigin -> String -> Option (List Kind)
builtinParamKinds OriginBuiltin n
  | contains n ["List", "Ref", "Array"] = Some [KType]
  | otherwise = match tupleTagArity n
    Some k => Some (map (_ => KType) [1..=k])
    None => Some []
builtinParamKinds _ _ = None

-- The declared kinds of the data type [key] where it is written applied to
-- [args], no more of them than it has parameters.  A partial application
-- (`Lz <Stdout>` where a `Type -> Type` is wanted) has its arguments read at
-- their parameters' kinds as a saturated one has; every reader of a written
-- application asks here, so none reads a row or an authority slot the others
-- took for a type.
export
appliedKinds : OrdMap (List (TabKey, List Kind)) ->
  TabKey ->
  List a ->
  Option (List Kind)
appliedKinds index key args = match tabNameLookup index key
  Some kinds if listLen args <= listLen kinds => Some kinds
  _ => None

paramKindsFrom : List (String, Kind) ->
  List String ->
  List (Option Kind) ->
  List Kind
paramKindsFrom ev (_ :: ps) ((Some k) :: ds) = k :: paramKindsFrom ev ps ds
paramKindsFrom ev (p :: ps) (None :: ds) =
  optionOr KType (lookupAssoc p ev) :: paramKindsFrom ev ps ds
paramKindsFrom _ _ _ = []

sameKindRows : List (Option (TabKey, List Kind)) ->
  List (Option (TabKey, List Kind)) ->
  Bool
sameKindRows ((Some (_, a)) :: as2) ((Some (_, b)) :: bs) =
  kindsEq a b && sameKindRows as2 bs
sameKindRows (None :: as2) (None :: bs) = sameKindRows as2 bs
sameKindRows [] [] = True
sameKindRows _ _ = False

export
kindsEq : List Kind -> List Kind -> Bool
kindsEq (a :: as2) (b :: bs) = kindEq a b && kindsEq as2 bs
kindsEq [] [] = True
kindsEq _ _ = False

-- An interface may abstract over a row-indexed constructor (`f : Row -> Type -> Type`), so
-- that its methods carry the grade in the type index: `gandThen : f e a -> (a -> <e> f e b)
-- -> f e b` (EFFECTS-SEMANTICS section 6, "Graded interfaces").  Without the kind, the `e`
-- of `f e a` would be a type variable.
--
-- Inference: slot i of typaram `p` is KRow
-- iff SOME application `p … a_i …` in a method signature puts a bare NAME at slot
-- i that the SAME signature also uses in an effect-tail position (`<e>`).  The
-- per-interface union matters: `gpure : a -> f e a` alone would infer slot 0 as
-- KType, and disagreeing slot kinds across two methods of one interface would
-- elaborate the same index to a row in one and a tyvar in the other.
--
-- No table stores the inference's result.  The inference above (`ifaceParamKindsOf`) has one
-- consumer, the evidence `checkDeclaredKinds` gives the author of an interface
-- whose parameter needed an annotation (`checkIfaceHeadKinds`).  The per-method
-- scope comes from the declared kinds (`declGradedScope`), and stage K's `CE` from
-- the declared kinds and the uses (`ifaceParamKindsDecl`).
export
anyKRow : List Kind -> Bool
anyKRow [] = False
anyKRow (KRow :: _) = True
anyKRow (_ :: rest) = anyKRow rest

-- Whether a slot of kind [k] is an index, an effect row or an authority.
export
kindIsIndex : Kind -> Bool
kindIsIndex (KRow | KAuth _ _) = True
kindIsIndex (KType | KArrow _ _) = False

-- ── the slot key shape ──────────
-- `CE` finds an interface's row by `ceRowKey`, and a slot's kinds by its position in the
-- row (`ceRowParamKinds`).
--
-- A type parameter's name is no key: `rowArgNames`/`fromAstTypeE` elaborate every
-- signature, so a table from `f` to its kinds would be read by every unrelated `f a b` of
-- the program.  The scope is therefore an argument (`rowArgNamesIn`), and it comes from
-- the declaration being elaborated.  An interface parameter is graded iff its head writes
-- an arrow kind with an `Effect` or an `Authority` in it
-- (`(f : Effect -> Type -> Type)`, EFFECTS-SEMANTICS §6.3, §6.8).  [anns] is positional
-- with the parameters.
export
declGradedScope : GraphCtx ->
  List String ->
  List (Option KindAnn) ->
  List (String, List Kind)
declGradedScope gctx ps0 anns0 = go ps0 anns0
  where
    go [] _ = []
    go (p :: ps) [] = go (p :: ps) [None]
    go (p :: ps) (a :: anns) =
      declGradedScopeAdd p (declaredSlotKinds gctx a) (go ps anns)

-- The slot kinds a parameter's declared arrow kind gives it; none otherwise.
declaredSlotKinds : GraphCtx -> Option KindAnn -> List Kind
declaredSlotKinds gctx (Some (KindArrow a b)) =
  kindAnnSlots gctx (KindArrow a b)
declaredSlotKinds _gctx _ = []

-- An interface parameter's RESOLVED slot kinds (§6.3): the declared arrow
-- kind's slots where one is written; otherwise the slots of the constructor
-- kinds its uses fix, in the `requires` clauses and in the methods, joined
-- (`kindJoin`), each method's own variables on their own (`varKindsOf`).  An
-- unannotated parameter is never `Effect`-kinded, so only a use over `Type`
-- counts.
export
ifaceParamKindsDecl : GraphCtx ->
  KindReads ->
  Option KindAnn ->
  String ->
  List Super ->
  List IfaceMethod ->
  List Kind
ifaceParamKindsDecl gctx _ (Some (KindArrow a b)) _ _ _ =
  kindAnnSlots gctx (KindArrow a b)
ifaceParamKindsDecl _gctx reads _ p supers methods =
  let uses =
    flatMap (superParamKinds reads.krIfaces p) supers
      ++ flatMap (methodParamKind reads p) methods
  match filterList kindHasArrow uses
    k :: ks => kindParams (fold kindJoin k ks)
    [] => []

-- The kind one method's signature gives [p], if it gives one.
methodParamKind : KindReads -> String -> IfaceMethod -> List Kind
methodParamKind reads p (IfaceMethod _ mty _ _) =
  match lookupAssoc p (varKindsOf reads [] [(Some KType, mty)])
    Some k => [k]
    None => []

-- The kind `requires S … p …` gives [p]: the super's parameter kind at each
-- position [p] is passed.
superParamKinds : (TyConOrigin -> String -> Option (List Kind)) ->
  String ->
  Super ->
  List Kind
superParamKinds ifaces p (Super { superHead = n, superParams = ps, superOrigin = o }) =
  match ifaces o n
    Some kinds => map snd (filterList (pk => fst pk == p) (zipL ps kinds))
    None => []

declGradedScopeAdd : String ->
  List Kind ->
  List (String, List Kind) ->
  List (String, List Kind)
declGradedScopeAdd p kinds rest
  | anyList kindIsIndex kinds = (p, kinds) :: rest
  | otherwise = rest

-- Slot kinds of interface typaram [p].  Arity is the FIRST application's; an
-- application at any other arity is ignored (every lookup site guards on the arity
-- anyway, so a mixed-arity head simply stays opaque).
export
ifaceParamKindsOf : String -> List IfaceMethod -> List Kind
ifaceParamKindsOf p methods = match flatMap (ifaceMethodVarApps p) methods
  [] => []
  apps@((args0, _) :: _) =>
    ifaceSlotKinds
      (listLen args0)
      (filterList (a => listLen (fst a) == listLen args0) apps)

-- every application of [p] in one method signature, paired with that signature's
-- effect-tail names (the "same signature" side of the KRow rule).
ifaceMethodVarApps : String -> IfaceMethod -> List (List Ty, List String)
ifaceMethodVarApps p (IfaceMethod _ mty _ _) =
  let tails = dedup (effTailNames mty)
  map (args => (args, tails)) (varHeadApps p mty)

ifaceSlotKinds : Int -> List (List Ty, List String) -> List Kind
ifaceSlotKinds arity apps = go 0
  where
    go i
      | i >= arity = []
      | otherwise = (if anySlotIsRow i apps then KRow else KType) :: go (i + 1)

anySlotIsRow : Int -> List (List Ty, List String) -> Bool
anySlotIsRow _ [] = False
anySlotIsRow i ((args, tails) :: rest) = match nthTy i args
  Some (TyVar n) => contains n tails || anySlotIsRow i rest
  _ => anySlotIsRow i rest

-- every application whose SPINE HEAD is the type VARIABLE [p], as its argument
-- list.  The head of a spine is an atom (TyCon/TyVar), so recursing through the
-- arguments alone covers the whole tree.
varHeadApps : String -> Ty -> List (List Ty)
varHeadApps p (TyApp a b) =
  let sp = tyAppSpine (TyApp a b)
  varHeadHere p (fst sp) (snd sp) ++ flatMap (varHeadApps p) (snd sp)
varHeadApps p (TyFun a b) = varHeadApps p a ++ varHeadApps p b
varHeadApps p (TyTuple ts) = flatMap (varHeadApps p) ts
varHeadApps p (TyEffect _ _ t) = varHeadApps p t
varHeadApps p (TyConstrained _ t) = varHeadApps p t
varHeadApps p (TyNamed _ t _) = varHeadApps p t
varHeadApps p (TyQual t _ _) = varHeadApps p t
varHeadApps _ (TyCon {} | TyVar _ | TyRow _ _ _ | TyAuth _ _) = []

varHeadHere : String -> Ty -> List Ty -> List (List Ty)
varHeadHere p (TyVar h) args
  | h == p = [args]
  | otherwise = []
varHeadHere _ _ _ = []
# DESUGAR
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "nthTy" false) (mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "rangedOver" false) (mem "tyTabKey" false) (mem "effTailNames" false) (mem "tabNameIndex" false) (mem "tabNameLookup" false) (mem "kindPublicDataDecl" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Decl" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "variantFieldTys" false))))
(DUse false (UseGroup ("types" "repr") ((mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "partition" false) (mem "somes" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DTypeSig true "declParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "declParamKinds" ((PVar "gctx") (PVar "params") (PVar "anns")) (EApp (EApp (EVar "map") (EApp (EVar "kindOfAnn") (EVar "gctx"))) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))
(DTypeSig true "padAnns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "padAnns" ((PList) PWild) (EListLit))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "rest"))))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PList)) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EListLit))))
(DTypeSig false "kindOfAnn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Kind"))))
(DFunDef false "kindOfAnn" ((PVar "gctx") (PCon "Some" (PVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")))
(DFunDef false "kindOfAnn" ((PVar "_gctx") (PCon "None")) (EVar "KType"))
(DTypeSig true "kindAnnSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindAnnSlots" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "::" (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EVar "b"))))
(DFunDef false "kindAnnSlots" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "kindAnnAtom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyCon "Kind"))))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindType")) (EVar "KType"))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindEffect")) (EVar "KRow"))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)) (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "b"))))
(DTypeSig true "kindOfParams" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Kind")))
(DFunDef false "kindOfParams" ((PList)) (EVar "KType"))
(DFunDef false "kindOfParams" ((PCons (PVar "k") (PVar "ks"))) (EApp (EApp (EVar "KArrow") (EVar "k")) (EApp (EVar "kindOfParams") (EVar "ks"))))
(DTypeSig true "kindParams" (TyFun (TyCon "Kind") (TyApp (TyCon "List") (TyCon "Kind"))))
(DFunDef false "kindParams" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "::" (EVar "d") (EApp (EVar "kindParams") (EVar "r"))))
(DFunDef false "kindParams" (PWild) (EListLit))
(DTypeSig true "kindTypeOnly" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindTypeOnly" ((PCon "KType")) (EVar "True"))
(DFunDef false "kindTypeOnly" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "&&" (EApp (EVar "kindTypeOnly") (EVar "d")) (EApp (EVar "kindTypeOnly") (EVar "r"))))
(DFunDef false "kindTypeOnly" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "False"))
(DTypeSig true "kindEq" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindEq" ((PCon "KType") (PCon "KType")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KRow") (PCon "KRow")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KAuth" (PVar "l1") (PVar "p1")) (PCon "KAuth" (PVar "l2") (PVar "p2"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "labelKey") (EVar "l1")) (EApp (EVar "labelKey") (EVar "l2"))) (EBinOp "==" (EVar "p1") (EVar "p2"))))
(DFunDef false "kindEq" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "d1")) (EVar "d2")) (EApp (EApp (EVar "kindEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindEq" (PWild PWild) (EVar "False"))
(DTypeSig true "kindClashes" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindClashes" ((PVar "got") (PVar "want")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "kindTypeOnly") (EVar "got")) (EApp (EVar "isNonEmptyL") (EApp (EVar "kindParams") (EVar "got")))) (EApp (EVar "kindTypeOnly") (EVar "want"))) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "got")) (EVar "want")))))
(DData Public "KindReads" () ((variant "KindReads" (ConNamed (field "krSlots" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))) ())
(DTypeSig false "kindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUses" ((PVar "reads") (PVar "vars") (PVar "pos") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) (PList)) () (EMatch (EVar "pos") (arm (PCon "Some" (PCon "KType")) () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EListLit (ETuple (EVar "v") (EVar "k")))) (arm (PCon "None") () (EListLit)))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EBinOp "::" (ETuple (EVar "v") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "map") (EApp (EApp (EVar "argKindOf") (EFieldAccess (EVar "reads") "krHeads")) (EVar "vars"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "varSlots") (EVar "vars")) (EVar "v"))) (EVar "args")))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EIf (EApp (EApp (EVar "anyList") (EVar "takesPosition")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krSlots") (EVar "o")) (EVar "n")))) (EVar "args")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "hd")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args"))))))
(DTypeSig false "varSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "varSlots" ((PVar "vars") (PVar "v")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) ((GBool (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EVar "kindParams") (EVar "k"))) (arm PWild () (EListLit))))
(DTypeSig false "argKindOf" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Ty") (TyCon "Kind")))))
(DFunDef false "argKindOf" ((PVar "heads") (PVar "vars") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "heads") (EVar "o")) (EVar "n")))) (EApp (EVar "listLen") (EVar "args")))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (EVar "KType")))) (arm PWild () (EVar "KType"))))
(DTypeSig false "leftUnapplied" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyCon "Int") (TyCon "Kind"))))
(DFunDef false "leftUnapplied" ((PVar "params") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "params")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "n") (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "kindTypeOnly") (EVar "k"))) (EVar "k") (EVar "KType")))))
(DTypeSig false "takesPosition" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "takesPosition" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "takesPosition" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" (PWild) (EVar "False"))
(DTypeSig false "kindUsesIn" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "constraintKindUses") (EVar "reads")) (EVar "vars"))) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "constraintKindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "constraintKindUses" ((PVar "reads") (PVar "vars") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "kindUsesAt" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesAt" ((PVar "reads") (PVar "vars") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "as2")))) (clause ((PList) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as2")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "varKindsOf" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "varKindsOf" ((PVar "reads") (PVar "declared") (PVar "items")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "first")) (EApp (EApp (EVar "carriesKind") (EVar "first")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "it")) (EApp (EVar "varArgNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))) (EApp (EApp (EApp (EApp (EApp (EVar "varKindsFix") (EVar "reads")) (EVar "declared")) (EVar "items")) (EApp (EVar "listLen") (EVar "first"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "carriesKind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "carriesKind" ((PVar "vars") (PVar "passed")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars"))))) (EVar "passed")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "passed")) (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "takesConstructor") (EApp (EVar "snd") (EVar "e"))))) (EVar "vars")))))
(DTypeSig false "takesConstructor" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesConstructor" ((PVar "k")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "kindParams") (EVar "k"))))
(DTypeSig false "varKindsFix" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))))
(DFunDef false "varKindsFix" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameVarKinds") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "varKindsRound" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "varKindsRound" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "vars")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "flatMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "declared") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u")))))) (EVar "used"))) (EApp (EVar "joinedKinds") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u"))))) (EVar "used")))))))
(DTypeSig false "joinedKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))
(DFunDef false "joinedKinds" ((PList)) (EListLit))
(DFunDef false "joinedKinds" ((PCons (PTuple (PVar "v") (PVar "k")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "mine") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "v")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EApp (EVar "fold") (EVar "kindJoin")) (EVar "k")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "mine")))) (EApp (EVar "joinedKinds") (EVar "others"))))))
(DTypeSig false "kindJoin" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Kind"))))
(DFunDef false "kindJoin" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindJoin") (EVar "d1")) (EVar "d2"))) (EApp (EApp (EVar "kindJoin") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindJoin" ((PCon "KType") (PVar "b")) (EVar "b"))
(DFunDef false "kindJoin" ((PAs "a" (POr (PCon "KRow") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) PWild) (EVar "a"))
(DTypeSig false "sameVarKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyCon "Bool"))))
(DFunDef false "sameVarKinds" ((PCons (PTuple (PVar "a") (PVar "ka")) (PVar "as2")) (PCons (PTuple (PVar "b") (PVar "kb")) (PVar "bs"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "kindEq") (EVar "ka")) (EVar "kb"))) (EApp (EApp (EVar "sameVarKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameVarKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameVarKinds" (PWild PWild) (EVar "False"))
(DTypeSig false "varArgNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNames" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "argHeadVar")) (EVar "args")) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "varArgNamesIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EVar "varArgNamesIn") (EVar "hd")) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "args"))))))
(DTypeSig false "argHeadVar" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argHeadVar" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) PWild) () (EListLit (EVar "v"))) (arm PWild () (EListLit))))
(DTypeSig false "varArgNamesIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNamesIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "varArgNames") (EVar "a")) (EApp (EVar "varArgNames") (EVar "b"))))
(DFunDef false "varArgNamesIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "varArgNames")) (EVar "ts")))
(DFunDef false "varArgNamesIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" (PWild) (EListLit))
(DTypeSig true "constraintHeadsIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EVar "constraintHeadsIn") (EVar "t"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "constraintHeadsIn")) (EVar "ts")))
(DFunDef false "constraintHeadsIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "kindHasArrow" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindHasArrow" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EApp (EVar "kindTypeOnly") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))
(DFunDef false "kindHasArrow" (PWild) (EVar "False"))
(DData Private "KindHead" () ((variant "KindHead" (ConNamed (field "khKey" (TyCon "TabKey")) (field "khPublic" (TyCon "Bool")) (field "khParams" (TyApp (TyCon "List") (TyCon "String"))) (field "khDeclared" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))) (field "khUses" (TyApp (TyCon "List") (TyCon "Ty")))))) ())
(DTypeSig false "kindHeadsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadsOf" ((PVar "gctx") (PVar "ds")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EApp (EVar "kindPublicDataDecl") (EVar "d"))) (EVar "d")))) (EVar "ds")))
(DTypeSig true "kindHeadOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadOf" ((PVar "gctx") (PVar "pub") (PVar "x0")) (ELetGroup ((lgb "head" (clause ((PVar "o") (PVar "n") (PVar "ps") (PVar "ks") (PVar "uses")) (EApp (EVar "Some") (ERecordCreate "KindHead" ((fa "khKey" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (fa "khPublic" (EVar "pub")) (fa "khParams" (EVar "ps")) (fa "khDeclared" (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (fa "khUses" (EVar "uses"))))))) (lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EApp (EApp (EVar "flatMap") (EVar "variantFieldTys")) (EVar "vs")))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "fty")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "rhs")))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declaredParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))))))
(DFunDef false "declaredParamKinds" ((PVar "gctx") (PVar "ps") (PVar "ks")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "kindAnnAtom") (EVar "gctx")))) (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "ks"))))
(DTypeSig true "declKindsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declKindsIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "snd"))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EVar "somes") (EApp (EApp (EApp (EVar "declKindsIn") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesPublicIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesPublicIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCon "Some" (PTuple (PCon "True") (PVar "entry"))) () (EApp (EVar "Some") (EVar "entry"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig false "declKindsSolved" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "declKindsSolved" ((PVar "gctx") (PVar "known") (PVar "ds")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))) (DoLet false false (PVar "arrows") (EIf (EApp (EApp (EVar "anyList") (EVar "kindHeadInfers")) (EVar "heads")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EListLit))) (DoLet false false (PVar "others") (EIf (EApp (EVar "kindHeadsPassHeads") (EVar "heads")) (EApp (EVar "tabNameIndex") (EVar "known")) (EVar "omEmpty"))) (DoLet false false (PVar "start") (EApp (EApp (EVar "map") (EApp (EVar "map") (EVar "kindHeadStart"))) (EVar "heads"))) (DoLet false false (PVar "solved") (EApp (EApp (EApp (EApp (EApp (EVar "kindsFixpoint") (EVar "arrows")) (EVar "others")) (EVar "heads")) (EApp (EVar "listLen") (EVar "ds"))) (EVar "start"))) (DoExpr (EApp (EApp (EVar "withPublicity") (EVar "heads")) (EVar "solved")))))
(DTypeSig true "declKindsReadKnown" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "declKindsReadKnown" ((PVar "gctx") (PVar "ds")) (EApp (EVar "kindHeadsPassHeads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))))
(DTypeSig false "kindHeadsPassHeads" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyCon "Bool")))
(DFunDef false "kindHeadsPassHeads" ((PVar "heads")) (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EFieldAccess (EVar "h") "khUses")))) (EApp (EVar "somes") (EVar "heads"))))
(DTypeSig false "passesHead" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHead" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isHeadArg")) (EVar "args")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "passesHeadIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "passesHeadIn") (EVar "hd")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args"))))))
(DTypeSig false "isHeadArg" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isHeadArg" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "passesHeadIn" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHeadIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "passesHead") (EVar "a")) (EApp (EVar "passesHead") (EVar "b"))))
(DFunDef false "passesHeadIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "ts")))
(DFunDef false "passesHeadIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" (PWild) (EVar "False"))
(DTypeSig false "kindHeadStart" (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindHeadStart" ((PVar "h")) (ETuple (EFieldAccess (EVar "h") "khKey") (EApp (EApp (EVar "map") (EApp (EVar "optionOr") (EVar "KType"))) (EFieldAccess (EVar "h") "khDeclared"))))
(DTypeSig false "withPublicity" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "withPublicity" ((PCons (PCon "Some" (PVar "h")) (PVar "hs")) (PCons (PCon "Some" (PVar "e")) (PVar "es"))) (EBinOp "::" (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "h") "khPublic") (EVar "e"))) (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" ((PCons PWild (PVar "hs")) (PCons PWild (PVar "es"))) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" (PWild PWild) (EListLit))
(DTypeSig false "kindsFixpoint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "kindsFixpoint" ((PVar "arrows") (PVar "others") (PVar "heads") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tabNameIndex") (EBinOp "++" (EApp (EVar "somes") (EVar "cur")) (EVar "arrows")))) (DoLet false false (PVar "reads") (ERecordCreate "KindReads" ((fa "krSlots" (EApp (EVar "headKindsIn") (EVar "table"))) (fa "krHeads" (ELam ((PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "table")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "headKindsIn") (EVar "others")) (EVar "o")) (EVar "n")))))) (fa "krIfaces" (ELam (PWild PWild) (EVar "None")))))) (DoLet false false (PVar "next") (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "kindHeadRound") (EVar "reads")))) (EVar "heads"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameKindRows") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "kindHeadInfers" (TyFun (TyApp (TyCon "Option") (TyCon "KindHead")) (TyCon "Bool")))
(DFunDef false "kindHeadInfers" ((PCon "None")) (EVar "False"))
(DFunDef false "kindHeadInfers" ((PCon "Some" (PVar "h"))) (EApp (EApp (EVar "anyList") (EVar "isNone")) (EFieldAccess (EVar "h") "khDeclared")))
(DTypeSig false "kindHeadRound" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "kindHeadRound" ((PVar "reads") (PVar "h")) (EBlock (DoLet false false (PVar "evidence") (EIf (EApp (EApp (EVar "anyList") (EVar "isNone")) (EFieldAccess (EVar "h") "khDeclared")) (EApp (EApp (EVar "kindEvidence") (EVar "reads")) (EVar "h")) (EListLit))) (DoExpr (ETuple (EFieldAccess (EVar "h") "khKey") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "evidence")) (EFieldAccess (EVar "h") "khParams")) (EFieldAccess (EVar "h") "khDeclared"))))))
(DTypeSig false "kindEvidence" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "kindEvidence" ((PVar "reads") (PVar "h")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "kindHasArrow") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EApp (EApp (EVar "declaredPairs") (EFieldAccess (EVar "h") "khParams")) (EFieldAccess (EVar "h") "khDeclared"))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EFieldAccess (EVar "h") "khUses")))))
(DTypeSig false "declaredPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "declaredPairs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds"))))
(DFunDef false "declaredPairs" ((PCons PWild (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds")))
(DFunDef false "declaredPairs" (PWild PWild) (EListLit))
(DTypeSig true "headKindsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "headKindsIn" ((PVar "index") (PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "index")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EVar "builtinParamKinds") (EVar "o")) (EVar "n")))))
(DTypeSig false "builtinParamKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "builtinParamKinds" ((PCon "OriginBuiltin") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")))) (EApp (EVar "Some") (EListLit (EVar "KType"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "KType"))) (ERangeList (ELit (LInt 1)) (EVar "k") true)))) (arm (PCon "None") () (EApp (EVar "Some") (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "builtinParamKinds" (PWild PWild) (EVar "None"))
(DTypeSig true "appliedKinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "appliedKinds" ((PVar "index") (PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "index")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EVar "kinds"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramKindsFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons PWild (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "ev"))) (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" (PWild PWild PWild) (EListLit))
(DTypeSig false "sameKindRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "Bool"))))
(DFunDef false "sameKindRows" ((PCons (PCon "Some" (PTuple PWild (PVar "a"))) (PVar "as2")) (PCons (PCon "Some" (PTuple PWild (PVar "b"))) (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindsEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameKindRows" ((PCons (PCon "None") (PVar "as2")) (PCons (PCon "None") (PVar "bs"))) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs")))
(DFunDef false "sameKindRows" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameKindRows" (PWild PWild) (EVar "False"))
(DTypeSig true "kindsEq" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "kindsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "kindsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "kindsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "kindsEq" (PWild PWild) (EVar "False"))
(DTypeSig true "anyKRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "anyKRow" ((PList)) (EVar "False"))
(DFunDef false "anyKRow" ((PCons (PCon "KRow") PWild)) (EVar "True"))
(DFunDef false "anyKRow" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyKRow") (EVar "rest")))
(DTypeSig true "kindIsIndex" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsIndex" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "kindIsIndex" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig true "declGradedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScope" ((PVar "gctx") (PVar "ps0") (PVar "anns0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps")) (PList)) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "p") (EVar "ps"))) (EListLit (EVar "None")))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EApp (EApp (EApp (EVar "declGradedScopeAdd") (EVar "p")) (EApp (EApp (EVar "declaredSlotKinds") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns")))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "anns0"))))
(DTypeSig false "declaredSlotKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "declaredSlotKinds" ((PVar "gctx") (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b")))) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "declaredSlotKinds" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig true "ifaceParamKindsDecl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "gctx") PWild (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b"))) PWild PWild PWild) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "_gctx") (PVar "reads") PWild (PVar "p") (PVar "supers") (PVar "methods")) (EBlock (DoLet false false (PVar "uses") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "superParamKinds") (EFieldAccess (EVar "reads") "krIfaces")) (EVar "p"))) (EVar "supers")) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "methodParamKind") (EVar "reads")) (EVar "p"))) (EVar "methods")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "kindHasArrow")) (EVar "uses")) (arm (PCons (PVar "k") (PVar "ks")) () (EApp (EVar "kindParams") (EApp (EApp (EApp (EVar "fold") (EVar "kindJoin")) (EVar "k")) (EVar "ks")))) (arm (PList) () (EListLit))))))
(DTypeSig false "methodParamKind" (TyFun (TyCon "KindReads") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "methodParamKind" ((PVar "reads") (PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty"))))) (arm (PCon "Some" (PVar "k")) () (EListLit (EVar "k"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superParamKinds" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "superParamKinds" ((PVar "ifaces") (PVar "p") (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps")) (rf "superOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "ifaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "pk")) (EBinOp "==" (EApp (EVar "fst") (EVar "pk")) (EVar "p")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "declGradedScopeAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScopeAdd" ((PVar "p") (PVar "kinds") (PVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "kinds")) (EBinOp "::" (ETuple (EVar "p") (EVar "kinds")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceParamKindsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceParamKindsOf" ((PVar "p") (PVar "methods")) (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "ifaceMethodVarApps") (EVar "p"))) (EVar "methods")) (arm (PList) () (EListLit)) (arm (PAs "apps" (PCons (PTuple (PVar "args0") PWild) PWild)) () (EApp (EApp (EVar "ifaceSlotKinds") (EApp (EVar "listLen") (EVar "args0"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "listLen") (EVar "args0"))))) (EVar "apps"))))))
(DTypeSig false "ifaceMethodVarApps" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodVarApps" ((PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EBlock (DoLet false false (PVar "tails") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EVar "mty")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "args")) (ETuple (EVar "args") (EVar "tails")))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "mty"))))))
(DTypeSig false "ifaceSlotKinds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceSlotKinds" ((PVar "arity") (PVar "apps")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EIf (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "apps")) (EVar "KRow") (EVar "KType")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "anySlotIsRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "anySlotIsRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anySlotIsRow" ((PVar "i") (PCons (PTuple (PVar "args") (PVar "tails")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthTy") (EVar "i")) (EVar "args")) (arm (PCon "Some" (PCon "TyVar" (PVar "n"))) () (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tails")) (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))))
(DTypeSig false "varHeadApps" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "sp") (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "varHeadHere") (EVar "p")) (EApp (EVar "fst") (EVar "sp"))) (EApp (EVar "snd") (EVar "sp"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EApp (EVar "snd") (EVar "sp")))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "b"))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EVar "ts")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "varHeadHere" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "varHeadHere" ((PVar "p") (PCon "TyVar" (PVar "h")) (PVar "args")) (EIf (EBinOp "==" (EVar "h") (EVar "p")) (EListLit (EVar "args")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "varHeadHere" (PWild PWild PWild) (EListLit))
# MARK
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "nthTy" false) (mem "tyAppSpine" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "rangedOver" false) (mem "tyTabKey" false) (mem "effTailNames" false) (mem "tabNameIndex" false) (mem "tabNameLookup" false) (mem "kindPublicDataDecl" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Decl" true) (mem "IfaceMethod" true) (mem "KindAnn" true) (mem "Super" true) (mem "TabKey" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "variantFieldTys" false))))
(DUse false (UseGroup ("types" "repr") ((mem "tupleTagArity" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffLabel" true) (mem "labelKey" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "filterMap" false) (mem "partition" false) (mem "somes" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "isNonEmptyL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "zipL" false))))
(DTypeSig true "declParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "declParamKinds" ((PVar "gctx") (PVar "params") (PVar "anns")) (EApp (EApp (EMethodRef "map") (EApp (EVar "kindOfAnn") (EVar "gctx"))) (EApp (EApp (EVar "padAnns") (EVar "params")) (EVar "anns"))))
(DTypeSig true "padAnns" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))))))
(DFunDef false "padAnns" ((PList) PWild) (EListLit))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "rest"))))
(DFunDef false "padAnns" ((PCons PWild (PVar "ps")) (PList)) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "padAnns") (EVar "ps")) (EListLit))))
(DTypeSig false "kindOfAnn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyCon "Kind"))))
(DFunDef false "kindOfAnn" ((PVar "gctx") (PCon "Some" (PVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")))
(DFunDef false "kindOfAnn" ((PVar "_gctx") (PCon "None")) (EVar "KType"))
(DTypeSig true "kindAnnSlots" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindAnnSlots" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EBinOp "::" (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a")) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EVar "b"))))
(DFunDef false "kindAnnSlots" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig false "kindAnnAtom" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindAnn") (TyCon "Kind"))))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindType")) (EVar "KType"))
(DFunDef false "kindAnnAtom" ((PVar "_gctx") (PCon "KindEffect")) (EVar "KRow"))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindAuthority" (PVar "l") (PVar "o") (PVar "pat") PWild)) (EApp (EApp (EVar "KAuth") (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EApp (EApp (EApp (EVar "rangedOver") (EVar "gctx")) (EApp (EApp (EVar "EffLabel") (EVar "l")) (EVar "o"))) (EVar "pat"))))
(DFunDef false "kindAnnAtom" ((PVar "gctx") (PCon "KindArrow" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "kindAnnAtom") (EVar "gctx")) (EVar "b"))))
(DTypeSig true "kindOfParams" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Kind")))
(DFunDef false "kindOfParams" ((PList)) (EVar "KType"))
(DFunDef false "kindOfParams" ((PCons (PVar "k") (PVar "ks"))) (EApp (EApp (EVar "KArrow") (EVar "k")) (EApp (EVar "kindOfParams") (EVar "ks"))))
(DTypeSig true "kindParams" (TyFun (TyCon "Kind") (TyApp (TyCon "List") (TyCon "Kind"))))
(DFunDef false "kindParams" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "::" (EVar "d") (EApp (EVar "kindParams") (EVar "r"))))
(DFunDef false "kindParams" (PWild) (EListLit))
(DTypeSig true "kindTypeOnly" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindTypeOnly" ((PCon "KType")) (EVar "True"))
(DFunDef false "kindTypeOnly" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EBinOp "&&" (EApp (EVar "kindTypeOnly") (EVar "d")) (EApp (EVar "kindTypeOnly") (EVar "r"))))
(DFunDef false "kindTypeOnly" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "False"))
(DTypeSig true "kindEq" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindEq" ((PCon "KType") (PCon "KType")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KRow") (PCon "KRow")) (EVar "True"))
(DFunDef false "kindEq" ((PCon "KAuth" (PVar "l1") (PVar "p1")) (PCon "KAuth" (PVar "l2") (PVar "p2"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "labelKey") (EVar "l1")) (EApp (EVar "labelKey") (EVar "l2"))) (EBinOp "==" (EVar "p1") (EVar "p2"))))
(DFunDef false "kindEq" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "d1")) (EVar "d2")) (EApp (EApp (EVar "kindEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindEq" (PWild PWild) (EVar "False"))
(DTypeSig true "kindClashes" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Bool"))))
(DFunDef false "kindClashes" ((PVar "got") (PVar "want")) (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EVar "kindTypeOnly") (EVar "got")) (EApp (EVar "isNonEmptyL") (EApp (EVar "kindParams") (EVar "got")))) (EApp (EVar "kindTypeOnly") (EVar "want"))) (EApp (EVar "not") (EApp (EApp (EVar "kindEq") (EVar "got")) (EVar "want")))))
(DData Public "KindReads" () ((variant "KindReads" (ConNamed (field "krSlots" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krHeads" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))) (field "krIfaces" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))))) ())
(DTypeSig false "kindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUses" ((PVar "reads") (PVar "vars") (PVar "pos") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) (PList)) () (EMatch (EVar "pos") (arm (PCon "Some" (PCon "KType")) () (EListLit)) (arm (PCon "Some" (PVar "k")) () (EListLit (ETuple (EVar "v") (EVar "k")))) (arm (PCon "None") () (EListLit)))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EBinOp "::" (ETuple (EVar "v") (EApp (EVar "kindOfParams") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "argKindOf") (EFieldAccess (EVar "reads") "krHeads")) (EVar "vars"))) (EVar "args")))) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "varSlots") (EVar "vars")) (EVar "v"))) (EVar "args")))) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EIf (EApp (EApp (EVar "anyList") (EVar "takesPosition")) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krSlots") (EVar "o")) (EVar "n")))) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args")))) (arm (PTuple (PVar "hd") (PList)) () (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "hd"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUsesIn") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "hd")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None"))) (EVar "args"))))))
(DTypeSig false "varSlots" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "varSlots" ((PVar "vars") (PVar "v")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) ((GBool (EApp (EVar "kindTypeOnly") (EVar "k")))) (EApp (EVar "kindParams") (EVar "k"))) (arm PWild () (EListLit))))
(DTypeSig false "argKindOf" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Ty") (TyCon "Kind")))))
(DFunDef false "argKindOf" ((PVar "heads") (PVar "vars") (PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false) (PVar "args")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "heads") (EVar "o")) (EVar "n")))) (EApp (EVar "listLen") (EVar "args")))) (arm (PTuple (PCon "TyVar" (PVar "v")) (PVar "args")) () (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "leftUnapplied") (EApp (EVar "kindParams") (EVar "k"))) (EApp (EVar "listLen") (EVar "args")))) (arm (PCon "None") () (EVar "KType")))) (arm PWild () (EVar "KType"))))
(DTypeSig false "leftUnapplied" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyCon "Int") (TyCon "Kind"))))
(DFunDef false "leftUnapplied" ((PVar "params") (PVar "n")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "kindOfParams") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "params")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "n") (EApp (EVar "listLen") (EVar "params"))) (EApp (EVar "kindTypeOnly") (EVar "k"))) (EVar "k") (EVar "KType")))))
(DTypeSig false "takesPosition" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "takesPosition" ((PCon "TyVar" PWild)) (EVar "True"))
(DFunDef false "takesPosition" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "takesPosition") (EVar "t")))
(DFunDef false "takesPosition" (PWild) (EVar "False"))
(DTypeSig false "kindUsesIn" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "Option") (TyCon "Kind")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "a")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType"))) (EVar "b"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") PWild (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "KType")))) (EVar "ts")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "constraintKindUses") (EVar "reads")) (EVar "vars"))) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t"))))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" ((PVar "reads") (PVar "vars") (PVar "pos") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "pos")) (EVar "t")))
(DFunDef false "kindUsesIn" (PWild PWild PWild PWild) (EListLit))
(DTypeSig false "constraintKindUses" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "constraintKindUses" ((PVar "reads") (PVar "vars") (PRec "Constraint" ((rf "constraintHead" (PVar "n")) (rf "constraintOrigin" (PVar "o")) (rf "constraintArgs" (PVar "args"))) false)) (EApp (EApp (EApp (EApp (EVar "kindUsesAt") (EVar "reads")) (EVar "vars")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EFieldAccess (EVar "reads") "krIfaces") (EVar "o")) (EVar "n")))) (EVar "args")))
(DTypeSig false "kindUsesAt" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "kindUsesAt" ((PVar "reads") (PVar "vars") (PVar "xs0") (PVar "xs1")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "Some") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "as2")))) (clause ((PList) (PCons (PVar "a") (PVar "as2"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EVar "None")) (EVar "a")) (EApp (EApp (EVar "go") (EListLit)) (EVar "as2")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "xs1"))))
(DTypeSig true "varKindsOf" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))
(DFunDef false "varKindsOf" ((PVar "reads") (PVar "declared") (PVar "items")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "declared"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "first")) (EApp (EApp (EVar "carriesKind") (EVar "first")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "it")) (EApp (EVar "varArgNames") (EApp (EVar "snd") (EVar "it"))))) (EVar "items")))) (EApp (EApp (EApp (EApp (EApp (EVar "varKindsFix") (EVar "reads")) (EVar "declared")) (EVar "items")) (EApp (EVar "listLen") (EVar "first"))) (EVar "first")) (EVar "first")))))
(DTypeSig false "carriesKind" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "carriesKind" ((PVar "vars") (PVar "passed")) (EBinOp "||" (EApp (EApp (EVar "anyList") (ELam ((PVar "v")) (EApp (EVar "isSome") (EApp (EApp (EVar "lookupAssoc") (EVar "v")) (EVar "vars"))))) (EVar "passed")) (EBinOp "&&" (EApp (EVar "isNonEmptyL") (EVar "passed")) (EApp (EApp (EVar "anyList") (ELam ((PVar "e")) (EApp (EVar "takesConstructor") (EApp (EVar "snd") (EVar "e"))))) (EVar "vars")))))
(DTypeSig false "takesConstructor" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "takesConstructor" ((PVar "k")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "kindParams") (EVar "k"))))
(DTypeSig false "varKindsFix" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))))))
(DFunDef false "varKindsFix" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EApp (EApp (EVar "varKindsRound") (EVar "reads")) (EVar "declared")) (EVar "items")) (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameVarKinds") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "varKindsRound" (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Kind")) (TyCon "Ty"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))))
(DFunDef false "varKindsRound" ((PVar "reads") (PVar "declared") (PVar "items") (PVar "vars")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "it")) (EApp (EApp (EApp (EApp (EVar "kindUses") (EVar "reads")) (EVar "vars")) (EApp (EVar "fst") (EVar "it"))) (EApp (EVar "snd") (EVar "it"))))) (EVar "items"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "declared") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u")))))) (EVar "used"))) (EApp (EVar "joinedKinds") (EApp (EApp (EVar "filterList") (ELam ((PVar "u")) (EApp (EVar "kindTypeOnly") (EApp (EVar "snd") (EVar "u"))))) (EVar "used")))))))
(DTypeSig false "joinedKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind")))))
(DFunDef false "joinedKinds" ((PList)) (EListLit))
(DFunDef false "joinedKinds" ((PCons (PTuple (PVar "v") (PVar "k")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "mine") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "u")) (EBinOp "==" (EApp (EVar "fst") (EVar "u")) (EVar "v")))) (EVar "rest"))) (DoExpr (EBinOp "::" (ETuple (EVar "v") (EApp (EApp (EApp (EMethodRef "fold") (EVar "kindJoin")) (EVar "k")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "mine")))) (EApp (EVar "joinedKinds") (EVar "others"))))))
(DTypeSig false "kindJoin" (TyFun (TyCon "Kind") (TyFun (TyCon "Kind") (TyCon "Kind"))))
(DFunDef false "kindJoin" ((PCon "KArrow" (PVar "d1") (PVar "r1")) (PCon "KArrow" (PVar "d2") (PVar "r2"))) (EApp (EApp (EVar "KArrow") (EApp (EApp (EVar "kindJoin") (EVar "d1")) (EVar "d2"))) (EApp (EApp (EVar "kindJoin") (EVar "r1")) (EVar "r2"))))
(DFunDef false "kindJoin" ((PCon "KType") (PVar "b")) (EVar "b"))
(DFunDef false "kindJoin" ((PAs "a" (POr (PCon "KRow") (PCon "KAuth" PWild PWild) (PCon "KArrow" PWild PWild))) PWild) (EVar "a"))
(DTypeSig false "sameVarKinds" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyCon "Bool"))))
(DFunDef false "sameVarKinds" ((PCons (PTuple (PVar "a") (PVar "ka")) (PVar "as2")) (PCons (PTuple (PVar "b") (PVar "kb")) (PVar "bs"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "b")) (EApp (EApp (EVar "kindEq") (EVar "ka")) (EVar "kb"))) (EApp (EApp (EVar "sameVarKinds") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameVarKinds" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameVarKinds" (PWild PWild) (EVar "False"))
(DTypeSig false "varArgNames" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNames" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "argHeadVar")) (EVar "args")) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "varArgNamesIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "++" (EApp (EVar "varArgNamesIn") (EVar "hd")) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "args"))))))
(DTypeSig false "argHeadVar" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argHeadVar" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" (PVar "v")) PWild) () (EListLit (EVar "v"))) (arm PWild () (EListLit))))
(DTypeSig false "varArgNamesIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "varArgNamesIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "varArgNames") (EVar "a")) (EApp (EVar "varArgNames") (EVar "b"))))
(DFunDef false "varArgNamesIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "varArgNames")) (EVar "ts")))
(DFunDef false "varArgNamesIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "varArgNames") (EVar "t")))
(DFunDef false "varArgNamesIn" (PWild) (EListLit))
(DTypeSig true "constraintHeadsIn" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "constraintHead"))) (EVar "cs")) (EApp (EVar "constraintHeadsIn") (EVar "t"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "constraintHeadsIn") (EVar "a")) (EApp (EVar "constraintHeadsIn") (EVar "b"))))
(DFunDef false "constraintHeadsIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "constraintHeadsIn")) (EVar "ts")))
(DFunDef false "constraintHeadsIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "constraintHeadsIn") (EVar "t")))
(DFunDef false "constraintHeadsIn" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig true "kindHasArrow" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindHasArrow" ((PCon "KArrow" (PVar "d") (PVar "r"))) (EApp (EVar "kindTypeOnly") (EApp (EApp (EVar "KArrow") (EVar "d")) (EVar "r"))))
(DFunDef false "kindHasArrow" (PWild) (EVar "False"))
(DData Private "KindHead" () ((variant "KindHead" (ConNamed (field "khKey" (TyCon "TabKey")) (field "khPublic" (TyCon "Bool")) (field "khParams" (TyApp (TyCon "List") (TyCon "String"))) (field "khDeclared" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))) (field "khUses" (TyApp (TyCon "List") (TyCon "Ty")))))) ())
(DTypeSig false "kindHeadsOf" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadsOf" ((PVar "gctx") (PVar "ds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "kindHeadOf") (EVar "gctx")) (EApp (EVar "kindPublicDataDecl") (EVar "d"))) (EVar "d")))) (EVar "ds")))
(DTypeSig true "kindHeadOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "KindHead"))))))
(DFunDef false "kindHeadOf" ((PVar "gctx") (PVar "pub") (PVar "x0")) (ELetGroup ((lgb "head" (clause ((PVar "o") (PVar "n") (PVar "ps") (PVar "ks") (PVar "uses")) (EApp (EVar "Some") (ERecordCreate "KindHead" ((fa "khKey" (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (fa "khPublic" (EVar "pub")) (fa "khParams" (EVar "ps")) (fa "khDeclared" (EApp (EApp (EApp (EVar "declaredParamKinds") (EVar "gctx")) (EVar "ps")) (EVar "ks"))) (fa "khUses" (EVar "uses"))))))) (lgb "go" (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))) (clause ((PRec "DData" ((rf "dataName" (PVar "n")) (rf "dataParams" (PVar "ps")) (rf "dataParamKinds" (PVar "ks")) (rf "dataCtors" (PVar "vs")) (rf "dataOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EApp (EApp (EDictApp "flatMap") (EVar "variantFieldTys")) (EVar "vs")))) (clause ((PRec "DNewtype" ((rf "newtypeName" (PVar "n")) (rf "newtypeParams" (PVar "ps")) (rf "newtypeParamKinds" (PVar "ks")) (rf "newtypeFieldTy" (PVar "fty")) (rf "newtypeOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "fty")))) (clause ((PRec "DTypeAlias" ((rf "tyAliasName" (PVar "n")) (rf "tyAliasParams" (PVar "ps")) (rf "tyAliasParamKinds" (PVar "ks")) (rf "tyAliasRhs" (PVar "rhs")) (rf "tyAliasOrigin" (PVar "o"))) false)) (EApp (EApp (EApp (EApp (EApp (EVar "head") (EVar "o")) (EVar "n")) (EVar "ps")) (EVar "ks")) (EListLit (EVar "rhs")))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "declaredParamKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind")))))))
(DFunDef false "declaredParamKinds" ((PVar "gctx") (PVar "ps") (PVar "ks")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "kindAnnAtom") (EVar "gctx")))) (EApp (EApp (EVar "padAnns") (EVar "ps")) (EVar "ks"))))
(DTypeSig true "declKindsIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "declKindsIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "snd"))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EVar "somes") (EApp (EApp (EApp (EVar "declKindsIn") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig true "declKindEntriesPublicIn" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declKindEntriesPublicIn" ((PVar "gctx") (PVar "known") (PVar "ds")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "s")) (EMatch (EVar "s") (arm (PCon "Some" (PTuple (PCon "True") (PVar "entry"))) () (EApp (EVar "Some") (EVar "entry"))) (arm PWild () (EVar "None"))))) (EApp (EApp (EApp (EVar "declKindsSolved") (EVar "gctx")) (EVar "known")) (EVar "ds"))))
(DTypeSig false "declKindsSolved" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))))))
(DFunDef false "declKindsSolved" ((PVar "gctx") (PVar "known") (PVar "ds")) (EBlock (DoLet false false (PVar "heads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))) (DoLet false false (PVar "arrows") (EIf (EApp (EApp (EVar "anyList") (EVar "kindHeadInfers")) (EVar "heads")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EApp (EVar "anyList") (EVar "kindHasArrow")) (EApp (EVar "snd") (EVar "e"))))) (EVar "known")) (EListLit))) (DoLet false false (PVar "others") (EIf (EApp (EVar "kindHeadsPassHeads") (EVar "heads")) (EApp (EVar "tabNameIndex") (EVar "known")) (EVar "omEmpty"))) (DoLet false false (PVar "start") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EVar "kindHeadStart"))) (EVar "heads"))) (DoLet false false (PVar "solved") (EApp (EApp (EApp (EApp (EApp (EVar "kindsFixpoint") (EVar "arrows")) (EVar "others")) (EVar "heads")) (EApp (EVar "listLen") (EVar "ds"))) (EVar "start"))) (DoExpr (EApp (EApp (EVar "withPublicity") (EVar "heads")) (EVar "solved")))))
(DTypeSig true "declKindsReadKnown" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Bool"))))
(DFunDef false "declKindsReadKnown" ((PVar "gctx") (PVar "ds")) (EApp (EVar "kindHeadsPassHeads") (EApp (EApp (EVar "kindHeadsOf") (EVar "gctx")) (EVar "ds"))))
(DTypeSig false "kindHeadsPassHeads" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyCon "Bool")))
(DFunDef false "kindHeadsPassHeads" ((PVar "heads")) (EApp (EApp (EVar "anyList") (ELam ((PVar "h")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EFieldAccess (EVar "h") "khUses")))) (EApp (EVar "somes") (EVar "heads"))))
(DTypeSig false "passesHead" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHead" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PCon "TyVar" PWild) (PVar "args")) () (EBinOp "||" (EApp (EApp (EVar "anyList") (EVar "isHeadArg")) (EVar "args")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args")))) (arm (PTuple PWild (PList)) () (EApp (EVar "passesHeadIn") (EVar "ty"))) (arm (PTuple (PVar "hd") (PVar "args")) () (EBinOp "||" (EApp (EVar "passesHeadIn") (EVar "hd")) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "args"))))))
(DTypeSig false "isHeadArg" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "isHeadArg" ((PVar "ty")) (EMatch (EApp (EVar "tyAppSpine") (EVar "ty")) (arm (PTuple (PRec "TyCon" ((rf "tyConName" PWild)) false) PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "passesHeadIn" (TyFun (TyCon "Ty") (TyCon "Bool")))
(DFunDef false "passesHeadIn" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "passesHead") (EVar "a")) (EApp (EVar "passesHead") (EVar "b"))))
(DFunDef false "passesHeadIn" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "anyList") (EVar "passesHead")) (EVar "ts")))
(DFunDef false "passesHeadIn" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "passesHead") (EVar "t")))
(DFunDef false "passesHeadIn" (PWild) (EVar "False"))
(DTypeSig false "kindHeadStart" (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "kindHeadStart" ((PVar "h")) (ETuple (EFieldAccess (EVar "h") "khKey") (EApp (EApp (EMethodRef "map") (EApp (EVar "optionOr") (EVar "KType"))) (EFieldAccess (EVar "h") "khDeclared"))))
(DTypeSig false "withPublicity" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "withPublicity" ((PCons (PCon "Some" (PVar "h")) (PVar "hs")) (PCons (PCon "Some" (PVar "e")) (PVar "es"))) (EBinOp "::" (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "h") "khPublic") (EVar "e"))) (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" ((PCons PWild (PVar "hs")) (PCons PWild (PVar "es"))) (EBinOp "::" (EVar "None") (EApp (EApp (EVar "withPublicity") (EVar "hs")) (EVar "es"))))
(DFunDef false "withPublicity" (PWild PWild) (EListLit))
(DTypeSig false "kindsFixpoint" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindHead"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind")))))))))))
(DFunDef false "kindsFixpoint" ((PVar "arrows") (PVar "others") (PVar "heads") (PVar "fuel0") (PVar "cur0")) (ELetGroup ((lgb "go" (clause ((PVar "fuel") (PVar "cur")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "tabNameIndex") (EBinOp "++" (EApp (EVar "somes") (EVar "cur")) (EVar "arrows")))) (DoLet false false (PVar "reads") (ERecordCreate "KindReads" ((fa "krSlots" (EApp (EVar "headKindsIn") (EVar "table"))) (fa "krHeads" (ELam ((PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EVar "table")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "headKindsIn") (EVar "others")) (EVar "o")) (EVar "n")))))) (fa "krIfaces" (ELam (PWild PWild) (EVar "None")))))) (DoLet false false (PVar "next") (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "kindHeadRound") (EVar "reads")))) (EVar "heads"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "fuel") (ELit (LInt 0))) (EApp (EApp (EVar "sameKindRows") (EVar "cur")) (EVar "next"))) (EVar "next") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "fuel") (ELit (LInt 1)))) (EVar "next")))))))) (EApp (EApp (EVar "go") (EVar "fuel0")) (EVar "cur0"))))
(DTypeSig false "kindHeadInfers" (TyFun (TyApp (TyCon "Option") (TyCon "KindHead")) (TyCon "Bool")))
(DFunDef false "kindHeadInfers" ((PCon "None")) (EVar "False"))
(DFunDef false "kindHeadInfers" ((PCon "Some" (PVar "h"))) (EApp (EApp (EVar "anyList") (EVar "isNone")) (EFieldAccess (EVar "h") "khDeclared")))
(DTypeSig false "kindHeadRound" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "kindHeadRound" ((PVar "reads") (PVar "h")) (EBlock (DoLet false false (PVar "evidence") (EIf (EApp (EApp (EVar "anyList") (EVar "isNone")) (EFieldAccess (EVar "h") "khDeclared")) (EApp (EApp (EVar "kindEvidence") (EVar "reads")) (EVar "h")) (EListLit))) (DoExpr (ETuple (EFieldAccess (EVar "h") "khKey") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "evidence")) (EFieldAccess (EVar "h") "khParams")) (EFieldAccess (EVar "h") "khDeclared"))))))
(DTypeSig false "kindEvidence" (TyFun (TyCon "KindReads") (TyFun (TyCon "KindHead") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "kindEvidence" ((PVar "reads") (PVar "h")) (EApp (EApp (EVar "filterList") (ELam ((PVar "e")) (EApp (EVar "kindHasArrow") (EApp (EVar "snd") (EVar "e"))))) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EApp (EApp (EVar "declaredPairs") (EFieldAccess (EVar "h") "khParams")) (EFieldAccess (EVar "h") "khDeclared"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "t")))) (EFieldAccess (EVar "h") "khUses")))))
(DTypeSig false "declaredPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))))))
(DFunDef false "declaredPairs" ((PCons (PVar "p") (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (ETuple (EVar "p") (EVar "k")) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds"))))
(DFunDef false "declaredPairs" ((PCons PWild (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EApp (EApp (EVar "declaredPairs") (EVar "ps")) (EVar "ds")))
(DFunDef false "declaredPairs" (PWild PWild) (EListLit))
(DTypeSig true "headKindsIn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "headKindsIn" ((PVar "index") (PVar "o") (PVar "n")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EMethodRef "index")) (EApp (EApp (EVar "tyTabKey") (EVar "o")) (EVar "n"))) (arm (PCon "Some" (PVar "kinds")) () (EApp (EVar "Some") (EVar "kinds"))) (arm (PCon "None") () (EApp (EApp (EVar "builtinParamKinds") (EVar "o")) (EVar "n")))))
(DTypeSig false "builtinParamKinds" (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "builtinParamKinds" ((PCon "OriginBuiltin") (PVar "n")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EListLit (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")))) (EApp (EVar "Some") (EListLit (EVar "KType"))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "tupleTagArity") (EVar "n")) (arm (PCon "Some" (PVar "k")) () (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "KType"))) (ERangeList (ELit (LInt 1)) (EVar "k") true)))) (arm (PCon "None") () (EApp (EVar "Some") (EListLit)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "builtinParamKinds" (PWild PWild) (EVar "None"))
(DTypeSig true "appliedKinds" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "TabKey") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind")))))))
(DFunDef false "appliedKinds" ((PVar "index") (PVar "key") (PVar "args")) (EMatch (EApp (EApp (EVar "tabNameLookup") (EMethodRef "index")) (EVar "key")) (arm (PCon "Some" (PVar "kinds")) ((GBool (EBinOp "<=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "kinds"))))) (EApp (EVar "Some") (EVar "kinds"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramKindsFrom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Kind"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Kind"))) (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons PWild (PVar "ps")) (PCons (PCon "Some" (PVar "k")) (PVar "ds"))) (EBinOp "::" (EVar "k") (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" ((PVar "ev") (PCons (PVar "p") (PVar "ps")) (PCons (PCon "None") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "optionOr") (EVar "KType")) (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EVar "ev"))) (EApp (EApp (EApp (EVar "paramKindsFrom") (EVar "ev")) (EVar "ps")) (EVar "ds"))))
(DFunDef false "paramKindsFrom" (PWild PWild PWild) (EListLit))
(DTypeSig false "sameKindRows" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyTuple (TyCon "TabKey") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyCon "Bool"))))
(DFunDef false "sameKindRows" ((PCons (PCon "Some" (PTuple PWild (PVar "a"))) (PVar "as2")) (PCons (PCon "Some" (PTuple PWild (PVar "b"))) (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindsEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs"))))
(DFunDef false "sameKindRows" ((PCons (PCon "None") (PVar "as2")) (PCons (PCon "None") (PVar "bs"))) (EApp (EApp (EVar "sameKindRows") (EVar "as2")) (EVar "bs")))
(DFunDef false "sameKindRows" ((PList) (PList)) (EVar "True"))
(DFunDef false "sameKindRows" (PWild PWild) (EVar "False"))
(DTypeSig true "kindsEq" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool"))))
(DFunDef false "kindsEq" ((PCons (PVar "a") (PVar "as2")) (PCons (PVar "b") (PVar "bs"))) (EBinOp "&&" (EApp (EApp (EVar "kindEq") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "kindsEq") (EVar "as2")) (EVar "bs"))))
(DFunDef false "kindsEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "kindsEq" (PWild PWild) (EVar "False"))
(DTypeSig true "anyKRow" (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyCon "Bool")))
(DFunDef false "anyKRow" ((PList)) (EVar "False"))
(DFunDef false "anyKRow" ((PCons (PCon "KRow") PWild)) (EVar "True"))
(DFunDef false "anyKRow" ((PCons PWild (PVar "rest"))) (EApp (EVar "anyKRow") (EVar "rest")))
(DTypeSig true "kindIsIndex" (TyFun (TyCon "Kind") (TyCon "Bool")))
(DFunDef false "kindIsIndex" ((POr (PCon "KRow") (PCon "KAuth" PWild PWild))) (EVar "True"))
(DFunDef false "kindIsIndex" ((POr (PCon "KType") (PCon "KArrow" PWild PWild))) (EVar "False"))
(DTypeSig true "declGradedScope" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "KindAnn"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScope" ((PVar "gctx") (PVar "ps0") (PVar "anns0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "p") (PVar "ps")) (PList)) (EApp (EApp (EVar "go") (EBinOp "::" (EVar "p") (EVar "ps"))) (EListLit (EVar "None")))) (clause ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "a") (PVar "anns"))) (EApp (EApp (EApp (EVar "declGradedScopeAdd") (EVar "p")) (EApp (EApp (EVar "declaredSlotKinds") (EVar "gctx")) (EVar "a"))) (EApp (EApp (EVar "go") (EVar "ps")) (EVar "anns")))))) (EApp (EApp (EVar "go") (EVar "ps0")) (EVar "anns0"))))
(DTypeSig false "declaredSlotKinds" (TyFun (TyCon "GraphCtx") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "declaredSlotKinds" ((PVar "gctx") (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b")))) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "declaredSlotKinds" ((PVar "_gctx") PWild) (EListLit))
(DTypeSig true "ifaceParamKindsDecl" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "KindReads") (TyFun (TyApp (TyCon "Option") (TyCon "KindAnn")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Super")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "gctx") PWild (PCon "Some" (PCon "KindArrow" (PVar "a") (PVar "b"))) PWild PWild PWild) (EApp (EApp (EVar "kindAnnSlots") (EVar "gctx")) (EApp (EApp (EVar "KindArrow") (EVar "a")) (EVar "b"))))
(DFunDef false "ifaceParamKindsDecl" ((PVar "_gctx") (PVar "reads") PWild (PVar "p") (PVar "supers") (PVar "methods")) (EBlock (DoLet false false (PVar "uses") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "superParamKinds") (EFieldAccess (EVar "reads") "krIfaces")) (EVar "p"))) (EVar "supers")) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "methodParamKind") (EVar "reads")) (EVar "p"))) (EVar "methods")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (EVar "kindHasArrow")) (EVar "uses")) (arm (PCons (PVar "k") (PVar "ks")) () (EApp (EVar "kindParams") (EApp (EApp (EApp (EMethodRef "fold") (EVar "kindJoin")) (EVar "k")) (EVar "ks")))) (arm (PList) () (EListLit))))))
(DTypeSig false "methodParamKind" (TyFun (TyCon "KindReads") (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "methodParamKind" ((PVar "reads") (PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "p")) (EApp (EApp (EApp (EVar "varKindsOf") (EVar "reads")) (EListLit)) (EListLit (ETuple (EApp (EVar "Some") (EVar "KType")) (EVar "mty"))))) (arm (PCon "Some" (PVar "k")) () (EListLit (EVar "k"))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superParamKinds" (TyFun (TyFun (TyCon "TyConOrigin") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Kind"))))) (TyFun (TyCon "String") (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "Kind"))))))
(DFunDef false "superParamKinds" ((PVar "ifaces") (PVar "p") (PRec "Super" ((rf "superHead" (PVar "n")) (rf "superParams" (PVar "ps")) (rf "superOrigin" (PVar "o"))) false)) (EMatch (EApp (EApp (EVar "ifaces") (EVar "o")) (EVar "n")) (arm (PCon "Some" (PVar "kinds")) () (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "pk")) (EBinOp "==" (EApp (EVar "fst") (EVar "pk")) (EVar "p")))) (EApp (EApp (EVar "zipL") (EVar "ps")) (EVar "kinds"))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "declGradedScopeAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Kind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Kind"))))))))
(DFunDef false "declGradedScopeAdd" ((PVar "p") (PVar "kinds") (PVar "rest")) (EIf (EApp (EApp (EVar "anyList") (EVar "kindIsIndex")) (EVar "kinds")) (EBinOp "::" (ETuple (EVar "p") (EVar "kinds")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "rest") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "ifaceParamKindsOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IfaceMethod")) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceParamKindsOf" ((PVar "p") (PVar "methods")) (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ifaceMethodVarApps") (EVar "p"))) (EVar "methods")) (arm (PList) () (EListLit)) (arm (PAs "apps" (PCons (PTuple (PVar "args0") PWild) PWild)) () (EApp (EApp (EVar "ifaceSlotKinds") (EApp (EVar "listLen") (EVar "args0"))) (EApp (EApp (EVar "filterList") (ELam ((PVar "a")) (EBinOp "==" (EApp (EVar "listLen") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "listLen") (EVar "args0"))))) (EVar "apps"))))))
(DTypeSig false "ifaceMethodVarApps" (TyFun (TyCon "String") (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "ifaceMethodVarApps" ((PVar "p") (PCon "IfaceMethod" PWild (PVar "mty") PWild PWild)) (EBlock (DoLet false false (PVar "tails") (EApp (EVar "dedup") (EApp (EVar "effTailNames") (EVar "mty")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "args")) (ETuple (EVar "args") (EVar "tails")))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "mty"))))))
(DTypeSig false "ifaceSlotKinds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "Kind")))))
(DFunDef false "ifaceSlotKinds" ((PVar "arity") (PVar "apps")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EIf (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "apps")) (EVar "KRow") (EVar "KType")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "anySlotIsRow" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyCon "String")))) (TyCon "Bool"))))
(DFunDef false "anySlotIsRow" (PWild (PList)) (EVar "False"))
(DFunDef false "anySlotIsRow" ((PVar "i") (PCons (PTuple (PVar "args") (PVar "tails")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "nthTy") (EVar "i")) (EVar "args")) (arm (PCon "Some" (PCon "TyVar" (PVar "n"))) () (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tails")) (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))) (arm PWild () (EApp (EApp (EVar "anySlotIsRow") (EVar "i")) (EVar "rest")))))
(DTypeSig false "varHeadApps" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty"))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyApp" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "sp") (EApp (EVar "tyAppSpine") (EApp (EApp (EVar "TyApp") (EVar "a")) (EVar "b")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "varHeadHere") (EVar "p")) (EApp (EVar "fst") (EVar "sp"))) (EApp (EVar "snd") (EVar "sp"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EApp (EVar "snd") (EVar "sp")))))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "a")) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "b"))))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "varHeadApps") (EVar "p"))) (EVar "ts")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyConstrained" PWild (PVar "t"))) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" ((PVar "p") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EVar "varHeadApps") (EVar "p")) (EVar "t")))
(DFunDef false "varHeadApps" (PWild (POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "varHeadHere" (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Ty")))))))
(DFunDef false "varHeadHere" ((PVar "p") (PCon "TyVar" (PVar "h")) (PVar "args")) (EIf (EBinOp "==" (EVar "h") (EVar "p")) (EListLit (EVar "args")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "varHeadHere" (PWild PWild PWild) (EListLit))
