# META
source_lines=62
stages=DESUGAR,MARK
# SOURCE
-- Request-owned identities and semantic evidence for the scoped solver.
--
-- These identities are nominal even where an ordinal would currently suffice:
-- callers cannot accidentally exchange a goal, scope, evidence binder, instance,
-- or destination merely because two of them were allocated at the same count.
-- `RequestInstanceId` is deliberately request-local.  It is not a stable cache
-- identity and must not be persisted across typechecking requests.

import frontend.ast.{EvId(..)}
import types.repr.{IfaceRef, Mono}

public export data GoalId = GoalId String Int deriving (Eq, Ord, Debug)

-- A migrated goal and its existing evidence destination share the request-local
-- ordinal.  Keeping the conversion here prevents adapters from allocating a
-- competing identity or reconstructing one from ambient module state.
export
goalIdForDestination : EvId -> GoalId
goalIdForDestination (EvId moduleId ordinal) = GoalId moduleId ordinal

public export data ScopeId = ScopeId Int deriving (Eq, Ord, Debug)

-- The owning scope is part of a formal evidence binder's identity.  Generated
-- dictionary names are later renderings of this value, never scope keys.
public export data EvidenceBinderId =
  EvidenceBinderId ScopeId Int
  deriving (Eq, Ord, Debug)

public export data RequestInstanceId =
  RequestInstanceId Int
  deriving (Eq, Ord, Debug)

-- The semantic prerequisite set selected with an instance.  The interface identity
-- and complete substituted vector travel together; route lowering may consume this
-- data but may not repeat selection to rediscover it.
public export data PrerequisiteEvidence = PrerequisiteEvidence {
  prerequisiteInterface : IfaceRef,
  prerequisiteArguments : List Mono,
}

-- One direct superinterface of a selected instance's interface, at the instance's
-- argument vector, in the interface's declaration order: the predicate the
-- dictionary's super segment is solved for at the construction goal.  Predicate only,
-- like a prerequisite; the solved sub-evidence lives in the route that dictionary is
-- built from.
public export data SuperEvidence = SuperEvidence {
  superInterface : IfaceRef,
  superArguments : List Mono,
}

-- Request evidence forms a DAG: a superclass edge names the binder it projects
-- from, and a prerequisite or super names only its predicate.  No constructor embeds
-- a recursively copied proof tree.  `Mono` is permitted here because this value is
-- request-owned; a later frozen contract must translate it to immutable templates
-- before publication.
public export data SolverEvidence =
  | GivenEvidence EvidenceBinderId
  | InstanceEvidence RequestInstanceId (List Mono) (List PrerequisiteEvidence) (List SuperEvidence)
  -- The dictionary bound at a formal evidence binder, projected onto one of its
  -- interface's transitive supers.  The path indexes successive DIRECT-super lists,
  -- starting at the bound predicate's own interface.
  | SuperclassEvidence EvidenceBinderId (List Int)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false))))
(DData Public "GoalId" () ((variant "GoalId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "GoalId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GoalId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "GoalId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GoalId" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "GoalId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GoalId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "goalIdForDestination" (TyFun (TyCon "EvId") (TyCon "GoalId")))
(DFunDef false "goalIdForDestination" ((PCon "EvId" (PVar "moduleId") (PVar "ordinal"))) (EApp (EApp (EVar "GoalId") (EVar "moduleId")) (EVar "ordinal")))
(DData Public "ScopeId" () ((variant "ScopeId" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "ScopeId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeId" (PVar "$der$a0")) (PCon "ScopeId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "ScopeId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeId" (PVar "$der$a0")) (PCon "ScopeId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "ScopeId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeId" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScopeId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "EvidenceBinderId" () ((variant "EvidenceBinderId" (ConPos (TyCon "ScopeId") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "EvidenceBinderId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EvidenceBinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "EvidenceBinderId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EvidenceBinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "EvidenceBinderId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EvidenceBinderId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "RequestInstanceId" () ((variant "RequestInstanceId" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "RequestInstanceId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RequestInstanceId" (PVar "$der$a0")) (PCon "RequestInstanceId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "RequestInstanceId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RequestInstanceId" (PVar "$der$a0")) (PCon "RequestInstanceId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "RequestInstanceId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RequestInstanceId" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RequestInstanceId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "PrerequisiteEvidence" () ((variant "PrerequisiteEvidence" (ConNamed (field "prerequisiteInterface" (TyCon "IfaceRef")) (field "prerequisiteArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "SuperEvidence" () ((variant "SuperEvidence" (ConNamed (field "superInterface" (TyCon "IfaceRef")) (field "superArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "SolverEvidence" () ((variant "GivenEvidence" (ConPos (TyCon "EvidenceBinderId"))) (variant "InstanceEvidence" (ConPos (TyCon "RequestInstanceId") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyApp (TyCon "List") (TyCon "SuperEvidence")))) (variant "SuperclassEvidence" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" false))))
(DData Public "GoalId" () ((variant "GoalId" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "GoalId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GoalId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "GoalId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "GoalId" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "GoalId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "GoalId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "GoalId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "goalIdForDestination" (TyFun (TyCon "EvId") (TyCon "GoalId")))
(DFunDef false "goalIdForDestination" ((PCon "EvId" (PVar "moduleId") (PVar "ordinal"))) (EApp (EApp (EVar "GoalId") (EVar "moduleId")) (EVar "ordinal")))
(DData Public "ScopeId" () ((variant "ScopeId" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "ScopeId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeId" (PVar "$der$a0")) (PCon "ScopeId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "ScopeId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeId" (PVar "$der$a0")) (PCon "ScopeId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "ScopeId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeId" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "ScopeId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "EvidenceBinderId" () ((variant "EvidenceBinderId" (ConPos (TyCon "ScopeId") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "EvidenceBinderId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EvidenceBinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "EvidenceBinderId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) (PCon "EvidenceBinderId" (PVar "$der$b0") (PVar "$der$b1"))) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "EvidenceBinderId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "EvidenceBinderId" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "EvidenceBinderId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "RequestInstanceId" () ((variant "RequestInstanceId" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "RequestInstanceId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RequestInstanceId" (PVar "$der$a0")) (PCon "RequestInstanceId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "RequestInstanceId")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "RequestInstanceId" (PVar "$der$a0")) (PCon "RequestInstanceId" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "RequestInstanceId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "RequestInstanceId" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "RequestInstanceId ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "PrerequisiteEvidence" () ((variant "PrerequisiteEvidence" (ConNamed (field "prerequisiteInterface" (TyCon "IfaceRef")) (field "prerequisiteArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "SuperEvidence" () ((variant "SuperEvidence" (ConNamed (field "superInterface" (TyCon "IfaceRef")) (field "superArguments" (TyApp (TyCon "List") (TyCon "Mono")))))) ())
(DData Public "SolverEvidence" () ((variant "GivenEvidence" (ConPos (TyCon "EvidenceBinderId"))) (variant "InstanceEvidence" (ConPos (TyCon "RequestInstanceId") (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PrerequisiteEvidence")) (TyApp (TyCon "List") (TyCon "SuperEvidence")))) (variant "SuperclassEvidence" (ConPos (TyCon "EvidenceBinderId") (TyApp (TyCon "List") (TyCon "Int"))))) ())
