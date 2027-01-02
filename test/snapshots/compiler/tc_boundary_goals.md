# META
source_lines=163
stages=DESUGAR,MARK
# SOURCE
-- tc_boundary_goals: a binding boundary's view of its goals: the window of goals the
-- boundary judges, those a written context must entail, and the numeric variables it may
-- default.  Data only.
--
-- Closure rule: `tc_slots` and `tc_goals` are the only `tc_*` modules this may import.

import types.tc_goals.{UObligation(..)}
import types.tc_slots.{PredicateSlot(..)}
import frontend.ast.{Ty(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import support.ordmap.{OrdMap}
import map.{Map}
import types.evidence.{ScopeId(..)}

-- The predicates a binder's declaration writes, and the types it writes them for: its
-- signature's, with the head's at an impl method.  [scGives] is whether the body receives
-- a dictionary for each.  An annotation's receives none: its predicates say which rows and
-- authorities the goals it covers have, and what gives those their evidence is the binder
-- the annotated expression is in.
public export data StatedContext = StatedContext {
  scSlots : List PredicateSlot,
  scTypes : List Mono,
  scGives : Bool,
}

-- One explicit description of a numeric-defaulting boundary.  Member and local-group
-- boundaries carry the just-exited HM level used by BOTH defaulting and ambiguity
-- rejection.  An SCC carries that level for ambiguity rejection while retaining its
-- legacy unrestricted SCC defaulting policy; method bodies carry their owned
-- inference level while retaining the body-local surviving-channel rule.
-- These four policies preserve the existing candidate sets while making the
-- outliving channels named data instead of positional arguments:
--   * member: roots in one member, excluding its arguments; a root its type does
--     not mention is handed to the enclosing boundary (`handOffNumVars`);
--   * group (a where component): none; every root outside the arrows of its
--     members' types is handed to the enclosing boundary, as is a variable of a goal
--     that one member's type has and another's lacks (`handOffPartialVars`);
--   * SCC: the group rule plus the existing per-member fallback;
--   * body-local: roots absent from the boundary's explicit surviving-channel set.
public export data NumBoundaryDisposition =
  | NumBoundaryOwnedMember Int
  | NumBoundaryOwnedGroup Int
  | NumBoundaryOwnedScc Int
  | NumBoundaryOwnedMethodBody Int

public export data NumBoundary = NumBoundary {
  nbDisposition : NumBoundaryDisposition,
  nbMembers : List Mono,
  nbSurvivingIds : OrdMap Unit,
  nbDefaultObls : List UObligation,
  nbAmbiguityObls : List UObligation,
  nbGuard : NumGuard,
}

-- What D3 clause 3 reads at one boundary: the goals it tests, the variables the
-- boundary holds for every instantiation, and, at a member or group, the level
-- below which a goal variable is an enclosing binder's.  Such a variable is held
-- too, seeds D3 clause 2's connection (`tiedSurvivors`), and is left out of this
-- boundary's ambiguity registration.
public export data NumGuard = NumGuard {
  ngGoals : List UObligation,
  ngRigidIds : OrdMap Unit,
  ngOuterBelow : Option Int,
}

-- D3 clause 3 at work over one boundary.  Its goals are taken once, before the
-- first candidate is grounded, so the outcome does not depend on candidate order.
public export data ArmedGuard = ArmedGuard {
  agWindow : GoalWindow,
  agRigidIds : OrdMap Unit,
  agOuterBelow : Option Int,
  agWithheld : Ref (List Mono),
}

-- A goal a boundary held for a live root, kept for the drain: its module, the binding
-- its verdict is reported for, and the verdict it waits for.
public export data LiveGoal = LiveGoal {
  lgModule : String,
  lgBinding : Int,
  lgVerdict : HeldVerdict,
  lgGoal : UObligation,
}

-- What an undetermined goal is judged against: the variables its boundary holds rigid,
-- and the goals recorded beside it.
public export data GoalBoundary = GoalBoundary {
  gbRigidIds : OrdMap Unit,
  gbWindow : GoalWindow,
}

-- A goal of a local binding that nothing in the module answers, the variables the schemes
-- of the binding's group quantify, and the report of the goal.  A use of one of the group
-- poses the goal where the use stands.  The verdict is the binding's close's: after it the
-- binding's own inferred context is a given of its scope and would answer the goal.
public export data UnusedGoal = UnusedGoal {
  ugQuantified : Map Int Unit,
  ugGoal : UObligation,
  ugRefuse : Unit -> Unit,
}

-- The verdict a held goal waits for: whether it is determined, at its boundary with the
-- live variables no longer rigid (`undeterminedVectorVerdict`), or whether the context a
-- binder wrote gives it (`judgeWrittenGoal`).  Two questions, neither the other's failure.
-- lint-disable-next-line rule-clone-type
public export data HeldVerdict =
  | HeldUndetermined GoalBoundary
  | HeldWritten WrittenContext

-- A boundary's goals by position in the window, and the positions of the goals on
-- each free variable, so a commit is tested against the siblings that share a
-- variable it binds rather than against the whole window.  An entry may be stale
-- after a commit re-files a goal; a stale entry costs one test and nothing else.
-- `gwPredsByVar` files the first goal of each predicate alone, and one goal of those with
-- open rows or authorities whose types are alike but for them, for a test whose verdict on
-- a goal depends neither on the scope that poses it nor on such an index.
public export data GoalWindow = GoalWindow {
  gwGoals : List (Int, UObligation),
  gwByIndex : Map Int UObligation,
  gwByVar : Ref (Map Int (Map Int Unit)),
  gwPredsByVar : Ref (Map Int (Map Int Unit)),
}

-- Who wrote a context: a member's signature, a method's (with the words that name its
-- body, and its declared type), or an expression annotation (with the scope it stands in,
-- whose givens are not the annotation's to give).
public export data DeclaringBinder =
  | DeclaredBySignature
  | DeclaredByMethod String Ty
  | DeclaredByAnnotation ScopeId

-- What a binder's written type gives its body, for `checkWrittenContext`.
public export data WrittenContext = WrittenContext {
  wcBinder : DeclaringBinder,
  -- the member, its type and its variables, one entry per type the binder writes
  wcVarMaps : List (String, Ty, List (String, Mono)),
  -- the variables the type quantifies; a predicate over one is this binder's to give
  wcVars : OrdMap Unit,
  -- every variable the body's caller chooses, an impl head's included
  wcRigid : OrdMap Unit,
  -- the givens the body's scope does not hold yet
  wcGivens : List PredicateSlot,
  -- the goals another check of the body reports
  wcReported : IfaceRef -> List Mono -> Bool,
}

-- A goal over a written context's variables that its binder closed over while another of
-- the goal's variables was open.  The variables an annotation declares are its own only
-- while they stand: when the annotated expression does not generalize, its uses can
-- bind them.  [hwFrozen] is the goal and its context with those variables replaced by
-- ones nothing can bind.
public export data HeldWrittenGoal = HeldWrittenGoal {
  hwContext : WrittenContext,
  hwGoal : UObligation,
  hwFrozen : Option (WrittenContext, UObligation),
}

-- A goal of an annotated expression that a predicate of the annotation's context has the
-- types of, while it did not have its rows and authorities when the annotation was checked:
-- the boundaries around it solve those.
public export data AnnotatedGoal = AnnotatedGoal {
  agContext : WrittenContext,
  agGoal : UObligation,
}
# DESUGAR
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlot" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "StatedContext" () ((variant "StatedContext" (ConNamed (field "scSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scTypes" (TyApp (TyCon "List") (TyCon "Mono"))) (field "scGives" (TyCon "Bool"))))) ())
(DData Public "NumBoundaryDisposition" () ((variant "NumBoundaryOwnedMember" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedGroup" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedScc" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedMethodBody" (ConPos (TyCon "Int")))) ())
(DData Public "NumBoundary" () ((variant "NumBoundary" (ConNamed (field "nbDisposition" (TyCon "NumBoundaryDisposition")) (field "nbMembers" (TyApp (TyCon "List") (TyCon "Mono"))) (field "nbSurvivingIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "nbDefaultObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbAmbiguityObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbGuard" (TyCon "NumGuard"))))) ())
(DData Public "NumGuard" () ((variant "NumGuard" (ConNamed (field "ngGoals" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "ngRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ngOuterBelow" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "ArmedGuard" () ((variant "ArmedGuard" (ConNamed (field "agWindow" (TyCon "GoalWindow")) (field "agRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "agOuterBelow" (TyApp (TyCon "Option") (TyCon "Int"))) (field "agWithheld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "LiveGoal" () ((variant "LiveGoal" (ConNamed (field "lgModule" (TyCon "String")) (field "lgBinding" (TyCon "Int")) (field "lgVerdict" (TyCon "HeldVerdict")) (field "lgGoal" (TyCon "UObligation"))))) ())
(DData Public "GoalBoundary" () ((variant "GoalBoundary" (ConNamed (field "gbRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "gbWindow" (TyCon "GoalWindow"))))) ())
(DData Public "UnusedGoal" () ((variant "UnusedGoal" (ConNamed (field "ugQuantified" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ugGoal" (TyCon "UObligation")) (field "ugRefuse" (TyFun (TyCon "Unit") (TyCon "Unit")))))) ())
(DData Public "HeldVerdict" () ((variant "HeldUndetermined" (ConPos (TyCon "GoalBoundary"))) (variant "HeldWritten" (ConPos (TyCon "WrittenContext")))) ())
(DData Public "GoalWindow" () ((variant "GoalWindow" (ConNamed (field "gwGoals" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation")))) (field "gwByIndex" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UObligation"))) (field "gwByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "gwPredsByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))) ())
(DData Public "DeclaringBinder" () ((variant "DeclaredBySignature" (ConPos)) (variant "DeclaredByMethod" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "DeclaredByAnnotation" (ConPos (TyCon "ScopeId")))) ())
(DData Public "WrittenContext" () ((variant "WrittenContext" (ConNamed (field "wcBinder" (TyCon "DeclaringBinder")) (field "wcVarMaps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))) (field "wcVars" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "wcReported" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))) ())
(DData Public "HeldWrittenGoal" () ((variant "HeldWrittenGoal" (ConNamed (field "hwContext" (TyCon "WrittenContext")) (field "hwGoal" (TyCon "UObligation")) (field "hwFrozen" (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))) ())
(DData Public "AnnotatedGoal" () ((variant "AnnotatedGoal" (ConNamed (field "agContext" (TyCon "WrittenContext")) (field "agGoal" (TyCon "UObligation"))))) ())
# MARK
(DUse false (UseGroup ("types" "tc_goals") ((mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "PredicateSlot" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "StatedContext" () ((variant "StatedContext" (ConNamed (field "scSlots" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "scTypes" (TyApp (TyCon "List") (TyCon "Mono"))) (field "scGives" (TyCon "Bool"))))) ())
(DData Public "NumBoundaryDisposition" () ((variant "NumBoundaryOwnedMember" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedGroup" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedScc" (ConPos (TyCon "Int"))) (variant "NumBoundaryOwnedMethodBody" (ConPos (TyCon "Int")))) ())
(DData Public "NumBoundary" () ((variant "NumBoundary" (ConNamed (field "nbDisposition" (TyCon "NumBoundaryDisposition")) (field "nbMembers" (TyApp (TyCon "List") (TyCon "Mono"))) (field "nbSurvivingIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "nbDefaultObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbAmbiguityObls" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "nbGuard" (TyCon "NumGuard"))))) ())
(DData Public "NumGuard" () ((variant "NumGuard" (ConNamed (field "ngGoals" (TyApp (TyCon "List") (TyCon "UObligation"))) (field "ngRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ngOuterBelow" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DData Public "ArmedGuard" () ((variant "ArmedGuard" (ConNamed (field "agWindow" (TyCon "GoalWindow")) (field "agRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "agOuterBelow" (TyApp (TyCon "Option") (TyCon "Int"))) (field "agWithheld" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Mono"))))))) ())
(DData Public "LiveGoal" () ((variant "LiveGoal" (ConNamed (field "lgModule" (TyCon "String")) (field "lgBinding" (TyCon "Int")) (field "lgVerdict" (TyCon "HeldVerdict")) (field "lgGoal" (TyCon "UObligation"))))) ())
(DData Public "GoalBoundary" () ((variant "GoalBoundary" (ConNamed (field "gbRigidIds" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "gbWindow" (TyCon "GoalWindow"))))) ())
(DData Public "UnusedGoal" () ((variant "UnusedGoal" (ConNamed (field "ugQuantified" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (field "ugGoal" (TyCon "UObligation")) (field "ugRefuse" (TyFun (TyCon "Unit") (TyCon "Unit")))))) ())
(DData Public "HeldVerdict" () ((variant "HeldUndetermined" (ConPos (TyCon "GoalBoundary"))) (variant "HeldWritten" (ConPos (TyCon "WrittenContext")))) ())
(DData Public "GoalWindow" () ((variant "GoalWindow" (ConNamed (field "gwGoals" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "UObligation")))) (field "gwByIndex" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "UObligation"))) (field "gwByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))) (field "gwPredsByVar" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))))) ())
(DData Public "DeclaringBinder" () ((variant "DeclaredBySignature" (ConPos)) (variant "DeclaredByMethod" (ConPos (TyCon "String") (TyCon "Ty"))) (variant "DeclaredByAnnotation" (ConPos (TyCon "ScopeId")))) ())
(DData Public "WrittenContext" () ((variant "WrittenContext" (ConNamed (field "wcBinder" (TyCon "DeclaringBinder")) (field "wcVarMaps" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))) (field "wcVars" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "wcGivens" (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (field "wcReported" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))))) ())
(DData Public "HeldWrittenGoal" () ((variant "HeldWrittenGoal" (ConNamed (field "hwContext" (TyCon "WrittenContext")) (field "hwGoal" (TyCon "UObligation")) (field "hwFrozen" (TyApp (TyCon "Option") (TyTuple (TyCon "WrittenContext") (TyCon "UObligation"))))))) ())
(DData Public "AnnotatedGoal" () ((variant "AnnotatedGoal" (ConNamed (field "agContext" (TyCon "WrittenContext")) (field "agGoal" (TyCon "UObligation"))))) ())
