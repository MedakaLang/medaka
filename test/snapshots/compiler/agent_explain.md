# META
source_lines=150
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/agent_explain.mdk — which interface dispatches a source position belongs
-- to, and what may be said of each.
--
-- The dispatches are the typechecker's own record (`types.dispatch_evidence`); nothing is
-- decided here.  An answer is one of three things: the evidence the compiler holds, why it
-- chose nothing, or a refusal to say.
import frontend.ast.{Loc(..)}
import frontend.desugar.{notationMethods}
import support.util.{contains}
import types.dispatch_evidence.{
  DispatchSite(..), Evidence(..), Goal, InstanceFacts(..), NoEvidenceReason(..),
  Premise(..), SitePlace(..), SiteUse(..)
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
  -- the dispatches of the token at the place; where it has none, those of the token's name
  -- that have no recorded position and so may be the ones there
  | Dispatches (List Finding) (List Finding)
  -- the module was checked whole and dispatches nothing at the place
  | NoDispatch
  -- none was recorded at that token, but this many of the module's have no token of their
  -- own and may be what it writes: those beside the place are listed
  | NotKnown (List Finding) Int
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
    let here = filter (writtenAt place) sites
    let named =
      if isEmpty here then filter (namedOnly place.plToken) sites else []
    if not (isEmpty here && isEmpty named) then
      Dispatches (map (judged observed) here) (map (judged observed) named)
    else if observed.obErrors > 0 then
      ErrorsHide
    else match filter (mayStandFor place.plToken) sites
      [] => NoDispatch
      some =>
        NotKnown
          (map (judged observed) (filter (near place) some))
          (length some)

{- | Every dispatch the check recorded for the module, each with what may be said of
   it, or `None` where the check recorded nothing of the module. -}
export
explainAll : Observation -> Option (List Finding)
explainAll observed = map (map (judged observed)) observed.obSites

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

writtenAt : Place -> DispatchSite -> Bool
writtenAt place site = match site.dsPlace
  AtToken span => covers place span
  InNotation _ | Unplaced => False

namedOnly : String -> DispatchSite -> Bool
namedOnly token site = match site.dsPlace
  Unplaced => usedName site.dsUse == Some token
  AtToken _ | InNotation _ => False

-- Whether a use with no token of its own may be what [token] writes.
mayStandFor : String -> DispatchSite -> Bool
mayStandFor token site = match site.dsPlace
  InNotation _ =>
    option
      True
      (method => contains method (notationMethods token))
      (usedMethod site.dsUse)
  Unplaced => usedName site.dsUse == None
  AtToken _ => False

-- Whether the expression recorded for a notation is around the place or starts on its line.
near : Place -> DispatchSite -> Bool
near place site = match site.dsPlace
  InNotation (Some (span@(Loc _ line _ _ _))) =>
    line == place.plLine || covers place span
  InNotation None | AtToken _ | Unplaced => False

covers : Place -> Loc -> Bool
covers place (Loc _ line col endLine endCol) =
  let at = (place.plLine, place.plCol)
  (line, col) <= at && at < (endLine, endCol)

-- The name a use writes; an operator or a literal writes none of its own.
usedName : SiteUse -> Option String
usedName (MethodUse name | CallConstraint name _ | MethodConstraint name _) =
  Some name
usedName (OperatorUse _ | ArithmeticUse | LiteralUse) = None

usedMethod : SiteUse -> Option String
usedMethod (OperatorUse method) = Some method
usedMethod use = usedName use
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "notationMethods" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "Goal" false) (mem "InstanceFacts" true) (mem "NoEvidenceReason" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true))))
(DData Public "Observation" () ((variant "Observation" (ConNamed (field "obSites" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite")))) (field "obErrors" (TyCon "Int"))))) ())
(DData Public "Place" () ((variant "Place" (ConNamed (field "plLine" (TyCon "Int")) (field "plCol" (TyCon "Int")) (field "plToken" (TyCon "String"))))) ())
(DData Public "Answer" () ((variant "Dispatches" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))) (variant "NoDispatch" (ConPos)) (variant "NotKnown" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int"))) (variant "ErrorsHide" (ConPos)) (variant "NotObserved" (ConPos))) ())
(DData Public "Finding" () ((variant "Finding" (ConPos (TyCon "DispatchSite") (TyCon "Verdict")))) ())
(DData Public "Verdict" () ((variant "Decided" (ConPos (TyCon "Evidence"))) (variant "NotDecided" (ConPos (TyApp (TyCon "List") (TyCon "Failure")))) (variant "Withheld" (ConPos))) ())
(DData Public "Failure" () ((variant "Failure" (ConPos (TyApp (TyCon "Option") (TyCon "Goal")) (TyCon "NoEvidenceReason")))) ())
(DTypeSig true "explainAt" (TyFun (TyCon "Observation") (TyFun (TyCon "Place") (TyCon "Answer"))))
(DFunDef false "explainAt" ((PVar "observed") (PVar "place")) (EMatch (EFieldAccess (EVar "observed") "obSites") (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EVar "NotObserved"))) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "filter") (EApp (EVar "writtenAt") (EVar "place"))) (EVar "sites"))) (DoLet false false (PVar "named") (EIf (EApp (EVar "isEmpty") (EVar "here")) (EApp (EApp (EVar "filter") (EApp (EVar "namedOnly") (EFieldAccess (EVar "place") "plToken"))) (EVar "sites")) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "here")) (EApp (EVar "isEmpty") (EVar "named")))) (EApp (EApp (EVar "Dispatches") (EApp (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "here"))) (EApp (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "named"))) (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "mayStandFor") (EFieldAccess (EVar "place") "plToken"))) (EVar "sites")) (arm (PList) () (EVar "NoDispatch")) (arm (PVar "some") () (EApp (EApp (EVar "NotKnown") (EApp (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed"))) (EApp (EApp (EVar "filter") (EApp (EVar "near") (EVar "place"))) (EVar "some")))) (EApp (EVar "length") (EVar "some"))))))))))))
(DTypeSig true "explainAll" (TyFun (TyCon "Observation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "explainAll" ((PVar "observed")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "judged") (EVar "observed")))) (EFieldAccess (EVar "observed") "obSites")))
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
(DTypeSig false "writtenAt" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "writtenAt" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "AtToken" (PVar "span")) () (EApp (EApp (EVar "covers") (EVar "place")) (EVar "span"))) (arm (POr (PCon "InNotation" PWild) (PCon "Unplaced")) () (EVar "False"))))
(DTypeSig false "namedOnly" (TyFun (TyCon "String") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "namedOnly" ((PVar "token") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "Unplaced") () (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "site") "dsUse")) (EApp (EVar "Some") (EVar "token")))) (arm (POr (PCon "AtToken" PWild) (PCon "InNotation" PWild)) () (EVar "False"))))
(DTypeSig false "mayStandFor" (TyFun (TyCon "String") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "mayStandFor" ((PVar "token") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "InNotation" PWild) () (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "method")) (EApp (EApp (EVar "contains") (EVar "method")) (EApp (EVar "notationMethods") (EVar "token"))))) (EApp (EVar "usedMethod") (EFieldAccess (EVar "site") "dsUse")))) (arm (PCon "Unplaced") () (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "site") "dsUse")) (EVar "None"))) (arm (PCon "AtToken" PWild) () (EVar "False"))))
(DTypeSig false "near" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "near" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "InNotation" (PCon "Some" (PAs "span" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) () (EBinOp "||" (EBinOp "==" (EVar "line") (EFieldAccess (EVar "place") "plLine")) (EApp (EApp (EVar "covers") (EVar "place")) (EVar "span")))) (arm (POr (PCon "InNotation" (PCon "None")) (PCon "AtToken" PWild) (PCon "Unplaced")) () (EVar "False"))))
(DTypeSig false "covers" (TyFun (TyCon "Place") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "covers" ((PVar "place") (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol")))))))
(DTypeSig false "usedName" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedName" ((POr (PCon "MethodUse" (PVar "name")) (PCon "CallConstraint" (PVar "name") PWild) (PCon "MethodConstraint" (PVar "name") PWild))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "usedName" ((POr (PCon "OperatorUse" PWild) (PCon "ArithmeticUse") (PCon "LiteralUse"))) (EVar "None"))
(DTypeSig false "usedMethod" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedMethod" ((PCon "OperatorUse" (PVar "method"))) (EApp (EVar "Some") (EVar "method")))
(DFunDef false "usedMethod" ((PVar "use")) (EApp (EVar "usedName") (EVar "use")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "notationMethods" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "Goal" false) (mem "InstanceFacts" true) (mem "NoEvidenceReason" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true))))
(DData Public "Observation" () ((variant "Observation" (ConNamed (field "obSites" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispatchSite")))) (field "obErrors" (TyCon "Int"))))) ())
(DData Public "Place" () ((variant "Place" (ConNamed (field "plLine" (TyCon "Int")) (field "plCol" (TyCon "Int")) (field "plToken" (TyCon "String"))))) ())
(DData Public "Answer" () ((variant "Dispatches" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding")))) (variant "NoDispatch" (ConPos)) (variant "NotKnown" (ConPos (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int"))) (variant "ErrorsHide" (ConPos)) (variant "NotObserved" (ConPos))) ())
(DData Public "Finding" () ((variant "Finding" (ConPos (TyCon "DispatchSite") (TyCon "Verdict")))) ())
(DData Public "Verdict" () ((variant "Decided" (ConPos (TyCon "Evidence"))) (variant "NotDecided" (ConPos (TyApp (TyCon "List") (TyCon "Failure")))) (variant "Withheld" (ConPos))) ())
(DData Public "Failure" () ((variant "Failure" (ConPos (TyApp (TyCon "Option") (TyCon "Goal")) (TyCon "NoEvidenceReason")))) ())
(DTypeSig true "explainAt" (TyFun (TyCon "Observation") (TyFun (TyCon "Place") (TyCon "Answer"))))
(DFunDef false "explainAt" ((PVar "observed") (PVar "place")) (EMatch (EFieldAccess (EVar "observed") "obSites") (arm (PCon "None") () (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EVar "NotObserved"))) (arm (PCon "Some" (PVar "sites")) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EMethodRef "filter") (EApp (EVar "writtenAt") (EVar "place"))) (EVar "sites"))) (DoLet false false (PVar "named") (EIf (EApp (EMethodRef "isEmpty") (EVar "here")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "namedOnly") (EFieldAccess (EVar "place") "plToken"))) (EVar "sites")) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "here")) (EApp (EMethodRef "isEmpty") (EVar "named")))) (EApp (EApp (EVar "Dispatches") (EApp (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "here"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed"))) (EVar "named"))) (EIf (EBinOp ">" (EFieldAccess (EVar "observed") "obErrors") (ELit (LInt 0))) (EVar "ErrorsHide") (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EVar "mayStandFor") (EFieldAccess (EVar "place") "plToken"))) (EVar "sites")) (arm (PList) () (EVar "NoDispatch")) (arm (PVar "some") () (EApp (EApp (EVar "NotKnown") (EApp (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed"))) (EApp (EApp (EMethodRef "filter") (EApp (EVar "near") (EVar "place"))) (EVar "some")))) (EApp (EMethodRef "length") (EVar "some"))))))))))))
(DTypeSig true "explainAll" (TyFun (TyCon "Observation") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "explainAll" ((PVar "observed")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "judged") (EVar "observed")))) (EFieldAccess (EVar "observed") "obSites")))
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
(DTypeSig false "writtenAt" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "writtenAt" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "AtToken" (PVar "span")) () (EApp (EApp (EVar "covers") (EVar "place")) (EVar "span"))) (arm (POr (PCon "InNotation" PWild) (PCon "Unplaced")) () (EVar "False"))))
(DTypeSig false "namedOnly" (TyFun (TyCon "String") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "namedOnly" ((PVar "token") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "Unplaced") () (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "site") "dsUse")) (EApp (EVar "Some") (EVar "token")))) (arm (POr (PCon "AtToken" PWild) (PCon "InNotation" PWild)) () (EVar "False"))))
(DTypeSig false "mayStandFor" (TyFun (TyCon "String") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "mayStandFor" ((PVar "token") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "InNotation" PWild) () (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "method")) (EApp (EApp (EVar "contains") (EVar "method")) (EApp (EVar "notationMethods") (EVar "token"))))) (EApp (EVar "usedMethod") (EFieldAccess (EVar "site") "dsUse")))) (arm (PCon "Unplaced") () (EBinOp "==" (EApp (EVar "usedName") (EFieldAccess (EVar "site") "dsUse")) (EVar "None"))) (arm (PCon "AtToken" PWild) () (EVar "False"))))
(DTypeSig false "near" (TyFun (TyCon "Place") (TyFun (TyCon "DispatchSite") (TyCon "Bool"))))
(DFunDef false "near" ((PVar "place") (PVar "site")) (EMatch (EFieldAccess (EVar "site") "dsPlace") (arm (PCon "InNotation" (PCon "Some" (PAs "span" (PCon "Loc" PWild (PVar "line") PWild PWild PWild)))) () (EBinOp "||" (EBinOp "==" (EVar "line") (EFieldAccess (EVar "place") "plLine")) (EApp (EApp (EVar "covers") (EVar "place")) (EVar "span")))) (arm (POr (PCon "InNotation" (PCon "None")) (PCon "AtToken" PWild) (PCon "Unplaced")) () (EVar "False"))))
(DTypeSig false "covers" (TyFun (TyCon "Place") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "covers" ((PVar "place") (PCon "Loc" PWild (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EBlock (DoLet false false (PVar "at") (ETuple (EFieldAccess (EVar "place") "plLine") (EFieldAccess (EVar "place") "plCol"))) (DoExpr (EBinOp "&&" (EBinOp "<=" (ETuple (EVar "line") (EVar "col")) (EVar "at")) (EBinOp "<" (EVar "at") (ETuple (EVar "endLine") (EVar "endCol")))))))
(DTypeSig false "usedName" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedName" ((POr (PCon "MethodUse" (PVar "name")) (PCon "CallConstraint" (PVar "name") PWild) (PCon "MethodConstraint" (PVar "name") PWild))) (EApp (EVar "Some") (EVar "name")))
(DFunDef false "usedName" ((POr (PCon "OperatorUse" PWild) (PCon "ArithmeticUse") (PCon "LiteralUse"))) (EVar "None"))
(DTypeSig false "usedMethod" (TyFun (TyCon "SiteUse") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "usedMethod" ((PCon "OperatorUse" (PVar "method"))) (EApp (EVar "Some") (EVar "method")))
(DFunDef false "usedMethod" ((PVar "use")) (EApp (EVar "usedName") (EVar "use")))
