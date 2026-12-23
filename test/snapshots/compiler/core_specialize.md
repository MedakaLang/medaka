# META
source_lines=506
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Pat(..), Route(..)}
import list.{reverse}
import ir.core_specialize_report.{
  SpecializeDecision(..), renderSpecializeReport
}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram(..),
  DeclFacts(..),
  LinkedRows(..),
  MethodEvidence(..),
  unitTag,
  leadingDictParams,
  originModule,
}
import ir.core_opt_inline.{isSited, raisesUnsited}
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
  maxWorkers = 64,
  maxWorkersPerFunction = 6,
  maxAddedExpressions = 4096,
}

-- [recursive] says the body calls itself with its given.  A call site in the
-- program's own bindings selects a recursive candidate, one that [raises] when
-- the call has a source location, or any candidate when
-- the call passes a lambda: the worker reads no dictionary, so the inliner can
-- carry the lambda into its body (P7) and on to a loop the body calls.  A site
-- inside a worker, whose given is then a constant, selects any.  [raises] says
-- the body can abort at a place that names no source location: the worker reads
-- no dictionary, so the inliner can give the abort the call's location (P8).
data Candidate = Candidate {
  source : CBind,
  valueArity : Int,
  expressions : Int,
  recursive : Bool,
  raises : Bool,
}

data Selection = Selection {
  workers : List CBind,
  names : OrdMap String,
  -- each worker's name to the function it is a copy of
  sources : OrdMap String,
  counts : OrdMap Int,
  usedWorkers : Int,
  usedExpressions : Int,
  reporting : Bool,
  decisions : List SpecializeDecision,
  -- what a worker's name ends with (`core_ir.unitTag`)
  tag : String,
}

export
specializeDictionaries : List String -> CProgram -> CProgram
specializeDictionaries = specializeWith defaultSpecializeBudget

-- Selection is bounded and sees only original calls, never newly made workers.
-- The prelude's original bodies and impl bodies remain program-independent.
export
specializeWith : SpecializeBudget -> List String -> CProgram -> CProgram
specializeWith budget excluded prog =
  fst (specializeRun False budget excluded prog)

export
specializeWithReport : SpecializeBudget ->
  List String ->
  CProgram ->
  (CProgram, String)
specializeWithReport budget excluded prog =
  let (out, state) = specializeRun True budget excluded prog
  (
    out,
    renderSpecializeReport
      [
        budget.maxBodyExpressions,
        budget.maxWorkersPerFunction,
        budget.maxWorkers,
        budget.maxAddedExpressions,
      ]
      state.usedWorkers
      state.usedExpressions
      (reverse state.decisions),
  )

specializeRun : Bool ->
  SpecializeBudget ->
  List String ->
  CProgram ->
  (CProgram, Selection)
specializeRun reporting budget excluded (prog@(CProgram binds ca ct impls mc facts)) =
  let state = Ref Selection {
    workers = [],
    names = omEmpty,
    sources = omEmpty,
    counts = omEmpty,
    usedWorkers = 0,
    usedExpressions = 0,
    reporting = reporting,
    decisions = [],
    tag = unitTag facts.factLinked,
  }
  match facts.factSymbolOrigins
    None =>
      noteDecision state "" "" [] "missing-origins" "" 0
      (prog, !state)
    Some origins =>
      let denied = omFromNames excluded omEmpty
      let own = fold (candidateRow reporting budget denied) omEmpty binds
      let candidates =
        foreignCandidates
          budget
          facts.factLinked.linkedBodies
          (flatMap dictHeads binds)
          own
      let occupied = omFromNames (map bindName binds ++ map fst ca) omEmpty
      let rewritten =
        map (rewriteCaller budget candidates occupied state facts) binds
      let workers = scanWorkers budget candidates occupied state
      let functions =
        fold
          (acc worker =>
            let name = bindName worker
            let parts = match omLookup name (!state).sources
              Some source => [name, source]
              None => [name]
            omInsert name (GeneratedOrigin "dictionary-worker" parts) acc)
          origins.functions
          workers
      (
        CProgram (rewritten ++ workers) ca ct impls mc { facts |
          factSymbolOrigins = Some ({ origins | functions = functions }),
        },
        !state,
      )

-- [acc] with each candidate among the functions another unit exposes
-- (`LinkedRows.linkedBodies`) that a call in [names], or in such a
-- candidate's body, is headed by.
foreignCandidates : SpecializeBudget ->
  OrdMap CBind ->
  List String ->
  OrdMap (Result String Candidate) ->
  OrdMap (Result String Candidate)
foreignCandidates budget bodies names0 acc0 = go names0 omEmpty acc0
  where
    go [] _ acc = acc
    go (name :: rest) seen acc =
      if omHasKey name seen || omHasKey name acc then
        go rest seen acc
      else match omLookup name bodies
        None => go rest (omInsert name () seen) acc
        Some b => match assessCandidate budget omEmpty b
          Ok candidate =>
            go
              (dictHeads b ++ rest)
              (omInsert name () seen)
              (omInsert name (Ok candidate) acc)
          Err _ => go rest (omInsert name () seen) acc

-- The functions the dictionary calls of [b] are headed by.
dictHeads : CBind -> List String
dictHeads (CBind _ clauses _ _) =
  fold (acc (CClause _ body) => foldExpr dictHead acc body) [] clauses

dictHead : List String -> CExpr -> List String
dictHead acc (CDict name _) = name :: acc
dictHead acc _ = acc

candidateRow : Bool ->
  SpecializeBudget ->
  OrdMap Unit ->
  OrdMap (Result String Candidate) ->
  CBind ->
  OrdMap (Result String Candidate)
candidateRow reporting budget denied acc (b@(CBind name _ _ _)) =
  let assessed = assessCandidate budget denied b
  match assessed
    Ok _ => omInsert name assessed acc
    Err _ => if reporting then omInsert name assessed acc else acc

assessCandidate : SpecializeBudget ->
  OrdMap Unit ->
  CBind ->
  Result String Candidate
assessCandidate budget denied (b@(CBind name clauses _ _)) =
  if omHasKey name denied then
    Err "noinline"
  else match clauses
    (CClause pats _) :: _ if leadingDictParams pats == 1 && length pats > 1 =>
      let arity = length pats - 1
      let expressions =
        fold (n (CClause _ body) => foldExpr (k _ => k + 1) n body) 0 clauses
      if expressions > budget.maxBodyExpressions then
        Err "body-limit"
      else if not (all (eligibleClause arity) clauses) then
        Err "clause-arity"
      else
        let opportunities = map (clauseOpportunities name) clauses
        let recursive = any fst opportunities
        if not (any snd opportunities) then
          Err (if recursive then "no-given-use" else "not-self-recursive")
        else
          Ok Candidate {
            source = b,
            valueArity = arity,
            expressions = expressions,
            recursive = recursive,
            raises = any (c => raisesUnsited (clauseBody c)) clauses,
          }
    _ => Err "dictionary-parameters"

clauseBody : CClause -> CExpr
clauseBody (CClause _ body) = body

eligibleClause : Int -> CClause -> Bool
eligibleClause arity (CClause pats _) =
  leadingDictParams pats == 1 && length pats == arity + 1

-- Whether the clause calls [name] again with its given, and whether it uses the
-- given otherwise: a method dispatched through it, or the given passed on to
-- another function, which in a worker then receives the selected instance.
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
          CDict target [actual] =>
            if forwardedGiven name dict scope target actual then
              found := (fst !found, True)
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
  OrdMap (Result String Candidate) ->
  OrdMap Unit ->
  Ref Selection ->
  DeclFacts ->
  CBind ->
  CBind
rewriteCaller budget candidates occupied state facts (b@(CBind name clauses site bid)) =
  if originModule facts name == preludeModuleId then
    noteDecision state name name [] "prelude-body" "" 0
    b
  else
    CBind
      name
      (map
        (rewriteClause
          (selectSite OriginalSite budget candidates occupied state name))
        clauses)
      site
      bid

-- The workers made so far, in the order they were made, each with its own call
-- sites selected in turn.  A worker's given is a constant, so a site there whose
-- route became that constant may select another worker, which is scanned after
-- it.  Reuse and the budget bound the run.
scanWorkers : SpecializeBudget ->
  OrdMap (Result String Candidate) ->
  OrdMap Unit ->
  Ref Selection ->
  List CBind
scanWorkers budget candidates occupied state = go []
  where
    go done = match reverse (!state).workers
      [] => reverse done
      fresh =>
        let old = !state
        state := { old | workers = [] }
        go (reverse (map scan fresh) ++ done)
    scan w =
      mapClauses
        (rewriteClause
          (selectSite WorkerSite budget candidates occupied state (bindName w)))
        w

mapClauses : (CClause -> CClause) -> CBind -> CBind
mapClauses f (CBind name clauses site bid) = CBind name (map f clauses) site bid

-- Where a call site is: in one of the program's bindings, or in a worker.
data SiteKind = OriginalSite | WorkerSite deriving (Eq)

rewriteClause : (OrdMap Unit -> CExpr -> CExpr) -> CClause -> CClause
rewriteClause f (CClause pats body) =
  CClause pats (rewriteExprScoped f (bindPats pats omEmpty) body)

selectSite : SiteKind ->
  SpecializeBudget ->
  OrdMap (Result String Candidate) ->
  OrdMap Unit ->
  Ref Selection ->
  String ->
  OrdMap Unit ->
  CExpr ->
  CExpr
selectSite kind budget candidates occupied state caller scope (e@(CApp (CDict name routes) args site)) =
  let skip reason =
    noteDecision state caller name routes reason "" 0
    e
  if kind == WorkerSite && not (all (r => isSome (closedKey r)) routes) then
    e
  else if omHasKey name scope then
    skip "shadowed-target"
  else match omLookup name candidates
    None => skip "body-unavailable"
    Some (Err reason) => skip reason
    Some (Ok candidate) if kind == OriginalSite
      && not candidate.recursive
      && not (candidate.raises && isSited site)
      && not (any isLambda args) => skip "not-self-recursive"
    Some (Ok candidate) => match routes
      [route] => match closedKey route
        None => skip "open-or-required-dictionary"
        Some key =>
          if length args /= candidate.valueArity then
            skip "unsaturated-call"
          else
            let identity = lenKey name ++ key
            match omLookup identity (!state).names
              Some worker =>
                noteDecision state caller name routes "reused" worker 0
                CApp (CDict worker [route]) args site
              None =>
                let worker = "$specialize$\{identity}\{(!state).tag}"
                match budgetRejection budget candidate name !state
                  Some reason => skip reason
                  None =>
                    if omHasKey worker occupied then
                      skip "worker-name-collision"
                    else
                      let clone = specializeWorker worker route candidate.source
                      let old = !state
                      state := { old |
                        workers = clone :: old.workers,
                        names = omInsert identity worker old.names,
                        sources = omInsert worker name old.sources,
                        counts =
                          omInsert
                            name
                            (1 + optionOr 0 (omLookup name old.counts))
                            old.counts,
                        usedWorkers = old.usedWorkers + 1,
                        usedExpressions =
                          old.usedExpressions + candidate.expressions,
                      }
                      noteDecision
                        state
                        caller
                        name
                        routes
                        "selected"
                        worker
                        candidate.expressions
                      CApp (CDict worker [route]) args site
      _ => skip "dictionary-arguments"
selectSite _ _ _ _ _ _ _ e = e

isLambda : CExpr -> Bool
isLambda (CLam _ _) = True
isLambda _ = False

budgetRejection : SpecializeBudget ->
  Candidate ->
  String ->
  Selection ->
  Option String
budgetRejection budget candidate name state =
  if state.usedWorkers >= budget.maxWorkers then
    Some "worker-limit"
  else if optionOr 0 (omLookup name state.counts)
    >= budget.maxWorkersPerFunction then
    Some "per-function-limit"
  else if state.usedExpressions + candidate.expressions
    > budget.maxAddedExpressions then
    Some "added-expression-limit"
  else
    None

noteDecision : Ref Selection ->
  String ->
  String ->
  List Route ->
  String ->
  String ->
  Int ->
  Unit
noteDecision state caller target routes reason worker added =
  if (!state).reporting then
    let old = !state
    state := { old |
      decisions =
        SpecializeDecision {
            caller = caller,
            target = target,
            dictionaries = routes,
            reason = reason,
            worker = worker,
            addedExpressions = added,
            usedWorkers = old.usedWorkers,
            usedExpressions = old.usedExpressions,
          }
          :: old.decisions,
    }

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

-- The given passed on as the one dictionary of another function's occurrence.
forwardedGiven : String -> String -> OrdMap Unit -> String -> Route -> Bool
forwardedGiven name dict scope target actual =
  target /= name && visibleGiven dict scope actual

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
-- The rewrite is bottom-up, so a recursive call's own occurrence is left for
-- the case above: only another function's occurrence takes the selected route.
workerSite name _ dict route scope (e@(CDict target [actual])) =
  if forwardedGiven name dict scope target actual then
    CDict target [route]
  else
    e
workerSite _ _ _ _ _ e = e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_specialize_report") ((mem "SpecializeDecision" true) (mem "renderSpecializeReport" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "isSited" false) (mem "raisesUnsited" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 64))) (fa "maxWorkersPerFunction" (ELit (LInt 6))) (fa "maxAddedExpressions" (ELit (LInt 4096))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int")) (field "recursive" (TyCon "Bool")) (field "raises" (TyCon "Bool"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int")) (field "reporting" (TyCon "Bool")) (field "decisions" (TyApp (TyCon "List") (TyCon "SpecializeDecision"))) (field "tag" (TyCon "String"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "False")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))))
(DTypeSig true "specializeWithReport" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "String"))))))
(DFunDef false "specializeWithReport" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "state")) (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "True")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))) (DoExpr (ETuple (EVar "out") (EApp (EApp (EApp (EApp (EVar "renderSpecializeReport") (EListLit (EFieldAccess (EVar "budget") "maxBodyExpressions") (EFieldAccess (EVar "budget") "maxWorkersPerFunction") (EFieldAccess (EVar "budget") "maxWorkers") (EFieldAccess (EVar "budget") "maxAddedExpressions"))) (EFieldAccess (EVar "state") "usedWorkers")) (EFieldAccess (EVar "state") "usedExpressions")) (EApp (EVar "reverse") (EFieldAccess (EVar "state") "decisions")))))))
(DTypeSig false "specializeRun" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "Selection")))))))
(DFunDef false "specializeRun" ((PVar "reporting") (PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))) (fa "reporting" (EVar "reporting")) (fa "decisions" (EListLit)) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoExpr (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (ELit (LString ""))) (ELit (LString ""))) (EListLit)) (ELit (LString "missing-origins"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "prog") (EUnOp "!" (EVar "state")))))) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "candidateRow") (EVar "reporting")) (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "foreignCandidates") (EVar "budget")) (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedBodies")) (EApp (EApp (EVar "flatMap") (EVar "dictHeads")) (EVar "binds"))) (EVar "own"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "rewritten") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EApp (EApp (EVar "scanWorkers") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoLet false false (PVar "parts") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "state")) "sources")) (arm (PCon "Some" (PVar "source")) () (EListLit (EVar "name") (EVar "source"))) (arm (PCon "None") () (EListLit (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))) (EUnOp "!" (EVar "state"))))))))))
(DTypeSig false "foreignCandidates" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))))
(DFunDef false "foreignCandidates" ((PVar "budget") (PVar "bodies") (PVar "names0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc"))) (arm (PCon "Some" (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "omEmpty")) (EVar "b")) (arm (PCon "Ok" (PVar "candidate")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "dictHeads") (EVar "b")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Ok") (EVar "candidate"))) (EVar "acc")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names0")) (EVar "omEmpty")) (EVar "acc0"))))
(DTypeSig false "dictHeads" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictHeads" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "dictHead")) (EVar "acc")) (EVar "body")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "dictHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHead" ((PVar "acc") (PCon "CDict" (PVar "name") PWild)) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "dictHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "candidateRow" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate")))))))))
(DFunDef false "candidateRow" ((PVar "reporting") (PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EBlock (DoLet false false (PVar "assessed") (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "denied")) (EVar "b"))) (DoExpr (EMatch (EVar "assessed") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc"))) (arm (PCon "Err" PWild) () (EIf (EVar "reporting") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc")) (EVar "acc")))))))
(DTypeSig false "assessCandidate" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))
(DFunDef false "assessCandidate" ((PVar "budget") (PVar "denied") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EApp (EVar "Err") (ELit (LString "noinline"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp ">" (EApp (EVar "length") (EVar "pats")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (ELit (LInt 1)))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp ">" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EVar "Err") (ELit (LString "body-limit"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EApp (EVar "eligibleClause") (EVar "arity"))) (EVar "clauses"))) (EApp (EVar "Err") (ELit (LString "clause-arity"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EVar "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoLet false false (PVar "recursive") (EApp (EApp (EVar "any") (EVar "fst")) (EVar "opportunities"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EVar "Err") (EIf (EVar "recursive") (ELit (LString "no-given-use")) (ELit (LString "not-self-recursive")))) (EApp (EVar "Ok") (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions")) (fa "recursive" (EVar "recursive")) (fa "raises" (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "raisesUnsited") (EApp (EVar "clauseBody") (EVar "c"))))) (EVar "clauses")))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "dictionary-parameters")))))))
(DTypeSig false "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "eligibleClause" ((PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))))))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values")) (PVar "body"))) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm (PCon "CDict" (PVar "target") (PList (PVar "actual"))) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "forwardedGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DFunDef false "clauseOpportunities" (PWild PWild) (ETuple (EVar "False") (EVar "False")))
(DTypeSig false "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PCon "RKey" (PVar "word") (PList) (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "closedKey")) (EVar "supers"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "lenKey")) (EVar "keys"))))))))
(DFunDef false "closedKey" (PWild) (EVar "None"))
(DTypeSig false "rewriteCaller" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "rewriteCaller" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EIf (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "preludeModuleId")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "name")) (EVar "name")) (EListLit)) (ELit (LString "prelude-body"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "OriginalSite")) (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "name")))) (EVar "clauses"))) (EVar "site")) (EVar "bid"))))
(DTypeSig false "scanWorkers" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyApp (TyCon "List") (TyCon "CBind")))))))
(DFunDef false "scanWorkers" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state")) (ELetGroup ((lgb "go" (clause ((PVar "done")) (EMatch (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "state")) "workers")) (arm (PList) () (EApp (EVar "reverse") (EVar "done"))) (arm (PVar "fresh") () (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EListLit)))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EVar "map") (EVar "scan")) (EVar "fresh"))) (EVar "done"))))))))) (lgb "scan" (clause ((PVar "w")) (EApp (EApp (EVar "mapClauses") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "WorkerSite")) (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EApp (EVar "bindName") (EVar "w"))))) (EVar "w"))))) (EApp (EVar "go") (EListLit))))
(DTypeSig false "mapClauses" (TyFun (TyFun (TyCon "CClause") (TyCon "CClause")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapClauses" ((PVar "f") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DData Private "SiteKind" () ((variant "OriginalSite" (ConPos)) (variant "WorkerSite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiteKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OriginalSite") (PCon "OriginalSite")) () (EVar "True")) (arm (PTuple (PCon "WorkerSite") (PCon "WorkerSite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "rewriteClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClause" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "selectSite" (TyFun (TyCon "SiteKind") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "selectSite" ((PVar "kind") (PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "caller") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PVar "routes")) (PVar "args") (PVar "site")))) (EBlock (DoLet false true (PVar "skip") (ELam ((PVar "reason")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (EVar "reason")) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "e"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "WorkerSite")) (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EVar "isSome") (EApp (EVar "closedKey") (EVar "r"))))) (EVar "routes")))) (EVar "e") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EApp (EVar "skip") (ELit (LString "shadowed-target"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "body-unavailable")))) (arm (PCon "Some" (PCon "Err" (PVar "reason"))) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "OriginalSite")) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "recursive"))) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "candidate") "raises") (EApp (EVar "isSited") (EVar "site"))))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isLambda")) (EVar "args")))))) (EApp (EVar "skip") (ELit (LString "not-self-recursive")))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) () (EMatch (EVar "routes") (arm (PList (PVar "route")) () (EMatch (EApp (EVar "closedKey") (EVar "route")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "open-or-required-dictionary")))) (arm (PCon "Some" (PVar "key")) () (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")) (EApp (EVar "skip") (ELit (LString "unsaturated-call"))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "reused"))) (EVar "worker")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$specialize$")) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EUnOp "!" (EVar "state")) "tag"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "budgetRejection") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")) (EApp (EVar "skip") (ELit (LString "worker-name-collision"))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "route")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "worker")) (EVar "name")) (EFieldAccess (EVar "old") "sources"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "selected"))) (EVar "worker")) (EFieldAccess (EVar "candidate") "expressions"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))))))))))))))))) (arm PWild () (EApp (EVar "skip") (ELit (LString "dictionary-arguments"))))))))))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "budgetRejection" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "budgetRejection" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EIf (EBinOp ">=" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EApp (EVar "Some") (ELit (LString "worker-limit"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction")) (EApp (EVar "Some") (ELit (LString "per-function-limit"))) (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions")) (EApp (EVar "Some") (ELit (LString "added-expression-limit"))) (EVar "None")))))
(DTypeSig false "noteDecision" (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))))))
(DFunDef false "noteDecision" ((PVar "state") (PVar "caller") (PVar "target") (PVar "routes") (PVar "reason") (PVar "worker") (PVar "added")) (EIf (EFieldAccess (EUnOp "!" (EVar "state")) "reporting") (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "decisions" (EBinOp "::" (ERecordCreate "SpecializeDecision" ((fa "caller" (EVar "caller")) (fa "target" (EVar "target")) (fa "dictionaries" (EVar "routes")) (fa "reason" (EVar "reason")) (fa "worker" (EVar "worker")) (fa "addedExpressions" (EVar "added")) (fa "usedWorkers" (EFieldAccess (EVar "old") "usedWorkers")) (fa "usedExpressions" (EFieldAccess (EVar "old") "usedExpressions")))) (EFieldAccess (EVar "old") "decisions")))))))) (ELit LUnit)))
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
(DTypeSig false "forwardedGiven" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool")))))))
(DFunDef false "forwardedGiven" ((PVar "name") (PVar "dict") (PVar "scope") (PVar "target") (PVar "actual")) (EBinOp "&&" (EBinOp "/=" (EVar "target") (EVar "name")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EVar "actual"))))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "workerSite" (PWild PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit))))) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "dict") PWild (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "actual")))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CDict" (PVar "target") (PList (PVar "actual"))))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "forwardedGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "CDict") (EVar "target")) (EListLit (EVar "route"))) (EVar "e")))
(DFunDef false "workerSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("ir" "core_specialize_report") ((mem "SpecializeDecision" true) (mem "renderSpecializeReport" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "leadingDictParams" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "isSited" false) (mem "raisesUnsited" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 64))) (fa "maxWorkersPerFunction" (ELit (LInt 6))) (fa "maxAddedExpressions" (ELit (LInt 4096))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int")) (field "recursive" (TyCon "Bool")) (field "raises" (TyCon "Bool"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int")) (field "reporting" (TyCon "Bool")) (field "decisions" (TyApp (TyCon "List") (TyCon "SpecializeDecision"))) (field "tag" (TyCon "String"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "False")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))))
(DTypeSig true "specializeWithReport" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "String"))))))
(DFunDef false "specializeWithReport" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "state")) (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "True")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))) (DoExpr (ETuple (EVar "out") (EApp (EApp (EApp (EApp (EVar "renderSpecializeReport") (EListLit (EFieldAccess (EVar "budget") "maxBodyExpressions") (EFieldAccess (EVar "budget") "maxWorkersPerFunction") (EFieldAccess (EVar "budget") "maxWorkers") (EFieldAccess (EVar "budget") "maxAddedExpressions"))) (EFieldAccess (EVar "state") "usedWorkers")) (EFieldAccess (EVar "state") "usedExpressions")) (EApp (EVar "reverse") (EFieldAccess (EVar "state") "decisions")))))))
(DTypeSig false "specializeRun" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "Selection")))))))
(DFunDef false "specializeRun" ((PVar "reporting") (PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))) (fa "reporting" (EVar "reporting")) (fa "decisions" (EListLit)) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoExpr (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (ELit (LString ""))) (ELit (LString ""))) (EListLit)) (ELit (LString "missing-origins"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "prog") (EUnOp "!" (EVar "state")))))) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "candidateRow") (EVar "reporting")) (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "foreignCandidates") (EVar "budget")) (EFieldAccess (EFieldAccess (EVar "facts") "factLinked") "linkedBodies")) (EApp (EApp (EDictApp "flatMap") (EVar "dictHeads")) (EVar "binds"))) (EVar "own"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "rewritten") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EApp (EApp (EVar "scanWorkers") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoLet false false (PVar "parts") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "state")) "sources")) (arm (PCon "Some" (PVar "source")) () (EListLit (EVar "name") (EVar "source"))) (arm (PCon "None") () (EListLit (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))) (EUnOp "!" (EVar "state"))))))))))
(DTypeSig false "foreignCandidates" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))))
(DFunDef false "foreignCandidates" ((PVar "budget") (PVar "bodies") (PVar "names0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc"))) (arm (PCon "Some" (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "omEmpty")) (EVar "b")) (arm (PCon "Ok" (PVar "candidate")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "dictHeads") (EVar "b")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Ok") (EVar "candidate"))) (EVar "acc")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names0")) (EVar "omEmpty")) (EVar "acc0"))))
(DTypeSig false "dictHeads" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictHeads" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "dictHead")) (EVar "acc")) (EVar "body")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "dictHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHead" ((PVar "acc") (PCon "CDict" (PVar "name") PWild)) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "dictHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "candidateRow" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate")))))))))
(DFunDef false "candidateRow" ((PVar "reporting") (PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EBlock (DoLet false false (PVar "assessed") (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "denied")) (EVar "b"))) (DoExpr (EMatch (EVar "assessed") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc"))) (arm (PCon "Err" PWild) () (EIf (EVar "reporting") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc")) (EVar "acc")))))))
(DTypeSig false "assessCandidate" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))
(DFunDef false "assessCandidate" ((PVar "budget") (PVar "denied") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EApp (EVar "Err") (ELit (LString "noinline"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp ">" (EApp (EMethodRef "length") (EVar "pats")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (ELit (LInt 1)))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp ">" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EVar "Err") (ELit (LString "body-limit"))) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EApp (EVar "eligibleClause") (EVar "arity"))) (EVar "clauses"))) (EApp (EVar "Err") (ELit (LString "clause-arity"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoLet false false (PVar "recursive") (EApp (EApp (EDictApp "any") (EVar "fst")) (EVar "opportunities"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EVar "Err") (EIf (EVar "recursive") (ELit (LString "no-given-use")) (ELit (LString "not-self-recursive")))) (EApp (EVar "Ok") (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions")) (fa "recursive" (EVar "recursive")) (fa "raises" (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "raisesUnsited") (EApp (EVar "clauseBody") (EVar "c"))))) (EVar "clauses")))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "dictionary-parameters")))))))
(DTypeSig false "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "eligibleClause" ((PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 1))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (ELit (LInt 1))))))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PCons (PCon "PVar" (PVar "dict") PWild PWild) (PVar "values")) (PVar "body"))) (EBlock (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm (PCon "CDict" (PVar "target") (PList (PVar "actual"))) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "forwardedGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EVar "values")) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
(DFunDef false "clauseOpportunities" (PWild PWild) (ETuple (EVar "False") (EVar "False")))
(DTypeSig false "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PCon "RKey" (PVar "word") (PList) (PVar "supers"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "closedKey")) (EVar "supers"))) (ELam ((PVar "keys")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "lenKey")) (EVar "keys"))))))))
(DFunDef false "closedKey" (PWild) (EVar "None"))
(DTypeSig false "rewriteCaller" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "DeclFacts") (TyFun (TyCon "CBind") (TyCon "CBind"))))))))
(DFunDef false "rewriteCaller" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "facts") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid")))) (EIf (EBinOp "==" (EApp (EApp (EVar "originModule") (EVar "facts")) (EVar "name")) (EVar "preludeModuleId")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "name")) (EVar "name")) (EListLit)) (ELit (LString "prelude-body"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "OriginalSite")) (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "name")))) (EVar "clauses"))) (EVar "site")) (EVar "bid"))))
(DTypeSig false "scanWorkers" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyApp (TyCon "List") (TyCon "CBind")))))))
(DFunDef false "scanWorkers" ((PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state")) (ELetGroup ((lgb "go" (clause ((PVar "done")) (EMatch (EApp (EVar "reverse") (EFieldAccess (EUnOp "!" (EVar "state")) "workers")) (arm (PList) () (EApp (EVar "reverse") (EVar "done"))) (arm (PVar "fresh") () (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EListLit)))))) (DoExpr (EApp (EVar "go") (EBinOp "++" (EApp (EVar "reverse") (EApp (EApp (EMethodRef "map") (EVar "scan")) (EVar "fresh"))) (EVar "done"))))))))) (lgb "scan" (clause ((PVar "w")) (EApp (EApp (EVar "mapClauses") (EApp (EVar "rewriteClause") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "selectSite") (EVar "WorkerSite")) (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EApp (EVar "bindName") (EVar "w"))))) (EVar "w"))))) (EApp (EVar "go") (EListLit))))
(DTypeSig false "mapClauses" (TyFun (TyFun (TyCon "CClause") (TyCon "CClause")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapClauses" ((PVar "f") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DData Private "SiteKind" () ((variant "OriginalSite" (ConPos)) (variant "WorkerSite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SiteKind")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "OriginalSite") (PCon "OriginalSite")) () (EVar "True")) (arm (PTuple (PCon "WorkerSite") (PCon "WorkerSite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "rewriteClause" (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClause" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "f")) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))
(DTypeSig false "selectSite" (TyFun (TyCon "SiteKind") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))))
(DFunDef false "selectSite" ((PVar "kind") (PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "caller") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PVar "routes")) (PVar "args") (PVar "site")))) (EBlock (DoLet false true (PVar "skip") (ELam ((PVar "reason")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (EVar "reason")) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "e"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "WorkerSite")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EVar "isSome") (EApp (EVar "closedKey") (EVar "r"))))) (EVar "routes")))) (EVar "e") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EApp (EVar "skip") (ELit (LString "shadowed-target"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "body-unavailable")))) (arm (PCon "Some" (PCon "Err" (PVar "reason"))) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "OriginalSite")) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "recursive"))) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "candidate") "raises") (EApp (EVar "isSited") (EVar "site"))))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isLambda")) (EVar "args")))))) (EApp (EVar "skip") (ELit (LString "not-self-recursive")))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) () (EMatch (EVar "routes") (arm (PList (PVar "route")) () (EMatch (EApp (EVar "closedKey") (EVar "route")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "open-or-required-dictionary")))) (arm (PCon "Some" (PVar "key")) () (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")) (EApp (EVar "skip") (ELit (LString "unsaturated-call"))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "reused"))) (EVar "worker")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$specialize$")) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EUnOp "!" (EVar "state")) "tag"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "budgetRejection") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")) (EApp (EVar "skip") (ELit (LString "worker-name-collision"))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "route")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "worker")) (EVar "name")) (EFieldAccess (EVar "old") "sources"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "selected"))) (EVar "worker")) (EFieldAccess (EVar "candidate") "expressions"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "route")))) (EVar "args")) (EVar "site"))))))))))))))))) (arm PWild () (EApp (EVar "skip") (ELit (LString "dictionary-arguments"))))))))))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "budgetRejection" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "budgetRejection" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EIf (EBinOp ">=" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EApp (EVar "Some") (ELit (LString "worker-limit"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction")) (EApp (EVar "Some") (ELit (LString "per-function-limit"))) (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions")) (EApp (EVar "Some") (ELit (LString "added-expression-limit"))) (EVar "None")))))
(DTypeSig false "noteDecision" (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))))))
(DFunDef false "noteDecision" ((PVar "state") (PVar "caller") (PVar "target") (PVar "routes") (PVar "reason") (PVar "worker") (PVar "added")) (EIf (EFieldAccess (EUnOp "!" (EVar "state")) "reporting") (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "decisions" (EBinOp "::" (ERecordCreate "SpecializeDecision" ((fa "caller" (EVar "caller")) (fa "target" (EVar "target")) (fa "dictionaries" (EVar "routes")) (fa "reason" (EVar "reason")) (fa "worker" (EVar "worker")) (fa "addedExpressions" (EVar "added")) (fa "usedWorkers" (EFieldAccess (EVar "old") "usedWorkers")) (fa "usedExpressions" (EFieldAccess (EVar "old") "usedExpressions")))) (EFieldAccess (EVar "old") "decisions")))))))) (ELit LUnit)))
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
(DTypeSig false "forwardedGiven" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool")))))))
(DFunDef false "forwardedGiven" ((PVar "name") (PVar "dict") (PVar "scope") (PVar "target") (PVar "actual")) (EBinOp "&&" (EBinOp "/=" (EVar "target") (EVar "name")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EVar "actual"))))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "workerSite" (PWild PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "dict")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit))))) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "dict") PWild (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PList (PVar "actual"))) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EListLit (EVar "actual")))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") PWild (PVar "dict") (PVar "route") (PVar "scope") (PAs "e" (PCon "CDict" (PVar "target") (PList (PVar "actual"))))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "forwardedGiven") (EVar "name")) (EVar "dict")) (EVar "scope")) (EVar "target")) (EVar "actual")) (EApp (EApp (EVar "CDict") (EVar "target")) (EListLit (EVar "route"))) (EVar "e")))
(DFunDef false "workerSite" (PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
