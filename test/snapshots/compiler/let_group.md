# META
source_lines=196
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/let_group.mdk — a `where` group as nested groups every backend can install.
--
-- `frontend/let_order.mdk` has put the group's bindings in the order they run, so a
-- binding reads a later value, or a value reads itself, only inside a cycle, and the
-- typechecker admits such a read only where it happens after the value is stored
-- (language-design I3).  Lowering makes that explicit, so a backend that captures a
-- closure's free names by value needs no rule of its own:
--
-- - a run of functions is one group, and a run of values (bindings without parameters,
--   lambdas included) is another inside or around it, so each value is computed after the
--   closures of the functions it may call;
-- - a value read before it is bound gets a reference cell, allocated outside the group
--   and written right after the value is computed; the early readers read the cell, and
--   everything later reads the value itself.

import frontend.ast.{Addr(..), Lit(..), Pat(..), noBinderId, noDeclLoc}
import ir.core_ir.{CBind(..), CClause(..), CExpr(..), mkApp}
import ir.core_walk.{
  bindName, bindPats, foldExpr, freeNames, patBinders, rewriteExprScoped
}
import list.{indexed, partition, reverse, zip}
import support.ordmap.{
  OrdMap, omDelete, omEmpty, omFromNames, omFromPairs, omHasKey, omInsert,
  omKeys, omLookup, omSize
}
import support.scc.{tarjanSCCs}
import support.util.{setRefName}
import types.extern_source.{runtimeExternSymbol}

-- The runtime externs a cell is made of, by declared name.  The lowered program calls
-- them by extern symbol, which no source name can shadow.
export
cellExterns : List String
cellExterns = ["Ref", setRefName]

-- [body] under the members of [binds].  A member of a cycle can name a function with a
-- value between them; installing a function runs nothing, so the functions then go first.
export
nestLetGroup : List CBind -> CExpr -> CExpr
nestLetGroup binds body
  | not (any isValue binds) = CLetGroup binds body
  | otherwise =
    let slots = slotsOf binds
    let byName = omFromPairs (map (s => (s.name, s)) slots) omEmpty
    let early = flatMap ((s, b) => readsAhead byName s b) (zip slots binds)
    if any (s => not s.holdsValue) early then
      let (values, functions) = partition isValue binds
      nestLetGroup (functions ++ values) body
    else
      let celled = omFromNames (map (s => s.name) early) omEmpty
      let inner = installRuns celled binds body
      fold
        (acc x => CLet False (cellBinder x) newCell acc)
        inner
        (omKeys celled)

-- A binding whose right-hand side is computed where it stands.  A lambda is one: its
-- closure captures what it names when it is built, itself included.
export
isValue : CBind -> Bool
isValue (CBind _ [CClause [] _] _ _) = True
isValue _ = False

-- ── early reads ──────────────────────────────────────────────────────────────

-- A member's place in the group: what it is, and how many values precede it.
data Slot = Slot { name : String, holdsValue : Bool, valuesBefore : Int }

slotsOf : List CBind -> List Slot
slotsOf binds = go 0 binds
  where
    go _ [] = []
    go n (b :: rest) =
      let value = isValue b
      Slot { name = bindName b, holdsValue = value, valuesBefore = n }
        :: go (if value then n + 1 else n) rest

-- Whether [reader] is installed before [target] can be read directly: at or before a
-- value, or with a value between it and a function.
isEarly : Slot -> Slot -> Bool
isEarly reader target
  | target.holdsValue = reader.valuesBefore <= target.valuesBefore
  | otherwise = reader.valuesBefore < target.valuesBefore

-- The members the binding [b], in the place [reader], reads early.  Nearly every binding
-- reads none, which the first walk settles without tracking scopes.
readsAhead : OrdMap Slot -> Slot -> CBind -> List Slot
readsAhead byName reader (CBind _ clauses _ _)
  | any spelledEarly clauses = flatMap earlyReads clauses
  | otherwise = []
  where
    spelledEarly (CClause _ body) = foldExpr spellsEarly False body
    earlyReads (CClause pats body) =
      filterMap early (freeNames (flatMap patBinders pats) body)
    early x = match omLookup x byName
      Some target if isEarly reader target => Some target
      _ => None
    spellsEarly found (CVar x _) = found || isSome (early x)
    spellsEarly found (CDict x _) = found || isSome (early x)
    spellsEarly found _ = found

-- ── installation ─────────────────────────────────────────────────────────────

installRuns : OrdMap Unit -> List CBind -> CExpr -> CExpr
installRuns _ [] body = body
installRuns celled binds body =
  let (run, rest) = nextRun celled binds
  let stored = filter (x => omHasKey x celled) (map bindName run)
  let after =
    installRuns (fold (acc x => omDelete x acc) celled stored) rest body
  CLetGroup
    (if omSize celled == 0 then run else map (readCells celled) run)
    (fold (acc x => CLet False PWild (storeCell x) acc) after stored)

-- The longest prefix of functions only or of values only, ended by a celled value, whose
-- cell is written before anything after it runs.
nextRun : OrdMap Unit -> List CBind -> (List CBind, List CBind)
nextRun _ [] = ([], [])
nextRun celled (b :: rest) = match rest
  next :: _ if isValue next == isValue b
    && not (omHasKey (bindName b) celled) =>
    let (run, after) = nextRun celled rest
    (b :: run, after)
  _ => ([b], rest)

-- ── cells ────────────────────────────────────────────────────────────────────

cellName : String -> String
cellName x = "\{x}$cell"

cellBinder : String -> Pat
cellBinder x = PVar (cellName x) noDeclLoc noBinderId

newCell : CExpr
newCell = callExtern "Ref" [CLit LUnit]

storeCell : String -> CExpr
storeCell x = callExtern setRefName [CVar (cellName x) AGlobal, CVar x AGlobal]

-- [b] with each free read of a celled name turned into a read of its cell.
readCells : OrdMap Unit -> CBind -> CBind
readCells celled (CBind name clauses site bid) =
  CBind
    name
    (map
      ((CClause pats body) =>
        CClause
          pats
          (rewriteExprScoped (readCell celled) (bindPats pats omEmpty) body))
      clauses)
    site
    bid

readCell : OrdMap Unit -> OrdMap Unit -> CExpr -> CExpr
readCell celled scope (CVar x _)
  | omHasKey x celled && not (omHasKey x scope) =
    CFieldAccess (CVar (cellName x) AGlobal) "value" "" (-1)
readCell _ _ e = e

callExtern : String -> List CExpr -> CExpr
callExtern name args = mkApp (CVar (runtimeExternSymbol name) AGlobal) args

-- ── reference cycles ─────────────────────────────────────────────────────────

-- The members of a group with what is known of each, one list for each set of members
-- that reach one another.  A set comes after every other that its members read, and
-- keeps the order the group gives them.  [readsOf] is the names a member's clauses read.
export
byCycle : (a -> List String) -> List (CBind, a) -> List (List (CBind, a))
byCycle _ [] = []
byCycle _ [row] = [[row]]
byCycle readsOf rows =
  let names = map ((b, _) => bindName b) rows
  let members = omFromNames names omEmpty
  let edges =
    omFromPairs
      (map
        ((b, known) => (
          bindName b,
          filter (x => omHasKey x members) (readsOf known),
        ))
        rows)
      omEmpty
  let cycles =
    map
      ((i, cycle) => (intToString i, cycle))
      (indexed (tarjanSCCs names edges))
  let cycleOf =
    omFromPairs
      (flatMap ((key, cycle) => map (x => (x, key)) cycle) cycles)
      omEmpty
  let addRow acc (row@(b, _)) = match omLookup (bindName b) cycleOf
    Some key => omInsert key (row :: optionOr [] (omLookup key acc)) acc
    None => acc
  let byKey = fold addRow omEmpty (reverse rows)
  filterMap ((key, _) => omLookup key byKey) cycles
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "mkApp" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "setRefName" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DTypeSig true "cellExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "cellExterns" () (EListLit (ELit (LString "Ref")) (EVar "setRefName")))
(DTypeSig true "nestLetGroup" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "nestLetGroup" ((PVar "binds") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "isValue")) (EVar "binds"))) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slots") (EApp (EVar "slotsOf") (EVar "binds"))) (DoLet false false (PVar "byName") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "name") (EVar "s")))) (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "early") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "s") (PVar "b"))) (EApp (EApp (EApp (EVar "readsAhead") (EVar "byName")) (EVar "s")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "slots")) (EVar "binds")))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "holdsValue")))) (EVar "early")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "functions")) (EApp (EApp (EVar "partition") (EVar "isValue")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "nestLetGroup") (EBinOp "++" (EVar "functions") (EVar "values"))) (EVar "body")))) (EBlock (DoLet false false (PVar "celled") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "name"))) (EVar "early"))) (EVar "omEmpty"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "installRuns") (EVar "celled")) (EVar "binds")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EVar "cellBinder") (EVar "x"))) (EVar "newCell")) (EVar "acc")))) (EVar "inner")) (EApp (EVar "omKeys") (EVar "celled")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValue" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild) (EVar "False"))
(DData Private "Slot" () ((variant "Slot" (ConNamed (field "name" (TyCon "String")) (field "holdsValue" (TyCon "Bool")) (field "valuesBefore" (TyCon "Int"))))) ())
(DTypeSig false "slotsOf" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "Slot"))))
(DFunDef false "slotsOf" ((PVar "binds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "n") (PCons (PVar "b") (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EVar "isValue") (EVar "b"))) (DoExpr (EBinOp "::" (ERecordCreate "Slot" ((fa "name" (EApp (EVar "bindName") (EVar "b"))) (fa "holdsValue" (EVar "value")) (fa "valuesBefore" (EVar "n")))) (EApp (EApp (EVar "go") (EIf (EVar "value") (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "binds"))))
(DTypeSig false "isEarly" (TyFun (TyCon "Slot") (TyFun (TyCon "Slot") (TyCon "Bool"))))
(DFunDef false "isEarly" ((PVar "reader") (PVar "target")) (EIf (EFieldAccess (EVar "target") "holdsValue") (EBinOp "<=" (EFieldAccess (EVar "reader") "valuesBefore") (EFieldAccess (EVar "target") "valuesBefore")) (EIf (EVar "otherwise") (EBinOp "<" (EFieldAccess (EVar "reader") "valuesBefore") (EFieldAccess (EVar "target") "valuesBefore")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readsAhead" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Slot")) (TyFun (TyCon "Slot") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "Slot"))))))
(DFunDef false "readsAhead" ((PVar "byName") (PVar "reader") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (ELetGroup ((lgb "spelledEarly" (clause ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "spellsEarly")) (EVar "False")) (EVar "body")))) (lgb "earlyReads" (clause ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "filterMap") (EVar "early")) (EApp (EApp (EVar "freeNames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "body"))))) (lgb "early" (clause ((PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "byName")) (arm (PCon "Some" (PVar "target")) ((GBool (EApp (EApp (EVar "isEarly") (EVar "reader")) (EVar "target")))) (EApp (EVar "Some") (EVar "target"))) (arm PWild () (EVar "None"))))) (lgb "spellsEarly" (clause ((PVar "found") (PCon "CVar" (PVar "x") PWild)) (EBinOp "||" (EVar "found") (EApp (EVar "isSome") (EApp (EVar "early") (EVar "x"))))) (clause ((PVar "found") (PCon "CDict" (PVar "x") PWild)) (EBinOp "||" (EVar "found") (EApp (EVar "isSome") (EApp (EVar "early") (EVar "x"))))) (clause ((PVar "found") PWild) (EVar "found")))) (EIf (EApp (EApp (EVar "any") (EVar "spelledEarly")) (EVar "clauses")) (EApp (EApp (EVar "flatMap") (EVar "earlyReads")) (EVar "clauses")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "installRuns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "installRuns" (PWild (PList) (PVar "body")) (EVar "body"))
(DFunDef false "installRuns" ((PVar "celled") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "run") (PVar "rest")) (EApp (EApp (EVar "nextRun") (EVar "celled")) (EVar "binds"))) (DoLet false false (PVar "stored") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "celled")))) (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "run")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "installRuns") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "acc")))) (EVar "celled")) (EVar "stored"))) (EVar "rest")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "celled")) (ELit (LInt 0))) (EVar "run") (EApp (EApp (EVar "map") (EApp (EVar "readCells") (EVar "celled"))) (EVar "run")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "PWild")) (EApp (EVar "storeCell") (EVar "x"))) (EVar "acc")))) (EVar "after")) (EVar "stored"))))))
(DTypeSig false "nextRun" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))))
(DFunDef false "nextRun" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "nextRun" ((PVar "celled") (PCons (PVar "b") (PVar "rest"))) (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "isValue") (EVar "next")) (EApp (EVar "isValue") (EVar "b"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "celled")))))) (EBlock (DoLet false false (PTuple (PVar "run") (PVar "after")) (EApp (EApp (EVar "nextRun") (EVar "celled")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "b") (EVar "run")) (EVar "after"))))) (arm PWild () (ETuple (EListLit (EVar "b")) (EVar "rest")))))
(DTypeSig false "cellName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cellName" ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$cell"))))
(DTypeSig false "cellBinder" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "cellBinder" ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig false "newCell" (TyCon "CExpr"))
(DFunDef false "newCell" () (EApp (EApp (EVar "callExtern") (ELit (LString "Ref"))) (EListLit (EApp (EVar "CLit") (EVar "LUnit")))))
(DTypeSig false "storeCell" (TyFun (TyCon "String") (TyCon "CExpr")))
(DFunDef false "storeCell" ((PVar "x")) (EApp (EApp (EVar "callExtern") (EVar "setRefName")) (EListLit (EApp (EApp (EVar "CVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "AGlobal")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "readCells" ((PVar "celled") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "readCell") (EVar "celled"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "readCell" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "readCell" ((PVar "celled") (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "celled")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "CVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "AGlobal"))) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readCell" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "callExtern" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "callExtern" ((PVar "name") (PVar "args")) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EApp (EVar "runtimeExternSymbol") (EVar "name"))) (EVar "AGlobal"))) (EVar "args")))
(DTypeSig true "byCycle" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyVar "a")))))))
(DFunDef false "byCycle" (PWild (PList)) (EListLit))
(DFunDef false "byCycle" (PWild (PList (PVar "row"))) (EListLit (EListLit (EVar "row"))))
(DFunDef false "byCycle" ((PVar "readsOf") (PVar "rows")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "rows"))) (DoLet false false (PVar "members") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "b") (PVar "known"))) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "members")))) (EApp (EVar "readsOf") (EVar "known")))))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "cycles") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "i") (PVar "cycle"))) (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "cycle")))) (EApp (EVar "indexed") (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "edges"))))) (DoLet false false (PVar "cycleOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") (PVar "cycle"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "key")))) (EVar "cycle")))) (EVar "cycles"))) (EVar "omEmpty"))) (DoLet false true (PVar "addRow") (ELam ((PVar "acc")) (ELam ((PAs "row" (PTuple (PVar "b") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "bindName") (EVar "b"))) (EVar "cycleOf")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))) (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EVar "fold") (EVar "addRow")) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "rows")))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")))) (EVar "cycles")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Lit" true) (mem "Pat" true) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "mkApp" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "patBinders" false) (mem "rewriteExprScoped" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "partition" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "scc") ((mem "tarjanSCCs" false))))
(DUse false (UseGroup ("support" "util") ((mem "setRefName" false))))
(DUse false (UseGroup ("types" "extern_source") ((mem "runtimeExternSymbol" false))))
(DTypeSig true "cellExterns" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "cellExterns" () (EListLit (ELit (LString "Ref")) (EVar "setRefName")))
(DTypeSig true "nestLetGroup" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "nestLetGroup" ((PVar "binds") (PVar "body")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "isValue")) (EVar "binds"))) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "slots") (EApp (EVar "slotsOf") (EVar "binds"))) (DoLet false false (PVar "byName") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "name") (EVar "s")))) (EVar "slots"))) (EVar "omEmpty"))) (DoLet false false (PVar "early") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "s") (PVar "b"))) (EApp (EApp (EApp (EVar "readsAhead") (EVar "byName")) (EVar "s")) (EVar "b")))) (EApp (EApp (EVar "zip") (EVar "slots")) (EVar "binds")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EVar "not") (EFieldAccess (EVar "s") "holdsValue")))) (EVar "early")) (EBlock (DoLet false false (PTuple (PVar "values") (PVar "functions")) (EApp (EApp (EVar "partition") (EVar "isValue")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "nestLetGroup") (EBinOp "++" (EVar "functions") (EVar "values"))) (EVar "body")))) (EBlock (DoLet false false (PVar "celled") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "name"))) (EVar "early"))) (EVar "omEmpty"))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "installRuns") (EVar "celled")) (EVar "binds")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EVar "cellBinder") (EVar "x"))) (EVar "newCell")) (EVar "acc")))) (EVar "inner")) (EApp (EVar "omKeys") (EVar "celled")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "isValue" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isValue" ((PCon "CBind" PWild (PList (PCon "CClause" (PList) PWild)) PWild PWild)) (EVar "True"))
(DFunDef false "isValue" (PWild) (EVar "False"))
(DData Private "Slot" () ((variant "Slot" (ConNamed (field "name" (TyCon "String")) (field "holdsValue" (TyCon "Bool")) (field "valuesBefore" (TyCon "Int"))))) ())
(DTypeSig false "slotsOf" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "Slot"))))
(DFunDef false "slotsOf" ((PVar "binds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "n") (PCons (PVar "b") (PVar "rest"))) (EBlock (DoLet false false (PVar "value") (EApp (EVar "isValue") (EVar "b"))) (DoExpr (EBinOp "::" (ERecordCreate "Slot" ((fa "name" (EApp (EVar "bindName") (EVar "b"))) (fa "holdsValue" (EVar "value")) (fa "valuesBefore" (EVar "n")))) (EApp (EApp (EVar "go") (EIf (EVar "value") (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "binds"))))
(DTypeSig false "isEarly" (TyFun (TyCon "Slot") (TyFun (TyCon "Slot") (TyCon "Bool"))))
(DFunDef false "isEarly" ((PVar "reader") (PVar "target")) (EIf (EFieldAccess (EVar "target") "holdsValue") (EBinOp "<=" (EFieldAccess (EVar "reader") "valuesBefore") (EFieldAccess (EVar "target") "valuesBefore")) (EIf (EVar "otherwise") (EBinOp "<" (EFieldAccess (EVar "reader") "valuesBefore") (EFieldAccess (EVar "target") "valuesBefore")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readsAhead" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Slot")) (TyFun (TyCon "Slot") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "Slot"))))))
(DFunDef false "readsAhead" ((PVar "byName") (PVar "reader") (PCon "CBind" PWild (PVar "clauses") PWild PWild)) (ELetGroup ((lgb "spelledEarly" (clause ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "spellsEarly")) (EVar "False")) (EVar "body")))) (lgb "earlyReads" (clause ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EMethodRef "filterMap") (EVar "early")) (EApp (EApp (EVar "freeNames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (EVar "body"))))) (lgb "early" (clause ((PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "byName")) (arm (PCon "Some" (PVar "target")) ((GBool (EApp (EApp (EVar "isEarly") (EVar "reader")) (EVar "target")))) (EApp (EVar "Some") (EVar "target"))) (arm PWild () (EVar "None"))))) (lgb "spellsEarly" (clause ((PVar "found") (PCon "CVar" (PVar "x") PWild)) (EBinOp "||" (EVar "found") (EApp (EVar "isSome") (EApp (EVar "early") (EVar "x"))))) (clause ((PVar "found") (PCon "CDict" (PVar "x") PWild)) (EBinOp "||" (EVar "found") (EApp (EVar "isSome") (EApp (EVar "early") (EVar "x"))))) (clause ((PVar "found") PWild) (EVar "found")))) (EIf (EApp (EApp (EDictApp "any") (EVar "spelledEarly")) (EVar "clauses")) (EApp (EApp (EDictApp "flatMap") (EVar "earlyReads")) (EVar "clauses")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "installRuns" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "installRuns" (PWild (PList) (PVar "body")) (EVar "body"))
(DFunDef false "installRuns" ((PVar "celled") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PTuple (PVar "run") (PVar "rest")) (EApp (EApp (EVar "nextRun") (EVar "celled")) (EVar "binds"))) (DoLet false false (PVar "stored") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "celled")))) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "run")))) (DoLet false false (PVar "after") (EApp (EApp (EApp (EVar "installRuns") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "omDelete") (EVar "x")) (EVar "acc")))) (EVar "celled")) (EVar "stored"))) (EVar "rest")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "celled")) (ELit (LInt 0))) (EVar "run") (EApp (EApp (EMethodRef "map") (EApp (EVar "readCells") (EVar "celled"))) (EVar "run")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EVar "PWild")) (EApp (EVar "storeCell") (EVar "x"))) (EVar "acc")))) (EVar "after")) (EVar "stored"))))))
(DTypeSig false "nextRun" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))))
(DFunDef false "nextRun" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "nextRun" ((PVar "celled") (PCons (PVar "b") (PVar "rest"))) (EMatch (EVar "rest") (arm (PCons (PVar "next") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "isValue") (EVar "next")) (EApp (EVar "isValue") (EVar "b"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "b"))) (EVar "celled")))))) (EBlock (DoLet false false (PTuple (PVar "run") (PVar "after")) (EApp (EApp (EVar "nextRun") (EVar "celled")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "b") (EVar "run")) (EVar "after"))))) (arm PWild () (ETuple (EListLit (EVar "b")) (EVar "rest")))))
(DTypeSig false "cellName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cellName" ((PVar "x")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "$cell"))))
(DTypeSig false "cellBinder" (TyFun (TyCon "String") (TyCon "Pat")))
(DFunDef false "cellBinder" ((PVar "x")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig false "newCell" (TyCon "CExpr"))
(DFunDef false "newCell" () (EApp (EApp (EVar "callExtern") (ELit (LString "Ref"))) (EListLit (EApp (EVar "CLit") (EVar "LUnit")))))
(DTypeSig false "storeCell" (TyFun (TyCon "String") (TyCon "CExpr")))
(DFunDef false "storeCell" ((PVar "x")) (EApp (EApp (EVar "callExtern") (EVar "setRefName")) (EListLit (EApp (EApp (EVar "CVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "AGlobal")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "AGlobal")))))
(DTypeSig false "readCells" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "readCells" ((PVar "celled") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EVar "pats")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EVar "readCell") (EVar "celled"))) (EApp (EApp (EVar "bindPats") (EVar "pats")) (EVar "omEmpty"))) (EVar "body"))))) (EVar "clauses"))) (EVar "site")) (EVar "bid")))
(DTypeSig false "readCell" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "readCell" ((PVar "celled") (PVar "scope") (PCon "CVar" (PVar "x") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "celled")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "CVar") (EApp (EVar "cellName") (EVar "x"))) (EVar "AGlobal"))) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "readCell" (PWild PWild (PVar "e")) (EVar "e"))
(DTypeSig false "callExtern" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "callExtern" ((PVar "name") (PVar "args")) (EApp (EApp (EVar "mkApp") (EApp (EApp (EVar "CVar") (EApp (EVar "runtimeExternSymbol") (EVar "name"))) (EVar "AGlobal"))) (EVar "args")))
(DTypeSig true "byCycle" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyVar "a")))))))
(DFunDef false "byCycle" (PWild (PList)) (EListLit))
(DFunDef false "byCycle" (PWild (PList (PVar "row"))) (EListLit (EListLit (EVar "row"))))
(DFunDef false "byCycle" ((PVar "readsOf") (PVar "rows")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") PWild)) (EApp (EVar "bindName") (EVar "b")))) (EVar "rows"))) (DoLet false false (PVar "members") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty"))) (DoLet false false (PVar "edges") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "b") (PVar "known"))) (ETuple (EApp (EVar "bindName") (EVar "b")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "members")))) (EApp (EVar "readsOf") (EVar "known")))))) (EVar "rows"))) (EVar "omEmpty"))) (DoLet false false (PVar "cycles") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "i") (PVar "cycle"))) (ETuple (EApp (EVar "intToString") (EVar "i")) (EVar "cycle")))) (EApp (EVar "indexed") (EApp (EApp (EVar "tarjanSCCs") (EVar "names")) (EVar "edges"))))) (DoLet false false (PVar "cycleOf") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") (PVar "cycle"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "key")))) (EVar "cycle")))) (EVar "cycles"))) (EVar "omEmpty"))) (DoLet false true (PVar "addRow") (ELam ((PVar "acc")) (ELam ((PAs "row" (PTuple (PVar "b") PWild))) (EMatch (EApp (EApp (EVar "omLookup") (EApp (EVar "bindName") (EVar "b"))) (EVar "cycleOf")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "row") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))) (DoLet false false (PVar "byKey") (EApp (EApp (EApp (EMethodRef "fold") (EVar "addRow")) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "rows")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "byKey")))) (EVar "cycles")))))
