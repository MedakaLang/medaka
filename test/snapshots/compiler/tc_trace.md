# META
source_lines=72
stages=DESUGAR,MARK
# SOURCE
-- tc_trace: the entries a traced check records of its solving: assumptions, numeric
-- predicates and method returns, each with the stage that wrote it.  Tests read them; no
-- judgment does.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{Route(..), EvId(..), EvVal(..), Loc(..)}
import types.repr.{IfaceRef(..), Mono(..)}
import types.evidence.{EvidenceBinderId(..), ScopeId(..)}
import types.solver_contract.{ClassPredicate(..), SolverOutcome(..), Wanted(..)}

public export data AssumptionTraceKind =
  | ATDirectPredicate
  | ATSuperclassProjection
  deriving (Eq, Debug)

public export data AssumptionTraceEntry = AssumptionTraceEntry {
  atGoalScope : ScopeId,
  atBinder : EvidenceBinderId,
  atKind : AssumptionTraceKind,
}

public export data NumericPredicateTraceStage =
  | NPTProduced
  | NPTChecked
  | NPTReturn
  | NPTArithmetic
  deriving (Eq, Debug)

public export data NumericPredicateTraceEntry = NumericPredicateTraceEntry {
  nptStage : NumericPredicateTraceStage,
  nptPredicate : ClassPredicate,
  nptScope : ScopeId,
  nptOrigin : Option Loc,
  nptSelectedInterface : Option IfaceRef,
  nptRoute : Option Route,
  nptPrerequisites : List Route,
}

public export data MethodReturnTraceStage =
  | MRTProduced
  | MRTChecked
  | MRTStamped
  deriving (Eq, Debug)

public export data MethodReturnTraceEntry = MethodReturnTraceEntry {
  mrtStage : MethodReturnTraceStage,
  mrtInterface : IfaceRef,
  mrtMethod : String,
  mrtArguments : Option (List Mono),
  mrtScope : ScopeId,
  mrtOrigin : Option Loc,
  mrtGoal : Option EvId,
  mrtPublished : Option EvVal,
  mrtQualifiedBody : Option Mono,
  mrtWanted : Option Wanted,
  mrtOutcome : Option SolverOutcome,
  mrtRoute : Option Route,
  mrtPrerequisites : List Route,
}

-- A drained ordinary-return observation safe to retain in a memo.  It deliberately
-- excludes Monos, ScopeIds, evidence binders, ImplRows, and the request's resolution
-- Ref; those values belong to the request that produced the closed route.
public export data MethodReturnMemoView = MethodReturnMemoView {
  mrmvInterface : String,
  mrmvMethod : String,
  mrmvArguments : Option (List String),
  mrmvOutcome : String,
  mrmvPrerequisites : List (String, List String),
  mrmvEvidence : String,
} deriving (Eq, Debug)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "EvId" true) (mem "EvVal" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DData Public "AssumptionTraceKind" () ((variant "ATDirectPredicate" (ConPos)) (variant "ATSuperclassProjection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AssumptionTraceKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ATDirectPredicate") (PCon "ATDirectPredicate")) () (EVar "True")) (arm (PTuple (PCon "ATSuperclassProjection") (PCon "ATSuperclassProjection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssumptionTraceKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ATDirectPredicate") () (ELit (LString "ATDirectPredicate"))) (arm (PCon "ATSuperclassProjection") () (ELit (LString "ATSuperclassProjection")))))))
(DData Public "AssumptionTraceEntry" () ((variant "AssumptionTraceEntry" (ConNamed (field "atGoalScope" (TyCon "ScopeId")) (field "atBinder" (TyCon "EvidenceBinderId")) (field "atKind" (TyCon "AssumptionTraceKind"))))) ())
(DData Public "NumericPredicateTraceStage" () ((variant "NPTProduced" (ConPos)) (variant "NPTChecked" (ConPos)) (variant "NPTReturn" (ConPos)) (variant "NPTArithmetic" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumericPredicateTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NPTProduced") (PCon "NPTProduced")) () (EVar "True")) (arm (PTuple (PCon "NPTChecked") (PCon "NPTChecked")) () (EVar "True")) (arm (PTuple (PCon "NPTReturn") (PCon "NPTReturn")) () (EVar "True")) (arm (PTuple (PCon "NPTArithmetic") (PCon "NPTArithmetic")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumericPredicateTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NPTProduced") () (ELit (LString "NPTProduced"))) (arm (PCon "NPTChecked") () (ELit (LString "NPTChecked"))) (arm (PCon "NPTReturn") () (ELit (LString "NPTReturn"))) (arm (PCon "NPTArithmetic") () (ELit (LString "NPTArithmetic")))))))
(DData Public "NumericPredicateTraceEntry" () ((variant "NumericPredicateTraceEntry" (ConNamed (field "nptStage" (TyCon "NumericPredicateTraceStage")) (field "nptPredicate" (TyCon "ClassPredicate")) (field "nptScope" (TyCon "ScopeId")) (field "nptOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "nptSelectedInterface" (TyApp (TyCon "Option") (TyCon "IfaceRef"))) (field "nptRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "nptPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnTraceStage" () ((variant "MRTProduced" (ConPos)) (variant "MRTChecked" (ConPos)) (variant "MRTStamped" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodReturnTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MRTProduced") (PCon "MRTProduced")) () (EVar "True")) (arm (PTuple (PCon "MRTChecked") (PCon "MRTChecked")) () (EVar "True")) (arm (PTuple (PCon "MRTStamped") (PCon "MRTStamped")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodReturnTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MRTProduced") () (ELit (LString "MRTProduced"))) (arm (PCon "MRTChecked") () (ELit (LString "MRTChecked"))) (arm (PCon "MRTStamped") () (ELit (LString "MRTStamped")))))))
(DData Public "MethodReturnTraceEntry" () ((variant "MethodReturnTraceEntry" (ConNamed (field "mrtStage" (TyCon "MethodReturnTraceStage")) (field "mrtInterface" (TyCon "IfaceRef")) (field "mrtMethod" (TyCon "String")) (field "mrtArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (field "mrtScope" (TyCon "ScopeId")) (field "mrtOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrtGoal" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrtPublished" (TyApp (TyCon "Option") (TyCon "EvVal"))) (field "mrtQualifiedBody" (TyApp (TyCon "Option") (TyCon "Mono"))) (field "mrtWanted" (TyApp (TyCon "Option") (TyCon "Wanted"))) (field "mrtOutcome" (TyApp (TyCon "Option") (TyCon "SolverOutcome"))) (field "mrtRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "mrtPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnMemoView" () ((variant "MethodReturnMemoView" (ConNamed (field "mrmvInterface" (TyCon "String")) (field "mrmvMethod" (TyCon "String")) (field "mrmvArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "mrmvOutcome" (TyCon "String")) (field "mrmvPrerequisites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "mrmvEvidence" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "MethodReturnMemoView")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$b0")) (rf "mrmvMethod" (PVar "$der$b1")) (rf "mrmvArguments" (PVar "$der$b2")) (rf "mrmvOutcome" (PVar "$der$b3")) (rf "mrmvPrerequisites" (PVar "$der$b4")) (rf "mrmvEvidence" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "MethodReturnMemoView")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodReturnMemoView {")) (ELit (LString " mrmvInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrmvMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrmvArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrmvOutcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrmvPrerequisites = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrmvEvidence = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true) (mem "EvId" true) (mem "EvVal" true) (mem "Loc" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true) (mem "SolverOutcome" true) (mem "Wanted" true))))
(DData Public "AssumptionTraceKind" () ((variant "ATDirectPredicate" (ConPos)) (variant "ATSuperclassProjection" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AssumptionTraceKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ATDirectPredicate") (PCon "ATDirectPredicate")) () (EVar "True")) (arm (PTuple (PCon "ATSuperclassProjection") (PCon "ATSuperclassProjection")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssumptionTraceKind")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ATDirectPredicate") () (ELit (LString "ATDirectPredicate"))) (arm (PCon "ATSuperclassProjection") () (ELit (LString "ATSuperclassProjection")))))))
(DData Public "AssumptionTraceEntry" () ((variant "AssumptionTraceEntry" (ConNamed (field "atGoalScope" (TyCon "ScopeId")) (field "atBinder" (TyCon "EvidenceBinderId")) (field "atKind" (TyCon "AssumptionTraceKind"))))) ())
(DData Public "NumericPredicateTraceStage" () ((variant "NPTProduced" (ConPos)) (variant "NPTChecked" (ConPos)) (variant "NPTReturn" (ConPos)) (variant "NPTArithmetic" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NumericPredicateTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NPTProduced") (PCon "NPTProduced")) () (EVar "True")) (arm (PTuple (PCon "NPTChecked") (PCon "NPTChecked")) () (EVar "True")) (arm (PTuple (PCon "NPTReturn") (PCon "NPTReturn")) () (EVar "True")) (arm (PTuple (PCon "NPTArithmetic") (PCon "NPTArithmetic")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "NumericPredicateTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "NPTProduced") () (ELit (LString "NPTProduced"))) (arm (PCon "NPTChecked") () (ELit (LString "NPTChecked"))) (arm (PCon "NPTReturn") () (ELit (LString "NPTReturn"))) (arm (PCon "NPTArithmetic") () (ELit (LString "NPTArithmetic")))))))
(DData Public "NumericPredicateTraceEntry" () ((variant "NumericPredicateTraceEntry" (ConNamed (field "nptStage" (TyCon "NumericPredicateTraceStage")) (field "nptPredicate" (TyCon "ClassPredicate")) (field "nptScope" (TyCon "ScopeId")) (field "nptOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "nptSelectedInterface" (TyApp (TyCon "Option") (TyCon "IfaceRef"))) (field "nptRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "nptPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnTraceStage" () ((variant "MRTProduced" (ConPos)) (variant "MRTChecked" (ConPos)) (variant "MRTStamped" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodReturnTraceStage")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MRTProduced") (PCon "MRTProduced")) () (EVar "True")) (arm (PTuple (PCon "MRTChecked") (PCon "MRTChecked")) () (EVar "True")) (arm (PTuple (PCon "MRTStamped") (PCon "MRTStamped")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodReturnTraceStage")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MRTProduced") () (ELit (LString "MRTProduced"))) (arm (PCon "MRTChecked") () (ELit (LString "MRTChecked"))) (arm (PCon "MRTStamped") () (ELit (LString "MRTStamped")))))))
(DData Public "MethodReturnTraceEntry" () ((variant "MethodReturnTraceEntry" (ConNamed (field "mrtStage" (TyCon "MethodReturnTraceStage")) (field "mrtInterface" (TyCon "IfaceRef")) (field "mrtMethod" (TyCon "String")) (field "mrtArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Mono")))) (field "mrtScope" (TyCon "ScopeId")) (field "mrtOrigin" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "mrtGoal" (TyApp (TyCon "Option") (TyCon "EvId"))) (field "mrtPublished" (TyApp (TyCon "Option") (TyCon "EvVal"))) (field "mrtQualifiedBody" (TyApp (TyCon "Option") (TyCon "Mono"))) (field "mrtWanted" (TyApp (TyCon "Option") (TyCon "Wanted"))) (field "mrtOutcome" (TyApp (TyCon "Option") (TyCon "SolverOutcome"))) (field "mrtRoute" (TyApp (TyCon "Option") (TyCon "Route"))) (field "mrtPrerequisites" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DData Public "MethodReturnMemoView" () ((variant "MethodReturnMemoView" (ConNamed (field "mrmvInterface" (TyCon "String")) (field "mrmvMethod" (TyCon "String")) (field "mrmvArguments" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))) (field "mrmvOutcome" (TyCon "String")) (field "mrmvPrerequisites" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "mrmvEvidence" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "MethodReturnMemoView")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$b0")) (rf "mrmvMethod" (PVar "$der$b1")) (rf "mrmvArguments" (PVar "$der$b2")) (rf "mrmvOutcome" (PVar "$der$b3")) (rf "mrmvPrerequisites" (PVar "$der$b4")) (rf "mrmvEvidence" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "MethodReturnMemoView")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodReturnMemoView" ((rf "mrmvInterface" (PVar "$der$a0")) (rf "mrmvMethod" (PVar "$der$a1")) (rf "mrmvArguments" (PVar "$der$a2")) (rf "mrmvOutcome" (PVar "$der$a3")) (rf "mrmvPrerequisites" (PVar "$der$a4")) (rf "mrmvEvidence" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodReturnMemoView {")) (ELit (LString " mrmvInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", mrmvMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", mrmvArguments = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", mrmvOutcome = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", mrmvPrerequisites = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", mrmvEvidence = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
