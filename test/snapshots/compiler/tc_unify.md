# META
source_lines=359
stages=DESUGAR,MARK
# SOURCE
-- tc_unify: unification of two types: the one recursion over types, variables and pending
-- joins, with the variance guard of a data parameter and what a solved variable carries along
-- (its literals, its poison, the joins its shape settles).  Below it: variables and levels are
-- `tc_vars`', rows `tc_unify_rows`', authorities `tc_unify_authority`'s, the mismatch report
-- `tc_mismatch`'s.  Above it: `tc_joins`, `tc_unify_into` and `tc_deferred`.
--
-- Spec: HM-CORE section 3, section 4 (owed, #2555); EFFECTS section 6.6 to 6.8.
--
-- Placement: declarations are placed by R1-R6 of the Phase 4 module table,
-- compiler/ARCHITECTURE-PLAYBOOK.md section 6.
-- Closure rule: this module may not import `tc_joins`, `tc_unify_into`, `tc_deferred`,
-- `tc_scheme` or a module above them.

import types.tc_goals.{
  MethodInstantiationSubst(..), MethodTrackedInstantiation(..),
  ObligationSite(..), OblProjection(..), Predicate(..), Provenance(..),
  UObligation(..)
}
import types.tc_types.{
  DynCtx(..), PendingJoin(..), dynFor, ModuleCtx, ArgumentRead(..), PinWatch(..)
}
import types.tc_unify_rows.{unifyIndexRow, unifyRow}
import types.tc_slots.{
  CDeclared(..), CDeclaredPrefix(..), CSlot(..), PredicateSlotArgs(..)
}
import types.tc_mismatch.{typeMismatch}
import types.tc_decl_envs.{Polarity(..), Kind(..)}
import types.tc_slot_variance.{openSlotPolarities, SlotVariance(..), nextSlot}
import types.tc_state.{dynAtIfSome}
import types.tc_mono.{
  locSpanKey, hasHeadTycon, litLocList, monoUnboundIds, rootIdOf,
  spineHeadsClash, tconBuiltin, tyvarId
}
import types.tc_unify_authority.{unifyIndex, unifyQualifiers, wantAuthority}
import types.tc_held.{
  JoinContext(..), LitLocs(..), WholeLabelRead(..), AbsorptionEvent(..),
  HeldFieldRead(..), Windowed(..)
}
import types.tc_vars.{
  occursAdjust, reportClosedVariable, tyvarLevel, isPoisoned, poisonVars,
  freshVar, openRow
}
import types.effect_authority.{authDomainTop, isClosedLevel, authTop}
import types.effect_rows.{EffRow(..)}
import types.repr.{Mono(..), Tyvar(..), normalize}
import frontend.ast.{Loc(..), sameTyConHead}
import support.util.{filterList}
import list.{drop, partition}
import map as IdMap

-- Two types equated.  A qualifier is part of a type wherever it stands, so an
-- equation never drops one: a variable takes a qualified type verbatim, two
-- qualifiers must cover each other, and a qualified type equals a plain one only
-- where the qualifier admits the domain's top (a `Ref` holding `String @p` is
-- not the same cell as one holding any `String`).  An equation knows no value,
-- so it cannot forget a qualifier: whoever reads the plain side next would be
-- read at the qualified one.  Forgetting belongs to a directed flow, an argument
-- (`argumentInto`), a value bound to a type already met (`bindFrom`) or a join
-- of produced values.
--
-- `unify` is the call from outside every construct that sets a dynamic context;
-- the unification core takes the caller's `DynCtx` (`unifyIn`).
export
unify : ModuleCtx -> Mono -> Mono -> Unit
unify mctx a b = unifyIn (dynFor mctx) a b

export
unifyIn : DynCtx -> Mono -> Mono -> Unit
unifyIn dyn a b = unifyN dyn (normalize a) (normalize b)

unifyN : DynCtx -> Mono -> Mono -> Unit
unifyN dyn (TVar c1) (TVar c2) = unifyVars dyn c1 c2
unifyN dyn (TVar c) t = bindVar dyn c t
unifyN dyn t (TVar c) = bindVar dyn c t
-- The head comparison reads the tycon's identity: two modules' unrelated `T`s do not
-- unify (#1208, #1209), and the origin surviving a link does not depend on link
-- direction, so a key computed from the field is a function of the type.
-- `sameTyConHead` (`frontend/ast.mdk`) owns the absent-origin rule; read its
-- derivation before changing either side of this.
unifyN dyn (ta@(TCon a oa)) (tb@(TCon b ob)) =
  if sameTyConHead a oa b ob then () else typeMismatch dyn ta tb
-- A rigid variable equals itself alone.
unifyN dyn (TRigid a) (TRigid b) =
  if a == b then () else typeMismatch dyn (TRigid a) (TRigid b)
-- A rigid variable and a constructor can share a name, since both spell `__tupleN__`
-- (`Mono.TRigid`), so the two arms compare names: the catch-all would report a mismatch
-- whose sides render alike (`(,)` vs `(,)`).  The match is a forgery that DICT-SEMANTICS §8
-- I6.2(b) owes (#1110): a rigid variable is not the builtin tuple's head.
unifyN dyn (ta@(TCon a _)) (tb@(TRigid b)) =
  if a == b then () else typeMismatch dyn ta tb
unifyN dyn (ta@(TRigid a)) (tb@(TCon b _)) =
  if a == b then () else typeMismatch dyn ta tb
-- Two spines headed by different constructors mismatch as the two whole types
-- (`Option (List Int)` vs `List Int`, `(a, b)` vs `(a, b, c)`).  The `TApp`
-- arm below would report the bare heads and then pair arguments that do not
-- answer one another, a second mismatch between types the program never
-- related.  A variable-headed spine is no clash: `p a b` against a tuple
-- still flows through that arm.
unifyN dyn t1 t2
  | spineHeadsClash t1 t2 = typeMismatch dyn t1 t2
-- An effect row inside an argument whose slot is not covariant must be equal and not merely
-- compatible (`paramVarianceGuard`).
unifyN dyn (TApp a1 b1) (TApp a2 b2) =
  let slots = unifyHeads dyn a1 a2
  paramVarianceGuard dyn slots b1 b2
unifyN dyn (TFun a1 r1 b1) (TFun a2 r2 b2) =
  unifyIn dyn a1 a2
  unifyRow dyn r1 r2
  unifyIn dyn b1 b2
-- The row of an `Effect`-kinded argument is invariant, where an arrow's may differ in a
-- directed flow (`unifyIndexRow`).
unifyN dyn (TEff r1) (TEff r2) = unifyIndexRow dyn r1 r2
-- An `Authority`-kinded type-argument index is INVARIANT (§6.4): the two
-- authorities must cover each other, in both directions, whatever the flow.
unifyN dyn (TAuth qa) (TAuth qb) = unifyIndex dyn.dcModule qa qb
unifyN dyn (TQual a qa) (TQual b qb) =
  unifyQualifiers dyn.dcModule qa qb
  unifyIn dyn a b
unifyN dyn (TQual a qa) b =
  wantAuthority dyn.dcModule (authTop (authDomainTop qa)) qa
  unifyIn dyn a b
unifyN dyn a (TQual b qb) =
  wantAuthority dyn.dcModule (authTop (authDomainTop qb)) qb
  unifyIn dyn a b
unifyN dyn a b = typeMismatch dyn a b

-- [a1] and [a2], the applied parts of two spines whose heads do not clash, equated from
-- the head out.  The answer is the polarities still open above them
-- (`openSlotPolarities`), read once at the head after it is solved.
unifyHeads : DynCtx -> Mono -> Mono -> Option (List Polarity)
unifyHeads dyn a1 a2 = match (normalize a1, normalize a2)
  (TApp c1 d1, TApp c2 d2) =>
    let slots = unifyHeads dyn c1 c2
    paramVarianceGuard dyn slots d1 d2
    map (drop 1) slots
  (h1, h2) =>
    unifyN dyn h1 h2
    openSlotPolarities dyn.dcModule h1

-- A value of type [source] bound at type [target]: a declared parameter, a
-- match scrutinee, a call's result.  A variable takes the source verbatim,
-- qualifier included.  A target already shaped is met by its own qualifier
-- (`flowSides`), and the two types under the qualifiers are equated.
export
bindFrom : DynCtx -> Mono -> Mono -> Unit
bindFrom dyn target source =
  let (t, s) = flowSides dyn target source
  unifyIn dyn t s

-- What is left to equate once [source]'s top-level qualifier has met
-- [target]'s: a qualified source is within a qualified target, and an
-- unqualified target forgets it.  An unqualified source keeps both sides whole,
-- so the equation refuses it at a target that does not admit the domain's top.
export
flowSides : DynCtx -> Mono -> Mono -> (Mono, Mono)
flowSides dyn target source = match (normalize target, normalize source)
  (TQual t q, TQual s p) =>
    wantAuthority dyn.dcModule p q
    (t, s)
  (TVar _ | TQual _ _, _) => (target, source)
  (_, TQual s _) => (target, s)
  _ => (target, source)

-- Equates an argument of two applied types under the variance of its slot.
--
-- Two closed rows may differ where a value flows one way (`unifyInto`).  Inside a slot that is
-- not covariant they may not, in either direction:
--   * `box : Ref (Unit -> <> Unit)` given to `alias : Ref (Unit -> <Stdout> Unit)` lets
--     `alias := shout` write a closure that performs into the cell `box` reads as pure;
--   * `pureTaker : Taker (Unit -> Unit)` given to `wide : Taker (Unit -> <IO> Unit)`, where
--     `data Taker a = MkTaker (a -> Int)`, passes an effect through a function's domain.
-- So the argument is unified with `dcNonCovariant` set: `closedRowEqCheck` reports a
-- mismatch with the variance wording, and `unifyInto` holds the slot by equality.  An open
-- tail is still solved, since that instantiates a variable and interchanges no two types.
--
-- A contravariant narrowing (`Taker (Unit -> <IO> Unit)` where `Taker (Unit -> <> Unit)` is
-- declared) is safe and is refused as well: unification has no direction, and equality is the
-- one symmetric rule that is sound.  A covariant slot inside another is unified in the
-- context the outer one set, so it is held by equality too.
paramVarianceGuard : DynCtx -> Option (List Polarity) -> Mono -> Mono -> Unit
paramVarianceGuard dyn slots b1 b2 = match nextSlot slots
  SlotCovariant => unifyIn dyn b1 b2
  SlotFixed | SlotUnseen => unifyIn { dyn | dcNonCovariant = True } b1 b2

unifyVars : DynCtx -> Ref Tyvar -> Ref Tyvar -> Unit
unifyVars dyn c1 c2 =
  if tyvarId c1 == tyvarId c2 then () else bindVar dyn c1 (TVar c2)

export
bindVar : DynCtx -> Ref Tyvar -> Mono -> Unit
bindVar dyn cell t =
  let level = tyvarLevel cell
  dyn.dcModule.mcCells.occursCheckFailed := False
  if isClosedLevel level then
    reportClosedVariable dyn.dcModule (tyvarId cell) None
  occursAdjust dyn.dcModule (tyvarId cell) level t
  if dyn.dcModule.mcCells.occursCheckFailed.value then
    ()
  else
    propagatePoison dyn.dcModule cell t
    notePin dyn cell t
    let shaped = takeJoinsShapedBy dyn.dcModule cell t
    let root = tyvarId cell
    cell := Link t
    moveOpenLits dyn.dcModule root t
    settleShapedJoins dyn shaped

-- The literals typed by the variable [root] follow it to the one it was bound to.
-- Bound to a type they are no longer open.
moveOpenLits : ModuleCtx -> Int -> Mono -> Unit
moveOpenLits mctx root t = match IdMap.get root mctx.mcCells.numlitOpen.value
  None => ()
  Some lits =>
    let others = IdMap.delete root mctx.mcCells.numlitOpen.value
    let target = rootIdOf t
    mctx.mcCells.numlitOpen :=
      if target < 0 then others else IdMap.insertWith LitJoin target lits others

-- A recorded join whose result a unification is shaping is decided by that
-- use, as it was before joins were delayed: once the result has its shape,
-- every alternative flows into it, its rows by equality (EFFECTS-SEMANTICS
-- §6.8) and its qualifier within the result's.  Deciding it later would let the
-- use first relate a row the alternatives then share to a closed row, which a
-- caller-supplied row can meet only by equality.
-- Linking the result to another variable shapes nothing.  The common case, a
-- variable that is no recorded result, costs one lookup.  The join is settled in the
-- context of the unification that shaped it, under the construct it was
-- recorded for (`PendingJoin`).
takeJoinsShapedBy : ModuleCtx -> Ref Tyvar -> Mono -> List PendingJoin
takeJoinsShapedBy mctx cell t =
  let id = tyvarId cell
  let roots = mctx.mcCells.pendingJoinRoots.value
  if IdMap.has id roots then
    let others = IdMap.delete id roots
    match normalize t
      TVar other =>
        mctx.mcCells.pendingJoinRoots := IdMap.insert (tyvarId other) () others
        []
      _ =>
        mctx.mcCells.pendingJoinRoots := others
        let (hits, kept) =
          partition (joinResultIs id) mctx.mcCells.pendingJoinsRef.value
        mctx.mcCells.pendingJoinsRef := kept
        hits
  else
    []

joinResultIs : Int -> PendingJoin -> Bool
joinResultIs id pj = match normalize pj.pjResult
  TVar c => tyvarId c == id
  _ => False

export
settleShapedJoins : DynCtx -> List PendingJoin -> Unit
settleShapedJoins _dyn [] = ()
settleShapedJoins dyn shaped =
  fold
    (_ pj =>
      fold
        (_ (loc, value) => joinValueInto dyn pj.pjContext loc pj.pjResult value)
        ()
        pj.pjValues)
    ()
    shaped

-- A poisoned variable is one an earlier diagnostic already explained; whatever
-- it is bound to inherits that, so an obligation on a variable reached only
-- through the poisoned one (the result of applying it, a field of its shape)
-- is not reported as a second, unexplained error.
propagatePoison : ModuleCtx -> Ref Tyvar -> Mono -> Unit
propagatePoison mctx cell t =
  if isPoisoned mctx (tyvarId cell) then poisonVars mctx (monoUnboundIds t)

-- Follows a binding of a variable the enclosing method body must leave free
-- (`dcPins`).
notePin : DynCtx -> Ref Tyvar -> Mono -> Unit
notePin dyn cell t = match dyn.dcPins
  None => ()
  Some watch =>
    let namesAt id = map snd (filterList (v => fst v == id) watch.pwVars.value)
    match namesAt (tyvarId cell)
      [] => ()
      names =>
        let fixes =
          map
            (n => (n, dyn.dcModule.mcLoc))
            (match normalize t
              TVar other =>
                watch.pwVars :=
                  map (n => (tyvarId other, n)) names ++ watch.pwVars.value
                match (filterList
                  (n => not (elem n names))
                  (namesAt (tyvarId other)))
                  [] => []
                  met => names ++ met
              _ => names)
        watch.pwPins := watch.pwPins.value ++ fixes

-- Where one of the two types is a literal's open variable and the other has a head, notes
-- [kind] as what brought them together, for the wording of the literal's report.
export
noteNumlitCtx : ModuleCtx -> Mono -> Mono -> JoinContext -> Unit
noteNumlitCtx mctx a b kind =
  tagNumlitCtxIf mctx a b kind
  tagNumlitCtxIf mctx b a kind

-- Every literal of the variable is tagged and not one, so that the reports of a list whose
-- elements have two types read alike and fold into one.
tagNumlitCtxIf : ModuleCtx -> Mono -> Mono -> JoinContext -> Unit
tagNumlitCtxIf mctx v other kind
  | hasHeadTycon other = tagAllLitLocs mctx v kind
  | otherwise = ()

tagAllLitLocs : ModuleCtx -> Mono -> JoinContext -> Unit
tagAllLitLocs mctx v kind =
  match IdMap.get (rootIdOf v) mctx.mcCells.numlitOpen.value
    Some lits =>
      mctx.mcCells.numlitCtxTags :=
        fold
          (tags l => IdMap.insert (locSpanKey l) kind tags)
          mctx.mcCells.numlitCtxTags.value
          (litLocList lits)
    None => ()

-- The arrow a callee presents, introduced when its shape is still unknown.
export
calleeArrow : DynCtx -> Mono -> (Mono, EffRow, Mono)
calleeArrow dyn ft = match normalize ft
  TFun dom row res => (dom, row, res)
  _ =>
    let dom = freshVar dyn.dcModule ()
    let row = openRow dyn.dcModule ()
    let res = freshVar dyn.dcModule ()
    unifyIn dyn ft (TFun dom row res)
    (dom, row, res)

-- The type a `Ref` cell stores, read verbatim: the read is a directed flow out
-- of the cell, so a stored qualifier survives it.  A cell whose shape is still
-- unknown takes the `Ref` shape here.
export
refStored : DynCtx -> Mono -> Mono
refStored dyn t = match normalize t
  TApp (TCon "Ref" _) inner => inner
  _ =>
    let inner = freshVar dyn.dcModule ()
    unifyIn dyn t (TApp (tconBuiltin "Ref") inner)
    inner

-- One alternative of a join whose result a use has already shaped.
joinValueInto : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> Unit
joinValueInto outer context loc result value =
  bindFrom (joinDyn outer context loc result value) result value

export
joinDyn : DynCtx -> JoinContext -> Option Loc -> Mono -> Mono -> DynCtx
joinDyn outer context loc left right =
  let dyn = dynAtIfSome loc outer
  noteNumlitCtx dyn.dcModule left right context
  { dyn | dcJoin = Some context }
# DESUGAR
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "ObligationSite" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "Provenance" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "PendingJoin" true) (mem "dynFor" false) (mem "ModuleCtx" false) (mem "ArgumentRead" true) (mem "PinWatch" true))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "unifyIndexRow" false) (mem "unifyRow" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_mismatch") ((mem "typeMismatch" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "openSlotPolarities" false) (mem "SlotVariance" true) (mem "nextSlot" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locSpanKey" false) (mem "hasHeadTycon" false) (mem "litLocList" false) (mem "monoUnboundIds" false) (mem "rootIdOf" false) (mem "spineHeadsClash" false) (mem "tconBuiltin" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "unifyIndex" false) (mem "unifyQualifiers" false) (mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true) (mem "LitLocs" true) (mem "WholeLabelRead" true) (mem "AbsorptionEvent" true) (mem "HeldFieldRead" true) (mem "Windowed" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "occursAdjust" false) (mem "reportClosedVariable" false) (mem "tyvarLevel" false) (mem "isPoisoned" false) (mem "poisonVars" false) (mem "freshVar" false) (mem "openRow" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false) (mem "isClosedLevel" false) (mem "authTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "partition" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "unify" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unify" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig true "unifyIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyIn" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "normalize") (EVar "b"))))
(DTypeSig false "unifyN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c1")) (PCon "TVar" (PVar "c2"))) (EApp (EApp (EApp (EVar "unifyVars") (EVar "dyn")) (EVar "c1")) (EVar "c2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c")) (PVar "t")) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t") (PCon "TVar" (PVar "c"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") (PVar "oa"))) (PAs "tb" (PCon "TCon" (PVar "b") (PVar "ob")))) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TRigid" (PVar "a")) (PCon "TRigid" (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EApp (EVar "TRigid") (EVar "a"))) (EApp (EVar "TRigid") (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") PWild)) (PAs "tb" (PCon "TRigid" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TRigid" (PVar "a"))) (PAs "tb" (PCon "TCon" (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t1") (PVar "t2")) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "t1")) (EVar "t2")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "t1")) (EVar "t2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyRow") (EVar "dyn")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TAuth" (PVar "qa")) (PCon "TAuth" (PVar "qb"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyQualifiers") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qb")))) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")))
(DTypeSig false "unifyHeads" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "unifyHeads" ((PVar "dyn") (PVar "a1") (PVar "a2")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a1")) (EApp (EVar "normalize") (EVar "a2"))) (arm (PTuple (PCon "TApp" (PVar "c1") (PVar "d1")) (PCon "TApp" (PVar "c2") (PVar "d2"))) () (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "c1")) (EVar "c2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "d1")) (EVar "d2"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "drop") (ELit (LInt 1)))) (EVar "slots"))))) (arm (PTuple (PVar "h1") (PVar "h2")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EVar "h1")) (EVar "h2"))) (DoExpr (EApp (EApp (EVar "openSlotPolarities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "h1")))))))
(DTypeSig true "bindFrom" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "dyn") (PVar "target") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "t") (PVar "s")) (EApp (EApp (EApp (EVar "flowSides") (EVar "dyn")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "s")))))
(DTypeSig true "flowSides" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "flowSides" ((PVar "dyn") (PVar "target") (PVar "source")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "target")) (EApp (EVar "normalize") (EVar "source"))) (arm (PTuple (PCon "TQual" (PVar "t") (PVar "q")) (PCon "TQual" (PVar "s") (PVar "p"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "p")) (EVar "q"))) (DoExpr (ETuple (EVar "t") (EVar "s"))))) (arm (PTuple (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) PWild) () (ETuple (EVar "target") (EVar "source"))) (arm (PTuple PWild (PCon "TQual" (PVar "s") PWild)) () (ETuple (EVar "target") (EVar "s"))) (arm PWild () (ETuple (EVar "target") (EVar "source")))))
(DTypeSig false "paramVarianceGuard" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "paramVarianceGuard" ((PVar "dyn") (PVar "slots") (PVar "b1") (PVar "b2")) (EMatch (EApp (EVar "nextSlot") (EVar "slots")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EVar "unifyIn") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "b1")) (EVar "b2")))))
(DTypeSig false "unifyVars" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit")))))
(DFunDef false "unifyVars" ((PVar "dyn") (PVar "c1") (PVar "c2")) (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c1")) (EApp (EVar "tyvarId") (EVar "c2"))) (ELit LUnit) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c1")) (EApp (EVar "TVar") (EVar "c2")))))
(DTypeSig true "bindVar" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindVar" ((PVar "dyn") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "tyvarLevel") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "level")) (EVar "t"))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "propagatePoison") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "notePin") (EVar "dyn")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "shaped") (EApp (EApp (EApp (EVar "takeJoinsShapedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "root") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "t")))) (DoExpr (EApp (EApp (EApp (EVar "moveOpenLits") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "root")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EVar "shaped"))))))))
(DTypeSig false "moveOpenLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "moveOpenLits" ((PVar "mctx") (PVar "root") (PVar "t")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "lits")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value"))) (DoLet false false (PVar "target") (EApp (EVar "rootIdOf") (EVar "t"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen")) (EIf (EBinOp "<" (EVar "target") (ELit (LInt 0))) (EVar "others") (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (EVar "LitJoin")) (EVar "target")) (EVar "lits")) (EVar "others")))))))))
(DTypeSig false "takeJoinsShapedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "takeJoinsShapedBy" ((PVar "mctx") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")) (DoExpr (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "roots")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "roots"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "other"))) (ELit LUnit)) (EVar "others")))) (DoExpr (EListLit)))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EVar "others"))) (DoLet false false (PTuple (PVar "hits") (PVar "kept")) (EApp (EApp (EVar "partition") (EApp (EVar "joinResultIs") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EVar "hits"))))))) (EListLit)))))
(DTypeSig false "joinResultIs" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinResultIs" ((PVar "id") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig true "settleShapedJoins" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyCon "Unit"))))
(DFunDef false "settleShapedJoins" ((PVar "_dyn") (PList)) (ELit LUnit))
(DFunDef false "settleShapedJoins" ((PVar "dyn") (PVar "shaped")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "pj")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinValueInto") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EVar "loc")) (EFieldAccess (EVar "pj") "pjResult")) (EVar "value")))) (ELit LUnit)) (EFieldAccess (EVar "pj") "pjValues")))) (ELit LUnit)) (EVar "shaped")))
(DTypeSig false "propagatePoison" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "propagatePoison" ((PVar "mctx") (PVar "cell") (PVar "t")) (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "t"))) (ELit LUnit)))
(DTypeSig false "notePin" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "notePin" ((PVar "dyn") (PVar "cell") (PVar "t")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "watch")) () (EBlock (DoLet false true (PVar "namesAt") (ELam ((PVar "id")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EVar "id")))) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value"))))) (DoExpr (EMatch (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (ELit LUnit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "fixes") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwVars")) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "tyvarId") (EVar "other")) (EVar "n")))) (EVar "names")) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "n")) (EVar "names"))))) (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "other")))) (arm (PList) () (EListLit)) (arm (PVar "met") () (EBinOp "++" (EVar "names") (EVar "met"))))))) (arm PWild () (EVar "names"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EVar "fixes"))))))))))))
(DTypeSig true "noteNumlitCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "noteNumlitCtx" ((PVar "mctx") (PVar "a") (PVar "b") (PVar "kind")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "a")) (EVar "b")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "b")) (EVar "a")) (EVar "kind")))))
(DTypeSig false "tagNumlitCtxIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "tagNumlitCtxIf" ((PVar "mctx") (PVar "v") (PVar "other") (PVar "kind")) (EIf (EApp (EVar "hasHeadTycon") (EVar "other")) (EApp (EApp (EApp (EVar "tagAllLitLocs") (EVar "mctx")) (EVar "v")) (EVar "kind")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tagAllLitLocs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit")))))
(DFunDef false "tagAllLitLocs" ((PVar "mctx") (PVar "v") (PVar "kind")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "rootIdOf") (EVar "v"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "Some" (PVar "lits")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "tags") (PVar "l")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "locSpanKey") (EVar "l"))) (EVar "kind")) (EVar "tags")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")) (EApp (EVar "litLocList") (EVar "lits"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "calleeArrow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono")))))
(DFunDef false "calleeArrow" ((PVar "dyn") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (ETuple (EVar "dom") (EVar "row") (EVar "res"))) (arm PWild () (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "res")))) (DoExpr (ETuple (EVar "dom") (EVar "row") (EVar "res")))))))
(DTypeSig true "refStored" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "refStored" ((PVar "dyn") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PCon "TCon" (PLit (LString "Ref")) PWild) (PVar "inner")) () (EVar "inner")) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Ref")))) (EVar "inner")))) (DoExpr (EVar "inner"))))))
(DTypeSig false "joinValueInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueInto" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "result") (PVar "value")) (EApp (EApp (EApp (EVar "bindFrom") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "result")) (EVar "value"))) (EVar "result")) (EVar "value")))
(DTypeSig true "joinDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))))
(DFunDef false "joinDyn" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "left")) (EVar "right")) (EVar "context"))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "context"))))))))
# MARK
(DUse false (UseGroup ("types" "tc_goals") ((mem "MethodInstantiationSubst" true) (mem "MethodTrackedInstantiation" true) (mem "ObligationSite" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "Provenance" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DynCtx" true) (mem "PendingJoin" true) (mem "dynFor" false) (mem "ModuleCtx" false) (mem "ArgumentRead" true) (mem "PinWatch" true))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "unifyIndexRow" false) (mem "unifyRow" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "CSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_mismatch") ((mem "typeMismatch" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "Polarity" true) (mem "Kind" true))))
(DUse false (UseGroup ("types" "tc_slot_variance") ((mem "openSlotPolarities" false) (mem "SlotVariance" true) (mem "nextSlot" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "dynAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "locSpanKey" false) (mem "hasHeadTycon" false) (mem "litLocList" false) (mem "monoUnboundIds" false) (mem "rootIdOf" false) (mem "spineHeadsClash" false) (mem "tconBuiltin" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_unify_authority") ((mem "unifyIndex" false) (mem "unifyQualifiers" false) (mem "wantAuthority" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "JoinContext" true) (mem "LitLocs" true) (mem "WholeLabelRead" true) (mem "AbsorptionEvent" true) (mem "HeldFieldRead" true) (mem "Windowed" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "occursAdjust" false) (mem "reportClosedVariable" false) (mem "tyvarLevel" false) (mem "isPoisoned" false) (mem "poisonVars" false) (mem "freshVar" false) (mem "openRow" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authDomainTop" false) (mem "isClosedLevel" false) (mem "authTop" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "partition" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig true "unify" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unify" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyIn") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "a")) (EVar "b")))
(DTypeSig true "unifyIn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyIn" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EApp (EVar "normalize") (EVar "a"))) (EApp (EVar "normalize") (EVar "b"))))
(DTypeSig false "unifyN" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c1")) (PCon "TVar" (PVar "c2"))) (EApp (EApp (EApp (EVar "unifyVars") (EVar "dyn")) (EVar "c1")) (EVar "c2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TVar" (PVar "c")) (PVar "t")) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t") (PCon "TVar" (PVar "c"))) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c")) (EVar "t")))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") (PVar "oa"))) (PAs "tb" (PCon "TCon" (PVar "b") (PVar "ob")))) (EIf (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "a")) (EVar "oa")) (EVar "b")) (EVar "ob")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TRigid" (PVar "a")) (PCon "TRigid" (PVar "b"))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EApp (EVar "TRigid") (EVar "a"))) (EApp (EVar "TRigid") (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TCon" (PVar "a") PWild)) (PAs "tb" (PCon "TRigid" (PVar "b")))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PAs "ta" (PCon "TRigid" (PVar "a"))) (PAs "tb" (PCon "TCon" (PVar "b") PWild))) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit LUnit) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "ta")) (EVar "tb"))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "t1") (PVar "t2")) (EIf (EApp (EApp (EVar "spineHeadsClash") (EVar "t1")) (EVar "t2")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "t1")) (EVar "t2")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TApp" (PVar "a1") (PVar "b1")) (PCon "TApp" (PVar "a2") (PVar "b2"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TFun" (PVar "a1") (PVar "r1") (PVar "b1")) (PCon "TFun" (PVar "a2") (PVar "r2") (PVar "b2"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a1")) (EVar "a2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyRow") (EVar "dyn")) (EVar "r1")) (EVar "r2"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TEff" (PVar "r1")) (PCon "TEff" (PVar "r2"))) (EApp (EApp (EApp (EVar "unifyIndexRow") (EVar "dyn")) (EVar "r1")) (EVar "r2")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TAuth" (PVar "qa")) (PCon "TAuth" (PVar "qb"))) (EApp (EApp (EApp (EVar "unifyIndex") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb")))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyQualifiers") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "qa")) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PCon "TQual" (PVar "a") (PVar "qa")) (PVar "b")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qa")))) (EVar "qa"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PCon "TQual" (PVar "b") (PVar "qb"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "authTop") (EApp (EVar "authDomainTop") (EVar "qb")))) (EVar "qb"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "a")) (EVar "b")))))
(DFunDef false "unifyN" ((PVar "dyn") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "typeMismatch") (EVar "dyn")) (EVar "a")) (EVar "b")))
(DTypeSig false "unifyHeads" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity")))))))
(DFunDef false "unifyHeads" ((PVar "dyn") (PVar "a1") (PVar "a2")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "a1")) (EApp (EVar "normalize") (EVar "a2"))) (arm (PTuple (PCon "TApp" (PVar "c1") (PVar "d1")) (PCon "TApp" (PVar "c2") (PVar "d2"))) () (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "unifyHeads") (EVar "dyn")) (EVar "c1")) (EVar "c2"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "paramVarianceGuard") (EVar "dyn")) (EVar "slots")) (EVar "d1")) (EVar "d2"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (ELit (LInt 1)))) (EVar "slots"))))) (arm (PTuple (PVar "h1") (PVar "h2")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unifyN") (EVar "dyn")) (EVar "h1")) (EVar "h2"))) (DoExpr (EApp (EApp (EVar "openSlotPolarities") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "h1")))))))
(DTypeSig true "bindFrom" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindFrom" ((PVar "dyn") (PVar "target") (PVar "source")) (EBlock (DoLet false false (PTuple (PVar "t") (PVar "s")) (EApp (EApp (EApp (EVar "flowSides") (EVar "dyn")) (EVar "target")) (EVar "source"))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EVar "s")))))
(DTypeSig true "flowSides" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "Mono"))))))
(DFunDef false "flowSides" ((PVar "dyn") (PVar "target") (PVar "source")) (EMatch (ETuple (EApp (EVar "normalize") (EVar "target")) (EApp (EVar "normalize") (EVar "source"))) (arm (PTuple (PCon "TQual" (PVar "t") (PVar "q")) (PCon "TQual" (PVar "s") (PVar "p"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "wantAuthority") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "p")) (EVar "q"))) (DoExpr (ETuple (EVar "t") (EVar "s"))))) (arm (PTuple (POr (PCon "TVar" PWild) (PCon "TQual" PWild PWild)) PWild) () (ETuple (EVar "target") (EVar "source"))) (arm (PTuple PWild (PCon "TQual" (PVar "s") PWild)) () (ETuple (EVar "target") (EVar "s"))) (arm PWild () (ETuple (EVar "target") (EVar "source")))))
(DTypeSig false "paramVarianceGuard" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Polarity"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "paramVarianceGuard" ((PVar "dyn") (PVar "slots") (PVar "b1") (PVar "b2")) (EMatch (EApp (EVar "nextSlot") (EVar "slots")) (arm (PCon "SlotCovariant") () (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "b1")) (EVar "b2"))) (arm (POr (PCon "SlotFixed") (PCon "SlotUnseen")) () (EApp (EApp (EApp (EVar "unifyIn") (ERecordUpdate (EVar "dyn") ((fa "dcNonCovariant" (EVar "True"))))) (EVar "b1")) (EVar "b2")))))
(DTypeSig false "unifyVars" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit")))))
(DFunDef false "unifyVars" ((PVar "dyn") (PVar "c1") (PVar "c2")) (EIf (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c1")) (EApp (EVar "tyvarId") (EVar "c2"))) (ELit LUnit) (EApp (EApp (EApp (EVar "bindVar") (EVar "dyn")) (EVar "c1")) (EApp (EVar "TVar") (EVar "c2")))))
(DTypeSig true "bindVar" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "bindVar" ((PVar "dyn") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "level") (EApp (EVar "tyvarLevel") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed")) (EVar "False"))) (DoExpr (EIf (EApp (EVar "isClosedLevel") (EVar "level")) (EApp (EApp (EApp (EVar "reportClosedVariable") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "None")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EFieldAccess (EVar "dyn") "dcModule")) (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "level")) (EVar "t"))) (DoExpr (EIf (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcCells") "occursCheckFailed") "value") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "propagatePoison") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "notePin") (EVar "dyn")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "shaped") (EApp (EApp (EApp (EVar "takeJoinsShapedBy") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "cell")) (EVar "t"))) (DoLet false false (PVar "root") (EApp (EVar "tyvarId") (EVar "cell"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EVar "Link") (EVar "t")))) (DoExpr (EApp (EApp (EApp (EVar "moveOpenLits") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "root")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "settleShapedJoins") (EVar "dyn")) (EVar "shaped"))))))))
(DTypeSig false "moveOpenLits" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "moveOpenLits" ((PVar "mctx") (PVar "root") (PVar "t")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "lits")) () (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "root")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value"))) (DoLet false false (PVar "target") (EApp (EVar "rootIdOf") (EVar "t"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen")) (EIf (EBinOp "<" (EVar "target") (ELit (LInt 0))) (EVar "others") (EApp (EApp (EApp (EApp (EVar "IdMap.insertWith") (EVar "LitJoin")) (EVar "target")) (EVar "lits")) (EVar "others")))))))))
(DTypeSig false "takeJoinsShapedBy" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "PendingJoin"))))))
(DFunDef false "takeJoinsShapedBy" ((PVar "mctx") (PVar "cell") (PVar "t")) (EBlock (DoLet false false (PVar "id") (EApp (EVar "tyvarId") (EVar "cell"))) (DoLet false false (PVar "roots") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots") "value")) (DoExpr (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "roots")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "IdMap.delete") (EVar "id")) (EVar "roots"))) (DoExpr (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "other"))) (ELit LUnit)) (EVar "others")))) (DoExpr (EListLit)))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinRoots")) (EVar "others"))) (DoLet false false (PTuple (PVar "hits") (PVar "kept")) (EApp (EApp (EVar "partition") (EApp (EVar "joinResultIs") (EVar "id"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef") "value"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "pendingJoinsRef")) (EVar "kept"))) (DoExpr (EVar "hits"))))))) (EListLit)))))
(DTypeSig false "joinResultIs" (TyFun (TyCon "Int") (TyFun (TyCon "PendingJoin") (TyCon "Bool"))))
(DFunDef false "joinResultIs" ((PVar "id") (PVar "pj")) (EMatch (EApp (EVar "normalize") (EFieldAccess (EVar "pj") "pjResult")) (arm (PCon "TVar" (PVar "c")) () (EBinOp "==" (EApp (EVar "tyvarId") (EVar "c")) (EVar "id"))) (arm PWild () (EVar "False"))))
(DTypeSig true "settleShapedJoins" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "List") (TyCon "PendingJoin")) (TyCon "Unit"))))
(DFunDef false "settleShapedJoins" ((PVar "_dyn") (PList)) (ELit LUnit))
(DFunDef false "settleShapedJoins" ((PVar "dyn") (PVar "shaped")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "pj")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PTuple (PVar "loc") (PVar "value"))) (EApp (EApp (EApp (EApp (EApp (EVar "joinValueInto") (EVar "dyn")) (EFieldAccess (EVar "pj") "pjContext")) (EVar "loc")) (EFieldAccess (EVar "pj") "pjResult")) (EVar "value")))) (ELit LUnit)) (EFieldAccess (EVar "pj") "pjValues")))) (ELit LUnit)) (EVar "shaped")))
(DTypeSig false "propagatePoison" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "propagatePoison" ((PVar "mctx") (PVar "cell") (PVar "t")) (EIf (EApp (EApp (EVar "isPoisoned") (EVar "mctx")) (EApp (EVar "tyvarId") (EVar "cell"))) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EApp (EVar "monoUnboundIds") (EVar "t"))) (ELit LUnit)))
(DTypeSig false "notePin" (TyFun (TyCon "DynCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "notePin" ((PVar "dyn") (PVar "cell") (PVar "t")) (EMatch (EFieldAccess (EVar "dyn") "dcPins") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "watch")) () (EBlock (DoLet false true (PVar "namesAt") (ELam ((PVar "id")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "filterList") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "fst") (EVar "v")) (EVar "id")))) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value"))))) (DoExpr (EMatch (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "cell"))) (arm (PList) () (ELit LUnit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "fixes") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EFieldAccess (EFieldAccess (EVar "dyn") "dcModule") "mcLoc")))) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "other")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwVars")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "tyvarId") (EVar "other")) (EVar "n")))) (EVar "names")) (EFieldAccess (EFieldAccess (EVar "watch") "pwVars") "value")))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "n")) (EVar "names"))))) (EApp (EVar "namesAt") (EApp (EVar "tyvarId") (EVar "other")))) (arm (PList) () (EListLit)) (arm (PVar "met") () (EBinOp "++" (EVar "names") (EVar "met"))))))) (arm PWild () (EVar "names"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "watch") "pwPins")) (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "watch") "pwPins") "value") (EVar "fixes"))))))))))))
(DTypeSig true "noteNumlitCtx" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "noteNumlitCtx" ((PVar "mctx") (PVar "a") (PVar "b") (PVar "kind")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "a")) (EVar "b")) (EVar "kind"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "tagNumlitCtxIf") (EVar "mctx")) (EVar "b")) (EVar "a")) (EVar "kind")))))
(DTypeSig false "tagNumlitCtxIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit"))))))
(DFunDef false "tagNumlitCtxIf" ((PVar "mctx") (PVar "v") (PVar "other") (PVar "kind")) (EIf (EApp (EVar "hasHeadTycon") (EVar "other")) (EApp (EApp (EApp (EVar "tagAllLitLocs") (EVar "mctx")) (EVar "v")) (EVar "kind")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "tagAllLitLocs" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "JoinContext") (TyCon "Unit")))))
(DFunDef false "tagAllLitLocs" ((PVar "mctx") (PVar "v") (PVar "kind")) (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "rootIdOf") (EVar "v"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitOpen") "value")) (arm (PCon "Some" (PVar "lits")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "tags") (PVar "l")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "locSpanKey") (EVar "l"))) (EVar "kind")) (EVar "tags")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "numlitCtxTags") "value")) (EApp (EVar "litLocList") (EVar "lits"))))) (arm (PCon "None") () (ELit LUnit))))
(DTypeSig true "calleeArrow" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyTuple (TyCon "Mono") (TyCon "EffRow") (TyCon "Mono")))))
(DFunDef false "calleeArrow" ((PVar "dyn") (PVar "ft")) (EMatch (EApp (EVar "normalize") (EVar "ft")) (arm (PCon "TFun" (PVar "dom") (PVar "row") (PVar "res")) () (ETuple (EVar "dom") (EVar "row") (EVar "res"))) (arm PWild () (EBlock (DoLet false false (PVar "dom") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "row") (EApp (EApp (EVar "openRow") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoLet false false (PVar "res") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "ft")) (EApp (EApp (EApp (EVar "TFun") (EVar "dom")) (EVar "row")) (EVar "res")))) (DoExpr (ETuple (EVar "dom") (EVar "row") (EVar "res")))))))
(DTypeSig true "refStored" (TyFun (TyCon "DynCtx") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "refStored" ((PVar "dyn") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PCon "TCon" (PLit (LString "Ref")) PWild) (PVar "inner")) () (EVar "inner")) (arm PWild () (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "freshVar") (EFieldAccess (EVar "dyn") "dcModule")) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "unifyIn") (EVar "dyn")) (EVar "t")) (EApp (EApp (EVar "TApp") (EApp (EVar "tconBuiltin") (ELit (LString "Ref")))) (EVar "inner")))) (DoExpr (EVar "inner"))))))
(DTypeSig false "joinValueInto" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "joinValueInto" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "result") (PVar "value")) (EApp (EApp (EApp (EVar "bindFrom") (EApp (EApp (EApp (EApp (EApp (EVar "joinDyn") (EVar "outer")) (EVar "context")) (EVar "loc")) (EVar "result")) (EVar "value"))) (EVar "result")) (EVar "value")))
(DTypeSig true "joinDyn" (TyFun (TyCon "DynCtx") (TyFun (TyCon "JoinContext") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "DynCtx")))))))
(DFunDef false "joinDyn" ((PVar "outer") (PVar "context") (PVar "loc") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "dyn") (EApp (EApp (EVar "dynAtIfSome") (EVar "loc")) (EVar "outer"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteNumlitCtx") (EFieldAccess (EVar "dyn") "dcModule")) (EVar "left")) (EVar "right")) (EVar "context"))) (DoExpr (ERecordUpdate (EVar "dyn") ((fa "dcJoin" (EApp (EVar "Some") (EVar "context"))))))))
