# META
source_lines=64
stages=DESUGAR,MARK
# SOURCE
-- Request-local contracts for scoped class solving and scheme instantiation.
-- This module owns no inference state and imports no private typechecker
-- operation.

import frontend.ast.{EvId, Ident, Loc}
import types.evidence.{
  EvidenceBinderId,
  GoalId,
  RequestInstanceId,
  ScopeId,
  SolverEvidence,
}
import types.repr.{IfaceRef, Mono}
import types.effect_rows.{EffRow}

public export data ClassPredicate = ClassPredicate {
  predicateInterface : IfaceRef,
  predicateArguments : List Mono,
}

public export data GoalOrigin = GoalOrigin {
  location : Option Loc,
  moduleId : String,
  binding : Option Ident,
}

public export data Wanted = Wanted {
  id : GoalId,
  predicate : ClassPredicate,
  origin : GoalOrigin,
  scope : ScopeId,
  destination : EvId,
}

public export data InstantiationArgument = InstantiationArgument {
  formal : EvidenceBinderId,
  wanted : Wanted,
}

-- [arguments] is in dictionary-parameter order.
public export data Instantiation = Instantiation {
  body : Mono,
  force : EffRow,
  arguments : List InstantiationArgument,
}

-- The deferred form preserves the original wanted and classifies why it cannot
-- yet be decided.  Whole-graph finalization is explicit rather than encoded as
-- an empty blocker list.
public export data SolverBlocker =
  | BlockingTypeVariable Int
  | BlockingEffectVariable Int
  | BlockingScope ScopeId
  | BlockingFinalization

public export data SolverFailure =
  | MissingInstance
  | AmbiguousInstances (List RequestInstanceId)
  | ResolutionCycle (List GoalId)

public export data SolverOutcome =
  | Solved SolverEvidence
  | Deferred Wanted (List SolverBlocker)
  | Insoluble Wanted SolverFailure
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" false) (mem "Ident" false) (mem "Loc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" false) (mem "GoalId" false) (mem "RequestInstanceId" false) (mem "ScopeId" false) (mem "SolverEvidence" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false))))
(DData Public "ClassPredicate" () ((variant "ClassPredicate" (ConNamed (field "predicateInterface" (TyCon "IfaceRef")) (field "predicateArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "GoalOrigin" () ((variant "GoalOrigin" (ConNamed (field "location" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "moduleId" (TyCon "String")) (field "binding" (TyApp (TyCon "Option") (TyCon "Ident")))))) ())
(DData Public "Wanted" () ((variant "Wanted" (ConNamed (field "id" (TyCon "GoalId")) (field "predicate" (TyCon "ClassPredicate")) (field "origin" (TyCon "GoalOrigin")) (field "scope" (TyCon "ScopeId")) (field "destination" (TyCon "EvId"))))) ())
(DData Public "InstantiationArgument" () ((variant "InstantiationArgument" (ConNamed (field "formal" (TyCon "EvidenceBinderId")) (field "wanted" (TyCon "Wanted"))))) ())
(DData Public "Instantiation" () ((variant "Instantiation" (ConNamed (field "body" (TyCon "Mono")) (field "force" (TyCon "EffRow")) (field "arguments" (TyApp (TyCon "List") (TyCon "InstantiationArgument")))))) ())
(DData Public "SolverBlocker" () ((variant "BlockingTypeVariable" (ConPos (TyCon "Int"))) (variant "BlockingEffectVariable" (ConPos (TyCon "Int"))) (variant "BlockingScope" (ConPos (TyCon "ScopeId"))) (variant "BlockingFinalization" (ConPos))) ())
(DData Public "SolverFailure" () ((variant "MissingInstance" (ConPos)) (variant "AmbiguousInstances" (ConPos (TyApp (TyCon "List") (TyCon "RequestInstanceId")))) (variant "ResolutionCycle" (ConPos (TyApp (TyCon "List") (TyCon "GoalId"))))) ())
(DData Public "SolverOutcome" () ((variant "Solved" (ConPos (TyCon "SolverEvidence"))) (variant "Deferred" (ConPos (TyCon "Wanted") (TyApp (TyCon "List") (TyCon "SolverBlocker")))) (variant "Insoluble" (ConPos (TyCon "Wanted") (TyCon "SolverFailure")))) ())
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" false) (mem "Ident" false) (mem "Loc" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" false) (mem "GoalId" false) (mem "RequestInstanceId" false) (mem "ScopeId" false) (mem "SolverEvidence" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" false))))
(DData Public "ClassPredicate" () ((variant "ClassPredicate" (ConNamed (field "predicateInterface" (TyCon "IfaceRef")) (field "predicateArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "GoalOrigin" () ((variant "GoalOrigin" (ConNamed (field "location" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "moduleId" (TyCon "String")) (field "binding" (TyApp (TyCon "Option") (TyCon "Ident")))))) ())
(DData Public "Wanted" () ((variant "Wanted" (ConNamed (field "id" (TyCon "GoalId")) (field "predicate" (TyCon "ClassPredicate")) (field "origin" (TyCon "GoalOrigin")) (field "scope" (TyCon "ScopeId")) (field "destination" (TyCon "EvId"))))) ())
(DData Public "InstantiationArgument" () ((variant "InstantiationArgument" (ConNamed (field "formal" (TyCon "EvidenceBinderId")) (field "wanted" (TyCon "Wanted"))))) ())
(DData Public "Instantiation" () ((variant "Instantiation" (ConNamed (field "body" (TyCon "Mono")) (field "force" (TyCon "EffRow")) (field "arguments" (TyApp (TyCon "List") (TyCon "InstantiationArgument")))))) ())
(DData Public "SolverBlocker" () ((variant "BlockingTypeVariable" (ConPos (TyCon "Int"))) (variant "BlockingEffectVariable" (ConPos (TyCon "Int"))) (variant "BlockingScope" (ConPos (TyCon "ScopeId"))) (variant "BlockingFinalization" (ConPos))) ())
(DData Public "SolverFailure" () ((variant "MissingInstance" (ConPos)) (variant "AmbiguousInstances" (ConPos (TyApp (TyCon "List") (TyCon "RequestInstanceId")))) (variant "ResolutionCycle" (ConPos (TyApp (TyCon "List") (TyCon "GoalId"))))) ())
(DData Public "SolverOutcome" () ((variant "Solved" (ConPos (TyCon "SolverEvidence"))) (variant "Deferred" (ConPos (TyCon "Wanted") (TyApp (TyCon "List") (TyCon "SolverBlocker")))) (variant "Insoluble" (ConPos (TyCon "Wanted") (TyCon "SolverFailure")))) ())
