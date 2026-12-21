# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/agent_explain.mdk — which interface dispatches a source position belongs
-- to, and what may be said of each.
--
-- The dispatches are the typechecker's own record (`types.dispatch_evidence`); nothing is
-- decided here.  An answer is one of three things: the evidence the compiler holds, why it
-- chose nothing, or a refusal to say.
import frontend.ast.{Loc(..)}
import list.{partition, sortBy}
import types.dispatch_evidence.{
  DispatchSite(..), Evidence(..), Goal, InstanceFacts(..), NoEvidenceReason(..),
  Premise(..), SiteUse(..)
}

-- What one check says of the module asked about: its dispatches, absent when the check did
-- not reach it, and the errors of the whole program.
public export data Observation = Observation {
  obSites : Option (List DispatchSite),
  obErrors : Int,
}

-- A place in the module's source, one-based line and zero-based column, and the text of
-- the token there.
public export data Place = Place { plLine : Int, plCol : Int, plToken : String }

public export data Answer =
  -- the dispatches at the place, the innermost first, then those of the token's name that
  -- have no recorded position and so may be the ones there
  | Dispatches (List Finding) (List Finding)
  -- the module was checked whole and dispatches nothing at the place
  | NoDispatch
  -- none was recorded there, but this many operators and literals of the module have no
  -- recorded position, so one of them may be there
  | MayBeUnplaced Int
  -- the program has errors, and no dispatch was recorded at the place
  | ErrorsHide
  -- the check did not reach the module
  | NotObserved

public export data Finding = Finding DispatchSite Verdict

public export data Verdict =
  | Decided Evidence
  | NotDecided (List Failure)
  -- an answer was recorded, in a program with errors
  | Withheld

-- A goal nothing answers: the site's own, or one its answer needs.  The goal is absent
-- where the interface is unknown.
public export data Failure = Failure (Option Goal) NoEvidenceReason

{- | What the check [observed] says of [place]. -}
export
explainAt : Observation -> Place -> Answer
explainAt observed place = match observed.obSites
  None => if observed.obErrors > 0 then ErrorsHide else NotObserved
  Some sites =>
    let (placed, unplaced) = partition (s => isSome s.dsSpan) sites
    let here = sortBy innermostFirst (filter (covers place) placed)
    let named = filter (s => usedName s.dsUse == Some place.plToken) unplaced
    if not (isEmpty here && isEmpty named) then
      Dispatches (map (judged observed) here) (map (judged observed) named)
    else if observed.obErrors > 0 then
      ErrorsHide
    else match filter (s => usedName s.dsUse == None) unplaced
      [] => NoDispatch
      nameless => MayBeUnplaced (length nameless)

judged : Observation -> DispatchSite -> Finding
judged observed site =
  Finding site (verdictOn (observed.obErrors > 0) site.dsGoal site.dsEvidence)

{- | What may be said of [evidence] for [goal], [rejected] when the program has errors.

   The typechecker commits a route even to a goal it reports an error for, and an error
   anywhere may have shaped any other answer, so a rejected program shows its unmet goals
   and none of its evidence. -}
export
verdictOn : Bool -> Option Goal -> Evidence -> Verdict
verdictOn False goal (NoEvidence why) = NotDecided [Failure goal why]
verdictOn False _ evidence = Decided evidence
verdictOn True goal evidence = match filter isFinding (failures goal evidence)
  [] => Withheld
  found => NotDecided found

failures : Option Goal -> Evidence -> List Failure
failures goal (NoEvidence why) = [Failure goal why]
failures _ (FromInstance ins) =
  flatMap
    ((Premise goal evidence) => failures (Some goal) evidence)
    (ins.insRequires ++ ins.insSupers)
failures _ (FromGiven _ _ | BuiltIn _) = []

-- The reasons that are the typechecker's judgement of the goal, not a gap in the record.
isFinding : Failure -> Bool
isFinding (Failure _ (NoInstance | AmbiguousInstances _ | UndecidedInterface)) =
  True
isFinding (Failure _ (NoRoute | NotCarried | Unexplained)) = False

covers : Place -> DispatchSite -> Bool
covers place site = match site.dsSpan
  Some (Loc _ line col endLine endCol) =>
    let at = (place.plLine, place.plCol)
    (line, col) <= at && at < (endLine, endCol)
  None => False

-- Of two spans around one place, the one that starts later or ends sooner is inside.
innermostFirst : DispatchSite -> DispatchSite -> Ordering
innermostFirst a b = compare (extent a) (extent b)

extent : DispatchSite -> (Int, Int, Int, Int)
extent site = match site.dsSpan
  Some (Loc _ line col endLine endCol) =>
    (negate line, negate col, endLine, endCol)
  None => (0, 0, 0, 0)

-- The name a use writes; an operator or a literal writes none of its own.
usedName : SiteUse -> Option String
usedName (MethodUse name | CallConstraint name _ | MethodConstraint name _) =
  Some name
usedName (OperatorUse _ | ArithmeticUse | LiteralUse) = None
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "Goal" false) (mem "InstanceFacts" true) (mem "NoEvidenceReason" true) (mem "Premise" true) (mem "SiteUse" true))))
(DData Public "Observation" () ((variant "Observation" (ConNamed (field "obSites" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite")))) (field "obErrors" (TyCon "Int"))))) ())
(DData Public "Place" () ((variant "Place" (ConNamed (field "plLine" (TyCon "Int")) (field "plCol" (TyCon "Int")) (field "plToken" (TyCon "String"))))) ())
(DData Public "Answer" () ((variant "Dispatches" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))) (variant "NoDispatch" (ConPos)) (variant "MayBeUnplaced" (ConPos (TyCon "Int"))) (variant "ErrorsHide" (ConPos)) (variant "NotObserved" (ConPos))) ())
(DData Public "Finding" () ((variant "Finding" (ConPos (TyCon "DispatchSite") (TyCon "Verdict")))) ())
(DData Public "Verdict" () ((variant "Decided" (ConPos (TyCon "Evidence"))) (variant "NotDecided" (ConPos (TyApp (TyCon "List") (TyCon "Failure")))) (variant "Withheld" (ConPos))) ())
(DData Public "Failure" () ((variant "Failure" (ConPos (TyApp (TyCon "Option") (TyCon "Goal")) (TyCon "NoEvidenceReason")))) ())
(DTypeSig true "explainAt" (TyFun (TyCon "Observation") (TyFun (TyCon "Place") (TyCon "Answer"))))
(DFunDef false "explainAt" ((PVar "observed") (PVar "place")) (EMatch (EFieldAccess (EVar "observed") "obSites") (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EVar "NotObserved"))) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PTuple (PVar "placed") (PVar "unplaced")) (EApp (EApp (EVar "partition") (ELam ((PVar "s")) (EApp (EVar "isSome") (EFieldAccess (EVar "s") "dsSpan")))) (EVar "sites"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "sortBy") (EVar "innermostFirst")) (EApp (EApp (EVar "filter") (EApp (EVar "covers") (EVar "place"))) (EVar "placed")))) (DoLet false false (PVar "named") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "s") "dsUse")) (EApp (EVar "Some") (EFieldAccess (EVar "place") "plToken"))))) (EVar "unplaced"))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "here")) (EApp (EVar "isEmpty") (EVar "named")))) (EApp (EApp (EVar "Dispatches") (EApp (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "here"))) (EApp (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "named"))) (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "s") "dsUse")) (EVar "None")))) (EVar "unplaced")) (arm (PList) () (EVar "NoDispatch")) (arm (PVar "nameless") () (EApp (EVar "MayBeUnplaced") (EApp (EVar "length") (EVar "nameless"))))))))))))
(DTypeSig false "judged" (TyFun (TyCon "Observation") (TyFun (TyCon "DispatchSite") (TyCon "Finding"))))
(DFunDef false "judged" ((PVar "observed") (PVar "site")) (EApp (EApp (EVar "Finding") (EVar "site")) (EApp (EApp (EApp (EVar "verdictOn") (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0)))) (EFieldAccess (EVar "site") "dsGoal")) (EFieldAccess (EVar "site") "dsEvidence"))))
(DTypeSig true "verdictOn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Goal")) (TyFun (TyCon "Evidence") (TyCon "Verdict")))))
(DFunDef false "verdictOn" ((PCon "False") (PVar "goal") (PCon "NoEvidence" (PVar "why"))) (EApp (EVar "NotDecided") (EListLit (EApp (EApp (EVar "Failure") (EVar "goal")) (EVar "why")))))
(DFunDef false "verdictOn" ((PCon "False") PWild (PVar "evidence")) (EApp (EVar "Decided") (EVar "evidence")))
(DFunDef false "verdictOn" ((PCon "True") (PVar "goal") (PVar "evidence")) (EMatch (EApp (EApp (EVar "filter") (EVar "isFinding")) (EApp (EApp (EVar "failures") (EVar "goal")) (EVar "evidence"))) (arm (PList) () (EVar "Withheld")) (arm (PVar "found") () (EApp (EVar "NotDecided") (EVar "found")))))
(DTypeSig false "failures" (TyFun (TyApp (TyCon "Option") (TyCon "Goal")) (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "Failure")))))
(DFunDef false "failures" ((PVar "goal") (PCon "NoEvidence" (PVar "why"))) (EListLit (EApp (EApp (EVar "Failure") (EVar "goal")) (EVar "why"))))
(DFunDef false "failures" (PWild (PCon "FromInstance" (PVar "ins"))) (EApp (EApp (EVar "flatMap") (ELam ((PCon "Premise" (PVar "goal") (PVar "evidence"))) (EApp (EApp (EVar "failures") (EApp (EVar "Some") (EVar "goal"))) (EVar "evidence")))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers"))))
(DFunDef false "failures" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild))) (EListLit))
(DTypeSig false "isFinding" (TyFun (TyCon "Failure") (TyCon "Bool")))
(DFunDef false "isFinding" ((PCon "Failure" PWild (POr (PCon "NoInstance") (PCon "AmbiguousInstances" PWild) (PCon "UndecidedInterface")))) (EVar "True"))
(DFunDef false "isFinding" ((PCon "Failure" PWild (POr (PCon "NoRoute") (PCon "NotCarried") (PCon "Unexplained")))) (EVar "False"))
(DTypeSig false "covers" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "covers" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsSpan") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "innermostFirst" (TyFun (TyCon "DispatchSite") (TyFun (TyCon "DispatchSite") (TyCon "Ordering"))))
(DFunDef false "innermostFirst" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "extent") (EVar "a"))) (EApp (EVar "extent") (EVar "b"))))
(DTypeSig false "extent" (TyFun (TyCon "DispatchSite") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "extent" ((PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsSpan") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (ETuple (EApp (EVar "negate") (EVar "line")) (EApp (EVar "negate") (EVar "col")) (EVar "endLine") (EVar "endCol"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))))
(DTypeSig false "usedName" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedName" ((POr (PCon "MethodUse" (PVar "name")) (PCon "CallConstraint" (PVar "name") PWild) (PCon "MethodConstraint" (PVar "name") PWild))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "usedName" ((POr (PCon "OperatorUse" PWild) (PCon "ArithmeticUse") (PCon "LiteralUse"))) (EVar "None"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "Goal" false) (mem "InstanceFacts" true) (mem "NoEvidenceReason" true) (mem "Premise" true) (mem "SiteUse" true))))
(DData Public "Observation" () ((variant "Observation" (ConNamed (field "obSites" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite")))) (field "obErrors" (TyCon "Int"))))) ())
(DData Public "Place" () ((variant "Place" (ConNamed (field "plLine" (TyCon "Int")) (field "plCol" (TyCon "Int")) (field "plToken" (TyCon "String"))))) ())
(DData Public "Answer" () ((variant "Dispatches" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))) (variant "NoDispatch" (ConPos)) (variant "MayBeUnplaced" (ConPos (TyCon "Int"))) (variant "ErrorsHide" (ConPos)) (variant "NotObserved" (ConPos))) ())
(DData Public "Finding" () ((variant "Finding" (ConPos (TyCon "DispatchSite") (TyCon "Verdict")))) ())
(DData Public "Verdict" () ((variant "Decided" (ConPos (TyCon "Evidence"))) (variant "NotDecided" (ConPos (TyApp (TyCon "List") (TyCon "Failure")))) (variant "Withheld" (ConPos))) ())
(DData Public "Failure" () ((variant "Failure" (ConPos (TyApp (TyCon "Option") (TyCon "Goal")) (TyCon "NoEvidenceReason")))) ())
(DTypeSig true "explainAt" (TyFun (TyCon "Observation") (TyFun (TyCon "Place") (TyCon "Answer"))))
(DFunDef false "explainAt" ((PVar "observed") (PVar "place")) (EMatch (EFieldAccess (EVar "observed") "obSites") (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EVar "NotObserved"))) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PTuple (PVar "placed") (PVar "unplaced")) (EApp (EApp (EVar "partition") (ELam ((PVar "s")) (EApp (EVar "isSome") (EFieldAccess (EVar "s") "dsSpan")))) (EVar "sites"))) (DoLet false false (PVar "here") (EApp (EApp (EVar "sortBy") (EVar "innermostFirst")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "covers") (EVar "place"))) (EVar "placed")))) (DoLet false false (PVar "named") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "s") "dsUse")) (EApp (EVar "Some") (EFieldAccess (EVar "place") "plToken"))))) (EVar "unplaced"))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "here")) (EApp (EMethodRef "isEmpty") (EVar "named")))) (EApp (EApp (EVar "Dispatches") (EApp (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "here"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "named"))) (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "s") "dsUse")) (EVar "None")))) (EVar "unplaced")) (arm (PList) () (EVar "NoDispatch")) (arm (PVar "nameless") () (EApp (EVar "MayBeUnplaced") (EApp (EMethodRef "length") (EVar "nameless"))))))))))))
(DTypeSig false "judged" (TyFun (TyCon "Observation") (TyFun (TyCon "DispatchSite") (TyCon "Finding"))))
(DFunDef false "judged" ((PVar "observed") (PVar "site")) (EApp (EApp (EVar "Finding") (EVar "site")) (EApp (EApp (EApp (EVar "verdictOn") (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0)))) (EFieldAccess (EVar "site") "dsGoal")) (EFieldAccess (EVar "site") "dsEvidence"))))
(DTypeSig true "verdictOn" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "Goal")) (TyFun (TyCon "Evidence") (TyCon "Verdict")))))
(DFunDef false "verdictOn" ((PCon "False") (PVar "goal") (PCon "NoEvidence" (PVar "why"))) (EApp (EVar "NotDecided") (EListLit (EApp (EApp (EVar "Failure") (EVar "goal")) (EVar "why")))))
(DFunDef false "verdictOn" ((PCon "False") PWild (PVar "evidence")) (EApp (EVar "Decided") (EVar "evidence")))
(DFunDef false "verdictOn" ((PCon "True") (PVar "goal") (PVar "evidence")) (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isFinding")) (EApp (EApp (EVar "failures") (EVar "goal")) (EVar "evidence"))) (arm (PList) () (EVar "Withheld")) (arm (PVar "found") () (EApp (EVar "NotDecided") (EVar "found")))))
(DTypeSig false "failures" (TyFun (TyApp (TyCon "Option") (TyCon "Goal")) (TyFun (TyCon "Evidence") (TyApp (TyCon "List") (TyCon "Failure")))))
(DFunDef false "failures" ((PVar "goal") (PCon "NoEvidence" (PVar "why"))) (EListLit (EApp (EApp (EVar "Failure") (EVar "goal")) (EVar "why"))))
(DFunDef false "failures" (PWild (PCon "FromInstance" (PVar "ins"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PCon "Premise" (PVar "goal") (PVar "evidence"))) (EApp (EApp (EVar "failures") (EApp (EVar "Some") (EVar "goal"))) (EVar "evidence")))) (EBinOp "++" (EFieldAccess (EVar "ins") "insRequires") (EFieldAccess (EVar "ins") "insSupers"))))
(DFunDef false "failures" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild))) (EListLit))
(DTypeSig false "isFinding" (TyFun (TyCon "Failure") (TyCon "Bool")))
(DFunDef false "isFinding" ((PCon "Failure" PWild (POr (PCon "NoInstance") (PCon "AmbiguousInstances" PWild) (PCon "UndecidedInterface")))) (EVar "True"))
(DFunDef false "isFinding" ((PCon "Failure" PWild (POr (PCon "NoRoute") (PCon "NotCarried") (PCon "Unexplained")))) (EVar "False"))
(DTypeSig false "covers" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "covers" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsSpan") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol"))))))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "innermostFirst" (TyFun (TyCon "DispatchSite") (TyFun (TyCon "DispatchSite") (TyCon "Ordering"))))
(DFunDef false "innermostFirst" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "extent") (EVar "a"))) (EApp (EVar "extent") (EVar "b"))))
(DTypeSig false "extent" (TyFun (TyCon "DispatchSite") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "extent" ((PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsSpan") (arm (PCon "Some" (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) () (ETuple (EApp (EMethodRef "negate") (EVar "line")) (EApp (EMethodRef "negate") (EVar "col")) (EVar "endLine") (EVar "endCol"))) (arm (PCon "None") () (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))))
(DTypeSig false "usedName" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedName" ((POr (PCon "MethodUse" (PVar "name")) (PCon "CallConstraint" (PVar "name") PWild) (PCon "MethodConstraint" (PVar "name") PWild))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "usedName" ((POr (PCon "OperatorUse" PWild) (PCon "ArithmeticUse") (PCon "LiteralUse"))) (EVar "None"))
