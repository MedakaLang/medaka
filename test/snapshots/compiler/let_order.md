# META
source_lines=233
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/let_order.mdk — the order a local binding group (`where`) runs in.
--
-- A group's bindings may refer to each other in any order (docs/spec/SYNTAX.md, "Where
-- clauses"), and every engine installs them in the order the tree lists them, so the
-- list is put in the order language-design I1 gives top-level values: a value after every
-- value it reaches, ties by source position.  A reference counts wherever it is written,
-- lambdas included, since a value may call what it names.  Which cycles through a value are
-- legal is the typechecker's question (`types/tc_init.mdk`); here a cycle keeps its
-- functions before its values.
--
-- The input is a stamped group: a reference to a member is `ERef _ (Local b)` with the
-- member's `BinderId`, so a shadowed spelling is never mistaken for one.

import frontend.ast.{
  BinderId(..), Expr(..), FunClause(..), LetBind(..), NameRef(..), letBindName
}
import frontend.ast_walk.{childExprs}
import list.{indexed, partition, reverse, sortOn}
import map.{Map}
import map as M
import support.ordmap.{omEmpty, omFromNames, omFromPairs, omLookup, omSize}
import support.scc.{tarjanSCCs}
import support.util.{allList, listLen}

-- One binding with its source position and the positions of the other bindings it
-- mentions.
data Member = Member {
  memberBind : LetBind,
  position : Int,
  mentions : List Int,
}

-- Bindings that reach one another, in the order they are emitted, with the numbers of the
-- other components they mention.  Of the components ready to run, the lowest [turn] is next.
data Component = Component {
  turn : Int,
  bindings : List Member,
  waitsFor : List Int,
}

-- [binds] in the order they run.  A group whose written order is already right is
-- returned unchanged, and so is one that repeats a name or whose binders carry no minted
-- ids: its references have no single meaning.
export
orderLetGroup : List LetBind -> List LetBind
orderLetGroup [] = []
orderLetGroup [b] = [b]
orderLetGroup binds
  | allList takesParams binds = binds
  | otherwise =
    let positions = fold addPosition M.empty (indexed binds)
    let names = omFromNames (map letBindName binds) omEmpty
    if M.size positions < listLen binds || omSize names < listLen binds then
      binds
    else
      let members =
        map ((i, b) => Member b i (mentionsOf positions i b)) (indexed binds)
      if runsAsWritten members then
        binds
      else
        map (m => m.memberBind) (dependencyOrder members)

-- ── references ───────────────────────────────────────────────────────────────

-- Each binding's module and source position, by the ordinal of its binder.
addPosition : Map Int (String, Int) -> (Int, LetBind) -> Map Int (String, Int)
addPosition acc (i, LetBind _ _ _ (BinderId mid ordinal)) =
  M.insert ordinal (mid, i) acc

mentionsOf : Map Int (String, Int) -> Int -> LetBind -> List Int
mentionsOf positions self (LetBind _ clauses _ _) =
  M.keys
    (M.delete
      self
      (fold
        (seen (FunClause _ body) => mentionsIn positions seen body)
        M.empty
        clauses))

mentionsIn : Map Int (String, Int) -> Map Int Unit -> Expr -> Map Int Unit
mentionsIn positions seen (ERef _ (Local (BinderId mid ordinal))) =
  match M.get ordinal positions
    Some (owner, i) if owner == mid => M.insert i () seen
    _ => seen
mentionsIn positions seen e = fold (mentionsIn positions) seen (childExprs e)

-- ── what a binding is ────────────────────────────────────────────────────────

takesParams : LetBind -> Bool
takesParams (LetBind _ clauses _ _) = allList clauseTakesParams clauses

clauseTakesParams : FunClause -> Bool
clauseTakesParams (FunClause pats _) = not (isEmpty pats)

-- Installing the binding evaluates nothing: it takes parameters, or it is a lambda.
isFunction : LetBind -> Bool
isFunction (LetBind _ clauses _ _) =
  allList
    (c => match c
      FunClause [] body => isLambda body
      _ => True)
    clauses

isLambda : Expr -> Bool
isLambda (ELam _ _) = True
isLambda (ELoc _ e) = isLambda e
isLambda (EAnnot e _) = isLambda e
isLambda _ = False

-- ── the written order ────────────────────────────────────────────────────────

-- Whether every member mentions only what is installed before it.  Consecutive bindings
-- with parameters are installed together, so one may mention any other of its run; the
-- native emitter ties the knot over such a run and over nothing wider.
runsAsWritten : List Member -> Bool
runsAsWritten members = go (reverse members) (listLen members)
  where
    go [] _ = True
    go (m :: earlier) runEnd =
      let end = if takesParams m.memberBind then runEnd else m.position
      allList (< end) m.mentions && go earlier end

-- ── the dependency order ─────────────────────────────────────────────────────

-- The members, each component after the components it mentions.  A component of functions
-- alone is emitted as soon as it can be, so only the values a value reaches ever delay it,
-- and independent values keep their source order.
dependencyOrder : List Member -> List Member
dependencyOrder members =
  let components = componentsOf members
  let numbered = M.fromList (indexed components)
  let waiting = M.mapWithKey (_ c => listLen c.waitsFor) numbered
  let ready =
    fold
      (acc (i, c) => if isEmpty c.waitsFor then M.insert c.turn i acc else acc)
      M.empty
      (indexed components)
  runReady numbered (dependentsOf components) waiting ready

componentsOf : List Member -> List Component
componentsOf members =
  let byKey = omFromPairs (map (m => (memberKey m.position, m)) members) omEmpty
  let edges = omFromPairs (map memberEdges members) omEmpty
  let groups =
    map
      (keys => filterMap (k => omLookup k byKey) keys)
      (tarjanSCCs (map (m => memberKey m.position) members) edges)
  let home =
    fold
      (acc (i, ms) => fold (acc2 m => M.insert m.position i acc2) acc ms)
      M.empty
      (indexed groups)
  map ((i, ms) => componentOf (listLen members) home i ms) (indexed groups)

memberKey : Int -> String
memberKey = intToString

memberEdges : Member -> (String, List String)
memberEdges m = (memberKey m.position, map memberKey m.mentions)

-- Component [number] of a group of [size] members; [home] numbers each position's
-- component.  Its functions come before its values.  A component with a value takes its
-- turn by its first value, one without comes before every such component.
componentOf : Int -> Map Int Int -> Int -> List Member -> Component
componentOf size home number members =
  let (functions, values) =
    partition (m => isFunction m.memberBind) (sortOn (m => m.position) members)
  let turn = match (values, functions)
    (v :: _, _) => v.position
    ([], f :: _) => f.position - size
    ([], []) => 0
  let others =
    fold
      (acc m =>
        fold
          (acc2 p => match M.get p home
            Some c if c /= number => M.insert c () acc2
            _ => acc2)
          acc
          m.mentions)
      M.empty
      members
  Component {
    turn = turn,
    bindings = functions ++ values,
    waitsFor = M.keys others,
  }

-- For each component number, the numbers of the components that wait for it.
dependentsOf : List Component -> Map Int (List Int)
dependentsOf components =
  fold
    (acc (i, c) =>
      fold
        (acc2 d => M.insert d (i :: optionOr [] (M.get d acc2)) acc2)
        acc
        c.waitsFor)
    M.empty
    (indexed components)

-- Emits the ready component with the lowest turn until none is left.  [waiting0] counts
-- the components each one waits for.
runReady : Map Int Component ->
  Map Int (List Int) ->
  Map Int Int ->
  Map Int Int ->
  List Member
runReady numbered dependents waiting0 ready0 = go waiting0 ready0 []
  where
    go waiting ready out = match M.minView ready
      None => reverse out
      Some (_, number, rest) =>
        let emitted = match M.get number numbered
          Some c => fold (acc m => m :: acc) out c.bindings
          None => out
        let (waiting2, ready2) =
          fold
            (release numbered)
            (waiting, rest)
            (optionOr [] (M.get number dependents))
        go waiting2 ready2 emitted

-- One component fewer for component [d] to wait for; it is ready at the last.
release : Map Int Component ->
  (Map Int Int, Map Int Int) ->
  Int ->
  (Map Int Int, Map Int Int)
release numbered (waiting, ready) d =
  let left = optionOr 0 (M.get d waiting) - 1
  let waiting2 = M.insert d left waiting
  match M.get d numbered
    Some c if left == 0 => (waiting2, M.insert c.turn d ready)
    _ => (waiting2, ready)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "NameRef" true) (mem "letBindName" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "listLen" false))))
(DData Private "Member" () ((variant "Member" (ConNamed (field "memberBind" (TyCon "LetBind")) (field "position" (TyCon "Int")) (field "mentions" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "Component" () ((variant "Component" (ConNamed (field "turn" (TyCon "Int")) (field "bindings" (TyApp (TyCon "List") (TyCon "Member"))) (field "waitsFor" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "orderLetGroup" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "orderLetGroup" ((PList)) (EListLit))
(DFunDef false "orderLetGroup" ((PList (PVar "b"))) (EListLit (EVar "b")))
(DFunDef false "orderLetGroup" ((PVar "binds")) (EIf (EApp (EApp (EVar "allList") (EVar "takesParams")) (EVar "binds")) (EVar "binds") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EVar "fold") (EVar "addPosition")) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "binds")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "M.size") (EVar "positions")) (EApp (EVar "listLen") (EVar "binds"))) (EBinOp "<" (EApp (EVar "omSize") (EVar "names")) (EApp (EVar "listLen") (EVar "binds")))) (EVar "binds") (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "b"))) (EApp (EApp (EApp (EVar "Member") (EVar "b")) (EVar "i")) (EApp (EApp (EApp (EVar "mentionsOf") (EVar "positions")) (EVar "i")) (EVar "b"))))) (EApp (EVar "indexed") (EVar "binds")))) (DoExpr (EIf (EApp (EVar "runsAsWritten") (EVar "members")) (EVar "binds") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "memberBind"))) (EApp (EVar "dependencyOrder") (EVar "members"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addPosition" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "LetBind")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "addPosition" ((PVar "acc") (PTuple (PVar "i") (PCon "LetBind" PWild PWild PWild (PCon "BinderId" (PVar "mid") (PVar "ordinal"))))) (EApp (EApp (EApp (EVar "M.insert") (EVar "ordinal")) (ETuple (EVar "mid") (EVar "i"))) (EVar "acc")))
(DTypeSig false "mentionsOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "mentionsOf" ((PVar "positions") (PVar "self") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "M.keys") (EApp (EApp (EVar "M.delete") (EVar "self")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "seen") (PCon "FunClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "mentionsIn") (EVar "positions")) (EVar "seen")) (EVar "body")))) (EVar "M.empty")) (EVar "clauses")))))
(DTypeSig false "mentionsIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "mentionsIn" ((PVar "positions") (PVar "seen") (PCon "ERef" PWild (PCon "Local" (PCon "BinderId" (PVar "mid") (PVar "ordinal"))))) (EMatch (EApp (EApp (EVar "M.get") (EVar "ordinal")) (EVar "positions")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "i"))) ((GBool (EBinOp "==" (EVar "owner") (EVar "mid")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (EVar "seen"))))
(DFunDef false "mentionsIn" ((PVar "positions") (PVar "seen") (PVar "e")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "mentionsIn") (EVar "positions"))) (EVar "seen")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "takesParams" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "takesParams" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseTakesParams")) (EVar "clauses")))
(DTypeSig false "clauseTakesParams" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "clauseTakesParams" ((PCon "FunClause" (PVar "pats") PWild)) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "pats"))))
(DTypeSig false "isFunction" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "isFunction" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PList) (PVar "body")) () (EApp (EVar "isLambda") (EVar "body"))) (arm PWild () (EVar "True"))))) (EVar "clauses")))
(DTypeSig false "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "runsAsWritten" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Bool")))
(DFunDef false "runsAsWritten" ((PVar "members")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "True")) (clause ((PCons (PVar "m") (PVar "earlier")) (PVar "runEnd")) (EBlock (DoLet false false (PVar "end") (EIf (EApp (EVar "takesParams") (EFieldAccess (EVar "m") "memberBind")) (EVar "runEnd") (EFieldAccess (EVar "m") "position"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "end")))) (EFieldAccess (EVar "m") "mentions")) (EApp (EApp (EVar "go") (EVar "earlier")) (EVar "end")))))))) (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EVar "members"))) (EApp (EVar "listLen") (EVar "members")))))
(DTypeSig false "dependencyOrder" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyApp (TyCon "List") (TyCon "Member"))))
(DFunDef false "dependencyOrder" ((PVar "members")) (EBlock (DoLet false false (PVar "components") (EApp (EVar "componentsOf") (EVar "members"))) (DoLet false false (PVar "numbered") (EApp (EVar "M.fromList") (EApp (EVar "indexed") (EVar "components")))) (DoLet false false (PVar "waiting") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "c")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "waitsFor")))) (EVar "numbered"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "c"))) (EIf (EApp (EVar "isEmpty") (EFieldAccess (EVar "c") "waitsFor")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "c") "turn")) (EVar "i")) (EVar "acc")) (EVar "acc")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "components")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runReady") (EVar "numbered")) (EApp (EVar "dependentsOf") (EVar "components"))) (EVar "waiting")) (EVar "ready")))))
(DTypeSig false "componentsOf" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyApp (TyCon "List") (TyCon "Component"))))
(DFunDef false "componentsOf" ((PVar "members")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")) (EVar "m")))) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (EVar "memberEdges")) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "map") (ELam ((PVar "keys")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")))) (EVar "keys")))) (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")))) (EVar "members"))) (EVar "edges")))) (DoLet false false (PVar "home") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "ms"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "m")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "m") "position")) (EVar "i")) (EVar "acc2")))) (EVar "acc")) (EVar "ms")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "ms"))) (EApp (EApp (EApp (EApp (EVar "componentOf") (EApp (EVar "listLen") (EVar "members"))) (EVar "home")) (EVar "i")) (EVar "ms")))) (EApp (EVar "indexed") (EVar "groups"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberKey" () (EVar "intToString"))
(DTypeSig false "memberEdges" (TyFun (TyCon "Member") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberEdges" ((PVar "m")) (ETuple (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")) (EApp (EApp (EVar "map") (EVar "memberKey")) (EFieldAccess (EVar "m") "mentions"))))
(DTypeSig false "componentOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Component"))))))
(DFunDef false "componentOf" ((PVar "size") (PVar "home") (PVar "number") (PVar "members")) (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "values")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EApp (EVar "isFunction") (EFieldAccess (EVar "m") "memberBind")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "position"))) (EVar "members")))) (DoLet false false (PVar "turn") (EMatch (ETuple (EVar "values") (EVar "functions")) (arm (PTuple (PCons (PVar "v") PWild) PWild) () (EFieldAccess (EVar "v") "position")) (arm (PTuple (PList) (PCons (PVar "f") PWild)) () (EBinOp "-" (EFieldAccess (EVar "f") "position") (EVar "size"))) (arm (PTuple (PList) (PList)) () (ELit (LInt 0))))) (DoLet false false (PVar "others") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "p")) (EMatch (EApp (EApp (EVar "M.get") (EVar "p")) (EVar "home")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "/=" (EVar "c") (EVar "number")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (ELit LUnit)) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EFieldAccess (EVar "m") "mentions")))) (EVar "M.empty")) (EVar "members"))) (DoExpr (ERecordCreate "Component" ((fa "turn" (EVar "turn")) (fa "bindings" (EBinOp "++" (EVar "functions") (EVar "values"))) (fa "waitsFor" (EApp (EVar "M.keys") (EVar "others"))))))))
(DTypeSig false "dependentsOf" (TyFun (TyApp (TyCon "List") (TyCon "Component")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "dependentsOf" ((PVar "components")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "c"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc2") (PVar "d")) (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EFieldAccess (EVar "c") "waitsFor")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "components"))))
(DTypeSig false "runReady" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Component")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Member")))))))
(DFunDef false "runReady" ((PVar "numbered") (PVar "dependents") (PVar "waiting0") (PVar "ready0")) (ELetGroup ((lgb "go" (clause ((PVar "waiting") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EApp (EVar "reverse") (EVar "out"))) (arm (PCon "Some" (PTuple PWild (PVar "number") (PVar "rest"))) () (EBlock (DoLet false false (PVar "emitted") (EMatch (EApp (EApp (EVar "M.get") (EVar "number")) (EVar "numbered")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EBinOp "::" (EVar "m") (EVar "acc")))) (EVar "out")) (EFieldAccess (EVar "c") "bindings"))) (arm (PCon "None") () (EVar "out")))) (DoLet false false (PTuple (PVar "waiting2") (PVar "ready2")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "release") (EVar "numbered"))) (ETuple (EVar "waiting") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "number")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "waiting2")) (EVar "ready2")) (EVar "emitted"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "waiting0")) (EVar "ready0")) (EListLit))))
(DTypeSig false "release" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Component")) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "release" ((PVar "numbered") (PTuple (PVar "waiting") (PVar "ready")) (PVar "d")) (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "waiting"))) (ELit (LInt 1)))) (DoLet false false (PVar "waiting2") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EVar "left")) (EVar "waiting"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "numbered")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "==" (EVar "left") (ELit (LInt 0))))) (ETuple (EVar "waiting2") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "c") "turn")) (EVar "d")) (EVar "ready")))) (arm PWild () (ETuple (EVar "waiting2") (EVar "ready")))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "NameRef" true) (mem "letBindName" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "sortOn" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "listLen" false))))
(DData Private "Member" () ((variant "Member" (ConNamed (field "memberBind" (TyCon "LetBind")) (field "position" (TyCon "Int")) (field "mentions" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DData Private "Component" () ((variant "Component" (ConNamed (field "turn" (TyCon "Int")) (field "bindings" (TyApp (TyCon "List") (TyCon "Member"))) (field "waitsFor" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig true "orderLetGroup" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "LetBind"))))
(DFunDef false "orderLetGroup" ((PList)) (EListLit))
(DFunDef false "orderLetGroup" ((PList (PVar "b"))) (EListLit (EVar "b")))
(DFunDef false "orderLetGroup" ((PVar "binds")) (EIf (EApp (EApp (EVar "allList") (EVar "takesParams")) (EVar "binds")) (EVar "binds") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EApp (EMethodRef "fold") (EVar "addPosition")) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "binds")))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds"))) (EVar "omEmpty"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "M.size") (EVar "positions")) (EApp (EVar "listLen") (EVar "binds"))) (EBinOp "<" (EApp (EVar "omSize") (EVar "names")) (EApp (EVar "listLen") (EVar "binds")))) (EVar "binds") (EBlock (DoLet false false (PVar "members") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "b"))) (EApp (EApp (EApp (EVar "Member") (EVar "b")) (EVar "i")) (EApp (EApp (EApp (EVar "mentionsOf") (EVar "positions")) (EVar "i")) (EVar "b"))))) (EApp (EVar "indexed") (EVar "binds")))) (DoExpr (EIf (EApp (EVar "runsAsWritten") (EVar "members")) (EVar "binds") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "memberBind"))) (EApp (EVar "dependencyOrder") (EVar "members"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "addPosition" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyTuple (TyCon "Int") (TyCon "LetBind")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "addPosition" ((PVar "acc") (PTuple (PVar "i") (PCon "LetBind" PWild PWild PWild (PCon "BinderId" (PVar "mid") (PVar "ordinal"))))) (EApp (EApp (EApp (EVar "M.insert") (EVar "ordinal")) (ETuple (EVar "mid") (EVar "i"))) (EVar "acc")))
(DTypeSig false "mentionsOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "mentionsOf" ((PVar "positions") (PVar "self") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EVar "M.keys") (EApp (EApp (EVar "M.delete") (EVar "self")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "seen") (PCon "FunClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "mentionsIn") (EVar "positions")) (EVar "seen")) (EVar "body")))) (EVar "M.empty")) (EVar "clauses")))))
(DTypeSig false "mentionsIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyCon "Expr") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "mentionsIn" ((PVar "positions") (PVar "seen") (PCon "ERef" PWild (PCon "Local" (PCon "BinderId" (PVar "mid") (PVar "ordinal"))))) (EMatch (EApp (EApp (EVar "M.get") (EVar "ordinal")) (EVar "positions")) (arm (PCon "Some" (PTuple (PVar "owner") (PVar "i"))) ((GBool (EBinOp "==" (EVar "owner") (EVar "mid")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (EVar "seen"))))
(DFunDef false "mentionsIn" ((PVar "positions") (PVar "seen") (PVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "mentionsIn") (EVar "positions"))) (EVar "seen")) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "takesParams" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "takesParams" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (EVar "clauseTakesParams")) (EVar "clauses")))
(DTypeSig false "clauseTakesParams" (TyFun (TyCon "FunClause") (TyCon "Bool")))
(DFunDef false "clauseTakesParams" ((PCon "FunClause" (PVar "pats") PWild)) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "pats"))))
(DTypeSig false "isFunction" (TyFun (TyCon "LetBind") (TyCon "Bool")))
(DFunDef false "isFunction" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "allList") (ELam ((PVar "c")) (EMatch (EVar "c") (arm (PCon "FunClause" (PList) (PVar "body")) () (EApp (EVar "isLambda") (EVar "body"))) (arm PWild () (EVar "True"))))) (EVar "clauses")))
(DTypeSig false "isLambda" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "isLambda" ((PCon "ELam" PWild PWild)) (EVar "True"))
(DFunDef false "isLambda" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "isLambda") (EVar "e")))
(DFunDef false "isLambda" (PWild) (EVar "False"))
(DTypeSig false "runsAsWritten" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Bool")))
(DFunDef false "runsAsWritten" ((PVar "members")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "True")) (clause ((PCons (PVar "m") (PVar "earlier")) (PVar "runEnd")) (EBlock (DoLet false false (PVar "end") (EIf (EApp (EVar "takesParams") (EFieldAccess (EVar "m") "memberBind")) (EVar "runEnd") (EFieldAccess (EVar "m") "position"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "allList") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "end")))) (EFieldAccess (EVar "m") "mentions")) (EApp (EApp (EVar "go") (EVar "earlier")) (EVar "end")))))))) (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EVar "members"))) (EApp (EVar "listLen") (EVar "members")))))
(DTypeSig false "dependencyOrder" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyApp (TyCon "List") (TyCon "Member"))))
(DFunDef false "dependencyOrder" ((PVar "members")) (EBlock (DoLet false false (PVar "components") (EApp (EVar "componentsOf") (EVar "members"))) (DoLet false false (PVar "numbered") (EApp (EVar "M.fromList") (EApp (EVar "indexed") (EVar "components")))) (DoLet false false (PVar "waiting") (EApp (EApp (EVar "M.mapWithKey") (ELam (PWild (PVar "c")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "waitsFor")))) (EVar "numbered"))) (DoLet false false (PVar "ready") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "c"))) (EIf (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "c") "waitsFor")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "c") "turn")) (EVar "i")) (EVar "acc")) (EVar "acc")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "components")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "runReady") (EVar "numbered")) (EApp (EVar "dependentsOf") (EVar "components"))) (EVar "waiting")) (EVar "ready")))))
(DTypeSig false "componentsOf" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyApp (TyCon "List") (TyCon "Component"))))
(DFunDef false "componentsOf" ((PVar "members")) (EBlock (DoLet false false (PVar "byKey") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")) (EVar "m")))) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (EVar "memberEdges")) (EVar "members"))) (EVar "omEmpty"))) (DoLet false false (PVar "groups") (EApp (EApp (EMethodRef "map") (ELam ((PVar "keys")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "byKey")))) (EVar "keys")))) (EApp (EApp (EVar "tarjanSCCs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")))) (EVar "members"))) (EVar "edges")))) (DoLet false false (PVar "home") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "ms"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "m")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "m") "position")) (EVar "i")) (EVar "acc2")))) (EVar "acc")) (EVar "ms")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "groups")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "ms"))) (EApp (EApp (EApp (EApp (EVar "componentOf") (EApp (EVar "listLen") (EVar "members"))) (EVar "home")) (EVar "i")) (EVar "ms")))) (EApp (EVar "indexed") (EVar "groups"))))))
(DTypeSig false "memberKey" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "memberKey" () (EVar "intToString"))
(DTypeSig false "memberEdges" (TyFun (TyCon "Member") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberEdges" ((PVar "m")) (ETuple (EApp (EVar "memberKey") (EFieldAccess (EVar "m") "position")) (EApp (EApp (EMethodRef "map") (EVar "memberKey")) (EFieldAccess (EVar "m") "mentions"))))
(DTypeSig false "componentOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Component"))))))
(DFunDef false "componentOf" ((PVar "size") (PVar "home") (PVar "number") (PVar "members")) (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "values")) (EApp (EApp (EVar "partition") (ELam ((PVar "m")) (EApp (EVar "isFunction") (EFieldAccess (EVar "m") "memberBind")))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "position"))) (EVar "members")))) (DoLet false false (PVar "turn") (EMatch (ETuple (EVar "values") (EVar "functions")) (arm (PTuple (PCons (PVar "v") PWild) PWild) () (EFieldAccess (EVar "v") "position")) (arm (PTuple (PList) (PCons (PVar "f") PWild)) () (EBinOp "-" (EFieldAccess (EVar "f") "position") (EVar "size"))) (arm (PTuple (PList) (PList)) () (ELit (LInt 0))))) (DoLet false false (PVar "others") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "p")) (EMatch (EApp (EApp (EVar "M.get") (EVar "p")) (EVar "home")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "/=" (EVar "c") (EVar "number")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "c")) (ELit LUnit)) (EVar "acc2"))) (arm PWild () (EVar "acc2"))))) (EVar "acc")) (EFieldAccess (EVar "m") "mentions")))) (EVar "M.empty")) (EVar "members"))) (DoExpr (ERecordCreate "Component" ((fa "turn" (EVar "turn")) (fa "bindings" (EBinOp "++" (EVar "functions") (EVar "values"))) (fa "waitsFor" (EApp (EVar "M.keys") (EVar "others"))))))))
(DTypeSig false "dependentsOf" (TyFun (TyApp (TyCon "List") (TyCon "Component")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "dependentsOf" ((PVar "components")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "c"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc2") (PVar "d")) (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EBinOp "::" (EVar "i") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "acc2"))))) (EVar "acc2")))) (EVar "acc")) (EFieldAccess (EVar "c") "waitsFor")))) (EVar "M.empty")) (EApp (EVar "indexed") (EVar "components"))))
(DTypeSig false "runReady" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Component")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Member")))))))
(DFunDef false "runReady" ((PVar "numbered") (PVar "dependents") (PVar "waiting0") (PVar "ready0")) (ELetGroup ((lgb "go" (clause ((PVar "waiting") (PVar "ready") (PVar "out")) (EMatch (EApp (EVar "M.minView") (EVar "ready")) (arm (PCon "None") () (EApp (EVar "reverse") (EVar "out"))) (arm (PCon "Some" (PTuple PWild (PVar "number") (PVar "rest"))) () (EBlock (DoLet false false (PVar "emitted") (EMatch (EApp (EApp (EVar "M.get") (EVar "number")) (EVar "numbered")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EBinOp "::" (EVar "m") (EVar "acc")))) (EVar "out")) (EFieldAccess (EVar "c") "bindings"))) (arm (PCon "None") () (EVar "out")))) (DoLet false false (PTuple (PVar "waiting2") (PVar "ready2")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "release") (EVar "numbered"))) (ETuple (EVar "waiting") (EVar "rest"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "M.get") (EVar "number")) (EVar "dependents"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "waiting2")) (EVar "ready2")) (EVar "emitted"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "waiting0")) (EVar "ready0")) (EListLit))))
(DTypeSig false "release" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Component")) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")))))))
(DFunDef false "release" ((PVar "numbered") (PTuple (PVar "waiting") (PVar "ready")) (PVar "d")) (EBlock (DoLet false false (PVar "left") (EBinOp "-" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "waiting"))) (ELit (LInt 1)))) (DoLet false false (PVar "waiting2") (EApp (EApp (EApp (EVar "M.insert") (EVar "d")) (EVar "left")) (EVar "waiting"))) (DoExpr (EMatch (EApp (EApp (EVar "M.get") (EVar "d")) (EVar "numbered")) (arm (PCon "Some" (PVar "c")) ((GBool (EBinOp "==" (EVar "left") (ELit (LInt 0))))) (ETuple (EVar "waiting2") (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "c") "turn")) (EVar "d")) (EVar "ready")))) (arm PWild () (ETuple (EVar "waiting2") (EVar "ready")))))))
