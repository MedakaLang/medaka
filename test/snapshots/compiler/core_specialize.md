# META
source_lines=549
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Pat(..), Route(..)}
import list.{drop, findMap, reverse, take, zip}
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
  linkedBody,
  originModule,
}
import ir.core_opt_inline.{isSited, raisesUnsited}
import ir.core_opt_local_functions.{closedKey}
import ir.core_walk.{
  bindName, bindPats, foldExpr, patBinders, rewriteExprScoped
}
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
  maxWorkers = 128,
  maxWorkersPerFunction = 12,
  maxAddedExpressions = 4096,
}

-- [recursive] says the body calls itself with its given.  A call site in the
-- program's own bindings selects a recursive candidate, one that [raises] when
-- the call has a source location, one that [steps], or any candidate when
-- the call passes a lambda: the worker reads no dictionary, so the inliner can
-- carry the lambda into its body (P7) and on to a loop the body calls.  [steps]
-- says the body hands a lambda, or a method of a given, to a method of a given,
-- as `elem` hands `foldUntil` its step and `sum` hands `fold` its `+`: at a
-- known instance that method is a loop the static-argument pass copies for the
-- step.  A site inside a worker, whose given is then a constant, selects any.
-- [raises] says the body can abort at a place that names no source location:
-- the worker reads no dictionary, so the inliner can give the abort the call's
-- location (P8).
data Candidate = Candidate {
  source : CBind,
  valueArity : Int,
  expressions : Int,
  recursive : Bool,
  raises : Bool,
  steps : Bool,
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
        foreignCandidates budget facts.factLinked (flatMap dictHeads binds) own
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
-- (`core_ir.linkedBody`) that a call in [names], or in such a
-- candidate's body, is headed by.
foreignCandidates : SpecializeBudget ->
  LinkedRows ->
  List String ->
  OrdMap (Result String Candidate) ->
  OrdMap (Result String Candidate)
foreignCandidates budget linked names0 acc0 = go names0 omEmpty acc0
  where
    go [] _ acc = acc
    go (name :: rest) seen acc =
      if omHasKey name seen || omHasKey name acc then
        go rest seen acc
      else match linkedBody linked name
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
    (CClause pats _) :: _ if leadingDictParams pats > 0
      && length pats > leadingDictParams pats =>
      let count = leadingDictParams pats
      let arity = length pats - count
      let expressions =
        fold (n (CClause _ body) => foldExpr (k _ => k + 1) n body) 0 clauses
      if expressions > budget.maxBodyExpressions then
        Err "body-limit"
      else if not (all (eligibleClause count arity) clauses) then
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
            steps = any (stepsClause count) clauses,
          }
    _ => Err "dictionary-parameters"

clauseBody : CClause -> CExpr
clauseBody (CClause _ body) = body

eligibleClause : Int -> Int -> CClause -> Bool
eligibleClause count arity (CClause pats _) =
  leadingDictParams pats == count && length pats == arity + count

-- The names of a clause's dictionary parameters.
givens : List Pat -> List String
givens pats = flatMap patBinders (take (leadingDictParams pats) pats)

-- The clause passes a lambda to a method of one of its givens.
stepsClause : Int -> CClause -> Bool
stepsClause count (CClause pats body) =
  foldExpr
    (acc e => acc || stepsHere (flatMap patBinders (take count pats)) e)
    False
    body

stepsHere : List String -> CExpr -> Bool
stepsHere dicts (CApp (CMethod _ ev) args _) =
  any (isStep dicts) args && any (d => given d ev.meDispatch) dicts
stepsHere _ _ = False

-- A lambda, or a method of one of the givens [dicts] passed as a function.
isStep : List String -> CExpr -> Bool
isStep dicts (CMethod _ ev) =
  ev.meArity > 0 && any (d => given d ev.meDispatch) dicts
isStep _ e = isLambda e

-- Whether the clause calls [name] again with its givens, and whether it uses a
-- given otherwise: a method dispatched through it, or a given passed on to
-- another function, which in a worker then receives the selected instance.
clauseOpportunities : String -> CClause -> (Bool, Bool)
clauseOpportunities name (CClause pats body) =
  let dicts = givens pats
  let found = Ref (False, False)
  let _ =
    rewriteExprScoped
      (scope e =>
        match e
          CMethod _ ev =>
            if any (d => visibleGiven d scope ev.meDispatch) dicts then
              found := (fst !found, True)
          CApp (CDict target actuals) _ _ =>
            if recursiveGivens name dicts scope target actuals then
              found := (True, snd !found)
          CDict target actuals =>
            if target /= name
              && any (r => any (d => visibleGiven d scope r) dicts) actuals then
              found := (fst !found, True)
          _ => ()
        e)
      (bindPats (drop (length dicts) pats) omEmpty)
      body
  !found

-- Only fully closed, prerequisite-free dictionaries are admitted (`closedKey`).
-- Superclass evidence is retained in full; projections inside the worker stay
-- generic.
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
      && not candidate.steps
      && not (candidate.raises && isSited site)
      && not (any isLambda args) => skip "not-self-recursive"
    Some (Ok candidate) => match traverse closedKey routes
      None => skip "open-or-required-dictionary"
      Some keys =>
        if length args /= candidate.valueArity
          || length keys /= givenCount candidate then
          skip "unsaturated-call"
        else
          let identity = lenKey name ++ joinWith "" keys
          match omLookup identity (!state).names
            Some worker =>
              noteDecision state caller name routes "reused" worker 0
              CApp (CDict worker routes) args site
            None =>
              let worker = "$specialize$\{identity}\{(!state).tag}"
              match budgetRejection budget candidate name !state
                Some reason => skip reason
                None =>
                  if omHasKey worker occupied then
                    skip "worker-name-collision"
                  else
                    let clone = specializeWorker worker routes candidate.source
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
                    CApp (CDict worker routes) args site
selectSite _ _ _ _ _ _ _ e = e

-- How many dictionaries [candidate] takes.
givenCount : Candidate -> Int
givenCount candidate = match candidate.source
  CBind _ ((CClause pats _) :: _) _ _ => leadingDictParams pats
  _ => 0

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

specializeWorker : String -> List Route -> CBind -> CBind
specializeWorker worker routes (CBind name clauses site bid) =
  CBind worker (map (workerClause name worker routes) clauses) site bid

workerClause : String -> String -> List Route -> CClause -> CClause
workerClause name worker routes (CClause pats body) =
  -- The witness parameters are in scope, not shadowed. The scoped walk adds only
  -- inner binders, which must inhibit substitution when they reuse a name.
  let dicts = givens pats
  CClause
    pats
    (rewriteExprScoped
      (workerSite name worker (zip dicts routes))
      (bindPats (drop (length dicts) pats) omEmpty)
      body)

given : String -> Route -> Bool
given dict (RDict name) = dict == name
given dict (RDictFwd name) = dict == name
given _ _ = False

visibleGiven : String -> OrdMap Unit -> Route -> Bool
visibleGiven dict scope route = not (omHasKey dict scope) && given dict route

-- A call of [name] with exactly the clause's givens, in order.
recursiveGivens : String ->
  List String ->
  OrdMap Unit ->
  String ->
  List Route ->
  Bool
recursiveGivens name dicts scope target actuals =
  target == name
    && not (omHasKey name scope)
    && length actuals == length dicts
    && all ((d, r) => visibleGiven d scope r) (zip dicts actuals)

-- The instance selected for the given a route reads, if it reads one.
selectedFor : List (String, Route) -> OrdMap Unit -> Route -> Option Route
selectedFor chosen scope route =
  findMap
    ((d, selected) =>
      if visibleGiven d scope route then Some selected else None)
    chosen

workerSite : String ->
  String ->
  List (String, Route) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
workerSite _ _ chosen scope (e@(CMethod method ev)) =
  match selectedFor chosen scope ev.meDispatch
    Some route => CMethod method { ev | meDispatch = route, mePrereqs = [] }
    None => e
workerSite name worker chosen scope (e@(CApp (CDict target actuals) args site)) =
  if recursiveGivens name (map fst chosen) scope target actuals then
    CApp (CDict worker actuals) args site
  else
    e
-- The rewrite is bottom-up, so a recursive call's own occurrence is left for
-- the case above: only another function's occurrence takes the selected routes.
workerSite name _ chosen scope (e@(CDict target actuals)) =
  if target == name then
    e
  else
    CDict target (map (r => optionOr r (selectedFor chosen scope r)) actuals)
workerSite _ _ _ _ e = e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("ir" "core_specialize_report") ((mem "SpecializeDecision" true) (mem "renderSpecializeReport" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "isSited" false) (mem "raisesUnsited" false))))
(DUse false (UseGroup ("ir" "core_opt_local_functions") ((mem "closedKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 128))) (fa "maxWorkersPerFunction" (ELit (LInt 12))) (fa "maxAddedExpressions" (ELit (LInt 4096))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int")) (field "recursive" (TyCon "Bool")) (field "raises" (TyCon "Bool")) (field "steps" (TyCon "Bool"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int")) (field "reporting" (TyCon "Bool")) (field "decisions" (TyApp (TyCon "List") (TyCon "SpecializeDecision"))) (field "tag" (TyCon "String"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "False")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))))
(DTypeSig true "specializeWithReport" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "String"))))))
(DFunDef false "specializeWithReport" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "state")) (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "True")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))) (DoExpr (ETuple (EVar "out") (EApp (EApp (EApp (EApp (EVar "renderSpecializeReport") (EListLit (EFieldAccess (EVar "budget") "maxBodyExpressions") (EFieldAccess (EVar "budget") "maxWorkersPerFunction") (EFieldAccess (EVar "budget") "maxWorkers") (EFieldAccess (EVar "budget") "maxAddedExpressions"))) (EFieldAccess (EVar "state") "usedWorkers")) (EFieldAccess (EVar "state") "usedExpressions")) (EApp (EVar "reverse") (EFieldAccess (EVar "state") "decisions")))))))
(DTypeSig false "specializeRun" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "Selection")))))))
(DFunDef false "specializeRun" ((PVar "reporting") (PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))) (fa "reporting" (EVar "reporting")) (fa "decisions" (EListLit)) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoExpr (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (ELit (LString ""))) (ELit (LString ""))) (EListLit)) (ELit (LString "missing-origins"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "prog") (EUnOp "!" (EVar "state")))))) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EApp (EVar "candidateRow") (EVar "reporting")) (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "foreignCandidates") (EVar "budget")) (EFieldAccess (EVar "facts") "factLinked")) (EApp (EApp (EVar "flatMap") (EVar "dictHeads")) (EVar "binds"))) (EVar "own"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "rewritten") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EApp (EApp (EVar "scanWorkers") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoLet false false (PVar "parts") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "state")) "sources")) (arm (PCon "Some" (PVar "source")) () (EListLit (EVar "name") (EVar "source"))) (arm (PCon "None") () (EListLit (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))) (EUnOp "!" (EVar "state"))))))))))
(DTypeSig false "foreignCandidates" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))))
(DFunDef false "foreignCandidates" ((PVar "budget") (PVar "linked") (PVar "names0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EMatch (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc"))) (arm (PCon "Some" (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "omEmpty")) (EVar "b")) (arm (PCon "Ok" (PVar "candidate")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "dictHeads") (EVar "b")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Ok") (EVar "candidate"))) (EVar "acc")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names0")) (EVar "omEmpty")) (EVar "acc0"))))
(DTypeSig false "dictHeads" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictHeads" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "dictHead")) (EVar "acc")) (EVar "body")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "dictHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHead" ((PVar "acc") (PCon "CDict" (PVar "name") PWild)) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "dictHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "candidateRow" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate")))))))))
(DFunDef false "candidateRow" ((PVar "reporting") (PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EBlock (DoLet false false (PVar "assessed") (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "denied")) (EVar "b"))) (DoExpr (EMatch (EVar "assessed") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc"))) (arm (PCon "Err" PWild) () (EIf (EVar "reporting") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc")) (EVar "acc")))))))
(DTypeSig false "assessCandidate" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))
(DFunDef false "assessCandidate" ((PVar "budget") (PVar "denied") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EApp (EVar "Err") (ELit (LString "noinline"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EBinOp ">" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats")))))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (EVar "count"))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp ">" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EVar "Err") (ELit (LString "body-limit"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EApp (EApp (EVar "eligibleClause") (EVar "count")) (EVar "arity"))) (EVar "clauses"))) (EApp (EVar "Err") (ELit (LString "clause-arity"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EVar "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoLet false false (PVar "recursive") (EApp (EApp (EVar "any") (EVar "fst")) (EVar "opportunities"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EVar "Err") (EIf (EVar "recursive") (ELit (LString "no-given-use")) (ELit (LString "not-self-recursive")))) (EApp (EVar "Ok") (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions")) (fa "recursive" (EVar "recursive")) (fa "raises" (EApp (EApp (EVar "any") (ELam ((PVar "c")) (EApp (EVar "raisesUnsited") (EApp (EVar "clauseBody") (EVar "c"))))) (EVar "clauses"))) (fa "steps" (EApp (EApp (EVar "any") (EApp (EVar "stepsClause") (EVar "count"))) (EVar "clauses")))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "dictionary-parameters")))))))
(DTypeSig false "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "eligibleClause" ((PVar "count") (PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EVar "count")) (EBinOp "==" (EApp (EVar "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (EVar "count")))))
(DTypeSig false "givens" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "givens" ((PVar "pats")) (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "pats"))))
(DTypeSig false "stepsClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "stepsClause" ((PVar "count") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "stepsHere") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EVar "count")) (EVar "pats")))) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "stepsHere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "stepsHere" ((PVar "dicts") (PCon "CApp" (PCon "CMethod" PWild (PVar "ev")) (PVar "args") PWild)) (EBinOp "&&" (EApp (EApp (EVar "any") (EApp (EVar "isStep") (EVar "dicts"))) (EVar "args")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EApp (EVar "given") (EVar "d")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts"))))
(DFunDef false "stepsHere" (PWild PWild) (EVar "False"))
(DTypeSig false "isStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStep" ((PVar "dicts") (PCon "CMethod" PWild (PVar "ev"))) (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "ev") "meArity") (ELit (LInt 0))) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EApp (EVar "given") (EVar "d")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts"))))
(DFunDef false "isStep" (PWild (PVar "e")) (EApp (EVar "isLambda") (EVar "e")))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "dicts") (EApp (EVar "givens") (EVar "pats"))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PVar "actuals")) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGivens") (EVar "name")) (EVar "dicts")) (EVar "scope")) (EVar "target")) (EVar "actuals")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm (PCon "CDict" (PVar "target") (PVar "actuals")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "target") (EVar "name")) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EApp (EVar "any") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "r")))) (EVar "dicts")))) (EVar "actuals"))) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "drop") (EApp (EVar "length") (EVar "dicts"))) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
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
(DFunDef false "selectSite" ((PVar "kind") (PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "caller") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PVar "routes")) (PVar "args") (PVar "site")))) (EBlock (DoLet false true (PVar "skip") (ELam ((PVar "reason")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (EVar "reason")) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "e"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "WorkerSite")) (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EVar "isSome") (EApp (EVar "closedKey") (EVar "r"))))) (EVar "routes")))) (EVar "e") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EApp (EVar "skip") (ELit (LString "shadowed-target"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "body-unavailable")))) (arm (PCon "Some" (PCon "Err" (PVar "reason"))) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "OriginalSite")) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "recursive"))) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "steps"))) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "candidate") "raises") (EApp (EVar "isSited") (EVar "site"))))) (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isLambda")) (EVar "args")))))) (EApp (EVar "skip") (ELit (LString "not-self-recursive")))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) () (EMatch (EApp (EApp (EVar "traverse") (EVar "closedKey")) (EVar "routes")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "open-or-required-dictionary")))) (arm (PCon "Some" (PVar "keys")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")) (EBinOp "/=" (EApp (EVar "length") (EVar "keys")) (EApp (EVar "givenCount") (EVar "candidate")))) (EApp (EVar "skip") (ELit (LString "unsaturated-call"))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "keys")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "reused"))) (EVar "worker")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "routes"))) (EVar "args")) (EVar "site"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$specialize$")) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EUnOp "!" (EVar "state")) "tag"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "budgetRejection") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")) (EApp (EVar "skip") (ELit (LString "worker-name-collision"))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "routes")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "worker")) (EVar "name")) (EFieldAccess (EVar "old") "sources"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "selected"))) (EVar "worker")) (EFieldAccess (EVar "candidate") "expressions"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "routes"))) (EVar "args")) (EVar "site")))))))))))))))))))))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "givenCount" (TyFun (TyCon "Candidate") (TyCon "Int")))
(DFunDef false "givenCount" ((PVar "candidate")) (EMatch (EFieldAccess (EVar "candidate") "source") (arm (PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "budgetRejection" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "budgetRejection" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EIf (EBinOp ">=" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EApp (EVar "Some") (ELit (LString "worker-limit"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction")) (EApp (EVar "Some") (ELit (LString "per-function-limit"))) (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions")) (EApp (EVar "Some") (ELit (LString "added-expression-limit"))) (EVar "None")))))
(DTypeSig false "noteDecision" (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))))))
(DFunDef false "noteDecision" ((PVar "state") (PVar "caller") (PVar "target") (PVar "routes") (PVar "reason") (PVar "worker") (PVar "added")) (EIf (EFieldAccess (EUnOp "!" (EVar "state")) "reporting") (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "decisions" (EBinOp "::" (ERecordCreate "SpecializeDecision" ((fa "caller" (EVar "caller")) (fa "target" (EVar "target")) (fa "dictionaries" (EVar "routes")) (fa "reason" (EVar "reason")) (fa "worker" (EVar "worker")) (fa "addedExpressions" (EVar "added")) (fa "usedWorkers" (EFieldAccess (EVar "old") "usedWorkers")) (fa "usedExpressions" (EFieldAccess (EVar "old") "usedExpressions")))) (EFieldAccess (EVar "old") "decisions")))))))) (ELit LUnit)))
(DTypeSig false "specializeWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "specializeWorker" ((PVar "worker") (PVar "routes") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "workerClause") (EVar "name")) (EVar "worker")) (EVar "routes"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "workerClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "CClause") (TyCon "CClause"))))))
(DFunDef false "workerClause" ((PVar "name") (PVar "worker") (PVar "routes") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "dicts") (EApp (EVar "givens") (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "workerSite") (EVar "name")) (EVar "worker")) (EApp (EApp (EVar "zip") (EVar "dicts")) (EVar "routes")))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "drop") (EApp (EVar "length") (EVar "dicts"))) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig false "given" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "given" ((PVar "dict") (PCon "RDict" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" ((PVar "dict") (PCon "RDictFwd" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" (PWild PWild) (EVar "False"))
(DTypeSig false "visibleGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "visibleGiven" ((PVar "dict") (PVar "scope") (PVar "route")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dict")) (EVar "scope"))) (EApp (EApp (EVar "given") (EVar "dict")) (EVar "route"))))
(DTypeSig false "recursiveGivens" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))))))
(DFunDef false "recursiveGivens" ((PVar "name") (PVar "dicts") (PVar "scope") (PVar "target") (PVar "actuals")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "target") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EBinOp "==" (EApp (EVar "length") (EVar "actuals")) (EApp (EVar "length") (EVar "dicts")))) (EApp (EApp (EVar "all") (ELam ((PTuple (PVar "d") (PVar "r"))) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "r")))) (EApp (EApp (EVar "zip") (EVar "dicts")) (EVar "actuals")))))
(DTypeSig false "selectedFor" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Route"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))))))
(DFunDef false "selectedFor" ((PVar "chosen") (PVar "scope") (PVar "route")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "d") (PVar "selected"))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "route")) (EApp (EVar "Some") (EVar "selected")) (EVar "None")))) (EVar "chosen")))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Route"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "workerSite" (PWild PWild (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EMatch (EApp (EApp (EApp (EVar "selectedFor") (EVar "chosen")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (arm (PCon "Some" (PVar "route")) () (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit)))))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PVar "actuals")) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGivens") (EVar "name")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "chosen"))) (EVar "scope")) (EVar "target")) (EVar "actuals")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "actuals"))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") PWild (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CDict" (PVar "target") (PVar "actuals")))) (EIf (EBinOp "==" (EVar "target") (EVar "name")) (EVar "e") (EApp (EApp (EVar "CDict") (EVar "target")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EApp (EVar "selectedFor") (EVar "chosen")) (EVar "scope")) (EVar "r"))))) (EVar "actuals")))))
(DFunDef false "workerSite" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "reverse" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("ir" "core_specialize_report") ((mem "SpecializeDecision" true) (mem "renderSpecializeReport" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true) (mem "DeclFacts" true) (mem "LinkedRows" true) (mem "MethodEvidence" true) (mem "unitTag" false) (mem "leadingDictParams" false) (mem "linkedBody" false) (mem "originModule" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "isSited" false) (mem "raisesUnsited" false))))
(DUse false (UseGroup ("ir" "core_opt_local_functions") ((mem "closedKey" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "preludeModuleId" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "SymbolOrigin" true))))
(DData Public "SpecializeBudget" () ((variant "SpecializeBudget" (ConNamed (field "maxBodyExpressions" (TyCon "Int")) (field "maxWorkers" (TyCon "Int")) (field "maxWorkersPerFunction" (TyCon "Int")) (field "maxAddedExpressions" (TyCon "Int"))))) ())
(DTypeSig true "defaultSpecializeBudget" (TyCon "SpecializeBudget"))
(DFunDef false "defaultSpecializeBudget" () (ERecordCreate "SpecializeBudget" ((fa "maxBodyExpressions" (ELit (LInt 96))) (fa "maxWorkers" (ELit (LInt 128))) (fa "maxWorkersPerFunction" (ELit (LInt 12))) (fa "maxAddedExpressions" (ELit (LInt 4096))))))
(DData Private "Candidate" () ((variant "Candidate" (ConNamed (field "source" (TyCon "CBind")) (field "valueArity" (TyCon "Int")) (field "expressions" (TyCon "Int")) (field "recursive" (TyCon "Bool")) (field "raises" (TyCon "Bool")) (field "steps" (TyCon "Bool"))))) ())
(DData Private "Selection" () ((variant "Selection" (ConNamed (field "workers" (TyApp (TyCon "List") (TyCon "CBind"))) (field "names" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "counts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "usedWorkers" (TyCon "Int")) (field "usedExpressions" (TyCon "Int")) (field "reporting" (TyCon "Bool")) (field "decisions" (TyApp (TyCon "List") (TyCon "SpecializeDecision"))) (field "tag" (TyCon "String"))))) ())
(DTypeSig true "specializeDictionaries" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "specializeDictionaries" () (EApp (EVar "specializeWith") (EVar "defaultSpecializeBudget")))
(DTypeSig true "specializeWith" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "specializeWith" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "False")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))))
(DTypeSig true "specializeWithReport" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "String"))))))
(DFunDef false "specializeWithReport" ((PVar "budget") (PVar "excluded") (PVar "prog")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "state")) (EApp (EApp (EApp (EApp (EVar "specializeRun") (EVar "True")) (EVar "budget")) (EVar "excluded")) (EVar "prog"))) (DoExpr (ETuple (EVar "out") (EApp (EApp (EApp (EApp (EVar "renderSpecializeReport") (EListLit (EFieldAccess (EVar "budget") "maxBodyExpressions") (EFieldAccess (EVar "budget") "maxWorkersPerFunction") (EFieldAccess (EVar "budget") "maxWorkers") (EFieldAccess (EVar "budget") "maxAddedExpressions"))) (EFieldAccess (EVar "state") "usedWorkers")) (EFieldAccess (EVar "state") "usedExpressions")) (EApp (EVar "reverse") (EFieldAccess (EVar "state") "decisions")))))))
(DTypeSig false "specializeRun" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CProgram") (TyTuple (TyCon "CProgram") (TyCon "Selection")))))))
(DFunDef false "specializeRun" ((PVar "reporting") (PVar "budget") (PVar "excluded") (PAs "prog" (PCon "CProgram" (PVar "binds") (PVar "ca") (PVar "ct") (PVar "impls") (PVar "mc") (PVar "facts")))) (EBlock (DoLet false false (PVar "state") (EApp (EVar "Ref") (ERecordCreate "Selection" ((fa "workers" (EListLit)) (fa "names" (EVar "omEmpty")) (fa "sources" (EVar "omEmpty")) (fa "counts" (EVar "omEmpty")) (fa "usedWorkers" (ELit (LInt 0))) (fa "usedExpressions" (ELit (LInt 0))) (fa "reporting" (EVar "reporting")) (fa "decisions" (EListLit)) (fa "tag" (EApp (EVar "unitTag") (EFieldAccess (EVar "facts") "factLinked"))))))) (DoExpr (EMatch (EFieldAccess (EVar "facts") "factSymbolOrigins") (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (ELit (LString ""))) (ELit (LString ""))) (EListLit)) (ELit (LString "missing-origins"))) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "prog") (EUnOp "!" (EVar "state")))))) (arm (PCon "Some" (PVar "origins")) () (EBlock (DoLet false false (PVar "denied") (EApp (EApp (EVar "omFromNames") (EVar "excluded")) (EVar "omEmpty"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EApp (EVar "candidateRow") (EVar "reporting")) (EVar "budget")) (EVar "denied"))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "candidates") (EApp (EApp (EApp (EApp (EVar "foreignCandidates") (EVar "budget")) (EFieldAccess (EVar "facts") "factLinked")) (EApp (EApp (EDictApp "flatMap") (EVar "dictHeads")) (EVar "binds"))) (EVar "own"))) (DoLet false false (PVar "occupied") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ca")))) (EVar "omEmpty"))) (DoLet false false (PVar "rewritten") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EApp (EApp (EVar "rewriteCaller") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state")) (EVar "facts"))) (EVar "binds"))) (DoLet false false (PVar "workers") (EApp (EApp (EApp (EApp (EVar "scanWorkers") (EVar "budget")) (EVar "candidates")) (EVar "occupied")) (EVar "state"))) (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "worker")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EVar "worker"))) (DoLet false false (PVar "parts") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EUnOp "!" (EVar "state")) "sources")) (arm (PCon "Some" (PVar "source")) () (EListLit (EVar "name") (EVar "source"))) (arm (PCon "None") () (EListLit (EVar "name"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EApp (EVar "GeneratedOrigin") (ELit (LString "dictionary-worker"))) (EVar "parts"))) (EVar "acc")))))) (EFieldAccess (EVar "origins") "functions")) (EVar "workers"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EBinOp "++" (EVar "rewritten") (EVar "workers"))) (EVar "ca")) (EVar "ct")) (EVar "impls")) (EVar "mc")) (ERecordUpdate (EVar "facts") ((fa "factSymbolOrigins" (EApp (EVar "Some") (ERecordUpdate (EVar "origins") ((fa "functions" (EVar "functions"))))))))) (EUnOp "!" (EVar "state"))))))))))
(DTypeSig false "foreignCandidates" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))))
(DFunDef false "foreignCandidates" ((PVar "budget") (PVar "linked") (PVar "names0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) PWild (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen") (PVar "acc")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EVar "acc")) (EMatch (EApp (EApp (EVar "linkedBody") (EVar "linked")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc"))) (arm (PCon "Some" (PVar "b")) () (EMatch (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "omEmpty")) (EVar "b")) (arm (PCon "Ok" (PVar "candidate")) () (EApp (EApp (EApp (EVar "go") (EBinOp "++" (EApp (EVar "dictHeads") (EVar "b")) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "Ok") (EVar "candidate"))) (EVar "acc")))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (EVar "acc")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "names0")) (EVar "omEmpty")) (EVar "acc0"))))
(DTypeSig false "dictHeads" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "dictHeads" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "dictHead")) (EVar "acc")) (EVar "body")))) (EListLit)) (EVar "clauses")))
(DTypeSig false "dictHead" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "dictHead" ((PVar "acc") (PCon "CDict" (PVar "name") PWild)) (EBinOp "::" (EVar "name") (EVar "acc")))
(DFunDef false "dictHead" ((PVar "acc") PWild) (EVar "acc"))
(DTypeSig false "candidateRow" (TyFun (TyCon "Bool") (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate")))))))))
(DFunDef false "candidateRow" ((PVar "reporting") (PVar "budget") (PVar "denied") (PVar "acc") (PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EBlock (DoLet false false (PVar "assessed") (EApp (EApp (EApp (EVar "assessCandidate") (EVar "budget")) (EVar "denied")) (EVar "b"))) (DoExpr (EMatch (EVar "assessed") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc"))) (arm (PCon "Err" PWild) () (EIf (EVar "reporting") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "assessed")) (EVar "acc")) (EVar "acc")))))))
(DTypeSig false "assessCandidate" (TyFun (TyCon "SpecializeBudget") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Candidate"))))))
(DFunDef false "assessCandidate" ((PVar "budget") (PVar "denied") (PAs "b" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "denied")) (EApp (EVar "Err") (ELit (LString "noinline"))) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) ((GBool (EBinOp "&&" (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))) (EBinOp ">" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats")))))) (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (EDictApp "count"))) (DoLet false false (PVar "expressions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "k") PWild) (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (EVar "n")) (EVar "body")))) (ELit (LInt 0))) (EVar "clauses"))) (DoExpr (EIf (EBinOp ">" (EVar "expressions") (EFieldAccess (EVar "budget") "maxBodyExpressions")) (EApp (EVar "Err") (ELit (LString "body-limit"))) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "eligibleClause") (EDictApp "count")) (EVar "arity"))) (EVar "clauses"))) (EApp (EVar "Err") (ELit (LString "clause-arity"))) (EBlock (DoLet false false (PVar "opportunities") (EApp (EApp (EMethodRef "map") (EApp (EVar "clauseOpportunities") (EVar "name"))) (EVar "clauses"))) (DoLet false false (PVar "recursive") (EApp (EApp (EDictApp "any") (EVar "fst")) (EVar "opportunities"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "snd")) (EVar "opportunities"))) (EApp (EVar "Err") (EIf (EVar "recursive") (ELit (LString "no-given-use")) (ELit (LString "not-self-recursive")))) (EApp (EVar "Ok") (ERecordCreate "Candidate" ((fa "source" (EVar "b")) (fa "valueArity" (EVar "arity")) (fa "expressions" (EVar "expressions")) (fa "recursive" (EVar "recursive")) (fa "raises" (EApp (EApp (EDictApp "any") (ELam ((PVar "c")) (EApp (EVar "raisesUnsited") (EApp (EVar "clauseBody") (EVar "c"))))) (EVar "clauses"))) (fa "steps" (EApp (EApp (EDictApp "any") (EApp (EVar "stepsClause") (EDictApp "count"))) (EVar "clauses")))))))))))))) (arm PWild () (EApp (EVar "Err") (ELit (LString "dictionary-parameters")))))))
(DTypeSig false "clauseBody" (TyFun (TyCon "CClause") (TyCon "CExpr")))
(DFunDef false "clauseBody" ((PCon "CClause" PWild (PVar "body"))) (EVar "body"))
(DTypeSig false "eligibleClause" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool")))))
(DFunDef false "eligibleClause" ((PVar "count") (PVar "arity") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EDictApp "count")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "pats")) (EBinOp "+" (EVar "arity") (EDictApp "count")))))
(DTypeSig false "givens" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "givens" ((PVar "pats")) (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EApp (EVar "leadingDictParams") (EVar "pats"))) (EVar "pats"))))
(DTypeSig false "stepsClause" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "stepsClause" ((PVar "count") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "e")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "stepsHere") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EApp (EApp (EVar "take") (EDictApp "count")) (EVar "pats")))) (EVar "e"))))) (EVar "False")) (EVar "body")))
(DTypeSig false "stepsHere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "stepsHere" ((PVar "dicts") (PCon "CApp" (PCon "CMethod" PWild (PVar "ev")) (PVar "args") PWild)) (EBinOp "&&" (EApp (EApp (EDictApp "any") (EApp (EVar "isStep") (EVar "dicts"))) (EVar "args")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EApp (EVar "given") (EVar "d")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts"))))
(DFunDef false "stepsHere" (PWild PWild) (EVar "False"))
(DTypeSig false "isStep" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isStep" ((PVar "dicts") (PCon "CMethod" PWild (PVar "ev"))) (EBinOp "&&" (EBinOp ">" (EFieldAccess (EVar "ev") "meArity") (ELit (LInt 0))) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EApp (EVar "given") (EVar "d")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts"))))
(DFunDef false "isStep" (PWild (PVar "e")) (EApp (EVar "isLambda") (EVar "e")))
(DTypeSig false "clauseOpportunities" (TyFun (TyCon "String") (TyFun (TyCon "CClause") (TyTuple (TyCon "Bool") (TyCon "Bool")))))
(DFunDef false "clauseOpportunities" ((PVar "name") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "dicts") (EApp (EVar "givens") (EVar "pats"))) (DoLet false false (PVar "found") (EApp (EVar "Ref") (ETuple (EVar "False") (EVar "False")))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (ELam ((PVar "scope") (PVar "e")) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CMethod" PWild (PVar "ev")) () (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")))) (EVar "dicts")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm (PCon "CApp" (PCon "CDict" (PVar "target") (PVar "actuals")) PWild PWild) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGivens") (EVar "name")) (EVar "dicts")) (EVar "scope")) (EVar "target")) (EVar "actuals")) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EVar "True") (EApp (EVar "snd") (EUnOp "!" (EVar "found"))))) (ELit LUnit))) (arm (PCon "CDict" (PVar "target") (PVar "actuals")) () (EIf (EBinOp "&&" (EBinOp "/=" (EVar "target") (EVar "name")) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EApp (EDictApp "any") (ELam ((PVar "d")) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "r")))) (EVar "dicts")))) (EVar "actuals"))) (EApp (EApp (EVar "$setRef") (EVar "found")) (ETuple (EApp (EVar "fst") (EUnOp "!" (EVar "found"))) (EVar "True"))) (ELit LUnit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e"))))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "drop") (EApp (EMethodRef "length") (EVar "dicts"))) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))) (DoExpr (EUnOp "!" (EVar "found")))))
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
(DFunDef false "selectSite" ((PVar "kind") (PVar "budget") (PVar "candidates") (PVar "occupied") (PVar "state") (PVar "caller") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "name") (PVar "routes")) (PVar "args") (PVar "site")))) (EBlock (DoLet false true (PVar "skip") (ELam ((PVar "reason")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (EVar "reason")) (ELit (LString ""))) (ELit (LInt 0)))) (DoExpr (EVar "e"))))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "WorkerSite")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EVar "isSome") (EApp (EVar "closedKey") (EVar "r"))))) (EVar "routes")))) (EVar "e") (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")) (EApp (EVar "skip") (ELit (LString "shadowed-target"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "candidates")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "body-unavailable")))) (arm (PCon "Some" (PCon "Err" (PVar "reason"))) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "kind") (EVar "OriginalSite")) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "recursive"))) (EApp (EVar "not") (EFieldAccess (EVar "candidate") "steps"))) (EApp (EVar "not") (EBinOp "&&" (EFieldAccess (EVar "candidate") "raises") (EApp (EVar "isSited") (EVar "site"))))) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isLambda")) (EVar "args")))))) (EApp (EVar "skip") (ELit (LString "not-self-recursive")))) (arm (PCon "Some" (PCon "Ok" (PVar "candidate"))) () (EMatch (EApp (EApp (EMethodRef "traverse") (EVar "closedKey")) (EVar "routes")) (arm (PCon "None") () (EApp (EVar "skip") (ELit (LString "open-or-required-dictionary")))) (arm (PCon "Some" (PVar "keys")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EMethodRef "length") (EVar "args")) (EFieldAccess (EVar "candidate") "valueArity")) (EBinOp "/=" (EApp (EMethodRef "length") (EVar "keys")) (EApp (EVar "givenCount") (EVar "candidate")))) (EApp (EVar "skip") (ELit (LString "unsaturated-call"))) (EBlock (DoLet false false (PVar "identity") (EBinOp "++" (EApp (EVar "lenKey") (EVar "name")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EVar "keys")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "identity")) (EFieldAccess (EUnOp "!" (EVar "state")) "names")) (arm (PCon "Some" (PVar "worker")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "reused"))) (EVar "worker")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "routes"))) (EVar "args")) (EVar "site"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "worker") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$specialize$")) (EApp (EVar "$core.display") (EVar "identity"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EFieldAccess (EUnOp "!" (EVar "state")) "tag"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "budgetRejection") (EVar "budget")) (EVar "candidate")) (EVar "name")) (EUnOp "!" (EVar "state"))) (arm (PCon "Some" (PVar "reason")) () (EApp (EVar "skip") (EVar "reason"))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "omHasKey") (EVar "worker")) (EVar "occupied")) (EApp (EVar "skip") (ELit (LString "worker-name-collision"))) (EBlock (DoLet false false (PVar "clone") (EApp (EApp (EApp (EVar "specializeWorker") (EVar "worker")) (EVar "routes")) (EFieldAccess (EVar "candidate") "source"))) (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "workers" (EBinOp "::" (EVar "clone") (EFieldAccess (EVar "old") "workers"))) (fa "names" (EApp (EApp (EApp (EVar "omInsert") (EVar "identity")) (EVar "worker")) (EFieldAccess (EVar "old") "names"))) (fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "worker")) (EVar "name")) (EFieldAccess (EVar "old") "sources"))) (fa "counts" (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "old") "counts"))))) (EFieldAccess (EVar "old") "counts"))) (fa "usedWorkers" (EBinOp "+" (EFieldAccess (EVar "old") "usedWorkers") (ELit (LInt 1)))) (fa "usedExpressions" (EBinOp "+" (EFieldAccess (EVar "old") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions"))))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "noteDecision") (EVar "state")) (EVar "caller")) (EVar "name")) (EVar "routes")) (ELit (LString "selected"))) (EVar "worker")) (EFieldAccess (EVar "candidate") "expressions"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "routes"))) (EVar "args")) (EVar "site")))))))))))))))))))))))
(DFunDef false "selectSite" (PWild PWild PWild PWild PWild PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "givenCount" (TyFun (TyCon "Candidate") (TyCon "Int")))
(DFunDef false "givenCount" ((PVar "candidate")) (EMatch (EFieldAccess (EVar "candidate") "source") (arm (PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild) () (EApp (EVar "leadingDictParams") (EVar "pats"))) (arm PWild () (ELit (LInt 0)))))
(DTypeSig false "isLambda" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "CLam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "budgetRejection" (TyFun (TyCon "SpecializeBudget") (TyFun (TyCon "Candidate") (TyFun (TyCon "String") (TyFun (TyCon "Selection") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "budgetRejection" ((PVar "budget") (PVar "candidate") (PVar "name") (PVar "state")) (EIf (EBinOp ">=" (EFieldAccess (EVar "state") "usedWorkers") (EFieldAccess (EVar "budget") "maxWorkers")) (EApp (EVar "Some") (ELit (LString "worker-limit"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "state") "counts"))) (EFieldAccess (EVar "budget") "maxWorkersPerFunction")) (EApp (EVar "Some") (ELit (LString "per-function-limit"))) (EIf (EBinOp ">" (EBinOp "+" (EFieldAccess (EVar "state") "usedExpressions") (EFieldAccess (EVar "candidate") "expressions")) (EFieldAccess (EVar "budget") "maxAddedExpressions")) (EApp (EVar "Some") (ELit (LString "added-expression-limit"))) (EVar "None")))))
(DTypeSig false "noteDecision" (TyFun (TyApp (TyCon "Ref") (TyCon "Selection")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))))))
(DFunDef false "noteDecision" ((PVar "state") (PVar "caller") (PVar "target") (PVar "routes") (PVar "reason") (PVar "worker") (PVar "added")) (EIf (EFieldAccess (EUnOp "!" (EVar "state")) "reporting") (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "state"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "state")) (ERecordUpdate (EVar "old") ((fa "decisions" (EBinOp "::" (ERecordCreate "SpecializeDecision" ((fa "caller" (EVar "caller")) (fa "target" (EVar "target")) (fa "dictionaries" (EVar "routes")) (fa "reason" (EVar "reason")) (fa "worker" (EVar "worker")) (fa "addedExpressions" (EVar "added")) (fa "usedWorkers" (EFieldAccess (EVar "old") "usedWorkers")) (fa "usedExpressions" (EFieldAccess (EVar "old") "usedExpressions")))) (EFieldAccess (EVar "old") "decisions")))))))) (ELit LUnit)))
(DTypeSig false "specializeWorker" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "CBind") (TyCon "CBind")))))
(DFunDef false "specializeWorker" ((PVar "worker") (PVar "routes") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "worker")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "workerClause") (EVar "name")) (EVar "worker")) (EVar "routes"))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "workerClause" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "CClause") (TyCon "CClause"))))))
(DFunDef false "workerClause" ((PVar "name") (PVar "worker") (PVar "routes") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "dicts") (EApp (EVar "givens") (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "workerSite") (EVar "name")) (EVar "worker")) (EApp (EApp (EVar "zip") (EVar "dicts")) (EVar "routes")))) (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "drop") (EApp (EMethodRef "length") (EVar "dicts"))) (EVar "pats"))) (EVar "omEmpty"))) (EVar "body"))))))
(DTypeSig false "given" (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Bool"))))
(DFunDef false "given" ((PVar "dict") (PCon "RDict" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" ((PVar "dict") (PCon "RDictFwd" (PVar "name"))) (EBinOp "==" (EVar "dict") (EVar "name")))
(DFunDef false "given" (PWild PWild) (EVar "False"))
(DTypeSig false "visibleGiven" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "visibleGiven" ((PVar "dict") (PVar "scope") (PVar "route")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "dict")) (EVar "scope"))) (EApp (EApp (EVar "given") (EVar "dict")) (EVar "route"))))
(DTypeSig false "recursiveGivens" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Bool")))))))
(DFunDef false "recursiveGivens" ((PVar "name") (PVar "dicts") (PVar "scope") (PVar "target") (PVar "actuals")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "target") (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "actuals")) (EApp (EMethodRef "length") (EVar "dicts")))) (EApp (EApp (EDictApp "all") (ELam ((PTuple (PVar "d") (PVar "r"))) (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "r")))) (EApp (EApp (EVar "zip") (EVar "dicts")) (EVar "actuals")))))
(DTypeSig false "selectedFor" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Route"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route"))))))
(DFunDef false "selectedFor" ((PVar "chosen") (PVar "scope") (PVar "route")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "d") (PVar "selected"))) (EIf (EApp (EApp (EApp (EVar "visibleGiven") (EVar "d")) (EVar "scope")) (EVar "route")) (EApp (EVar "Some") (EVar "selected")) (EVar "None")))) (EVar "chosen")))
(DTypeSig false "workerSite" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Route"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "workerSite" (PWild PWild (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CMethod" (PVar "method") (PVar "ev")))) (EMatch (EApp (EApp (EApp (EVar "selectedFor") (EVar "chosen")) (EVar "scope")) (EFieldAccess (EVar "ev") "meDispatch")) (arm (PCon "Some" (PVar "route")) () (EApp (EApp (EVar "CMethod") (EVar "method")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "route")) (fa "mePrereqs" (EListLit)))))) (arm (PCon "None") () (EVar "e"))))
(DFunDef false "workerSite" ((PVar "name") (PVar "worker") (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CApp" (PCon "CDict" (PVar "target") (PVar "actuals")) (PVar "args") (PVar "site")))) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "recursiveGivens") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "chosen"))) (EVar "scope")) (EVar "target")) (EVar "actuals")) (EApp (EApp (EApp (EVar "CApp") (EApp (EApp (EVar "CDict") (EVar "worker")) (EVar "actuals"))) (EVar "args")) (EVar "site")) (EVar "e")))
(DFunDef false "workerSite" ((PVar "name") PWild (PVar "chosen") (PVar "scope") (PAs "e" (PCon "CDict" (PVar "target") (PVar "actuals")))) (EIf (EBinOp "==" (EVar "target") (EVar "name")) (EVar "e") (EApp (EApp (EVar "CDict") (EVar "target")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "optionOr") (EVar "r")) (EApp (EApp (EApp (EVar "selectedFor") (EVar "chosen")) (EVar "scope")) (EVar "r"))))) (EVar "actuals")))))
(DFunDef false "workerSite" (PWild PWild PWild PWild (PVar "e")) (EVar "e"))
