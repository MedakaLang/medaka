# META
source_lines=220
stages=DESUGAR,MARK
# SOURCE
-- tc_walks: what a walk from a goal to the evidence for it carries and answers: the kinds of
-- entailment, the walk along an instance's `requires`, the memo of discharged goals, and the
-- verdicts of a goal no instance or given determines.  Data only: the walks are
-- `tc_solve_entail`, `tc_solve` and `tc_solve_check`.
--
-- Closure rule: `tc_decl_envs` and `tc_slots` are the only `tc_*` modules this may import.

import types.tc_slots.{GivenEntry(..)}
import types.tc_decl_envs.{ImplRow(..)}
import frontend.ast.{Route(..), Loc(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import support.ordmap.{OrdMap}
import types.effect_authority.{Authority(..)}
import types.evidence.{ScopeId(..)}
import types.evidence_complete.{Inner(..)}
import types.solver_contract.{ClassPredicate(..)}

-- DICT-SEMANTICS §3 W2: the one termination measure every `requires` walk shares.  A
-- walk is the path from its seed to the goal being resolved, innermost first, each goal
-- with its `monoSizes`, and the non-shrinking steps it may still take.  A step to a goal
-- strictly smaller than its parent is free; any other step spends one unit; a goal
-- equal to one already on the path is a cycle.  Between two spending steps the size
-- strictly decreases, and the spending steps are bounded, so every walk is finite.  The
-- path is a value passed down one walk, never shared between walks.  The walk's
-- `WalkMemo` is the one part every branch of the walk shares.
public export data ReqWalk =
  ReqWalk (List (IfaceRef, List Mono, Int)) Int WalkMemo

-- Where the counters that number type variables, and effect and authority variables,
-- stood at some point: what is numbered from there on was minted since.
public export data MintMarks = MintMarks { mmTyvars : Int, mmEffvars : Int }

-- The goals one walk has already followed, so a goal its `requires` reach along
-- many paths (`Tag (Wrap a) requires Tag a, Tag2 a` and its twin) is followed once
-- per walk rather than once per path (#1924).  It is allocated where a walk starts
-- (`reqWalkStart`, `reqWalkSeed`) and lives only as long as that walk.
--
-- A walk that unifies an instance's head with an open goal mints a variable for each
-- part of the head the goal does not fix, afresh on every path.  Nothing binds one while
-- the walk runs, so two goals that differ only in the variables minted since the walk
-- started ([wmMarks]) are judged alike, have the same goals below them and the same routes: the judged,
-- followed and route tables hold one entry for both (`walkGoalRenamed`, `routeWalkRecorded`).
--
-- An entry is keyed on the whole goal (`sameIfaceDecl` and `monoVecSameGiven`, in a
-- bucket named by `enteredGoalKey`) and on the fuel left after entering it.  What a walk does below
-- a goal depends on that goal, that fuel and its path, and the path only decides
-- cycles.  A recorded subtree cannot hide one: a goal X on a later path that the
-- subtree below G reaches also reaches G, so the first walk below G, with G on its
-- path, met G again and reported a cycle.  A subtree that raised an error is recorded
-- like any other: every error of a walk is reported at the walk's one site, so judging
-- the goal again could only repeat it.  The routes of a rejected program are never
-- emitted, so the route walk records what it built below a goal that was cut as well.
--
-- A walk whose fuel ran out is over (`wmStopped`): each step it takes after that is
-- `ReqStopped`.  A context that keeps growing its goal reaches a new goal at every
-- step, so no record of the goals already judged bounds its branches.
--
-- A solving walk (`residualPredsOf`, `goalResiduals`, superContextLeaves)
-- records the residuals below a goal (`wmSolved`).  Each such walk is run by one
-- function whose other arguments are fixed for the walk, so the goal and the fuel are
-- the whole key.  It records only a subtree whose residuals hold no type or effect
-- variable minted while solving it (`solvedReusably`), so a hit returns exactly what
-- solving again would.  The
-- prerequisite walk (`nestedRequireGoals`) records the goals it has followed
-- (`wmFollowed`).
public export data WalkMemo = WalkMemo {
  wmMarks : MintMarks,
  wmRoutes : Ref (OrdMap (List RouteWalkEntry)),
  wmJudged : Ref (OrdMap (List (IfaceRef, List Mono))),
  wmSolved : Ref (OrdMap (List SolvedGoalEntry)),
  wmFollowed : Ref (OrdMap (List (IfaceRef, List Mono))),
  wmStopped : Ref Bool,
}

-- The residuals a solving walk left below one goal, deduplicated (`dedupWalkGoals`).
public export data SolvedGoalEntry = SolvedGoalEntry {
  sgeIface : IfaceRef,
  sgeGoals : List Mono,
  sgeResiduals : List (IfaceRef, List Mono),
}

-- The routes the route walk built below one goal, with everything they were built
-- from: the prerequisites of the goal's selected instance [rweRow], or, where there is
-- none, the one dictionary of the goal as a super.
public export data RouteWalkEntry = RouteWalkEntry {
  rweIface : IfaceRef,
  rweGoals : List Mono,
  rweRow : Option ImplRow,
  rweScope : ScopeId,
  rweRoutes : List Route,
  -- what building [rweRoutes] noted below a destination's top level, replayed on a hit
  rweInner : Inner,
}

-- What entering a goal gives a walk.  A cycle carries the goal whose `requires` posed
-- the repeat and the repeated goal; running out of fuel carries the goal reached, and
-- every step the walk takes after that is stopped.
public export data ReqStep =
  | ReqOn ReqWalk
  | ReqCycle IfaceRef (List Mono) IfaceRef (List Mono)
  | ReqDeep IfaceRef (List Mono)
  | ReqStopped

-- One admitted declaration's answer at an occurrence, or the whole admitted set's:
-- the instance it selects (with the declaration and the parameter vector it was
-- selected at), no instance, or no answer.  A declaration has no answer when the
-- occurrence's type does not instantiate its own declared type (inference typed the
-- occurrence against one declaration of the set, chosen by scope order, so a
-- mismatch says which declaration came first, not which one is meant), when its
-- receiver has no head (rigid, or still ungrounded at quiescence), or when it has no
-- method row here; the set has none when two or more declarations select or any one
-- has no answer, since the declarations have then not been shown to agree
-- (SHADOW-SEMANTICS S2-DECL (d), (e)).  A set whose one selecting declaration
-- cannot be routed at the occurrence is unroutable (`routableSelection`).
public export data AdmittedAnswer =
  | Selects IfaceRef ImplRow (List Mono)
  | SelectsNothing
  | Undecided
  | Unroutable IfaceRef

public export data MethodTemplateGivenResult =
  | MethodTemplateGivenNone
  | MethodTemplateGivenOne GivenEntry
  | MethodTemplateGivenMany

-- Caller-supplied policy for the UNDETERMINED arm of routeOf (the constraint var is
-- pinned by NEITHER an argument nor the result).  KeepNone (the nested element-dict
-- recursion) keeps the existing RNone; CountImpls iface (a TOP-LEVEL
-- constrained-call site) routes by the instances of [iface] the goal can still reach
-- (`routeUndeterminedTop`).  A VARIANT (not a
-- callback) so a nested element-position caller STRUCTURALLY cannot
-- raise T-AMBIGUOUS-INSTANCE — the type forbids it, so a blanket RNone→RKey can never
-- corrupt element-dict routing (the fear the three variants were "kept SEPARATE" for).
-- CommitSuper (a dictionary's super segment, `superRouteAt`) commits the instance the
-- checker's super judgment selects for the goal (`committedSuperRoute`).
-- lint-disable-next-line rule-clone-type
public export data Undetermined = KeepNone | CountImpls IfaceRef | CommitSuper

-- What a goal of the entailment core (`entail`) is posed for.  Each kind takes the same three
-- steps: a given that states the goal, else the selected instance, else a fallback.  The
-- answer is a primary route and the routes of the instance's own requirements.
--   * the given: a return-position method's is an `RDictFwd`, every other an `RDict`.
--   * the instance: a method occurrence keeps the requirements' routes apart, for the cell
--     its node has for them; a nested or top-level constrained call and an operator pack
--     them into the primary `RKey`.
--   * the fallback: `RNone`, or for a constrained call what its `Undetermined` says.
public export data EntailKind =
  -- return-position method site: the method's full (un-stripped) mono (for
  -- ifaceParamMonos), and whether the method is return-position.
  | EKReturn Mono Bool
  -- Numeric return sites carry the producer's fixed class predicate.  The method
  -- name remains separate because the route-word collision ABI is method-keyed.
  | EKNumReturn ClassPredicate Mono Bool (Option Loc)
  -- nested-element / top-level constrained call: iface, undetermined policy, and the
  -- `requires` walk that reached this goal (`ReqWalk`, the shared measure; `reqWalkStart`
  -- at a seed site).  See `argImplRequiresRoutesForRow`.
  -- The predicate's goal args PAST arg 0.  Arg 0 stays in `entail`'s
  -- own [m] (it keys assum and supplies the head tag), so this field holds only the
  -- TAIL — storing the whole vector would duplicate arg 0 and let the two copies
  -- drift.  `[]` at every caller with no vector to offer, which is the singleton.
  -- Same pattern as EKReturn/EKArg carrying the fullMono only THEY need.
  | EKNestedTop IfaceRef Undetermined ReqWalk (List Mono)
  -- Arg-position stamp (resolveArgStamp).  assum →
  -- RDict (never RDictFwd; arg-position); inst = same canonical
  -- RKey primary as EKReturn but element routes via argImplDictRoutes keyed on
  -- the (default-reduced) method; fallback = RNone (the load-bearing do-nothing arm).
  -- #609: also carries the method's full occurrence mono, so this kind can recover
  -- the interface's whole param vector (ifaceParamMonos) exactly as EKReturn does.
  -- Without it the arm could only ever see arg 0, and the arg-position leg is the
  -- one an ordinary `ix 1 'x'` call takes.  The list is the site's `SKArg`
  -- omitted-typaram variables (`occurrenceParamMonos`).
  | EKArg Mono (List (String, Mono))
  -- Operator site (resolveOpSite), with whether it is binary.  Its goal is the operator's
  -- built-in class at the operand's type.  inst = stampOpRouteVal (builtin head → RNone, else RKey with reqs PACKED in — no
  -- separate implRef); fallback = RNone.  Both do-nothing arms preserved by the adapter's
  -- RNone guard (op-site refs are always Ref RNone-seeded — parser/desugar).
  | EKOp Bool
  -- Arithmetic operator site with the producer's exact prelude Num predicate.
  -- Selection and assumption lookup use this identity and its complete args;
  -- the method name remains separate for the route-word ABI.
  | EKPredicateOp Bool ClassPredicate

-- What an undetermined goal's counted candidates decide (DICT-SEMANTICS §3, §4.2
-- OD3).  None leaves the goal no instance.  One is the instance.  So is one that
-- matches the goal as it stands and is ⊑ every other candidate: min⊑ selects it,
-- and no binding of the goal's variables can make another instance more specific.
-- Anything else is ambiguous.
public export data GoalReach = ReachNone | ReachOne ImplRow | ReachMany

-- A super goal a goal's construction builds, entered on the walk that reached the goal.
public export data SuperGoalEntry = SuperGoalEntry {
  sgWalk : ReqWalk,
  sgIface : IfaceRef,
  sgArgs : List Mono,
}

-- What an instance head settles for the goal it was selected for.  [HeadHolds]
-- carries the head's variables as the goal gives them, type and row variables
-- alike.  [HeadRowsDiffer] is a head that has the goal's shape and writes
-- another effect row.
public export data HeadScope =
  | HeadHolds (List (String, Mono))
  | HeadShapeDiffers
  | HeadRowsDiffer

-- What a walk over a selected instance is for.  [JudgesHead] is the checker's
-- walk: every row and authority of its goal is settled, so it holds the
-- instance to them and reports a difference.  [ReadsHead] is a walk run for a
-- residual (a binder's context, an impl head's): the goal's rows are the
-- binder's still, to be quantified or solved, so it reads the instance's
-- prerequisites under the shape match and leaves the verdict to the checker.
public export data HeadUse = JudgesHead | ReadsHead

-- What a goal's qualifiers owe the type its evidence was built at, one per
-- position where either side is qualified.  [QualifierTop] is a qualifier
-- facing an unqualified type, which is the type at its domain's top;
-- [QualifierSame] is two qualifiers at one position.
public export data QualifierDebt =
  | QualifierTop Authority
  | QualifierSame Authority Authority
# DESUGAR
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DData Public "ReqWalk" () ((variant "ReqWalk" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int"))) (TyCon "Int") (TyCon "WalkMemo")))) ())
(DData Public "MintMarks" () ((variant "MintMarks" (ConNamed (field "mmTyvars" (TyCon "Int")) (field "mmEffvars" (TyCon "Int"))))) ())
(DData Public "WalkMemo" () ((variant "WalkMemo" (ConNamed (field "wmMarks" (TyCon "MintMarks")) (field "wmRoutes" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RouteWalkEntry"))))) (field "wmJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmSolved" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SolvedGoalEntry"))))) (field "wmFollowed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmStopped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "SolvedGoalEntry" () ((variant "SolvedGoalEntry" (ConNamed (field "sgeIface" (TyCon "IfaceRef")) (field "sgeGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sgeResiduals" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))) ())
(DData Public "RouteWalkEntry" () ((variant "RouteWalkEntry" (ConNamed (field "rweIface" (TyCon "IfaceRef")) (field "rweGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "rweRow" (TyApp (TyCon "Option") (TyCon "ImplRow"))) (field "rweScope" (TyCon "ScopeId")) (field "rweRoutes" (TyApp (TyCon "List") (TyCon "Route"))) (field "rweInner" (TyCon "Inner"))))) ())
(DData Public "ReqStep" () ((variant "ReqOn" (ConPos (TyCon "ReqWalk"))) (variant "ReqCycle" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqDeep" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqStopped" (ConPos))) ())
(DData Public "AdmittedAnswer" () ((variant "Selects" (ConPos (TyCon "IfaceRef") (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "SelectsNothing" (ConPos)) (variant "Undecided" (ConPos)) (variant "Unroutable" (ConPos (TyCon "IfaceRef")))) ())
(DData Public "MethodTemplateGivenResult" () ((variant "MethodTemplateGivenNone" (ConPos)) (variant "MethodTemplateGivenOne" (ConPos (TyCon "GivenEntry"))) (variant "MethodTemplateGivenMany" (ConPos))) ())
(DData Public "Undetermined" () ((variant "KeepNone" (ConPos)) (variant "CountImpls" (ConPos (TyCon "IfaceRef"))) (variant "CommitSuper" (ConPos))) ())
(DData Public "EntailKind" () ((variant "EKReturn" (ConPos (TyCon "Mono") (TyCon "Bool"))) (variant "EKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EKNestedTop" (ConPos (TyCon "IfaceRef") (TyCon "Undetermined") (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "EKArg" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "EKOp" (ConPos (TyCon "Bool"))) (variant "EKPredicateOp" (ConPos (TyCon "Bool") (TyCon "ClassPredicate")))) ())
(DData Public "GoalReach" () ((variant "ReachNone" (ConPos)) (variant "ReachOne" (ConPos (TyCon "ImplRow"))) (variant "ReachMany" (ConPos))) ())
(DData Public "SuperGoalEntry" () ((variant "SuperGoalEntry" (ConNamed (field "sgWalk" (TyCon "ReqWalk")) (field "sgIface" (TyCon "IfaceRef")) (field "sgArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "HeadScope" () ((variant "HeadHolds" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "HeadShapeDiffers" (ConPos)) (variant "HeadRowsDiffer" (ConPos))) ())
(DData Public "HeadUse" () ((variant "JudgesHead" (ConPos)) (variant "ReadsHead" (ConPos))) ())
(DData Public "QualifierDebt" () ((variant "QualifierTop" (ConPos (TyCon "Authority"))) (variant "QualifierSame" (ConPos (TyCon "Authority") (TyCon "Authority")))) ())
# MARK
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "evidence_complete") ((mem "Inner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DData Public "ReqWalk" () ((variant "ReqWalk" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Int"))) (TyCon "Int") (TyCon "WalkMemo")))) ())
(DData Public "MintMarks" () ((variant "MintMarks" (ConNamed (field "mmTyvars" (TyCon "Int")) (field "mmEffvars" (TyCon "Int"))))) ())
(DData Public "WalkMemo" () ((variant "WalkMemo" (ConNamed (field "wmMarks" (TyCon "MintMarks")) (field "wmRoutes" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "RouteWalkEntry"))))) (field "wmJudged" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmSolved" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SolvedGoalEntry"))))) (field "wmFollowed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))))) (field "wmStopped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DData Public "SolvedGoalEntry" () ((variant "SolvedGoalEntry" (ConNamed (field "sgeIface" (TyCon "IfaceRef")) (field "sgeGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "sgeResiduals" (TyApp (TyCon "List") (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))))))) ())
(DData Public "RouteWalkEntry" () ((variant "RouteWalkEntry" (ConNamed (field "rweIface" (TyCon "IfaceRef")) (field "rweGoals" (TyApp (TyCon "List") (TyCon "Mono"))) (field "rweRow" (TyApp (TyCon "Option") (TyCon "ImplRow"))) (field "rweScope" (TyCon "ScopeId")) (field "rweRoutes" (TyApp (TyCon "List") (TyCon "Route"))) (field "rweInner" (TyCon "Inner"))))) ())
(DData Public "ReqStep" () ((variant "ReqOn" (ConPos (TyCon "ReqWalk"))) (variant "ReqCycle" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqDeep" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "ReqStopped" (ConPos))) ())
(DData Public "AdmittedAnswer" () ((variant "Selects" (ConPos (TyCon "IfaceRef") (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "SelectsNothing" (ConPos)) (variant "Undecided" (ConPos)) (variant "Unroutable" (ConPos (TyCon "IfaceRef")))) ())
(DData Public "MethodTemplateGivenResult" () ((variant "MethodTemplateGivenNone" (ConPos)) (variant "MethodTemplateGivenOne" (ConPos (TyCon "GivenEntry"))) (variant "MethodTemplateGivenMany" (ConPos))) ())
(DData Public "Undetermined" () ((variant "KeepNone" (ConPos)) (variant "CountImpls" (ConPos (TyCon "IfaceRef"))) (variant "CommitSuper" (ConPos))) ())
(DData Public "EntailKind" () ((variant "EKReturn" (ConPos (TyCon "Mono") (TyCon "Bool"))) (variant "EKNumReturn" (ConPos (TyCon "ClassPredicate") (TyCon "Mono") (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "EKNestedTop" (ConPos (TyCon "IfaceRef") (TyCon "Undetermined") (TyCon "ReqWalk") (TyApp (TyCon "List") (TyCon "Mono")))) (variant "EKArg" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "EKOp" (ConPos (TyCon "Bool"))) (variant "EKPredicateOp" (ConPos (TyCon "Bool") (TyCon "ClassPredicate")))) ())
(DData Public "GoalReach" () ((variant "ReachNone" (ConPos)) (variant "ReachOne" (ConPos (TyCon "ImplRow"))) (variant "ReachMany" (ConPos))) ())
(DData Public "SuperGoalEntry" () ((variant "SuperGoalEntry" (ConNamed (field "sgWalk" (TyCon "ReqWalk")) (field "sgIface" (TyCon "IfaceRef")) (field "sgArgs" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "HeadScope" () ((variant "HeadHolds" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))) (variant "HeadShapeDiffers" (ConPos)) (variant "HeadRowsDiffer" (ConPos))) ())
(DData Public "HeadUse" () ((variant "JudgesHead" (ConPos)) (variant "ReadsHead" (ConPos))) ())
(DData Public "QualifierDebt" () ((variant "QualifierTop" (ConPos (TyCon "Authority"))) (variant "QualifierSame" (ConPos (TyCon "Authority") (TyCon "Authority")))) ())
