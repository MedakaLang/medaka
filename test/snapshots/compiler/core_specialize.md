# META
source_lines=267
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Pat(..), Route(..)}
import list.{reverse}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram(..),
  DeclFacts,
  MethodEvidence(..),
  leadingDictParams,
  originModule,
}
import ir.core_walk.{bindName, bindPats, foldExpr, rewriteExprScoped}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omLookup
}
import support.util.{lenKey, preludeModuleId, joinWith}
import types.symbol_origins.{SymbolOrigin(..)}

-- Dictionary specialization preserves the generic ABI, including the witness
-- parameter. Only calls proved to supply the selected witness enter a worker.
-- Keeping source binder ids is intentional: as with default-method copies, the
-- worker's binders retain exactly the source's runtime types and representations.

public export data SpecializeBudget = SpecializeBudget {
  maxBodyExpressions : Int,
  maxWorkers : Int,
  maxWorkersPerFunction : Int,
  maxAddedExpressions : Int,
}

export
defaultSpecializeBudget : SpecializeBudget
defaultSpecializeBudget = SpecializeBudget {
  maxBodyExpressions = 96,
  maxWorkers = 16,
  maxWorkersPerFunction = 2,
  maxAddedExpressions = 768,
}

data Candidate = Candidate {
  source : CBind,
  valueArity : Int,
  expressions : Int,
}

data Selection = Selection {
  workers : List CBind,
  names : OrdMap String,
  counts : OrdMap Int,
  usedWorkers : Int,
  usedExpressions : Int,
}

export
specializeDictionaries : List String -> CProgram -> CProgram
specializeDictionaries = specializeWith defaultSpecializeBudget

-- Selection is bounded and sees only original calls, never newly made workers.
-- The prelude's original bodies and impl bodies remain program-independent.
export
specializeWith : SpecializeBudget -> List String -> CProgram -> CProgram
specializeWith budget excluded (prog@(CProgram binds ca ct impls mc facts)) =
  match facts.factSymbolOrigins
    None => prog
    Some origins =>
      let denied = omFromNames excluded omEmpty
      let candidates = fold (candidateRow budget denied) omEmpty binds
      let occupied = omFromNames (map bindName binds ++ map fst ca) omEmpty
      let state = Ref Selection {
        workers = [],
        names = omEmpty,
        counts = omEmpty,
        usedWorkers = 0,
        usedExpressions = 0,
      }
      let rewritten =
        map (rewriteCaller budget candidates occupied state facts) binds
      let workers = reverse (!state).workers
      let functions =
        fold
          (acc worker =>
            let name = bindName worker
            omInsert name (GeneratedOrigin "dictionary-worker" [name]) acc)
          origins.functions
          workers
      CProgram (rewritten ++ workers) ca ct impls mc { facts |
        factSymbolOrigins = Some ({ origins | functions = functions }),
      }

candidateRow : SpecializeBudget ->
  OrdMap Unit ->
  OrdMap Candidate ->
  CBind ->
  OrdMap Candidate
candidateRow budget denied acc (b@(CBind name clauses _ _)) =
  if omHasKey name denied then
    acc
  else match clauses
    (CClause pats _) :: _ if leadingDictParams pats == 1 && length pats > 1 =>
      let arity = length pats - 1
      let expressions =
        fold (n (CClause _ body) => foldExpr (k _ => k + 1) n body) 0 clauses
      if expressions <= budget.maxBodyExpressions
        && all (eligibleClause arity) clauses then
        let opportunities = map (clauseOpportunities name) clauses
        if any fst opportunities && any snd opportunities then
          omInsert
            name
            Candidate {
              source = b,
              valueArity = arity,
              expressions = expressions,
            }
            acc
        else
          acc
      else
        acc
    _ => acc

eligibleClause : Int -> CClause -> Bool
eligibleClause arity (CClause pats _) =
  leadingDictParams pats == 1 && length pats == arity + 1

clauseOpportunities : String -> CClause -> (Bool, Bool)
clauseOpportunities name (CClause ((PVar dict _ _) :: values) body) =
  let found = Ref (False, False)
  let _ =
    rewriteExprScoped
      (scope e =>
        match e
          CMethod _ ev =>
            if visibleGiven dict scope ev.meDispatch then
              found := (fst !found, True)
          CApp (CDict target [actual]) _ _ =>
            if recursiveGiven name dict scope target actual then
              found := (True, snd !found)
          _ => ()
        e)
      (bindPats values omEmpty)
      body
  !found
clauseOpportunities _ _ = (False, False)

-- Only fully closed, prerequisite-free dictionaries are admitted. Superclass
-- evidence is retained in full; projections inside the worker stay generic.
closedKey : Route -> Option String
closedKey (RKey word [] supers) = do
  keys <- traverse closedKey supers
  Some (lenKey word ++ joinWith "" (map lenKey keys))
closedKey _ = None

rewriteCaller : SpecializeBudget ->
  OrdMap Candidate ->
  OrdMap Unit ->
  Ref Selection ->
  DeclFacts ->
  CBind ->
  CBind
rewriteCaller budget candidates occupied state facts (b@(CBind name clauses site bid)) =
  if originModule facts name == preludeModuleId then
    b
  else
    CBind
      name
      (map
        (rewriteClause (selectSite budget candidates occupied state))
        clauses)
      site
      bid

rewriteClause : (OrdMap Unit -> CExpr -> CExpr) -> CClause -> CClause
rewriteClause f (CClause pats body) =
  CClause pats (rewriteExprScoped f (bindPats pats omEmpty) body)

selectSite : SpecializeBudget ->
  OrdMap Candidate ->
  OrdMap Unit ->
  Ref Selection ->
  OrdMap Unit ->
  CExpr ->
  CExpr
selectSite budget candidates occupied state scope (e@(CApp (CDict name [route]) args site)) =
  if omHasKey name scope then
    e
  else match (omLookup name candidates, closedKey route)
    (Some candidate, Some key) if length args == candidate.valueArity =>
      let identity = lenKey name ++ key
      match omLookup identity (!state).names
        Some worker => CApp (CDict worker [route]) args site
        None =>
          let worker = "$specialize$" ++ identity
          if admits budget candidate name !state
            && not (omHasKey worker occupied) then
            let clone = specializeWorker worker route candidate.source
            let old = !state
            state := { old |
              workers = clone :: old.workers,
              names = omInsert identity worker old.names,
              counts =
                omInsert
                  name
                  (1 + optionOr 0 (omLookup name old.counts))
                  old.counts,
              usedWorkers = old.usedWorkers + 1,
              usedExpressions = old.usedExpressions + candidate.expressions,
            }
            CApp (CDict worker [route]) args site
          else
            e
    _ => e
selectSite _ _ _ _ _ e = e

admits : SpecializeBudget -> Candidate -> String -> Selection -> Bool
admits budget candidate name state =
  state.usedWorkers < budget.maxWorkers
    && optionOr 0 (omLookup name state.counts) < budget.maxWorkersPerFunction
    && state.usedExpressions + candidate.expressions
      <= budget.maxAddedExpressions

specializeWorker : String -> Route -> CBind -> CBind
specializeWorker worker route (CBind name clauses site bid) =
  CBind worker (map (workerClause name worker route) clauses) site bid

workerClause : String -> String -> Route -> CClause -> CClause
workerClause name worker route (CClause (pats@((PVar dict _ _) :: values)) body) =
  -- The witness parameter is in scope, not shadowed. The scoped walk adds only
  -- inner binders, which must inhibit substitution when they reuse its name.
  CClause
    pats
    (rewriteExprScoped
      (workerSite name worker dict route)
      (bindPats values omEmpty)
      body)
workerClause _ _ _ clause = clause

given : String -> Route -> Bool
given dict (RDict name) = dict == name
given dict (RDictFwd name) = dict == name
given _ _ = False

visibleGiven : String -> OrdMap Unit -> Route -> Bool
visibleGiven dict scope route = not (omHasKey dict scope) && given dict route

recursiveGiven : String -> String -> OrdMap Unit -> String -> Route -> Bool
recursiveGiven name dict scope target actual =
  target == name && not (omHasKey name scope) && visibleGiven dict scope actual

workerSite : String ->
  String ->
  String ->
  Route ->
  OrdMap Unit ->
  CExpr ->
  CExpr
workerSite _ _ dict route scope (e@(CMethod method ev)) =
  if visibleGiven dict scope ev.meDispatch then
    CMethod method { ev | meDispatch = route, mePrereqs = [] }
  else
    e
workerSite name worker dict _ scope (e@(CApp (CDict target [actual]) args site)) =
  if recursiveGiven name dict scope target actual then
    CApp (CDict worker [actual]) args site
  else
    e
workerSite _ _ _ _ _ e = e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 16))) (fa "maxWorkersPerFunction" (ELit (LInt 2))) (fa "maxAddedExpressions" (ELit (LInt 768))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "candidateRow") (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))))))) (DoLet false false (PVar "rewritten") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "state")) "workers"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EListLit (EVar "name")))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))
(DTypeSig false "candidateRow" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Candidate")))))))
(DFunDef false "candidateRow" ((PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EVar "acc") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp ">" (EApp (EVar "length") (EVar "pats")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (ELit (LInt 1)))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EApp (EVar "all") (EApp (EVar "eligibleClause") (EVar "arity"))) (EVar "clauses"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EVar "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "fst")) (EVar "opportunities")) (EApp (EApp (EVar "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions"))))) (EVar "acc")) (EVar "acc")))) (EVar "acc"))))) (arm PWild () (EVar "acc")))))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "eligibleClause" ((PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))))))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values")) (PVar "body"))) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DFunDef false "clauseOpportunities" (PWild PWild) (ETuple (EVar "False") (EVar "False")))
(DTypeSig false "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PCon "RKey" (PVar "word") (PList) (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "closedKey")) (EVar "supers"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "lenKey")) (EVar "keys"))))))))
(DFunDef false "closedKey" (PWild) (EVar "None"))
(DTypeSig false "rewriteCaller" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "rewriteCaller" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EIf (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "preludeModuleId")) (EVar "b") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")))) (EVar "clauses"))) (EVar "site")) (EVar "bid"))))
(DTypeSig false "rewriteClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClause" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "selectSite" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "selectSite" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PList (PVar "route"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "e") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (EApp (EVar "closedKey") (EVar "route"))) (arm (PTuple (PCon "Some" (PVar "candidate")) (PCon "Some" (PVar "key"))) ((GBool (EBinOp "==" (EApp (EVar "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (ELit (LString "$specialize$")) (EVar "identity"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "admits") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "route")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site")))) (EVar "e"))))))))) (arm PWild () (EVar "e")))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "admits" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyCon "Bool"))))))
(DFunDef false "admits" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EBinOp "<" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction"))) (EBinOp "<=" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions"))))
(DTypeSig false "specializeWorker" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "specializeWorker" ((PVar "worker") (PVar "route") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "workerClause") (EVar "name")) (EVar "worker")) (EVar "route"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "workerClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyCon "CClause") (TyCon "CClause"))))))
(DFunDef false "workerClause" ((PVar "name") (PVar "worker") (PVar "route") (PCon "CClause" (PAs "pats" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values"))) (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "workerSite") (EVar "name")) (EVar "worker")) (EVar "dict")) (EVar "route"))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))))
(DFunDef false "workerClause" (PWild PWild PWild (PVar "clause")) (EVar "clause"))
(DTypeSig false "given" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "given" ((PVar "dict") (PCon "RDict" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" ((PVar "dict") (PCon "RDictFwd" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" (PWild PWild) (EVar "False"))
(DTypeSig false "visibleGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "visibleGiven" ((PVar "dict") (PVar "scope") (PVar "route")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dict")) (EVar "scope"))) (EApp (EApp (EVar "given") (EVar "dict")) (EVar "route"))))
(DTypeSig false "recursiveGiven" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool")))))))
(DFunDef false "recursiveGiven" ((PVar "name") (PVar "dict") (PVar "scope") (PVar "target") (PVar "actual")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "target") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EVar "actual"))))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "workerSite" (PWild PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit))))) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "dict") PWild (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "actual")))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" false) (mem "MethodEvidence" true) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 16))) (fa "maxWorkersPerFunction" (ELit (LInt 2))) (fa "maxAddedExpressions" (ELit (LInt 768))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EVar "prog")) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "candidateRow") (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))))))) (DoLet false false (PVar "rewritten") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "state")) "workers"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EListLit (EVar "name")))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))))))))
(DTypeSig false "candidateRow" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Candidate")))))))
(DFunDef false "candidateRow" ((PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EVar "acc") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp ">" (EApp (EMethodRef "length") (EVar "pats")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (ELit (LInt 1)))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "<=" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EApp (EDictApp "all") (EApp (EVar "eligibleClause") (EVar "arity"))) (EVar "clauses"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "fst")) (EVar "opportunities")) (EApp (EApp (EDictApp "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions"))))) (EVar "acc")) (EVar "acc")))) (EVar "acc"))))) (arm PWild () (EVar "acc")))))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "eligibleClause" ((PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))))))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values")) (PVar "body"))) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DFunDef false "clauseOpportunities" (PWild PWild) (ETuple (EVar "False") (EVar "False")))
(DTypeSig false "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PCon "RKey" (PVar "word") (PList) (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "closedKey")) (EVar "supers"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "lenKey")) (EVar "keys"))))))))
(DFunDef false "closedKey" (PWild) (EVar "None"))
(DTypeSig false "rewriteCaller" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "rewriteCaller" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EIf (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "preludeModuleId")) (EVar "b") (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")))) (EVar "clauses"))) (EVar "site")) (EVar "bid"))))
(DTypeSig false "rewriteClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClause" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "selectSite" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Candidate")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "selectSite" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PList (PVar "route"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EVar "e") (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (EApp (EVar "closedKey") (EVar "route"))) (arm (PTuple (PCon "Some" (PVar "candidate")) (PCon "Some" (PVar "key"))) ((GBool (EBinOp "==" (EApp (EMethodRef "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (ELit (LString "$specialize$")) (EVar "identity"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "admits") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "route")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site")))) (EVar "e"))))))))) (arm PWild () (EVar "e")))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "admits" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyCon "Bool"))))))
(DFunDef false "admits" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EBinOp "<" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction"))) (EBinOp "<=" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions"))))
(DTypeSig false "specializeWorker" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "specializeWorker" ((PVar "worker") (PVar "route") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "workerClause") (EVar "name")) (EVar "worker")) (EVar "route"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "workerClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyCon "CClause") (TyCon "CClause"))))))
(DFunDef false "workerClause" ((PVar "name") (PVar "worker") (PVar "route") (PCon "CClause" (PAs "pats" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values"))) (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "workerSite") (EVar "name")) (EVar "worker")) (EVar "dict")) (EVar "route"))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))))
(DFunDef false "workerClause" (PWild PWild PWild (PVar "clause")) (EVar "clause"))
(DTypeSig false "given" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "given" ((PVar "dict") (PCon "RDict" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" ((PVar "dict") (PCon "RDictFwd" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" (PWild PWild) (EVar "False"))
(DTypeSig false "visibleGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "visibleGiven" ((PVar "dict") (PVar "scope") (PVar "route")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dict")) (EVar "scope"))) (EApp (EApp (EVar "given") (EVar "dict")) (EVar "route"))))
(DTypeSig false "recursiveGiven" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool")))))))
(DFunDef false "recursiveGiven" ((PVar "name") (PVar "dict") (PVar "scope") (PVar "target") (PVar "actual")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "target") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EVar "actual"))))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "workerSite" (PWild PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit))))) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "dict") PWild (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "actual")))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
