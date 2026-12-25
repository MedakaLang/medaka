# META
source_lines=400
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..)}
import ir.constructor_facts.{ConstructorFacts, declaredCtorArity}
import ir.core_ir.{CArm(..), CExpr(..), CStmt(..)}
import ir.core_walk.{
  foldExpr,
  foldExprScoped,
  mapChildren,
  nodeCount,
  readName,
  rewriteExpr,
  rewriteExprScoped,
}
import list.{unsnoc}
import map.{Map, empty, foldWithKey, get, insert, size}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omHasKey, omInsert, omKeys, omLookup, omSize
}
-- Held terms: large subterms a rewriting pass sets aside, each with a summary of
-- what the rules ask about it, so that a rule at an enclosing node costs what
-- lies between that node and the held terms below it, not the whole subterm.
--
-- A held term stands in its parent as a variable no source can spell (its frame
-- is negative), and the store has its body, which may hold terms in turn.  It
-- stands only where few rules look at the root of an expression: the body of a
-- lambda or an arm, a branch of an `if`, the last statement of a block.  A rule
-- that looks there, or moves the expression elsewhere, opens it first
-- (`opened`).  A rewrite of a name's reads enters just the held terms that read
-- the name (`rewriteInto`).  A term with an assignment in it is never held.
--
-- A held term is the term it stands for: a pass expands every one before its
-- result leaves it (`withHeld`), and that result is the one the pass has with
-- none held.

-- A held term.  [heReads] counts the occurrences that read each name, bound in
-- the term or not, and [heFree] holds the names it reads and does not bind.
-- [heDecides] holds the variables a decision in it is on, bound in it or not.
public export data Held = Held {
  heBody : CExpr,
  heReads : OrdMap Int,
  heFree : OrdMap Unit,
  heSize : Int,
  heAllocs : Int,
  heHasIf : Bool,
  heDecides : OrdMap Unit,
  heStepped : Ref (Option CExpr),
  heTidied : Ref (Option CExpr),
}

-- The terms held, and the fewest nodes a term is held at; at 0 none is.
export data Store = Store {
  terms : Ref (Map Int Held),
  least : Ref Int,
  ctors : Option ConstructorFacts,
}

-- The nodes a term is held at, and those of a body worth holding terms of.  In
-- a smaller body the walks the summaries save cost less than the summaries.
heldNodes : Int
heldNodes = 32

heldFrom : Int
heldFrom = 600

export
newStore : ConstructorFacts -> Store
newStore ctors = Store (Ref empty) (Ref 0) (Some ctors)

-- The store of a rewrite that holds nothing.
export
noStore : Unit -> Store
noStore _ = Store (Ref empty) (Ref 0) None

-- [run ()] for a pass over [body], with terms held when it is large.
export
withHeld : Store -> CExpr -> (Unit -> CExpr) -> CExpr
withHeld st body run =
  if nodeCount body < heldFrom then
    run ()
  else
    st.least := heldNodes
    let out = expanded st (run ())
    st.least := 0
    st.terms := empty
    out

-- Whether the pass holds terms of the body it is at.
export
holds : Store -> Bool
holds st = !st.least > 0

expanded : Store -> CExpr -> CExpr
expanded st e = match heldAt st e
  Some h => expanded st h.heBody
  None => mapChildren (expanded st) e

-- The held term [e] stands for.
export
heldAt : Store -> CExpr -> Option Held
heldAt st (CVar _ (ALocal frame k))
  | frame < 0 = get k !st.terms
heldAt _ _ = None

-- [e], or the body of the held term it stands for.
export
opened : Store -> CExpr -> CExpr
opened st e = match heldAt st e
  Some h => h.heBody
  None => e

-- ── holding ───────────────────────────────────────────────────────────────

-- [e] held, when it is large enough and assigns nothing.
export
hold : Store -> CExpr -> CExpr
hold _ (e@(CVar _ _)) = e
hold _ (e@(CLit _)) = e
hold st e =
  if not (holds st) || nodeCount e < !st.least || assignsHere e then
    e
  else
    let k = size !st.terms
    st.terms := insert k (summary st e) !st.terms
    CVar "$held" (ALocal (-1) k)

assignsHere : CExpr -> Bool
assignsHere e = foldExpr (acc n => acc || isAssigning n) False e

isAssigning : CExpr -> Bool
isAssigning (CBlock stmts) = any assigns stmts
isAssigning _ = False

export
assigns : CStmt -> Bool
assigns (CSAssign _ _) = True
assigns _ = False

-- [e] with the expressions directly in it held, where a held term may stand.
export
holdParts : Store -> CExpr -> CExpr
holdParts st e
  | not (holds st) = e
  | otherwise = match e
    CLam pats body => CLam pats (hold st body)
    CIf cond yes no => CIf cond (hold st yes) (hold st no)
    CDecision scrut arms tree => CDecision scrut (map (holdArm st) arms) tree
    CBlock stmts => match unsnoc stmts
      Some (lead, CSExpr last) if not (isEmpty lead) =>
        let kept = hold st last
        if isSome (heldAt st kept) then CBlock (lead ++ [CSExpr kept]) else e
      _ => e
    _ => e

holdArm : Store -> CArm -> CArm
holdArm st (CArm pat guards body) = CArm pat guards (hold st body)
holdArm _ alt = alt

-- `holdParts` at every node of [e], the innermost first.
export
holdAll : Store -> CExpr -> CExpr
holdAll st e = if holds st then rewriteExpr (holdParts st) e else e

summary : Store -> CExpr -> Held
summary st e =
  let reads = Ref omEmpty
  let free = Ref omEmpty
  let nodes = Ref 0
  let allocs = Ref 0
  let hasIf = Ref False
  let decides = Ref omEmpty
  let note scope _ node = match heldAt st node
    Some h =>
      reads := addCounts !reads h.heReads
      free := joined !free (without scope h.heFree)
      nodes := !nodes + h.heSize
      allocs := !allocs + h.heAllocs
      hasIf := !hasIf || h.heHasIf
      decides := joined !decides h.heDecides
    None =>
      nodes := !nodes + 1
      allocs := !allocs + allocates st.ctors node
      match node
        CIf _ _ _ => hasIf := True
        CDecision (CVar x _) _ _ => decides := omInsert x () !decides
        _ => ()
      match readName node
        Some x =>
          reads := omInsert x (1 + optionOr 0 (omLookup x !reads)) !reads
          if not (omHasKey x scope) then free := omInsert x () !free
        None => ()
  foldExprScoped note omEmpty () e
  Held {
    heBody = e,
    heReads = !reads,
    heFree = !free,
    heSize = !nodes,
    heAllocs = !allocs,
    heHasIf = !hasIf,
    heDecides = !decides,
    heStepped = Ref None,
    heTidied = Ref None,
  }

-- The smaller map is folded into the larger, so a chain of held terms costs
-- what each link adds.
addCounts : OrdMap Int -> OrdMap Int -> OrdMap Int
addCounts one two
  | omSize one < omSize two = foldWithKey addCount two one
  | otherwise = foldWithKey addCount one two

addCount : OrdMap Int -> String -> Int -> OrdMap Int
addCount m x n = omInsert x (n + optionOr 0 (omLookup x m)) m

joined : OrdMap Unit -> OrdMap Unit -> OrdMap Unit
joined one two
  | omSize one < omSize two = foldWithKey (m x _ => omInsert x () m) two one
  | otherwise = foldWithKey (m x _ => omInsert x () m) one two

-- [names] without the names [scope] binds.
without : OrdMap Unit -> OrdMap Unit -> OrdMap Unit
without scope names =
  foldWithKey (m x _ => if omHasKey x m then omDelete x m else m) names scope

-- ── what the rules ask ────────────────────────────────────────────────────

-- How many nodes of [e] read or assign [x], shadowed or not.
export
readCount : Store -> String -> CExpr -> Int
readCount st x e = foldExpr (n node => n + readsAt st x node) 0 e

readsAt : Store -> String -> CExpr -> Int
readsAt st x node = match heldAt st node
  Some h => optionOr 0 (omLookup x h.heReads)
  None => if touches [x] node then 1 else 0

export
readsName : String -> Held -> Bool
readsName x h = omHasKey x h.heReads

-- The term reads one of the names [keyed] has a row for.
export
readsKeyOf : OrdMap a -> Held -> Bool
readsKeyOf keyed h
  | omSize keyed < omSize h.heReads =
    any (x => omHasKey x h.heReads) (omKeys keyed)
  | otherwise = any (x => omHasKey x keyed) (omKeys h.heReads)

-- [e] reads or assigns one of [names] anywhere, shadowed or not.  A method or
-- constrained-function occurrence reads its name from the scope.
export
mentions : Store -> List String -> CExpr -> Bool
mentions _ [] _ = False
mentions st names e = foldExpr (acc n => acc || mentionsAt st names n) False e

mentionsAt : Store -> List String -> CExpr -> Bool
mentionsAt st names node = match heldAt st node
  Some h => any (x => readsName x h) names
  None => touches names node

export
touches : List String -> CExpr -> Bool
touches names (CVar x _) = elem x names
touches names (CMethod x _) = elem x names
touches names (CDict x _) = elem x names
touches names (CBlock stmts) = any (assignsTo names) stmts
touches _ _ = False

export
assignsTo : List String -> CStmt -> Bool
assignsTo names (CSAssign x _) = elem x names
assignsTo _ _ = False

-- Whether [e] holds a decision on a variable spelled [x], shadowed or not.
export
decidesOn : Store -> String -> CExpr -> Bool
decidesOn st x e = foldExpr (acc node => acc || decidesAt st x node) False e

decidesAt : Store -> String -> CExpr -> Bool
decidesAt _ x (CDecision (CVar y _) _ _) = x == y
decidesAt st x node = match heldAt st node
  Some h => omHasKey x h.heDecides
  None => False

-- The variables `decidesOn` answers `True` for.
export
decidedIn : Store -> CExpr -> OrdMap Unit
decidedIn st e =
  foldExpr
    (acc node => match node
      CDecision (CVar x _) _ _ => omInsert x () acc
      _ => match heldAt st node
        Some h => joined acc h.heDecides
        None => acc)
    omEmpty
    e

-- The names [e] reads that no binder of its own binds.
export
freeIn : Store -> CExpr -> List String
freeIn st e =
  foldExprScoped
    (scope acc node => match heldAt st node
      Some h => omKeys (without scope h.heFree) ++ acc
      None => match readName node
        Some x if not (omHasKey x scope) => x :: acc
        _ => acc)
    omEmpty
    []
    e

-- `nodeCount` of the term [e] stands for.
export
sizeOf : Store -> CExpr -> Int
sizeOf st e =
  foldExpr
    (n node => match heldAt st node
      Some h => n + h.heSize
      None => n + 1)
    0
    e

-- The closures and constructor cells [e] builds: a lambda, a saturated
-- constructor application, a tuple and a record.
export
allocations : Store -> CExpr -> Int
allocations st e =
  foldExpr
    (n node => match heldAt st node
      Some h => n + h.heAllocs
      None => n + allocates st.ctors node)
    0
    e

allocates : Option ConstructorFacts -> CExpr -> Int
allocates _ (CLam _ _) = 1
allocates _ (CTuple _) = 1
allocates _ (CRecord _ _) = 1
allocates (Some ctors) (CApp (CVar c _) args _) =
  if declaredCtorArity ctors c == Some (length args) then 1 else 0
allocates _ _ = 0

export
hasIf : Store -> CExpr -> Bool
hasIf st e = foldExpr (acc n => acc || hasIfAt st n) False e

hasIfAt : Store -> CExpr -> Bool
hasIfAt _ (CIf _ _ _) = True
hasIfAt st node = match heldAt st node
  Some h => h.heHasIf
  None => False

-- ── rewriting ─────────────────────────────────────────────────────────────

-- `rewriteExprScoped` over the term [e0] stands for, when [f] leaves a held
-- term that [enters] answers `False` for as it is: such a term is passed over,
-- and every other one is rewritten and held again.  [f] sees no node that
-- stands for one.
export
rewriteInto : Store ->
  (Held -> Bool) ->
  (OrdMap Unit -> CExpr -> CExpr) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
rewriteInto st enters f scope0 e0 = go scope0 e0
  where
    go scope e = rewriteExprScoped at scope e
    at scope e = match heldAt st e
      Some h => if enters h then hold st (go scope h.heBody) else e
      None => f scope e

-- The held term [e] after one walk of a pass, [walk], which counts what it
-- changes; [e] itself when that is nothing.  [memo] keeps the result, so the
-- term is walked once however many enclosing terms the pass is run on: a walk of
-- an enclosing term takes each term held in it through one walk too, and gives
-- what it would with none held.
export
walkHeld : Store ->
  (Held -> Ref (Option CExpr)) ->
  (Ref Int -> CExpr -> CExpr) ->
  Ref Int ->
  CExpr ->
  CExpr
walkHeld st memo walk changes e = match heldAt st e
  None => e
  Some h =>
    let kept = memo h
    let out = match !kept
      Some known => known
      None =>
        let own = Ref 0
        let walked = walk own h.heBody
        let result = if !own == 0 then e else hold st (holdAll st walked)
        kept := Some result
        result
    if not (sameHeld e out) then changes := !changes + 1
    out

sameHeld : CExpr -> CExpr -> Bool
sameHeld (CVar _ (ALocal f1 k1)) (CVar _ (ALocal f2 k2)) = f1 == f2 && k1 == k2
sameHeld _ _ = False
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "foldExprScoped" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "readName" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("list") ((mem "unsnoc" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "empty" false) (mem "foldWithKey" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "heBody" (TyCon "CExpr")) (field "heReads" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "heFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heSize" (TyCon "Int")) (field "heAllocs" (TyCon "Int")) (field "heHasIf" (TyCon "Bool")) (field "heDecides" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heStepped" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (field "heTidied" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr"))))))) ())
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "terms" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Held")))) (field "least" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctors" (TyApp (TyCon "Option") (TyCon "ConstructorFacts")))))) ())
(DTypeSig false "heldNodes" (TyCon "Int"))
(DFunDef false "heldNodes" () (ELit (LInt 32)))
(DTypeSig false "heldFrom" (TyCon "Int"))
(DFunDef false "heldFrom" () (ELit (LInt 600)))
(DTypeSig true "newStore" (TyFun (TyCon "ConstructorFacts") (TyCon "Store")))
(DFunDef false "newStore" ((PVar "ctors")) (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Some") (EVar "ctors"))))
(DTypeSig true "noStore" (TyFun (TyCon "Unit") (TyCon "Store")))
(DFunDef false "noStore" (PWild) (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EVar "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "None")))
(DTypeSig true "withHeld" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "withHeld" ((PVar "st") (PVar "body") (PVar "run")) (EIf (EBinOp "<" (EApp (EVar "nodeCount") (EVar "body")) (EVar "heldFrom")) (EApp (EVar "run") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (EVar "heldNodes"))) (DoLet false false (PVar "out") (EApp (EApp (EVar "expanded") (EVar "st")) (EApp (EVar "run") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EVar "empty"))) (DoExpr (EVar "out")))))
(DTypeSig true "holds" (TyFun (TyCon "Store") (TyCon "Bool")))
(DFunDef false "holds" ((PVar "st")) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "st") "least")) (ELit (LInt 0))))
(DTypeSig false "expanded" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "expanded" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "expanded") (EVar "st")) (EFieldAccess (EVar "h") "heBody"))) (arm (PCon "None") () (EApp (EApp (EVar "mapChildren") (EApp (EVar "expanded") (EVar "st"))) (EVar "e")))))
(DTypeSig true "heldAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "heldAt" ((PVar "st") (PCon "CVar" PWild (PCon "ALocal" (PVar "frame") (PVar "k")))) (EIf (EBinOp "<" (EVar "frame") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "heldAt" (PWild PWild) (EVar "None"))
(DTypeSig true "opened" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "opened" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heBody")) (arm (PCon "None") () (EVar "e"))))
(DTypeSig true "hold" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CVar" PWild PWild))) (EVar "e"))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CLit" PWild))) (EVar "e"))
(DFunDef false "hold" ((PVar "st") (PVar "e")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EBinOp "<" (EApp (EVar "nodeCount") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "st") "least")))) (EApp (EVar "assignsHere") (EVar "e"))) (EVar "e") (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EApp (EApp (EVar "summary") (EVar "st")) (EVar "e"))) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EApp (EApp (EVar "CVar") (ELit (LString "$held"))) (EApp (EApp (EVar "ALocal") (EUnOp "-" (ELit (LInt 1)))) (EVar "k")))))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isAssigning") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isAssigning" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAssigning" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "isAssigning" (PWild) (EVar "False"))
(DTypeSig true "assigns" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "assigns" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "assigns" (PWild) (EVar "False"))
(DTypeSig true "holdParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdParts" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EVar "e") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body")))) (arm (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no")) () (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "yes"))) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "no")))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EVar "map") (EApp (EVar "holdArm") (EVar "st"))) (EVar "arms"))) (EVar "tree"))) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "lead"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "hold") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "kept"))) (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "kept"))))) (EVar "e"))))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holdArm" (TyFun (TyCon "Store") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "holdArm" ((PVar "st") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body"))))
(DFunDef false "holdArm" (PWild (PVar "alt")) (EVar "alt"))
(DTypeSig true "holdAll" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdAll" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "holds") (EVar "st")) (EApp (EApp (EVar "rewriteExpr") (EApp (EVar "holdParts") (EVar "st"))) (EVar "e")) (EVar "e")))
(DTypeSig false "summary" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Held"))))
(DFunDef false "summary" ((PVar "st") (PVar "e")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "free") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "nodes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "allocs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "hasIf") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "decides") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PVar "scope")) (ELam (PWild) (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EVar "addCounts") (EUnOp "!" (EVar "reads"))) (EFieldAccess (EVar "h") "heReads")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "free"))) (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EFieldAccess (EVar "h") "heSize")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EFieldAccess (EVar "h") "heAllocs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EBinOp "||" (EUnOp "!" (EVar "hasIf")) (EFieldAccess (EVar "h") "heHasIf")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "decides"))) (EFieldAccess (EVar "h") "heDecides")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))) (DoExpr (EMatch (EVar "node") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EVar "True"))) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "decides"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "reads")))))) (EUnOp "!" (EVar "reads"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "free")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "note")) (EVar "omEmpty")) (ELit LUnit)) (EVar "e"))) (DoExpr (ERecordCreate "Held" ((fa "heBody" (EVar "e")) (fa "heReads" (EUnOp "!" (EVar "reads"))) (fa "heFree" (EUnOp "!" (EVar "free"))) (fa "heSize" (EUnOp "!" (EVar "nodes"))) (fa "heAllocs" (EUnOp "!" (EVar "allocs"))) (fa "heHasIf" (EUnOp "!" (EVar "hasIf"))) (fa "heDecides" (EUnOp "!" (EVar "decides"))) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "addCounts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addCounts" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "addCount" ((PVar "m") (PVar "x") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "joined" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "without" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "without" ((PVar "scope") (PVar "names")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "m")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "m")) (EVar "m")))) (EVar "names")) (EVar "scope")))
(DTypeSig true "readCount" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readCount" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readsAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "readsAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readsAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig true "readsName" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsName" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))
(DTypeSig true "readsKeyOf" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsKeyOf" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heReads"))) (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (EApp (EVar "omKeys") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "keyed")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mentions" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentions" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "mentions" ((PVar "st") (PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "mentionsAt") (EVar "st")) (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "mentionsAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsAt" ((PVar "st") (PVar "names") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "any") (ELam ((PVar "x")) (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")))) (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "touches") (EVar "names")) (EVar "node")))))
(DTypeSig true "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EVar "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EVar "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig true "decidesOn" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesOn" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "decidesAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "decidesAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesAt" (PWild (PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "decidesAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "decidedIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "decidedIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "joined") (EVar "acc")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "freeIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "acc"))) (arm PWild () (EVar "acc"))))))) (EVar "omEmpty")) (EListLit)) (EVar "e")))
(DTypeSig true "sizeOf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeOf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heSize"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig true "allocations" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocations" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heAllocs"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "allocates" (TyFun (TyApp (TyCon "Option") (TyCon "ConstructorFacts")) (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocates" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CTuple" PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CRecord" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" ((PCon "Some" (PVar "ctors")) (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EVar "length") (EVar "args")))) (ELit (LInt 1)) (ELit (LInt 0))))
(DFunDef false "allocates" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "hasIf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "hasIfAt") (EVar "st")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "hasIfAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIfAt" (PWild (PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hasIfAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heHasIf")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rewriteInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "rewriteInto" ((PVar "st") (PVar "enters") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EVar "enters") (EVar "h")) (EApp (EApp (EVar "hold") (EVar "st")) (EApp (EApp (EVar "go") (EVar "scope")) (EFieldAccess (EVar "h") "heBody"))) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig true "walkHeld" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "walkHeld" ((PVar "st") (PVar "memo") (PVar "walk") (PVar "changes") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "kept") (EApp (EVar "memo") (EVar "h"))) (DoLet false false (PVar "out") (EMatch (EUnOp "!" (EVar "kept")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "own") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walk") (EVar "own")) (EFieldAccess (EVar "h") "heBody"))) (DoLet false false (PVar "result") (EIf (EBinOp "==" (EUnOp "!" (EVar "own")) (ELit (LInt 0))) (EVar "e") (EApp (EApp (EVar "hold") (EVar "st")) (EApp (EApp (EVar "holdAll") (EVar "st")) (EVar "walked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EVar "Some") (EVar "result")))) (DoExpr (EVar "result")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out"))) (EApp (EApp (EVar "$setRef") (EVar "changes")) (EBinOp "+" (EUnOp "!" (EVar "changes")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "out"))))))
(DTypeSig false "sameHeld" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "sameHeld" ((PCon "CVar" PWild (PCon "ALocal" (PVar "f1") (PVar "k1"))) (PCon "CVar" PWild (PCon "ALocal" (PVar "f2") (PVar "k2")))) (EBinOp "&&" (EBinOp "==" (EVar "f1") (EVar "f2")) (EBinOp "==" (EVar "k1") (EVar "k2"))))
(DFunDef false "sameHeld" (PWild PWild) (EVar "False"))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false) (mem "declaredCtorArity" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CExpr" true) (mem "CStmt" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false) (mem "foldExprScoped" false) (mem "mapChildren" false) (mem "nodeCount" false) (mem "readName" false) (mem "rewriteExpr" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("list") ((mem "unsnoc" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "empty" false) (mem "foldWithKey" false) (mem "get" false) (mem "insert" false) (mem "size" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DData Public "Held" () ((variant "Held" (ConNamed (field "heBody" (TyCon "CExpr")) (field "heReads" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "heFree" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heSize" (TyCon "Int")) (field "heAllocs" (TyCon "Int")) (field "heHasIf" (TyCon "Bool")) (field "heDecides" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heStepped" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (field "heTidied" (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr"))))))) ())
(DData Abstract "Store" () ((variant "Store" (ConNamed (field "terms" (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Held")))) (field "least" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "ctors" (TyApp (TyCon "Option") (TyCon "ConstructorFacts")))))) ())
(DTypeSig false "heldNodes" (TyCon "Int"))
(DFunDef false "heldNodes" () (ELit (LInt 32)))
(DTypeSig false "heldFrom" (TyCon "Int"))
(DFunDef false "heldFrom" () (ELit (LInt 600)))
(DTypeSig true "newStore" (TyFun (TyCon "ConstructorFacts") (TyCon "Store")))
(DFunDef false "newStore" ((PVar "ctors")) (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EApp (EVar "Some") (EVar "ctors"))))
(DTypeSig true "noStore" (TyFun (TyCon "Unit") (TyCon "Store")))
(DFunDef false "noStore" (PWild) (EApp (EApp (EApp (EVar "Store") (EApp (EVar "Ref") (EMethodRef "empty"))) (EApp (EVar "Ref") (ELit (LInt 0)))) (EVar "None")))
(DTypeSig true "withHeld" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "withHeld" ((PVar "st") (PVar "body") (PVar "run")) (EIf (EBinOp "<" (EApp (EVar "nodeCount") (EVar "body")) (EVar "heldFrom")) (EApp (EVar "run") (ELit LUnit)) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (EVar "heldNodes"))) (DoLet false false (PVar "out") (EApp (EApp (EVar "expanded") (EVar "st")) (EApp (EVar "run") (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "least")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EMethodRef "empty"))) (DoExpr (EVar "out")))))
(DTypeSig true "holds" (TyFun (TyCon "Store") (TyCon "Bool")))
(DFunDef false "holds" ((PVar "st")) (EBinOp ">" (EUnOp "!" (EFieldAccess (EVar "st") "least")) (ELit (LInt 0))))
(DTypeSig false "expanded" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "expanded" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "expanded") (EVar "st")) (EFieldAccess (EVar "h") "heBody"))) (arm (PCon "None") () (EApp (EApp (EVar "mapChildren") (EApp (EVar "expanded") (EVar "st"))) (EVar "e")))))
(DTypeSig true "heldAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Held")))))
(DFunDef false "heldAt" ((PVar "st") (PCon "CVar" PWild (PCon "ALocal" (PVar "frame") (PVar "k")))) (EIf (EBinOp "<" (EVar "frame") (ELit (LInt 0))) (EApp (EApp (EVar "get") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "heldAt" (PWild PWild) (EVar "None"))
(DTypeSig true "opened" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "opened" ((PVar "st") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heBody")) (arm (PCon "None") () (EVar "e"))))
(DTypeSig true "hold" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CVar" PWild PWild))) (EVar "e"))
(DFunDef false "hold" (PWild (PAs "e" (PCon "CLit" PWild))) (EVar "e"))
(DFunDef false "hold" ((PVar "st") (PVar "e")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EBinOp "<" (EApp (EVar "nodeCount") (EVar "e")) (EUnOp "!" (EFieldAccess (EVar "st") "least")))) (EApp (EVar "assignsHere") (EVar "e"))) (EVar "e") (EBlock (DoLet false false (PVar "k") (EApp (EVar "size") (EUnOp "!" (EFieldAccess (EVar "st") "terms")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "terms")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EApp (EApp (EVar "summary") (EVar "st")) (EVar "e"))) (EUnOp "!" (EFieldAccess (EVar "st") "terms"))))) (DoExpr (EApp (EApp (EVar "CVar") (ELit (LString "$held"))) (EApp (EApp (EVar "ALocal") (EUnOp "-" (ELit (LInt 1)))) (EVar "k")))))))
(DTypeSig false "assignsHere" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "assignsHere" ((PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EVar "isAssigning") (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "isAssigning" (TyFun (TyCon "CExpr") (TyCon "Bool")))
(DFunDef false "isAssigning" ((PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EVar "assigns")) (EVar "stmts")))
(DFunDef false "isAssigning" (PWild) (EVar "False"))
(DTypeSig true "assigns" (TyFun (TyCon "CStmt") (TyCon "Bool")))
(DFunDef false "assigns" ((PCon "CSAssign" PWild PWild)) (EVar "True"))
(DFunDef false "assigns" (PWild) (EVar "False"))
(DTypeSig true "holdParts" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdParts" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "not") (EApp (EVar "holds") (EVar "st"))) (EVar "e") (EIf (EVar "otherwise") (EMatch (EVar "e") (arm (PCon "CLam" (PVar "pats") (PVar "body")) () (EApp (EApp (EVar "CLam") (EVar "pats")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body")))) (arm (PCon "CIf" (PVar "cond") (PVar "yes") (PVar "no")) () (EApp (EApp (EApp (EVar "CIf") (EVar "cond")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "yes"))) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "no")))) (arm (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")) () (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut")) (EApp (EApp (EMethodRef "map") (EApp (EVar "holdArm") (EVar "st"))) (EVar "arms"))) (EVar "tree"))) (arm (PCon "CBlock" (PVar "stmts")) () (EMatch (EApp (EVar "unsnoc") (EVar "stmts")) (arm (PCon "Some" (PTuple (PVar "lead") (PCon "CSExpr" (PVar "last")))) ((GBool (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "lead"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "hold") (EVar "st")) (EVar "last"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "kept"))) (EApp (EVar "CBlock") (EBinOp "++" (EVar "lead") (EListLit (EApp (EVar "CSExpr") (EVar "kept"))))) (EVar "e"))))) (arm PWild () (EVar "e")))) (arm PWild () (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "holdArm" (TyFun (TyCon "Store") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "holdArm" ((PVar "st") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EVar "pat")) (EVar "guards")) (EApp (EApp (EVar "hold") (EVar "st")) (EVar "body"))))
(DFunDef false "holdArm" (PWild (PVar "alt")) (EVar "alt"))
(DTypeSig true "holdAll" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "holdAll" ((PVar "st") (PVar "e")) (EIf (EApp (EVar "holds") (EVar "st")) (EApp (EApp (EVar "rewriteExpr") (EApp (EVar "holdParts") (EVar "st"))) (EVar "e")) (EVar "e")))
(DTypeSig false "summary" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Held"))))
(DFunDef false "summary" ((PVar "st") (PVar "e")) (EBlock (DoLet false false (PVar "reads") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "free") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "nodes") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "allocs") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "hasIf") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "decides") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false true (PVar "note") (ELam ((PVar "scope")) (ELam (PWild) (ELam ((PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EVar "addCounts") (EUnOp "!" (EVar "reads"))) (EFieldAccess (EVar "h") "heReads")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "free"))) (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (EFieldAccess (EVar "h") "heSize")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EFieldAccess (EVar "h") "heAllocs")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EBinOp "||" (EUnOp "!" (EVar "hasIf")) (EFieldAccess (EVar "h") "heHasIf")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EVar "joined") (EUnOp "!" (EVar "decides"))) (EFieldAccess (EVar "h") "heDecides")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "nodes")) (EBinOp "+" (EUnOp "!" (EVar "nodes")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "allocs")) (EBinOp "+" (EUnOp "!" (EVar "allocs")) (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))) (DoExpr (EMatch (EVar "node") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "hasIf")) (EVar "True"))) (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EVar "$setRef") (EVar "decides")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "decides"))))) (arm PWild () (ELit LUnit)))) (DoExpr (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "reads")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EUnOp "!" (EVar "reads")))))) (EUnOp "!" (EVar "reads"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))) (EApp (EApp (EVar "$setRef") (EVar "free")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EUnOp "!" (EVar "free")))) (ELit LUnit))))) (arm (PCon "None") () (ELit LUnit))))))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (EVar "note")) (EVar "omEmpty")) (ELit LUnit)) (EVar "e"))) (DoExpr (ERecordCreate "Held" ((fa "heBody" (EVar "e")) (fa "heReads" (EUnOp "!" (EVar "reads"))) (fa "heFree" (EUnOp "!" (EVar "free"))) (fa "heSize" (EUnOp "!" (EVar "nodes"))) (fa "heAllocs" (EUnOp "!" (EVar "allocs"))) (fa "heHasIf" (EUnOp "!" (EVar "hasIf"))) (fa "heDecides" (EUnOp "!" (EVar "decides"))) (fa "heStepped" (EApp (EVar "Ref") (EVar "None"))) (fa "heTidied" (EApp (EVar "Ref") (EVar "None"))))))))
(DTypeSig false "addCounts" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "addCounts" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "addCount")) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyCon "Int"))))))
(DFunDef false "addCount" ((PVar "m") (PVar "x") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EBinOp "+" (EVar "n") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "m"))))) (EVar "m")))
(DTypeSig false "joined" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "joined" ((PVar "one") (PVar "two")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "one")) (EApp (EVar "omSize") (EVar "two"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "two")) (EVar "one")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m")))) (EVar "one")) (EVar "two")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "without" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "without" ((PVar "scope") (PVar "names")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "m") (PVar "x") PWild) (EIf (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "m")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "m")) (EVar "m")))) (EVar "names")) (EVar "scope")))
(DTypeSig true "readCount" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readCount" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EBinOp "+" (EVar "n") (EApp (EApp (EApp (EVar "readsAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "readsAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Int")))))
(DFunDef false "readsAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "touches") (EListLit (EVar "x"))) (EVar "node")) (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig true "readsName" (TyFun (TyCon "String") (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsName" ((PVar "x") (PVar "h")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))
(DTypeSig true "readsKeyOf" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyFun (TyCon "Held") (TyCon "Bool"))))
(DFunDef false "readsKeyOf" ((PVar "keyed") (PVar "h")) (EIf (EBinOp "<" (EApp (EVar "omSize") (EVar "keyed")) (EApp (EVar "omSize") (EFieldAccess (EVar "h") "heReads"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heReads")))) (EApp (EVar "omKeys") (EVar "keyed"))) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "keyed")))) (EApp (EVar "omKeys") (EFieldAccess (EVar "h") "heReads"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "mentions" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentions" (PWild (PList) PWild) (EVar "False"))
(DFunDef false "mentions" ((PVar "st") (PVar "names") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "mentionsAt") (EVar "st")) (EVar "names")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "mentionsAt" (TyFun (TyCon "Store") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "mentionsAt" ((PVar "st") (PVar "names") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "x")) (EApp (EApp (EVar "readsName") (EVar "x")) (EVar "h")))) (EVar "names"))) (arm (PCon "None") () (EApp (EApp (EVar "touches") (EVar "names")) (EVar "node")))))
(DTypeSig true "touches" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "touches" ((PVar "names") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CMethod" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CDict" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "touches" ((PVar "names") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EDictApp "any") (EApp (EVar "assignsTo") (EVar "names"))) (EVar "stmts")))
(DFunDef false "touches" (PWild PWild) (EVar "False"))
(DTypeSig true "assignsTo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CStmt") (TyCon "Bool"))))
(DFunDef false "assignsTo" ((PVar "names") (PCon "CSAssign" (PVar "x") PWild)) (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "names")))
(DFunDef false "assignsTo" (PWild PWild) (EVar "False"))
(DTypeSig true "decidesOn" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesOn" ((PVar "st") (PVar "x") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EBinOp "||" (EVar "acc") (EApp (EApp (EApp (EVar "decidesAt") (EVar "st")) (EVar "x")) (EVar "node"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "decidesAt" (TyFun (TyCon "Store") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "decidesAt" (PWild (PVar "x") (PCon "CDecision" (PCon "CVar" (PVar "y") PWild) PWild PWild)) (EBinOp "==" (EVar "x") (EVar "y")))
(DFunDef false "decidesAt" ((PVar "st") (PVar "x") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "decidedIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "decidedIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "node")) (EMatch (EVar "node") (arm (PCon "CDecision" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc"))) (arm PWild () (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EApp (EApp (EVar "joined") (EVar "acc")) (EFieldAccess (EVar "h") "heDecides"))) (arm (PCon "None") () (EVar "acc"))))))) (EVar "omEmpty")) (EVar "e")))
(DTypeSig true "freeIn" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "freeIn" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EApp (EVar "foldExprScoped") (ELam ((PVar "scope") (PVar "acc") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "++" (EApp (EVar "omKeys") (EApp (EApp (EVar "without") (EVar "scope")) (EFieldAccess (EVar "h") "heFree"))) (EVar "acc"))) (arm (PCon "None") () (EMatch (EApp (EVar "readName") (EVar "node")) (arm (PCon "Some" (PVar "x")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope"))))) (EBinOp "::" (EVar "x") (EVar "acc"))) (arm PWild () (EVar "acc"))))))) (EVar "omEmpty")) (EListLit)) (EVar "e")))
(DTypeSig true "sizeOf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "sizeOf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heSize"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig true "allocations" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocations" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "n") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EBinOp "+" (EVar "n") (EFieldAccess (EVar "h") "heAllocs"))) (arm (PCon "None") () (EBinOp "+" (EVar "n") (EApp (EApp (EVar "allocates") (EFieldAccess (EVar "st") "ctors")) (EVar "node"))))))) (ELit (LInt 0))) (EVar "e")))
(DTypeSig false "allocates" (TyFun (TyApp (TyCon "Option") (TyCon "ConstructorFacts")) (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "allocates" (PWild (PCon "CLam" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CTuple" PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" (PWild (PCon "CRecord" PWild PWild)) (ELit (LInt 1)))
(DFunDef false "allocates" ((PCon "Some" (PVar "ctors")) (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (EIf (EBinOp "==" (EApp (EApp (EVar "declaredCtorArity") (EVar "ctors")) (EVar "c")) (EApp (EVar "Some") (EApp (EMethodRef "length") (EVar "args")))) (ELit (LInt 1)) (ELit (LInt 0))))
(DFunDef false "allocates" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "hasIf" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIf" ((PVar "st") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EApp (EApp (EVar "hasIfAt") (EVar "st")) (EVar "n"))))) (EVar "False")) (EVar "e")))
(DTypeSig false "hasIfAt" (TyFun (TyCon "Store") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "hasIfAt" (PWild (PCon "CIf" PWild PWild PWild)) (EVar "True"))
(DFunDef false "hasIfAt" ((PVar "st") (PVar "node")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "node")) (arm (PCon "Some" (PVar "h")) () (EFieldAccess (EVar "h") "heHasIf")) (arm (PCon "None") () (EVar "False"))))
(DTypeSig true "rewriteInto" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "rewriteInto" ((PVar "st") (PVar "enters") (PVar "f") (PVar "scope0") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "scope") (PVar "e")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EVar "at")) (EVar "scope")) (EVar "e")))) (lgb "at" (clause ((PVar "scope") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EIf (EApp (EVar "enters") (EVar "h")) (EApp (EApp (EVar "hold") (EVar "st")) (EApp (EApp (EVar "go") (EVar "scope")) (EFieldAccess (EVar "h") "heBody"))) (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EVar "f") (EVar "scope")) (EVar "e"))))))) (EApp (EApp (EVar "go") (EVar "scope0")) (EVar "e0"))))
(DTypeSig true "walkHeld" (TyFun (TyCon "Store") (TyFun (TyFun (TyCon "Held") (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyCon "CExpr")))) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "walkHeld" ((PVar "st") (PVar "memo") (PVar "walk") (PVar "changes") (PVar "e")) (EMatch (EApp (EApp (EVar "heldAt") (EVar "st")) (EVar "e")) (arm (PCon "None") () (EVar "e")) (arm (PCon "Some" (PVar "h")) () (EBlock (DoLet false false (PVar "kept") (EApp (EVar "memo") (EVar "h"))) (DoLet false false (PVar "out") (EMatch (EUnOp "!" (EVar "kept")) (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "own") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "walked") (EApp (EApp (EVar "walk") (EVar "own")) (EFieldAccess (EVar "h") "heBody"))) (DoLet false false (PVar "result") (EIf (EBinOp "==" (EUnOp "!" (EVar "own")) (ELit (LInt 0))) (EVar "e") (EApp (EApp (EVar "hold") (EVar "st")) (EApp (EApp (EVar "holdAll") (EVar "st")) (EVar "walked"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "kept")) (EApp (EVar "Some") (EVar "result")))) (DoExpr (EVar "result")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "sameHeld") (EVar "e")) (EVar "out"))) (EApp (EApp (EVar "$setRef") (EVar "changes")) (EBinOp "+" (EUnOp "!" (EVar "changes")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EVar "out"))))))
(DTypeSig false "sameHeld" (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "sameHeld" ((PCon "CVar" PWild (PCon "ALocal" (PVar "f1") (PVar "k1"))) (PCon "CVar" PWild (PCon "ALocal" (PVar "f2") (PVar "k2")))) (EBinOp "&&" (EBinOp "==" (EVar "f1") (EVar "f2")) (EBinOp "==" (EVar "k1") (EVar "k2"))))
(DFunDef false "sameHeld" (PWild PWild) (EVar "False"))
