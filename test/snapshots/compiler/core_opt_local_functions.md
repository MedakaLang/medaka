# META
source_lines=377
stages=DESUGAR,MARK
# SOURCE
import frontend.ast.{Addr(..), Pat(..), Route(..)}
import frontend.route.{rewriteRoute, routesWritten, writtenNumber, noteWritten}
import ir.core_ir.{
  CBind(..),
  CClause(..),
  CExpr(..),
  CProgram,
  MethodEvidence(..),
  givenNames,
  isGivenRooted,
  leadingDictParams,
}
import ir.core_opt_inline.{skipOtherwise}
import ir.core_opt_simplify.{placeOnce, simpleComponent}
import ir.core_walk.{
  bindPats,
  foldExpr,
  freeNames,
  readsFallthrough,
  rewriteExprScoped,
  rewriteProgram,
}
import list.{get, indexed}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omSize,
  restrictedPairs,
}
import support.util.{joinWith, lenKey}
-- Core IR rewrites of a local function that every use of it decides.  Neither
-- copies code.
--
-- A dictionary parameter that every use fills alike is dropped.  The typechecker
-- generalises a local function by itself, so `go` in
-- `f k = go k 0 where go n acc = ... go (n - 1) (acc + 1)` takes a `Num`
-- dictionary though `f` calls it at `Int` alone.  Each parameter of a local
-- function that is a dictionary is solved over the occurrences of the function
-- in its group and in the group's body: a recursive occurrence that passes the
-- parameter on says nothing, and any other says which dictionary it passes.  When
-- they all pass one, a constant instance with no prerequisites or a dictionary
-- the enclosing function was given, the parameter goes and its reads name that
-- dictionary.  A function used at two instances keeps its parameter, and so does
-- a group one of whose reads cannot name the dictionary that would stand for it.
--
-- A local function with no value parameter is a value computed from its
-- dictionaries at each occurrence, so it keeps them: without them it would be
-- computed once, where it is bound.
--
-- A function that does not call itself, has one clause of variables and is read
-- once, as an argument or a result outside every lambda, becomes the lambda it
-- is, written at that read.  A pass that carries a lambda into a loop then
-- carries it (`core_specialize`, `core_opt_static_args`).  A function that is
-- called where it is read stays, since the lift pass makes it a top-level one.

-- Every local function group of [prog] rewritten, an inner group before the one
-- that holds it.
export
settleLocalFunctions : CProgram -> CProgram
settleLocalFunctions prog = rewriteProgram settleGroup prog

settleGroup : CExpr -> CExpr
settleGroup (e@(CLetGroup binds _)) =
  asLambda (if any bindTakesDicts binds then pinGroup e else e)
settleGroup e = e

bindTakesDicts : CBind -> Bool
bindTakesDicts (CBind _ ((CClause pats _) :: _) _ _) =
  leadingDictParams pats > 0
bindTakesDicts _ = False

-- ── dictionaries every use agrees on ──────────────────────────────────────

-- What the occurrences seen so far pass for a parameter: one dictionary, with a
-- key that tells it from every other, or more than one.
data Given = Same String Route | Differ

-- One occurrence's argument for the parameter whose slot comes first: a
-- dictionary, `Differ` when nothing outside the occurrence can name it, or the
-- parameter of the group whose slot comes second.
data Flow = FromRoute String Given | FromSlot String String

-- A member's dictionary parameter, by the member's name and its position.
slotKey : String -> Int -> String
slotKey name i = "\{intToString i}:\{name}"

pinGroup : CExpr -> CExpr
pinGroup (e@(CLetGroup binds body)) =
  let counts = fold memberCount omEmpty binds
  let flows = Ref []
  let _ = map (memberFlows counts flows) binds
  let _ = rewriteExprScoped (noteOccurrence counts omEmpty flows) omEmpty body
  let pins = pinned (solve !flows)
  if omSize pins > 0 then
    let failed = Ref False
    let binds2 = map (pinBind counts pins failed) binds
    let body2 =
      rewriteExprScoped (pinSite counts pins omEmpty failed) omEmpty body
    if !failed then e else CLetGroup binds2 body2
  else
    e
pinGroup e = e

-- The dictionary count of a member that takes dictionaries and a value.
memberCount : OrdMap Int -> CBind -> OrdMap Int
memberCount acc (CBind name clauses _ _) = match clauses
  (CClause pats _) :: _ =>
    let count = leadingDictParams pats
    if count > 0 && all (takesMore count) clauses then
      omInsert name count acc
    else
      acc
  [] => acc

takesMore : Int -> CClause -> Bool
takesMore count (CClause pats _) =
  leadingDictParams pats == count && length pats > count

-- The dictionary parameters of a clause of member [name], each with its slot.
clauseSlots : OrdMap Int -> String -> List Pat -> OrdMap String
clauseSlots counts name pats =
  let count = optionOr 0 (omLookup name counts)
  fold
    (acc (i, pat) => match pat
      PVar d _ _ if i < count => omInsert d (slotKey name i) acc
      _ => acc)
    omEmpty
    (indexed pats)

memberFlows : OrdMap Int -> Ref (List Flow) -> CBind -> Unit
memberFlows counts flows (CBind name clauses _ _) =
  each
    ((CClause pats body) =>
      let own = clauseSlots counts name pats
      let scope = bindPats (filter (p => not (bindsSlot own p)) pats) omEmpty
      let _ = rewriteExprScoped (noteOccurrence counts own flows) scope body
      ())
    clauses

bindsSlot : OrdMap String -> Pat -> Bool
bindsSlot own (PVar d _ _) = omHasKey d own
bindsSlot _ _ = False

-- Notes what an occurrence of a member passes.  [own] maps the dictionary
-- parameters of the clause walked to their slots; [scope] holds every other
-- binder between the group and the occurrence.
noteOccurrence : OrdMap Int ->
  OrdMap String ->
  Ref (List Flow) ->
  OrdMap Unit ->
  CExpr ->
  CExpr
noteOccurrence counts own flows scope e =
  match e
    CDict name routes => noteRoutes name routes
    CVar name _ => noteRoutes name []
    _ => ()
  e
  where
    noteRoutes name routes = match omLookup name counts
      Some count if not (omHasKey name scope) =>
        if length routes == count then
          each
            ((i, r) => flows := flowOf own scope (slotKey name i) r :: !flows)
            (indexed routes)
        else
          each
            (i => flows := FromRoute (slotKey name i) Differ :: !flows)
            [0..count]
      _ => ()

flowOf : OrdMap String -> OrdMap Unit -> String -> Route -> Flow
flowOf own scope slot route = match givenOf route
  Some d if omHasKey d scope => FromRoute slot Differ
  Some d => match omLookup d own
    Some from => FromSlot slot from
    None => FromRoute slot (Same "given \{d}" (RDict d))
  None => match closedKey route
    Some key => FromRoute slot (Same "instance \{key}" route)
    None => FromRoute slot Differ

givenOf : Route -> Option String
givenOf (RDict d) = Some d
givenOf (RDictFwd d) = Some d
givenOf _ = None

-- What every occurrence passes for each parameter.  An answer that changes is
-- handed on to the parameters its own is passed for; it changes at most twice,
-- so each flow is followed at most twice.
solve : List Flow -> OrdMap Given
solve flows = go (flatMap stated flows) omEmpty
  where
    onward = fold passedOn omEmpty flows
    go [] known = known
    go ((slot, given) :: rest) known = match meet (omLookup slot known) given
      None => go rest known
      Some out =>
        let next = map (to => (to, out)) (optionOr [] (omLookup slot onward))
        go (next ++ rest) (omInsert slot out known)

stated : Flow -> List (String, Given)
stated (FromRoute slot given) = [(slot, given)]
stated (FromSlot _ _) = []

-- The parameters each parameter is passed for.
passedOn : OrdMap (List String) -> Flow -> OrdMap (List String)
passedOn acc (FromSlot slot from) =
  omInsert from (slot :: optionOr [] (omLookup from acc)) acc
passedOn acc (FromRoute _ _) = acc

-- The answer [given] changes [known] to, or `None` where it leaves it as it is.
meet : Option Given -> Given -> Option Given
meet None given = Some given
meet (Some Differ) _ = None
meet (Some (Same a _)) (Same b _)
  | a == b = None
meet _ _ = Some Differ

-- The dictionary of each parameter that has one.
pinned : OrdMap Given -> OrdMap Route
pinned known =
  fold
    (acc (slot, given) => match given
      Same _ route => omInsert slot route acc
      Differ => acc)
    omEmpty
    (restrictedPairs (omKeys known) known)

-- A member without the dictionary parameters [pins] answers for, its reads of
-- them naming what [pins] does.
pinBind : OrdMap Int -> OrdMap Route -> Ref Bool -> CBind -> CBind
pinBind counts pins failed (CBind name clauses site bid) =
  let clause (CClause pats body) =
    let slots = clauseSlots counts name pats
    let dropped pat = isSome (pinOf pins slots pat)
    let kept = filter (pat => not (dropped pat)) pats
    let own =
      fold
        (acc pat => match pinOf pins slots pat
          Some (d, route) => omInsert d route acc
          None => acc)
        omEmpty
        pats
    CClause
      kept
      (rewriteExprScoped
        (pinSite counts pins own failed)
        (bindPats kept omEmpty)
        body)
  CBind name (map clause clauses) site bid

-- The name of a dictionary parameter that goes, and what stands for it.
pinOf : OrdMap Route -> OrdMap String -> Pat -> Option (String, Route)
pinOf pins slots (PVar d _ _) = do
  slot <- omLookup d slots
  route <- omLookup slot pins
  Some (d, route)
pinOf _ _ _ = None

-- One node of the group with the dropped parameters gone: an occurrence of a
-- member passes the others, and a route that reads one of [own] reads what
-- stands for it.  [failed] is set where nothing can.
pinSite : OrdMap Int ->
  OrdMap Route ->
  OrdMap Route ->
  Ref Bool ->
  OrdMap Unit ->
  CExpr ->
  CExpr
pinSite counts pins own failed scope e = match e
  CDict name routes =>
    let kept = map standing (keptRoutes name routes)
    if isEmpty kept then CVar name AGlobal else CDict name kept
  CMethod name ev =>
    let dispatch = standing ev.meDispatch
    let settled = isGivenRooted ev.meDispatch && not (isGivenRooted dispatch)
    CMethod name { ev |
      meDispatch = dispatch,
      mePrereqs = if settled then [] else map standing ev.mePrereqs,
      meContext = map standing ev.meContext,
    }
  CVar x _ if omHasKey x own && not (omHasKey x scope) =>
    failed := True
    e
  _ => e
  where
    keptRoutes name routes =
      if omHasKey name counts && not (omHasKey name scope) then
        flatMap
          ((i, r) => if omHasKey (slotKey name i) pins then [] else [r])
          (indexed routes)
      else
        routes
    standing route = match substituteRoute visible route
      Some out => out
      None =>
        failed := True
        route
    -- What stands for [d] here; a binder between the group and this node may
    -- have taken the name of the dictionary that would.
    visible d = match omLookup d own
      Some out if not (omHasKey d scope) =>
        if any (n => omHasKey n scope) (givenNames [out]) then failed := True
        Some out
      _ => None

-- [route] with each dictionary parameter [stands] answers for replaced.  `None`
-- when a projection of one names a dictionary its instance does not list.
export
substituteRoute : (String -> Option Route) -> Route -> Option Route
substituteRoute stands = rewriteRoute standing
  where
    standing (RDict d) = Some (optionOr (RDict d) (stands d))
    standing (RDictFwd d) = match stands d
      Some (RDict outer) => Some (RDictFwd outer)
      Some out => Some out
      None => Some (RDictFwd d)
    standing (RProj root path) = projected root path
    standing r = Some r

-- The dictionary [path] leads to from [route]: a constant instance lists its
-- supers and then its prerequisites.
projected : Route -> List Int -> Option Route
projected route [] = Some route
projected (RKey _ _ reqs supers) (i :: path) = do
  next <- get i (supers ++ reqs)
  projected next path
projected route path = Some (RProj route path)

-- A constant instance that takes no prerequisites, nor do its supers, as a key.  A
-- super with supers of its own that the key already spells is written as its number
-- (`route.RoutesWritten`).
export
closedKey : Route -> Option String
closedKey route0 = go route0
  where
    written = routesWritten ()
    go (route@(RKey _ word [] supers)) = match writtenNumber written route
      Some number => Some "^\{intToString number}"
      None => do
        keys <- traverse go supers
        let _ = noteWritten written route
        Some (lenKey word ++ joinWith "" (map lenKey keys))
    go _ = None

-- ── a function read once ──────────────────────────────────────────────────

-- [e] with its one function written as a lambda at its one read.
asLambda : CExpr -> CExpr
asLambda (e@(CLetGroup [CBind name [CClause pats guarded] _ _] rest)) =
  let body = skipOtherwise guarded
  if all simpleComponent pats
    && leadingDictParams pats == 0
    && not (isEmpty pats)
    && not (isCalled name rest)
    && not (elem name (freeNames [] body))
    && not (readsFallthrough body) then
    optionOr e (placeOnce name (CLam pats body) rest)
  else
    e
asLambda e = e

-- Some application in [e] is headed by [name].
isCalled : String -> CExpr -> Bool
isCalled name e =
  foldExpr
    (acc n =>
      acc
        || (match n
          CApp (CVar x _) _ _ => x == name
          _ => False))
    False
    e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "rewriteRoute" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" false) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "skipOtherwise" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "placeOnce" false) (mem "simpleComponent" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "readsFallthrough" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "indexed" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lenKey" false))))
(DTypeSig true "settleLocalFunctions" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "settleLocalFunctions" ((PVar "prog")) (EApp (EApp (EVar "rewriteProgram") (EVar "settleGroup")) (EVar "prog")))
(DTypeSig false "settleGroup" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "settleGroup" ((PAs "e" (PCon "CLetGroup" (PVar "binds") PWild))) (EApp (EVar "asLambda") (EIf (EApp (EApp (EVar "any") (EVar "bindTakesDicts")) (EVar "binds")) (EApp (EVar "pinGroup") (EVar "e")) (EVar "e"))))
(DFunDef false "settleGroup" ((PVar "e")) (EVar "e"))
(DTypeSig false "bindTakesDicts" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindTakesDicts" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DFunDef false "bindTakesDicts" (PWild) (EVar "False"))
(DData Private "Given" () ((variant "Same" (ConPos (TyCon "String") (TyCon "Route"))) (variant "Differ" (ConPos))) ())
(DData Private "Flow" () ((variant "FromRoute" (ConPos (TyCon "String") (TyCon "Given"))) (variant "FromSlot" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "slotKey" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "slotKey" ((PVar "name") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "pinGroup" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "pinGroup" ((PAs "e" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EApp (EVar "fold") (EVar "memberCount")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "flows") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EVar "map") (EApp (EApp (EVar "memberFlows") (EVar "counts")) (EVar "flows"))) (EVar "binds"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "noteOccurrence") (EVar "counts")) (EVar "omEmpty")) (EVar "flows"))) (EVar "omEmpty")) (EVar "body"))) (DoLet false false (PVar "pins") (EApp (EVar "pinned") (EApp (EVar "solve") (EUnOp "!" (EVar "flows"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EVar "pins")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "failed") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "binds2") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "pinBind") (EVar "counts")) (EVar "pins")) (EVar "failed"))) (EVar "binds"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "pinSite") (EVar "counts")) (EVar "pins")) (EVar "omEmpty")) (EVar "failed"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "failed")) (EVar "e") (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EVar "body2"))))) (EVar "e")))))
(DFunDef false "pinGroup" ((PVar "e")) (EVar "e"))
(DTypeSig false "memberCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "memberCount" ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "count") (ELit (LInt 0))) (EApp (EApp (EVar "all") (EApp (EVar "takesMore") (EVar "count"))) (EVar "clauses"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "count")) (EVar "acc")) (EVar "acc"))))) (arm (PList) () (EVar "acc"))))
(DTypeSig false "takesMore" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "takesMore" ((PVar "count") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EVar "count")) (EBinOp ">" (EApp (EVar "length") (EVar "pats")) (EVar "count"))))
(DTypeSig false "clauseSlots" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "clauseSlots" ((PVar "counts") (PVar "name") (PVar "pats")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "pat"))) (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "d") PWild PWild) ((GBool (EBinOp "<" (EVar "i") (EVar "count")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "pats"))))))
(DTypeSig false "memberFlows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Flow"))) (TyFun (TyCon "CBind") (TyCon "Unit")))))
(DFunDef false "memberFlows" ((PVar "counts") (PVar "flows") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "clauseSlots") (EVar "counts")) (EVar "name")) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "bindPats") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "bindsSlot") (EVar "own")) (EVar "p"))))) (EVar "pats"))) (EVar "omEmpty"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "noteOccurrence") (EVar "counts")) (EVar "own")) (EVar "flows"))) (EVar "scope")) (EVar "body"))) (DoExpr (ELit LUnit))))) (EVar "clauses")))
(DTypeSig false "bindsSlot" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "bindsSlot" ((PVar "own") (PCon "PVar" (PVar "d") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "own")))
(DFunDef false "bindsSlot" (PWild PWild) (EVar "False"))
(DTypeSig false "noteOccurrence" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Flow"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "noteOccurrence" ((PVar "counts") (PVar "own") (PVar "flows") (PVar "scope") (PVar "e")) (ELetGroup ((lgb "noteRoutes" (clause ((PVar "name") (PVar "routes")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")) (arm (PCon "Some" (PVar "count")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope"))))) (EIf (EBinOp "==" (EApp (EVar "length") (EVar "routes")) (EVar "count")) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "i") (PVar "r"))) (EApp (EApp (EVar "$setRef") (EVar "flows")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "flowOf") (EVar "own")) (EVar "scope")) (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "r")) (EUnOp "!" (EVar "flows")))))) (EApp (EVar "indexed") (EVar "routes"))) (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EVar "$setRef") (EVar "flows")) (EBinOp "::" (EApp (EApp (EVar "FromRoute") (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "Differ")) (EUnOp "!" (EVar "flows")))))) (ERangeList (ELit (LInt 0)) (EVar "count") false)))) (arm PWild () (ELit LUnit)))))) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EVar "noteRoutes") (EVar "name")) (EVar "routes"))) (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EVar "noteRoutes") (EVar "name")) (EListLit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e")))))
(DTypeSig false "flowOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Flow"))))))
(DFunDef false "flowOf" ((PVar "own") (PVar "scope") (PVar "slot") (PVar "route")) (EMatch (EApp (EVar "givenOf") (EVar "route")) (arm (PCon "Some" (PVar "d")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "scope")))) (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EVar "Differ"))) (arm (PCon "Some" (PVar "d")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "own")) (arm (PCon "Some" (PVar "from")) () (EApp (EApp (EVar "FromSlot") (EVar "slot")) (EVar "from"))) (arm (PCon "None") () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EApp (EApp (EVar "Same") (EBinOp "++" (EBinOp "++" (ELit (LString "given ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "")))) (EApp (EVar "RDict") (EVar "d"))))))) (arm (PCon "None") () (EMatch (EApp (EVar "closedKey") (EVar "route")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EApp (EApp (EVar "Same") (EBinOp "++" (EBinOp "++" (ELit (LString "instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (EVar "route")))) (arm (PCon "None") () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EVar "Differ")))))))
(DTypeSig false "givenOf" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "givenOf" ((PCon "RDict" (PVar "d"))) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "givenOf" ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "givenOf" (PWild) (EVar "None"))
(DTypeSig false "solve" (TyFun (TyApp (TyCon "List") (TyCon "Flow")) (TyApp (TyCon "OrdMap") (TyCon "Given"))))
(DFunDef false "solve" ((PVar "flows")) (ELetGroup ((lgb "onward" (clause () (EApp (EApp (EApp (EVar "fold") (EVar "passedOn")) (EVar "omEmpty")) (EVar "flows")))) (lgb "go" (clause ((PList) (PVar "known")) (EVar "known")) (clause ((PCons (PTuple (PVar "slot") (PVar "given")) (PVar "rest")) (PVar "known")) (EMatch (EApp (EApp (EVar "meet") (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "known"))) (EVar "given")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "known"))) (arm (PCon "Some" (PVar "out")) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "map") (ELam ((PVar "to")) (ETuple (EVar "to") (EVar "out")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "onward"))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EVar "next") (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "slot")) (EVar "out")) (EVar "known")))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "flatMap") (EVar "stated")) (EVar "flows"))) (EVar "omEmpty"))))
(DTypeSig false "stated" (TyFun (TyCon "Flow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Given")))))
(DFunDef false "stated" ((PCon "FromRoute" (PVar "slot") (PVar "given"))) (EListLit (ETuple (EVar "slot") (EVar "given"))))
(DFunDef false "stated" ((PCon "FromSlot" PWild PWild)) (EListLit))
(DTypeSig false "passedOn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Flow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "passedOn" ((PVar "acc") (PCon "FromSlot" (PVar "slot") (PVar "from"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "from")) (EBinOp "::" (EVar "slot") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "acc"))))) (EVar "acc")))
(DFunDef false "passedOn" ((PVar "acc") (PCon "FromRoute" PWild PWild)) (EVar "acc"))
(DTypeSig false "meet" (TyFun (TyApp (TyCon "Option") (TyCon "Given")) (TyFun (TyCon "Given") (TyApp (TyCon "Option") (TyCon "Given")))))
(DFunDef false "meet" ((PCon "None") (PVar "given")) (EApp (EVar "Some") (EVar "given")))
(DFunDef false "meet" ((PCon "Some" (PCon "Differ")) PWild) (EVar "None"))
(DFunDef false "meet" ((PCon "Some" (PCon "Same" (PVar "a") PWild)) (PCon "Same" (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "meet" (PWild PWild) (EApp (EVar "Some") (EVar "Differ")))
(DTypeSig false "pinned" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Given")) (TyApp (TyCon "OrdMap") (TyCon "Route"))))
(DFunDef false "pinned" ((PVar "known")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "slot") (PVar "given"))) (EMatch (EVar "given") (arm (PCon "Same" PWild (PVar "route")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "slot")) (EVar "route")) (EVar "acc"))) (arm (PCon "Differ") () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EVar "restrictedPairs") (EApp (EVar "omKeys") (EVar "known"))) (EVar "known"))))
(DTypeSig false "pinBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))))
(DFunDef false "pinBind" ((PVar "counts") (PVar "pins") (PVar "failed") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false true (PVar "clause") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "clauseSlots") (EVar "counts")) (EVar "name")) (EVar "pats"))) (DoLet false true (PVar "dropped") (ELam ((PVar "pat")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "pinOf") (EVar "pins")) (EVar "slots")) (EVar "pat"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "pat")) (EApp (EVar "not") (EApp (EVar "dropped") (EVar "pat"))))) (EVar "pats"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "pat")) (EMatch (EApp (EApp (EApp (EVar "pinOf") (EVar "pins")) (EVar "slots")) (EVar "pat")) (arm (PCon "Some" (PTuple (PVar "d") (PVar "route"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (EVar "route")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "omEmpty")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "kept")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "pinSite") (EVar "counts")) (EVar "pins")) (EVar "own")) (EVar "failed"))) (EApp (EApp (EVar "bindPats") (EVar "kept")) (EVar "omEmpty"))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EVar "map") (EVar "clause")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))))
(DTypeSig false "pinOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Route")))))))
(DFunDef false "pinOf" ((PVar "pins") (PVar "slots") (PCon "PVar" (PVar "d") PWild PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "slots"))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "pins"))) (ELam ((PVar "route")) (EApp (EVar "Some") (ETuple (EVar "d") (EVar "route"))))))))
(DFunDef false "pinOf" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "pinSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "pinSite" ((PVar "counts") (PVar "pins") (PVar "own") (PVar "failed") (PVar "scope") (PVar "e")) (ELetGroup ((lgb "keptRoutes" (clause ((PVar "name") (PVar "routes")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "counts")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "r"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "pins")) (EListLit) (EListLit (EVar "r"))))) (EApp (EVar "indexed") (EVar "routes"))) (EVar "routes")))) (lgb "standing" (clause ((PVar "route")) (EMatch (EApp (EApp (EVar "substituteRoute") (EVar "visible")) (EVar "route")) (arm (PCon "Some" (PVar "out")) () (EVar "out")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True"))) (DoExpr (EVar "route"))))))) (lgb "visible" (clause ((PVar "d")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "own")) (arm (PCon "Some" (PVar "out")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "scope"))))) (EBlock (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EApp (EVar "givenNames") (EListLit (EVar "out")))) (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EVar "Some") (EVar "out"))))) (arm PWild () (EVar "None")))))) (EMatch (EVar "e") (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "map") (EVar "standing")) (EApp (EApp (EVar "keptRoutes") (EVar "name")) (EVar "routes")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "kept")) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "kept")))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EBlock (DoLet false false (PVar "dispatch") (EApp (EVar "standing") (EFieldAccess (EVar "ev") "meDispatch"))) (DoLet false false (PVar "settled") (EBinOp "&&" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "not") (EApp (EVar "isGivenRooted") (EVar "dispatch"))))) (DoExpr (EApp (EApp (EVar "CMethod") (EVar "name")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "dispatch")) (fa "mePrereqs" (EIf (EVar "settled") (EListLit) (EApp (EApp (EVar "map") (EVar "standing")) (EFieldAccess (EVar "ev") "mePrereqs")))) (fa "meContext" (EApp (EApp (EVar "map") (EVar "standing")) (EFieldAccess (EVar "ev") "meContext"))))))))) (arm (PCon "CVar" (PVar "x") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True"))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e")))))
(DTypeSig true "substituteRoute" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "substituteRoute" ((PVar "stands")) (ELetGroup ((lgb "standing" (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EApp (EVar "RDict") (EVar "d"))) (EApp (EVar "stands") (EVar "d"))))) (clause ((PCon "RDictFwd" (PVar "d"))) (EMatch (EApp (EVar "stands") (EVar "d")) (arm (PCon "Some" (PCon "RDict" (PVar "outer"))) () (EApp (EVar "Some") (EApp (EVar "RDictFwd") (EVar "outer")))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "Some") (EVar "out"))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "RDictFwd") (EVar "d")))))) (clause ((PCon "RProj" (PVar "root") (PVar "path"))) (EApp (EApp (EVar "projected") (EVar "root")) (EVar "path"))) (clause ((PVar "r")) (EApp (EVar "Some") (EVar "r"))))) (EApp (EVar "rewriteRoute") (EVar "standing"))))
(DTypeSig false "projected" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "projected" ((PVar "route") (PList)) (EApp (EVar "Some") (EVar "route")))
(DFunDef false "projected" ((PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")) (PCons (PVar "i") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EBinOp "++" (EVar "supers") (EVar "reqs")))) (ELam ((PVar "next")) (EApp (EApp (EVar "projected") (EVar "next")) (EVar "path")))))
(DFunDef false "projected" ((PVar "route") (PVar "path")) (EApp (EVar "Some") (EApp (EApp (EVar "RProj") (EVar "route")) (EVar "path"))))
(DTypeSig true "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PVar "route0")) (ELetGroup ((lgb "written" (clause () (EApp (EVar "routesWritten") (ELit LUnit)))) (lgb "go" (clause ((PAs "route" (PCon "RKey" PWild (PVar "word") (PList) (PVar "supers")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "written")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "^")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "number")))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "go")) (EVar "supers"))) (ELam ((PVar "keys")) (ELet false PWild (EApp (EApp (EVar "noteWritten") (EVar "written")) (EVar "route")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "lenKey")) (EVar "keys"))))))))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "route0"))))
(DTypeSig false "asLambda" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "asLambda" ((PAs "e" (PCon "CLetGroup" (PList (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "guarded"))) PWild PWild)) (PVar "rest")))) (EBlock (DoLet false false (PVar "body") (EApp (EVar "skipOtherwise") (EVar "guarded"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "simpleComponent")) (EVar "pats")) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "isCalled") (EVar "name")) (EVar "rest")))) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "body"))))) (EApp (EVar "not") (EApp (EVar "readsFallthrough") (EVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EVar "placeOnce") (EVar "name")) (EApp (EApp (EVar "CLam") (EVar "pats")) (EVar "body"))) (EVar "rest"))) (EVar "e")))))
(DFunDef false "asLambda" ((PVar "e")) (EVar "e"))
(DTypeSig false "isCalled" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isCalled" ((PVar "name") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EMatch (EVar "n") (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EBinOp "==" (EVar "x") (EVar "name"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "e")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Pat" true) (mem "Route" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "rewriteRoute" false) (mem "routesWritten" false) (mem "writtenNumber" false) (mem "noteWritten" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" false) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "isGivenRooted" false) (mem "leadingDictParams" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "skipOtherwise" false))))
(DUse false (UseGroup ("ir" "core_opt_simplify") ((mem "placeOnce" false) (mem "simpleComponent" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindPats" false) (mem "foldExpr" false) (mem "freeNames" false) (mem "readsFallthrough" false) (mem "rewriteExprScoped" false) (mem "rewriteProgram" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "indexed" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false) (mem "restrictedPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "lenKey" false))))
(DTypeSig true "settleLocalFunctions" (TyFun (TyCon "CProgram") (TyCon "CProgram")))
(DFunDef false "settleLocalFunctions" ((PVar "prog")) (EApp (EApp (EVar "rewriteProgram") (EVar "settleGroup")) (EVar "prog")))
(DTypeSig false "settleGroup" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "settleGroup" ((PAs "e" (PCon "CLetGroup" (PVar "binds") PWild))) (EApp (EVar "asLambda") (EIf (EApp (EApp (EDictApp "any") (EVar "bindTakesDicts")) (EVar "binds")) (EApp (EVar "pinGroup") (EVar "e")) (EVar "e"))))
(DFunDef false "settleGroup" ((PVar "e")) (EVar "e"))
(DTypeSig false "bindTakesDicts" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "bindTakesDicts" ((PCon "CBind" PWild (PCons (PCon "CClause" (PVar "pats") PWild) PWild) PWild PWild)) (EBinOp ">" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0))))
(DFunDef false "bindTakesDicts" (PWild) (EVar "False"))
(DData Private "Given" () ((variant "Same" (ConPos (TyCon "String") (TyCon "Route"))) (variant "Differ" (ConPos))) ())
(DData Private "Flow" () ((variant "FromRoute" (ConPos (TyCon "String") (TyCon "Given"))) (variant "FromSlot" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig false "slotKey" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "slotKey" ((PVar "name") (PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))
(DTypeSig false "pinGroup" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "pinGroup" ((PAs "e" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EApp (EMethodRef "fold") (EVar "memberCount")) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "flows") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "memberFlows") (EVar "counts")) (EVar "flows"))) (EVar "binds"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "noteOccurrence") (EVar "counts")) (EVar "omEmpty")) (EVar "flows"))) (EVar "omEmpty")) (EVar "body"))) (DoLet false false (PVar "pins") (EApp (EVar "pinned") (EApp (EVar "solve") (EUnOp "!" (EVar "flows"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EVar "pins")) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "failed") (EApp (EVar "Ref") (EVar "False"))) (DoLet false false (PVar "binds2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "pinBind") (EVar "counts")) (EVar "pins")) (EVar "failed"))) (EVar "binds"))) (DoLet false false (PVar "body2") (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "pinSite") (EVar "counts")) (EVar "pins")) (EVar "omEmpty")) (EVar "failed"))) (EVar "omEmpty")) (EVar "body"))) (DoExpr (EIf (EUnOp "!" (EVar "failed")) (EVar "e") (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EVar "body2"))))) (EVar "e")))))
(DFunDef false "pinGroup" ((PVar "e")) (EVar "e"))
(DTypeSig false "memberCount" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "CBind") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "memberCount" ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EBlock (DoLet false false (PVar "count") (EApp (EVar "leadingDictParams") (EVar "pats"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EDictApp "count") (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (EApp (EVar "takesMore") (EDictApp "count"))) (EVar "clauses"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EDictApp "count")) (EVar "acc")) (EVar "acc"))))) (arm (PList) () (EVar "acc"))))
(DTypeSig false "takesMore" (TyFun (TyCon "Int") (TyFun (TyCon "CClause") (TyCon "Bool"))))
(DFunDef false "takesMore" ((PVar "count") (PCon "CClause" (PVar "pats") PWild)) (EBinOp "&&" (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (EDictApp "count")) (EBinOp ">" (EApp (EMethodRef "length") (EVar "pats")) (EDictApp "count"))))
(DTypeSig false "clauseSlots" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "clauseSlots" ((PVar "counts") (PVar "name") (PVar "pats")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "i") (PVar "pat"))) (EMatch (EVar "pat") (arm (PCon "PVar" (PVar "d") PWild PWild) ((GBool (EBinOp "<" (EVar "i") (EDictApp "count")))) (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "acc"))) (arm PWild () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EVar "indexed") (EVar "pats"))))))
(DTypeSig false "memberFlows" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Flow"))) (TyFun (TyCon "CBind") (TyCon "Unit")))))
(DFunDef false "memberFlows" ((PVar "counts") (PVar "flows") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "clauseSlots") (EVar "counts")) (EVar "name")) (EVar "pats"))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "bindPats") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "not") (EApp (EApp (EVar "bindsSlot") (EVar "own")) (EVar "p"))))) (EVar "pats"))) (EVar "omEmpty"))) (DoLet false false PWild (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EVar "noteOccurrence") (EVar "counts")) (EVar "own")) (EVar "flows"))) (EVar "scope")) (EVar "body"))) (DoExpr (ELit LUnit))))) (EVar "clauses")))
(DTypeSig false "bindsSlot" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Pat") (TyCon "Bool"))))
(DFunDef false "bindsSlot" ((PVar "own") (PCon "PVar" (PVar "d") PWild PWild)) (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "own")))
(DFunDef false "bindsSlot" (PWild PWild) (EVar "False"))
(DTypeSig false "noteOccurrence" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Flow"))) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr")))))))
(DFunDef false "noteOccurrence" ((PVar "counts") (PVar "own") (PVar "flows") (PVar "scope") (PVar "e")) (ELetGroup ((lgb "noteRoutes" (clause ((PVar "name") (PVar "routes")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "counts")) (arm (PCon "Some" (PVar "count")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope"))))) (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "routes")) (EDictApp "count")) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "i") (PVar "r"))) (EApp (EApp (EVar "$setRef") (EVar "flows")) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "flowOf") (EVar "own")) (EVar "scope")) (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "r")) (EUnOp "!" (EVar "flows")))))) (EApp (EVar "indexed") (EVar "routes"))) (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EVar "$setRef") (EVar "flows")) (EBinOp "::" (EApp (EApp (EVar "FromRoute") (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "Differ")) (EUnOp "!" (EVar "flows")))))) (ERangeList (ELit (LInt 0)) (EDictApp "count") false)))) (arm PWild () (ELit LUnit)))))) (EBlock (DoExpr (EMatch (EVar "e") (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EVar "noteRoutes") (EVar "name")) (EVar "routes"))) (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EVar "noteRoutes") (EVar "name")) (EListLit))) (arm PWild () (ELit LUnit)))) (DoExpr (EVar "e")))))
(DTypeSig false "flowOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyFun (TyCon "Route") (TyCon "Flow"))))))
(DFunDef false "flowOf" ((PVar "own") (PVar "scope") (PVar "slot") (PVar "route")) (EMatch (EApp (EVar "givenOf") (EVar "route")) (arm (PCon "Some" (PVar "d")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "scope")))) (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EVar "Differ"))) (arm (PCon "Some" (PVar "d")) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "own")) (arm (PCon "Some" (PVar "from")) () (EApp (EApp (EVar "FromSlot") (EVar "slot")) (EVar "from"))) (arm (PCon "None") () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EApp (EApp (EVar "Same") (EBinOp "++" (EBinOp "++" (ELit (LString "given ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString "")))) (EApp (EVar "RDict") (EVar "d"))))))) (arm (PCon "None") () (EMatch (EApp (EVar "closedKey") (EVar "route")) (arm (PCon "Some" (PVar "key")) () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EApp (EApp (EVar "Same") (EBinOp "++" (EBinOp "++" (ELit (LString "instance ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))) (EVar "route")))) (arm (PCon "None") () (EApp (EApp (EVar "FromRoute") (EVar "slot")) (EVar "Differ")))))))
(DTypeSig false "givenOf" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "givenOf" ((PCon "RDict" (PVar "d"))) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "givenOf" ((PCon "RDictFwd" (PVar "d"))) (EApp (EVar "Some") (EVar "d")))
(DFunDef false "givenOf" (PWild) (EVar "None"))
(DTypeSig false "solve" (TyFun (TyApp (TyCon "List") (TyCon "Flow")) (TyApp (TyCon "OrdMap") (TyCon "Given"))))
(DFunDef false "solve" ((PVar "flows")) (ELetGroup ((lgb "onward" (clause () (EApp (EApp (EApp (EMethodRef "fold") (EVar "passedOn")) (EVar "omEmpty")) (EVar "flows")))) (lgb "go" (clause ((PList) (PVar "known")) (EVar "known")) (clause ((PCons (PTuple (PVar "slot") (PVar "given")) (PVar "rest")) (PVar "known")) (EMatch (EApp (EApp (EVar "meet") (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "known"))) (EVar "given")) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "rest")) (EVar "known"))) (arm (PCon "Some" (PVar "out")) () (EBlock (DoLet false false (PVar "next") (EApp (EApp (EMethodRef "map") (ELam ((PVar "to")) (ETuple (EVar "to") (EVar "out")))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "onward"))))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "++" (EVar "next") (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "slot")) (EVar "out")) (EVar "known")))))))))) (EApp (EApp (EVar "go") (EApp (EApp (EDictApp "flatMap") (EVar "stated")) (EVar "flows"))) (EVar "omEmpty"))))
(DTypeSig false "stated" (TyFun (TyCon "Flow") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Given")))))
(DFunDef false "stated" ((PCon "FromRoute" (PVar "slot") (PVar "given"))) (EListLit (ETuple (EVar "slot") (EVar "given"))))
(DFunDef false "stated" ((PCon "FromSlot" PWild PWild)) (EListLit))
(DTypeSig false "passedOn" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Flow") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "passedOn" ((PVar "acc") (PCon "FromSlot" (PVar "slot") (PVar "from"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "from")) (EBinOp "::" (EVar "slot") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "from")) (EVar "acc"))))) (EVar "acc")))
(DFunDef false "passedOn" ((PVar "acc") (PCon "FromRoute" PWild PWild)) (EVar "acc"))
(DTypeSig false "meet" (TyFun (TyApp (TyCon "Option") (TyCon "Given")) (TyFun (TyCon "Given") (TyApp (TyCon "Option") (TyCon "Given")))))
(DFunDef false "meet" ((PCon "None") (PVar "given")) (EApp (EVar "Some") (EVar "given")))
(DFunDef false "meet" ((PCon "Some" (PCon "Differ")) PWild) (EVar "None"))
(DFunDef false "meet" ((PCon "Some" (PCon "Same" (PVar "a") PWild)) (PCon "Same" (PVar "b") PWild)) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "meet" (PWild PWild) (EApp (EVar "Some") (EVar "Differ")))
(DTypeSig false "pinned" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Given")) (TyApp (TyCon "OrdMap") (TyCon "Route"))))
(DFunDef false "pinned" ((PVar "known")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "slot") (PVar "given"))) (EMatch (EVar "given") (arm (PCon "Same" PWild (PVar "route")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "slot")) (EVar "route")) (EVar "acc"))) (arm (PCon "Differ") () (EVar "acc"))))) (EVar "omEmpty")) (EApp (EApp (EVar "restrictedPairs") (EApp (EVar "omKeys") (EVar "known"))) (EVar "known"))))
(DTypeSig false "pinBind" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyCon "CBind") (TyCon "CBind"))))))
(DFunDef false "pinBind" ((PVar "counts") (PVar "pins") (PVar "failed") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false true (PVar "clause") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "clauseSlots") (EVar "counts")) (EVar "name")) (EVar "pats"))) (DoLet false true (PVar "dropped") (ELam ((PVar "pat")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "pinOf") (EVar "pins")) (EVar "slots")) (EVar "pat"))))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "pat")) (EApp (EVar "not") (EApp (EVar "dropped") (EVar "pat"))))) (EVar "pats"))) (DoLet false false (PVar "own") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "pat")) (EMatch (EApp (EApp (EApp (EVar "pinOf") (EVar "pins")) (EVar "slots")) (EVar "pat")) (arm (PCon "Some" (PTuple (PVar "d") (PVar "route"))) () (EApp (EApp (EApp (EVar "omInsert") (EVar "d")) (EVar "route")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "omEmpty")) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "kept")) (EApp (EApp (EApp (EVar "rewriteExprScoped") (EApp (EApp (EApp (EApp (EVar "pinSite") (EVar "counts")) (EVar "pins")) (EVar "own")) (EVar "failed"))) (EApp (EApp (EVar "bindPats") (EVar "kept")) (EVar "omEmpty"))) (EVar "body"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EApp (EApp (EMethodRef "map") (EVar "clause")) (EVar "clauses"))) (EVar "site")) (EVar "bid")))))
(DTypeSig false "pinOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "Pat") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Route")))))))
(DFunDef false "pinOf" ((PVar "pins") (PVar "slots") (PCon "PVar" (PVar "d") PWild PWild)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "slots"))) (ELam ((PVar "slot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "slot")) (EVar "pins"))) (ELam ((PVar "route")) (EApp (EVar "Some") (ETuple (EVar "d") (EVar "route"))))))))
(DFunDef false "pinOf" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "pinSite" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Route")) (TyFun (TyApp (TyCon "Ref") (TyCon "Bool")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))))))
(DFunDef false "pinSite" ((PVar "counts") (PVar "pins") (PVar "own") (PVar "failed") (PVar "scope") (PVar "e")) (ELetGroup ((lgb "keptRoutes" (clause ((PVar "name") (PVar "routes")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "counts")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "scope")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "r"))) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "slotKey") (EVar "name")) (EVar "i"))) (EVar "pins")) (EListLit) (EListLit (EVar "r"))))) (EApp (EVar "indexed") (EVar "routes"))) (EVar "routes")))) (lgb "standing" (clause ((PVar "route")) (EMatch (EApp (EApp (EVar "substituteRoute") (EVar "visible")) (EVar "route")) (arm (PCon "Some" (PVar "out")) () (EVar "out")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True"))) (DoExpr (EVar "route"))))))) (lgb "visible" (clause ((PVar "d")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "d")) (EVar "own")) (arm (PCon "Some" (PVar "out")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "d")) (EVar "scope"))))) (EBlock (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "scope")))) (EApp (EVar "givenNames") (EListLit (EVar "out")))) (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True")) (ELit LUnit))) (DoExpr (EApp (EVar "Some") (EVar "out"))))) (arm PWild () (EVar "None")))))) (EMatch (EVar "e") (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "map") (EVar "standing")) (EApp (EApp (EVar "keptRoutes") (EVar "name")) (EVar "routes")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "kept")) (EApp (EApp (EVar "CVar") (EVar "name")) (EVar "AGlobal")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "kept")))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EBlock (DoLet false false (PVar "dispatch") (EApp (EVar "standing") (EFieldAccess (EVar "ev") "meDispatch"))) (DoLet false false (PVar "settled") (EBinOp "&&" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EApp (EVar "not") (EApp (EVar "isGivenRooted") (EVar "dispatch"))))) (DoExpr (EApp (EApp (EVar "CMethod") (EVar "name")) (ERecordUpdate (EVar "ev") ((fa "meDispatch" (EVar "dispatch")) (fa "mePrereqs" (EIf (EVar "settled") (EListLit) (EApp (EApp (EMethodRef "map") (EVar "standing")) (EFieldAccess (EVar "ev") "mePrereqs")))) (fa "meContext" (EApp (EApp (EMethodRef "map") (EVar "standing")) (EFieldAccess (EVar "ev") "meContext"))))))))) (arm (PCon "CVar" (PVar "x") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "scope")))))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "failed")) (EVar "True"))) (DoExpr (EVar "e")))) (arm PWild () (EVar "e")))))
(DTypeSig true "substituteRoute" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Route"))) (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "substituteRoute" ((PVar "stands")) (ELetGroup ((lgb "standing" (clause ((PCon "RDict" (PVar "d"))) (EApp (EVar "Some") (EApp (EApp (EVar "optionOr") (EApp (EVar "RDict") (EVar "d"))) (EApp (EVar "stands") (EVar "d"))))) (clause ((PCon "RDictFwd" (PVar "d"))) (EMatch (EApp (EVar "stands") (EVar "d")) (arm (PCon "Some" (PCon "RDict" (PVar "outer"))) () (EApp (EVar "Some") (EApp (EVar "RDictFwd") (EVar "outer")))) (arm (PCon "Some" (PVar "out")) () (EApp (EVar "Some") (EVar "out"))) (arm (PCon "None") () (EApp (EVar "Some") (EApp (EVar "RDictFwd") (EVar "d")))))) (clause ((PCon "RProj" (PVar "root") (PVar "path"))) (EApp (EApp (EVar "projected") (EVar "root")) (EVar "path"))) (clause ((PVar "r")) (EApp (EVar "Some") (EVar "r"))))) (EApp (EVar "rewriteRoute") (EVar "standing"))))
(DTypeSig false "projected" (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Route")))))
(DFunDef false "projected" ((PVar "route") (PList)) (EApp (EVar "Some") (EVar "route")))
(DFunDef false "projected" ((PCon "RKey" PWild PWild (PVar "reqs") (PVar "supers")) (PCons (PVar "i") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "i")) (EBinOp "++" (EVar "supers") (EVar "reqs")))) (ELam ((PVar "next")) (EApp (EApp (EVar "projected") (EVar "next")) (EVar "path")))))
(DFunDef false "projected" ((PVar "route") (PVar "path")) (EApp (EVar "Some") (EApp (EApp (EVar "RProj") (EVar "route")) (EVar "path"))))
(DTypeSig true "closedKey" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "closedKey" ((PVar "route0")) (ELetGroup ((lgb "written" (clause () (EApp (EVar "routesWritten") (ELit LUnit)))) (lgb "go" (clause ((PAs "route" (PCon "RKey" PWild (PVar "word") (PList) (PVar "supers")))) (EMatch (EApp (EApp (EVar "writtenNumber") (EVar "written")) (EVar "route")) (arm (PCon "Some" (PVar "number")) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "^")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "number")))) (ELit (LString ""))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "go")) (EVar "supers"))) (ELam ((PVar "keys")) (ELet false PWild (EApp (EApp (EVar "noteWritten") (EVar "written")) (EVar "route")) (EApp (EVar "Some") (EBinOp "++" (EApp (EVar "lenKey") (EVar "word")) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "lenKey")) (EVar "keys"))))))))))) (clause (PWild) (EVar "None")))) (EApp (EVar "go") (EVar "route0"))))
(DTypeSig false "asLambda" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "asLambda" ((PAs "e" (PCon "CLetGroup" (PList (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PVar "pats") (PVar "guarded"))) PWild PWild)) (PVar "rest")))) (EBlock (DoLet false false (PVar "body") (EApp (EVar "skipOtherwise") (EVar "guarded"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "simpleComponent")) (EVar "pats")) (EBinOp "==" (EApp (EVar "leadingDictParams") (EVar "pats")) (ELit (LInt 0)))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "pats")))) (EApp (EVar "not") (EApp (EApp (EVar "isCalled") (EVar "name")) (EVar "rest")))) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EApp (EVar "freeNames") (EListLit)) (EVar "body"))))) (EApp (EVar "not") (EApp (EVar "readsFallthrough") (EVar "body")))) (EApp (EApp (EVar "optionOr") (EVar "e")) (EApp (EApp (EApp (EVar "placeOnce") (EVar "name")) (EApp (EApp (EVar "CLam") (EVar "pats")) (EVar "body"))) (EVar "rest"))) (EVar "e")))))
(DFunDef false "asLambda" ((PVar "e")) (EVar "e"))
(DTypeSig false "isCalled" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool"))))
(DFunDef false "isCalled" ((PVar "name") (PVar "e")) (EApp (EApp (EApp (EVar "foldExpr") (ELam ((PVar "acc") (PVar "n")) (EBinOp "||" (EVar "acc") (EMatch (EVar "n") (arm (PCon "CApp" (PCon "CVar" (PVar "x") PWild) PWild PWild) () (EBinOp "==" (EVar "x") (EVar "name"))) (arm PWild () (EVar "False")))))) (EVar "False")) (EVar "e")))
