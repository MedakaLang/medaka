# META
source_lines=274
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-param-clump: four or more parameters that travel together through four or more functions of a file. Name the concept they form and pass it as a record.

import frontend.ast.{Loc(..), Ty(..), Pat(..), Expr(..), Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{joinWith}
import tools.printer_types.{ppTy}
import hash_map.{HashMap, fromListWith, get, getOr}
import list.{head, indexed, partition, sortOn, take, transpose, unique, zip}
import map as M
import set as S
import string.{stripPrefix}
import tools.lint_core.{
  Category(..), FileFacts(..), Finding(..), Fixability(..), Ratchet(..), Rule,
  RuleMeta(..), Scope(..), StdlibIndex, factDeclLocs, mkRule, noFix
}
import tools.lint_shared.{
  appSpineOf, declHeadHits, isEVarNamed, ruleNameParamClump
}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameParamClump,
      summary =
        "four or more parameters travel together through four or more functions of the file. Name the concept they form and pass it as a record",
      doc =
        "Four or more parameters that appear together in the signatures of at least four functions. Each of those functions spells them all out, and a new one has to be added everywhere. Put them in a record and pass the record. If they describe more than one thing, make a small record for each.\n\nParameters are matched by name and type, in any order. They are not counted when the functions call each other with changed values, as a loop does with a position or a total. Each group is reported once, at the signature of its first function.\n\nBefore:\n  open : String -> Int -> String -> String -> String\n  open host port user key = \"open \\{host}:\\{port} \\{user} \\{key}\"\n\n  send : String -> Int -> String -> String -> String -> String\n  send host port user key body = \"\\{host}:\\{port} \\{user} \\{key} \\{body}\"\n\n  ping : String -> Int -> String -> String -> Int -> String\n  ping host port user key n = \"\\{host}:\\{port} \\{user} \\{key} \\{n}\"\n\n  close : String -> Int -> String -> String -> String\n  close host port user key = \"close \\{host}:\\{port} \\{user} \\{key}\"\n\n  main =\n    println (open \"a.org\" 80 \"ada\" \"k1\")\n    println (send \"a.org\" 80 \"ada\" \"k1\" \"hi\")\n    println (ping \"a.org\" 80 \"ada\" \"k1\" 3)\n    println (close \"a.org\" 80 \"ada\" \"k1\")\nAfter:\n  data Link = Link { host : String, port : Int, user : String, key : String }\n\n  place : Link -> String\n  place link = \"\\{link.host}:\\{link.port} \\{link.user} \\{link.key}\"\n\n  open : Link -> String\n  open link = \"open \\{place link}\"\n\n  send : Link -> String -> String\n  send link body = \"\\{place link} \\{body}\"\n\n  ping : Link -> Int -> String\n  ping link n = \"\\{place link} \\{n}\"\n\n  close : Link -> String\n  close link = \"close \\{place link}\"\n\n  main =\n    let link = Link { host = \"a.org\", port = 80, user = \"ada\", key = \"k1\" }\n    println (open link)\n    println (send link \"hi\")\n    println (ping link 3)\n    println (close link)",
      category = Complexity,
      scope = Universal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleParamClump
    None

minParams : Int
minParams = 4

minFunctions : Int
minFunctions = 4

-- A parameter: its name without a leading underscore, and its declared type,
-- first as parsed and then printed, since `Ty` has no `Eq`.
type Param t = (String, t)

-- A signed top-level function.  `cSlots` is its parameters by position, `None`
-- for one that does not count; `cClauses` is its clauses in no fixed order.
data Carrier p = Carrier {
  cName : String,
  cSite : Option Loc,
  cSlots : List (Option p),
  cClauses : List Decl,
}

ruleParamClump : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleParamClump _ _ facts _ _ =
  let decls = factDeclLocs facts
  -- Comparing by name alone first leaves few files with a type to print.
  let named = shared fst (carriersOf minParams decls)
  let typed = shared identity (map printTypes named)
  if isEmpty typed then
    []
  else
    let wanted = S.fromList (flatMap (map fst << params) typed)
    let holdsWanted (name, _) = S.has name wanted
    let everyone =
      map (printTypes << keepSlots holdsWanted) (carriersOf 1 decls)
    let carriers =
      indexed (shared identity (map (keepSlots (travels everyone)) typed))
    map
      (clumpFinding carriers)
      (sortOn (S.getMin << snd) (clumps (holders carriers)))

-- ── the functions and their parameters ──────────────────────────────────────

-- Every signed top-level function of at least `least` parameters.
carriersOf : Int -> List (Decl, Option Loc) -> List (Carrier (Param Ty))
carriersOf least decls =
  let signed =
    filter ((_, tys, _) => length tys >= least) (flatMap signatureOf decls)
  if isEmpty signed then
    []
  else
    map (carrierOf (fromListWith (++) (flatMap clauseOf decls))) signed

signatureOf : (Decl, Option Loc) -> List (String, List Ty, Option Loc)
signatureOf (DAttrib _ d, loc) = signatureOf (d, loc)
signatureOf (DTypeSig _ name ty _, loc) = [(name, paramTypes ty, loc)]
signatureOf _ = []

paramTypes : Ty -> List Ty
paramTypes (TyConstrained _ t) = paramTypes t
paramTypes (TyFun (TyNamed _ a _) b) = a :: paramTypes b
paramTypes (TyFun a b) = a :: paramTypes b
paramTypes (TyCon {} | TyVar _ | TyApp _ _ | TyTuple _ | TyEffect _ _ _ | TyNamed _ _ _ | TyQual _ _ _ | TyRow _ _ _ | TyAuth _ _) =
  []

clauseOf : (Decl, Option Loc) -> List (String, List Decl)
clauseOf (DAttrib _ d, loc) = clauseOf (d, loc)
clauseOf (DFunDef vis name pats body loc id, _) =
  [(name, [DFunDef vis name pats body loc id])]
clauseOf _ = []

clausePats : Decl -> List Pat
clausePats (DFunDef _ _ pats _ _ _) = pats
clausePats _ = []

carrierOf : HashMap String (List Decl) ->
  (String, List Ty, Option Loc) ->
  Carrier (Param Ty)
carrierOf clauses (name, tys, site) =
  let own = getOr [] name clauses
  Carrier {
    cName = name,
    cSite = site,
    cSlots = map slotOf (zip (transpose (map clausePats own)) tys),
    cClauses = own,
  }

-- The patterns of one position, one per clause.  A clause that ignores or
-- destructures the parameter says nothing about its name.
slotOf : (List Pat, Ty) -> Option (Param Ty)
slotOf (pats, ty) = match unique (flatMap boundName pats)
  [name] => Some (name, ty)
  _ => None

boundName : Pat -> List String
boundName (PVar n _ _) = [bareName n]
boundName (PAs n _ _ _) = [bareName n]
boundName (PAnn p _) = boundName p
boundName _ = []

bareName : String -> String
bareName n = optionOr n (stripPrefix "_" n)

printTypes : Carrier (Param Ty) -> Carrier (Param String)
printTypes c = Carrier {
  cName = c.cName,
  cSite = c.cSite,
  cSlots = map (map ((name, ty) => (name, ppTy ty))) c.cSlots,
  cClauses = c.cClauses,
}

-- ── narrowing ───────────────────────────────────────────────────────────────

-- The carriers that can belong to a clump: parameters whose key fewer than
-- `minFunctions` carriers hold are dropped, then carriers left with fewer than
-- `minParams`.  Empty when too few carriers remain.
shared : (Eq k, Hashable k) => (p -> k) -> List (Carrier p) -> List (Carrier p)
shared key cs =
  let counts =
    fromListWith (+) (flatMap (c => map (p => (key p, 1)) (params c)) cs)
  let common p = getOr 0 (key p) counts >= minFunctions
  let kept =
    filter (c => length (params c) >= minParams) (map (keepSlots common) cs)
  if length kept >= minFunctions then kept else []

keepSlots : (p -> Bool) -> Carrier p -> Carrier p
keepSlots keep c =
  { c | cSlots = map (slot => andThen slot (keepIf keep)) c.cSlots }

keepIf : (p -> Bool) -> p -> Option p
keepIf keep p = if keep p then Some p else None

params : Carrier p -> List p
params c = flatMap toList c.cSlots

-- Whether a parameter is handed on unchanged in at least two thirds of the
-- calls between functions of `cs` that both declare it.  Each such call scores 1 when
-- the argument is the caller's own parameter and -2 when it is anything else.
travels : List (Carrier (Param String)) -> Param String -> Bool
travels cs =
  let byName = fromListWith const (map (c => (c.cName, c)) cs)
  let scores = fromListWith (+) (flatMap (handoffs byName) cs)
  p => getOr 0 p scores >= 0

handoffs : HashMap String (Carrier (Param String)) ->
  Carrier (Param String) ->
  List (Param String, Int)
handoffs byName caller =
  let own = params caller
  let scoreCall (callee, args) = match get callee byName
    None => []
    Some c => flatMap (scoreArg own) (zip c.cSlots args)
  flatMap scoreCall (flatMap (declHeadHits namedCall) caller.cClauses)

scoreArg : List (Param String) ->
  (Option (Param String), Expr) ->
  List (Param String, Int)
scoreArg own (Some p, arg)
  | elem p own = [(p, if isEVarNamed (fst p) arg then 1 else -2)]
scoreArg _ _ = []

-- A call of a named function with its arguments, which are searched in turn.
namedCall : Expr -> Option ((String, List Expr), List Expr)
namedCall e = match appSpineOf e
  (EVar name, arg :: rest) => Some ((name, arg :: rest), arg :: rest)
  _ => None

-- ── choosing the clumps ─────────────────────────────────────────────────────

-- Each parameter with the positions of the carriers that hold it, in parameter
-- order, which settles ties.
holders : List (Int, Carrier (Param String)) -> List (Param String, S.Set Int)
holders carriers =
  M.entries
    (M.fromListWith
      S.union
      (flatMap ((i, c) => map (p => (p, S.singleton i)) (params c)) carriers))

-- A clump: its parameters and the positions of its carriers.
type Clump = (List (Param String), S.Set Int)

-- The clumps, largest first.  A clump takes its carriers and its parameters out
-- of the search for the next one.
clumps : List (Param String, S.Set Int) -> List Clump
clumps held =
  let groups =
    sortOn
      (g => negate (S.size g))
      (filter (g => S.size g >= minFunctions) (map snd held))
  let members = widest minParams (S.unions groups) groups S.empty
  if isEmpty members then
    []
  else
    let (common, others) = partition ((_, g) => S.isSubsetOf members g) held
    (map fst common, members)
      :: clumps (map ((p, g) => (p, S.difference g members)) others)

-- The largest intersection of `need` of the groups with `common`, when it beats
-- `best`.  The groups come largest first, so the first that cannot beat `best`
-- ends the search.
widest : Int -> S.Set Int -> List (S.Set Int) -> S.Set Int -> S.Set Int
widest 0 common _ _ = common
widest _ _ [] best = best
widest need common (g :: rest) best
  | not (beats best g) = best
  | otherwise =
    let both = S.intersection common g
    let best2 =
      if beats best both then widest (need - 1) both rest best else best
    widest need common rest best2

beats : S.Set Int -> S.Set Int -> Bool
beats best g = S.size g >= minFunctions && S.size g > S.size best

-- ── the finding ─────────────────────────────────────────────────────────────

clumpFinding : List (Int, Carrier (Param String)) -> Clump -> Finding
clumpFinding carriers (common, members) =
  let functions = map snd (filter ((i, _) => S.has i members) carriers)
  let first = head functions
  let ordered = filter (p => elem p common) (option [] params first)
  Finding {
    rule = ruleNameParamClump,
    message =
      "parameters \{quoted (map fst ordered)} travel together through \{length functions} functions (\{quoted (take 3 (map (c => c.cName) functions))}, …). Name the one concept they form and pass it as a record; if they form several, use several small records",
    severity = SevWarning,
    loc = andThen first (c => c.cSite),
    fix = noFix,
  }

quoted : List String -> String
quoted names = joinWith ", " (map (n => "`\{n}`") names)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "ppTy" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromListWith" false) (mem "get" false) (mem "getOr" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "transpose" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "appSpineOf" false) (mem "declHeadHits" false) (mem "isEVarNamed" false) (mem "ruleNameParamClump" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameParamClump")) (fa "summary" (ELit (LString "four or more parameters travel together through four or more functions of the file. Name the concept they form and pass it as a record"))) (fa "doc" (ELit (LString "Four or more parameters that appear together in the signatures of at least four functions. Each of those functions spells them all out, and a new one has to be added everywhere. Put them in a record and pass the record. If they describe more than one thing, make a small record for each.\n\nParameters are matched by name and type, in any order. They are not counted when the functions call each other with changed values, as a loop does with a position or a total. Each group is reported once, at the signature of its first function.\n\nBefore:\n  open : String -> Int -> String -> String -> String\n  open host port user key = \"open \\{host}:\\{port} \\{user} \\{key}\"\n\n  send : String -> Int -> String -> String -> String -> String\n  send host port user key body = \"\\{host}:\\{port} \\{user} \\{key} \\{body}\"\n\n  ping : String -> Int -> String -> String -> Int -> String\n  ping host port user key n = \"\\{host}:\\{port} \\{user} \\{key} \\{n}\"\n\n  close : String -> Int -> String -> String -> String\n  close host port user key = \"close \\{host}:\\{port} \\{user} \\{key}\"\n\n  main =\n    println (open \"a.org\" 80 \"ada\" \"k1\")\n    println (send \"a.org\" 80 \"ada\" \"k1\" \"hi\")\n    println (ping \"a.org\" 80 \"ada\" \"k1\" 3)\n    println (close \"a.org\" 80 \"ada\" \"k1\")\nAfter:\n  data Link = Link { host : String, port : Int, user : String, key : String }\n\n  place : Link -> String\n  place link = \"\\{link.host}:\\{link.port} \\{link.user} \\{link.key}\"\n\n  open : Link -> String\n  open link = \"open \\{place link}\"\n\n  send : Link -> String -> String\n  send link body = \"\\{place link} \\{body}\"\n\n  ping : Link -> Int -> String\n  ping link n = \"\\{place link} \\{n}\"\n\n  close : Link -> String\n  close link = \"close \\{place link}\"\n\n  main =\n    let link = Link { host = \"a.org\", port = 80, user = \"ada\", key = \"k1\" }\n    println (open link)\n    println (send link \"hi\")\n    println (ping link 3)\n    println (close link)"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleParamClump")) (EVar "None")))
(DTypeSig false "minParams" (TyCon "Int"))
(DFunDef false "minParams" () (ELit (LInt 4)))
(DTypeSig false "minFunctions" (TyCon "Int"))
(DFunDef false "minFunctions" () (ELit (LInt 4)))
(DTypeAlias false "Param" ("t") (TyTuple (TyCon "String") (TyVar "t")))
(DData Private "Carrier" ("p") ((variant "Carrier" (ConNamed (field "cName" (TyCon "String")) (field "cSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "cSlots" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "p")))) (field "cClauses" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "ruleParamClump" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleParamClump" (PWild PWild (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "factDeclLocs") (EVar "facts"))) (DoLet false false (PVar "named") (EApp (EApp (EVar "shared") (EVar "fst")) (EApp (EApp (EVar "carriersOf") (EVar "minParams")) (EVar "decls")))) (DoLet false false (PVar "typed") (EApp (EApp (EVar "shared") (EVar "identity")) (EApp (EApp (EVar "map") (EVar "printTypes")) (EVar "named")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "typed")) (EListLit) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "S.fromList") (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EApp (EVar "map") (EVar "fst")) (EVar "params"))) (EVar "typed")))) (DoLet false true (PVar "holdsWanted") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "wanted")))) (DoLet false false (PVar "everyone") (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "printTypes") (EApp (EVar "keepSlots") (EVar "holdsWanted")))) (EApp (EApp (EVar "carriersOf") (ELit (LInt 1))) (EVar "decls")))) (DoLet false false (PVar "carriers") (EApp (EVar "indexed") (EApp (EApp (EVar "shared") (EVar "identity")) (EApp (EApp (EVar "map") (EApp (EVar "keepSlots") (EApp (EVar "travels") (EVar "everyone")))) (EVar "typed"))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "clumpFinding") (EVar "carriers"))) (EApp (EApp (EVar "sortOn") (EBinOp "<<" (EVar "S.getMin") (EVar "snd"))) (EApp (EVar "clumps") (EApp (EVar "holders") (EVar "carriers")))))))))))
(DTypeSig false "carriersOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty")))))))
(DFunDef false "carriersOf" ((PVar "least") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "tys") PWild)) (EBinOp ">=" (EApp (EVar "length") (EVar "tys")) (EVar "least")))) (EApp (EApp (EVar "flatMap") (EVar "signatureOf")) (EVar "decls")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "signed")) (EListLit) (EApp (EApp (EVar "map") (EApp (EVar "carrierOf") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "flatMap") (EVar "clauseOf")) (EVar "decls"))))) (EVar "signed"))))))
(DTypeSig false "signatureOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "signatureOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "signatureOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "signatureOf" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EApp (EVar "paramTypes") (EVar "ty")) (EVar "loc"))))
(DFunDef false "signatureOf" (PWild) (EListLit))
(DTypeSig false "paramTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "clauseOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "clauseOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "clauseOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "clauseOf" ((PTuple (PCon "DFunDef" (PVar "vis") (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id")) PWild)) (EListLit (ETuple (EVar "name") (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id"))))))
(DFunDef false "clauseOf" (PWild) (EListLit))
(DTypeSig false "clausePats" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePats" ((PCon "DFunDef" PWild PWild (PVar "pats") PWild PWild PWild)) (EVar "pats"))
(DFunDef false "clausePats" (PWild) (EListLit))
(DTypeSig false "carrierOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty"))))))
(DFunDef false "carrierOf" ((PVar "clauses") (PTuple (PVar "name") (PVar "tys") (PVar "site"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EVar "clauses"))) (DoExpr (ERecordCreate "Carrier" ((fa "cName" (EVar "name")) (fa "cSite" (EVar "site")) (fa "cSlots" (EApp (EApp (EVar "map") (EVar "slotOf")) (EApp (EApp (EVar "zip") (EApp (EVar "transpose") (EApp (EApp (EVar "map") (EVar "clausePats")) (EVar "own")))) (EVar "tys")))) (fa "cClauses" (EVar "own")))))))
(DTypeSig false "slotOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "Param") (TyCon "Ty")))))
(DFunDef false "slotOf" ((PTuple (PVar "pats") (PVar "ty"))) (EMatch (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (EVar "boundName")) (EVar "pats"))) (arm (PList (PVar "name")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "ty")))) (arm PWild () (EVar "None"))))
(DTypeSig false "boundName" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundName" ((PCon "PVar" (PVar "n") PWild PWild)) (EListLit (EApp (EVar "bareName") (EVar "n"))))
(DFunDef false "boundName" ((PCon "PAs" (PVar "n") PWild PWild PWild)) (EListLit (EApp (EVar "bareName") (EVar "n"))))
(DFunDef false "boundName" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "boundName") (EVar "p")))
(DFunDef false "boundName" (PWild) (EListLit))
(DTypeSig false "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "_"))) (EVar "n"))))
(DTypeSig false "printTypes" (TyFun (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty"))) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))))
(DFunDef false "printTypes" ((PVar "c")) (ERecordCreate "Carrier" ((fa "cName" (EFieldAccess (EVar "c") "cName")) (fa "cSite" (EFieldAccess (EVar "c") "cSite")) (fa "cSlots" (EApp (EApp (EVar "map") (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PVar "ty"))) (ETuple (EVar "name") (EApp (EVar "ppTy") (EVar "ty")))))) (EFieldAccess (EVar "c") "cSlots"))) (fa "cClauses" (EFieldAccess (EVar "c") "cClauses")))))
(DTypeSig false "shared" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "p") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyVar "p"))) (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyVar "p")))))))
(DFunDef false "shared" ((PVar "key") (PVar "cs")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "c")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "key") (EVar "p")) (ELit (LInt 1))))) (EApp (EVar "params") (EVar "c"))))) (EVar "cs")))) (DoLet false true (PVar "common") (ELam ((PVar "p")) (EBinOp ">=" (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EApp (EVar "key") (EVar "p"))) (EVar "counts")) (EVar "minFunctions")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "c")) (EBinOp ">=" (EApp (EVar "length") (EApp (EVar "params") (EVar "c"))) (EVar "minParams")))) (EApp (EApp (EVar "map") (EApp (EVar "keepSlots") (EVar "common"))) (EVar "cs")))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "length") (EVar "kept")) (EVar "minFunctions")) (EVar "kept") (EListLit)))))
(DTypeSig false "keepSlots" (TyFun (TyFun (TyVar "p") (TyCon "Bool")) (TyFun (TyApp (TyCon "Carrier") (TyVar "p")) (TyApp (TyCon "Carrier") (TyVar "p")))))
(DFunDef false "keepSlots" ((PVar "keep") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "cSlots" (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EVar "andThen") (EVar "slot")) (EApp (EVar "keepIf") (EVar "keep"))))) (EFieldAccess (EVar "c") "cSlots"))))))
(DTypeSig false "keepIf" (TyFun (TyFun (TyVar "p") (TyCon "Bool")) (TyFun (TyVar "p") (TyApp (TyCon "Option") (TyVar "p")))))
(DFunDef false "keepIf" ((PVar "keep") (PVar "p")) (EIf (EApp (EVar "keep") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))
(DTypeSig false "params" (TyFun (TyApp (TyCon "Carrier") (TyVar "p")) (TyApp (TyCon "List") (TyVar "p"))))
(DFunDef false "params" ((PVar "c")) (EApp (EApp (EVar "flatMap") (EVar "toList")) (EFieldAccess (EVar "c") "cSlots")))
(DTypeSig false "travels" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))) (TyFun (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "travels" ((PVar "cs")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EVar "fromListWith") (EVar "const")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (ETuple (EFieldAccess (EVar "c") "cName") (EVar "c")))) (EVar "cs")))) (DoLet false false (PVar "scores") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "flatMap") (EApp (EVar "handoffs") (EVar "byName"))) (EVar "cs")))) (DoExpr (ELam ((PVar "p")) (EBinOp ">=" (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EVar "p")) (EVar "scores")) (ELit (LInt 0)))))))
(DTypeSig false "handoffs" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))) (TyFun (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "handoffs" ((PVar "byName") (PVar "caller")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "params") (EVar "caller"))) (DoLet false true (PVar "scoreCall") (ELam ((PTuple (PVar "callee") (PVar "args"))) (EMatch (EApp (EApp (EVar "get") (EVar "callee")) (EVar "byName")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "scoreArg") (EVar "own"))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "c") "cSlots")) (EVar "args"))))))) (DoExpr (EApp (EApp (EVar "flatMap") (EVar "scoreCall")) (EApp (EApp (EVar "flatMap") (EApp (EVar "declHeadHits") (EVar "namedCall"))) (EFieldAccess (EVar "caller") "cClauses"))))))
(DTypeSig false "scoreArg" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Param") (TyCon "String"))) (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Param") (TyCon "String"))) (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "scoreArg" ((PVar "own") (PTuple (PCon "Some" (PVar "p")) (PVar "arg"))) (EIf (EApp (EApp (EVar "elem") (EVar "p")) (EVar "own")) (EListLit (ETuple (EVar "p") (EIf (EApp (EApp (EVar "isEVarNamed") (EApp (EVar "fst") (EVar "p"))) (EVar "arg")) (ELit (LInt 1)) (EUnOp "-" (ELit (LInt 2)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "scoreArg" (PWild PWild) (EListLit))
(DTypeSig false "namedCall" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "namedCall" ((PVar "e")) (EMatch (EApp (EVar "appSpineOf") (EVar "e")) (arm (PTuple (PCon "EVar" (PVar "name")) (PCons (PVar "arg") (PVar "rest"))) () (EApp (EVar "Some") (ETuple (ETuple (EVar "name") (EBinOp "::" (EVar "arg") (EVar "rest"))) (EBinOp "::" (EVar "arg") (EVar "rest"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "holders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "Int"))))))
(DFunDef false "holders" ((PVar "carriers")) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.fromListWith") (EVar "S.union")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "c"))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EVar "S.singleton") (EVar "i"))))) (EApp (EVar "params") (EVar "c"))))) (EVar "carriers")))))
(DTypeAlias false "Clump" () (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Param") (TyCon "String"))) (TyApp (TyCon "S.Set") (TyCon "Int"))))
(DTypeSig false "clumps" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "Int")))) (TyApp (TyCon "List") (TyCon "Clump"))))
(DFunDef false "clumps" ((PVar "held")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EVar "sortOn") (ELam ((PVar "g")) (EApp (EVar "negate") (EApp (EVar "S.size") (EVar "g"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "g")) (EBinOp ">=" (EApp (EVar "S.size") (EVar "g")) (EVar "minFunctions")))) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "held"))))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EApp (EVar "widest") (EVar "minParams")) (EApp (EVar "S.unions") (EVar "groups"))) (EVar "groups")) (EVar "S.empty"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "members")) (EListLit) (EBlock (DoLet false false (PTuple (PVar "common") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "g"))) (EApp (EApp (EVar "S.isSubsetOf") (EVar "members")) (EVar "g")))) (EVar "held"))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "common")) (EVar "members")) (EApp (EVar "clumps") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "p") (PVar "g"))) (ETuple (EVar "p") (EApp (EApp (EVar "S.difference") (EVar "g")) (EVar "members"))))) (EVar "others"))))))))))
(DTypeSig false "widest" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "S.Set") (TyCon "Int"))) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyApp (TyCon "S.Set") (TyCon "Int")))))))
(DFunDef false "widest" ((PLit (LInt 0)) (PVar "common") PWild PWild) (EVar "common"))
(DFunDef false "widest" (PWild PWild (PList) (PVar "best")) (EVar "best"))
(DFunDef false "widest" ((PVar "need") (PVar "common") (PCons (PVar "g") (PVar "rest")) (PVar "best")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "beats") (EVar "best")) (EVar "g"))) (EVar "best") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "both") (EApp (EApp (EVar "S.intersection") (EVar "common")) (EVar "g"))) (DoLet false false (PVar "best2") (EIf (EApp (EApp (EVar "beats") (EVar "best")) (EVar "both")) (EApp (EApp (EApp (EApp (EVar "widest") (EBinOp "-" (EVar "need") (ELit (LInt 1)))) (EVar "both")) (EVar "rest")) (EVar "best")) (EVar "best"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "widest") (EVar "need")) (EVar "common")) (EVar "rest")) (EVar "best2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "beats" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "beats" ((PVar "best") (PVar "g")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "S.size") (EVar "g")) (EVar "minFunctions")) (EBinOp ">" (EApp (EVar "S.size") (EVar "g")) (EApp (EVar "S.size") (EVar "best")))))
(DTypeSig false "clumpFinding" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))))) (TyFun (TyCon "Clump") (TyCon "Finding"))))
(DFunDef false "clumpFinding" ((PVar "carriers") (PTuple (PVar "common") (PVar "members"))) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "i") PWild)) (EApp (EApp (EVar "S.has") (EVar "i")) (EVar "members")))) (EVar "carriers")))) (DoLet false false (PVar "first") (EApp (EVar "head") (EVar "functions"))) (DoLet false false (PVar "ordered") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EApp (EVar "elem") (EVar "p")) (EVar "common")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "params")) (EVar "first")))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameParamClump")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "parameters ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "ordered"))))) (ELit (LString " travel together through "))) (EApp (EVar "$core.display") (EApp (EVar "length") (EVar "functions")))) (ELit (LString " functions ("))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cName"))) (EVar "functions")))))) (ELit (LString ", …). Name the one concept they form and pass it as a record; if they form several, use several small records")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EApp (EVar "andThen") (EVar "first")) (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cSite")))) (fa "fix" (EVar "noFix")))))))
(DTypeSig false "quoted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quoted" ((PVar "names")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Ty" true) (mem "Pat" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "ppTy" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "fromListWith" false) (mem "get" false) (mem "getOr" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "partition" false) (mem "sortOn" false) (mem "take" false) (mem "transpose" false) (mem "unique" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "stripPrefix" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factDeclLocs" false) (mem "mkRule" false) (mem "noFix" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "appSpineOf" false) (mem "declHeadHits" false) (mem "isEVarNamed" false) (mem "ruleNameParamClump" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameParamClump")) (fa "summary" (ELit (LString "four or more parameters travel together through four or more functions of the file. Name the concept they form and pass it as a record"))) (fa "doc" (ELit (LString "Four or more parameters that appear together in the signatures of at least four functions. Each of those functions spells them all out, and a new one has to be added everywhere. Put them in a record and pass the record. If they describe more than one thing, make a small record for each.\n\nParameters are matched by name and type, in any order. They are not counted when the functions call each other with changed values, as a loop does with a position or a total. Each group is reported once, at the signature of its first function.\n\nBefore:\n  open : String -> Int -> String -> String -> String\n  open host port user key = \"open \\{host}:\\{port} \\{user} \\{key}\"\n\n  send : String -> Int -> String -> String -> String -> String\n  send host port user key body = \"\\{host}:\\{port} \\{user} \\{key} \\{body}\"\n\n  ping : String -> Int -> String -> String -> Int -> String\n  ping host port user key n = \"\\{host}:\\{port} \\{user} \\{key} \\{n}\"\n\n  close : String -> Int -> String -> String -> String\n  close host port user key = \"close \\{host}:\\{port} \\{user} \\{key}\"\n\n  main =\n    println (open \"a.org\" 80 \"ada\" \"k1\")\n    println (send \"a.org\" 80 \"ada\" \"k1\" \"hi\")\n    println (ping \"a.org\" 80 \"ada\" \"k1\" 3)\n    println (close \"a.org\" 80 \"ada\" \"k1\")\nAfter:\n  data Link = Link { host : String, port : Int, user : String, key : String }\n\n  place : Link -> String\n  place link = \"\\{link.host}:\\{link.port} \\{link.user} \\{link.key}\"\n\n  open : Link -> String\n  open link = \"open \\{place link}\"\n\n  send : Link -> String -> String\n  send link body = \"\\{place link} \\{body}\"\n\n  ping : Link -> Int -> String\n  ping link n = \"\\{place link} \\{n}\"\n\n  close : Link -> String\n  close link = \"close \\{place link}\"\n\n  main =\n    let link = Link { host = \"a.org\", port = 80, user = \"ada\", key = \"k1\" }\n    println (open link)\n    println (send link \"hi\")\n    println (ping link 3)\n    println (close link)"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleParamClump")) (EVar "None")))
(DTypeSig false "minParams" (TyCon "Int"))
(DFunDef false "minParams" () (ELit (LInt 4)))
(DTypeSig false "minFunctions" (TyCon "Int"))
(DFunDef false "minFunctions" () (ELit (LInt 4)))
(DTypeAlias false "Param" ("t") (TyTuple (TyCon "String") (TyVar "t")))
(DData Private "Carrier" ("p") ((variant "Carrier" (ConNamed (field "cName" (TyCon "String")) (field "cSite" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "cSlots" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "p")))) (field "cClauses" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeSig false "ruleParamClump" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleParamClump" (PWild PWild (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "factDeclLocs") (EVar "facts"))) (DoLet false false (PVar "named") (EApp (EApp (EDictApp "shared") (EVar "fst")) (EApp (EApp (EVar "carriersOf") (EVar "minParams")) (EVar "decls")))) (DoLet false false (PVar "typed") (EApp (EApp (EDictApp "shared") (EVar "identity")) (EApp (EApp (EMethodRef "map") (EVar "printTypes")) (EVar "named")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "typed")) (EListLit) (EBlock (DoLet false false (PVar "wanted") (EApp (EVar "S.fromList") (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "fst")) (EVar "params"))) (EVar "typed")))) (DoLet false true (PVar "holdsWanted") (ELam ((PTuple (PVar "name") PWild)) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "wanted")))) (DoLet false false (PVar "everyone") (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "printTypes") (EApp (EVar "keepSlots") (EVar "holdsWanted")))) (EApp (EApp (EVar "carriersOf") (ELit (LInt 1))) (EVar "decls")))) (DoLet false false (PVar "carriers") (EApp (EVar "indexed") (EApp (EApp (EDictApp "shared") (EVar "identity")) (EApp (EApp (EMethodRef "map") (EApp (EVar "keepSlots") (EApp (EVar "travels") (EVar "everyone")))) (EVar "typed"))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "clumpFinding") (EVar "carriers"))) (EApp (EApp (EVar "sortOn") (EBinOp "<<" (EVar "S.getMin") (EVar "snd"))) (EApp (EVar "clumps") (EApp (EVar "holders") (EVar "carriers")))))))))))
(DTypeSig false "carriersOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty")))))))
(DFunDef false "carriersOf" ((PVar "least") (PVar "decls")) (EBlock (DoLet false false (PVar "signed") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "tys") PWild)) (EBinOp ">=" (EApp (EMethodRef "length") (EVar "tys")) (EVar "least")))) (EApp (EApp (EDictApp "flatMap") (EVar "signatureOf")) (EVar "decls")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "signed")) (EListLit) (EApp (EApp (EMethodRef "map") (EApp (EVar "carrierOf") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EDictApp "flatMap") (EVar "clauseOf")) (EVar "decls"))))) (EVar "signed"))))))
(DTypeSig false "signatureOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "signatureOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "signatureOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "signatureOf" ((PTuple (PCon "DTypeSig" PWild (PVar "name") (PVar "ty") PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EApp (EVar "paramTypes") (EVar "ty")) (EVar "loc"))))
(DFunDef false "signatureOf" (PWild) (EListLit))
(DTypeSig false "paramTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyFun" (PCon "TyNamed" PWild (PVar "a") PWild) (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" ((POr (PRec "TyCon" () false) (PCon "TyVar" PWild) (PCon "TyApp" PWild PWild) (PCon "TyTuple" PWild) (PCon "TyEffect" PWild PWild PWild) (PCon "TyNamed" PWild PWild PWild) (PCon "TyQual" PWild PWild PWild) (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild))) (EListLit))
(DTypeSig false "clauseOf" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "clauseOf" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "clauseOf") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "clauseOf" ((PTuple (PCon "DFunDef" (PVar "vis") (PVar "name") (PVar "pats") (PVar "body") (PVar "loc") (PVar "id")) PWild)) (EListLit (ETuple (EVar "name") (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "vis")) (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "loc")) (EVar "id"))))))
(DFunDef false "clauseOf" (PWild) (EListLit))
(DTypeSig false "clausePats" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "Pat"))))
(DFunDef false "clausePats" ((PCon "DFunDef" PWild PWild (PVar "pats") PWild PWild PWild)) (EVar "pats"))
(DFunDef false "clausePats" (PWild) (EListLit))
(DTypeSig false "carrierOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Ty")) (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty"))))))
(DFunDef false "carrierOf" ((PVar "clauses") (PTuple (PVar "name") (PVar "tys") (PVar "site"))) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "getOr") (EListLit)) (EVar "name")) (EVar "clauses"))) (DoExpr (ERecordCreate "Carrier" ((fa "cName" (EVar "name")) (fa "cSite" (EVar "site")) (fa "cSlots" (EApp (EApp (EMethodRef "map") (EVar "slotOf")) (EApp (EApp (EVar "zip") (EApp (EVar "transpose") (EApp (EApp (EMethodRef "map") (EVar "clausePats")) (EVar "own")))) (EVar "tys")))) (fa "cClauses" (EVar "own")))))))
(DTypeSig false "slotOf" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Ty")) (TyApp (TyCon "Option") (TyApp (TyCon "Param") (TyCon "Ty")))))
(DFunDef false "slotOf" ((PTuple (PVar "pats") (PVar "ty"))) (EMatch (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (EVar "boundName")) (EVar "pats"))) (arm (PList (PVar "name")) () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "ty")))) (arm PWild () (EVar "None"))))
(DTypeSig false "boundName" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "boundName" ((PCon "PVar" (PVar "n") PWild PWild)) (EListLit (EApp (EVar "bareName") (EVar "n"))))
(DFunDef false "boundName" ((PCon "PAs" (PVar "n") PWild PWild PWild)) (EListLit (EApp (EVar "bareName") (EVar "n"))))
(DFunDef false "boundName" ((PCon "PAnn" (PVar "p") PWild)) (EApp (EVar "boundName") (EVar "p")))
(DFunDef false "boundName" (PWild) (EListLit))
(DTypeSig false "bareName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "bareName" ((PVar "n")) (EApp (EApp (EVar "optionOr") (EVar "n")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "_"))) (EVar "n"))))
(DTypeSig false "printTypes" (TyFun (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "Ty"))) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))))
(DFunDef false "printTypes" ((PVar "c")) (ERecordCreate "Carrier" ((fa "cName" (EFieldAccess (EVar "c") "cName")) (fa "cSite" (EFieldAccess (EVar "c") "cSite")) (fa "cSlots" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PVar "ty"))) (ETuple (EVar "name") (EApp (EVar "ppTy") (EVar "ty")))))) (EFieldAccess (EVar "c") "cSlots"))) (fa "cClauses" (EFieldAccess (EVar "c") "cClauses")))))
(DTypeSig false "shared" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "p") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyVar "p"))) (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyVar "p")))))))
(DFunDef false "shared" ((PVar "key") (PVar "cs")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "c")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "key") (EVar "p")) (ELit (LInt 1))))) (EApp (EVar "params") (EVar "c"))))) (EVar "cs")))) (DoLet false true (PVar "common") (ELam ((PVar "p")) (EBinOp ">=" (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EApp (EVar "key") (EVar "p"))) (EVar "counts")) (EVar "minFunctions")))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "c")) (EBinOp ">=" (EApp (EMethodRef "length") (EApp (EVar "params") (EVar "c"))) (EVar "minParams")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "keepSlots") (EVar "common"))) (EVar "cs")))) (DoExpr (EIf (EBinOp ">=" (EApp (EMethodRef "length") (EVar "kept")) (EVar "minFunctions")) (EVar "kept") (EListLit)))))
(DTypeSig false "keepSlots" (TyFun (TyFun (TyVar "p") (TyCon "Bool")) (TyFun (TyApp (TyCon "Carrier") (TyVar "p")) (TyApp (TyCon "Carrier") (TyVar "p")))))
(DFunDef false "keepSlots" ((PVar "keep") (PVar "c")) (ERecordUpdate (EVar "c") ((fa "cSlots" (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EMethodRef "andThen") (EVar "slot")) (EApp (EVar "keepIf") (EVar "keep"))))) (EFieldAccess (EVar "c") "cSlots"))))))
(DTypeSig false "keepIf" (TyFun (TyFun (TyVar "p") (TyCon "Bool")) (TyFun (TyVar "p") (TyApp (TyCon "Option") (TyVar "p")))))
(DFunDef false "keepIf" ((PVar "keep") (PVar "p")) (EIf (EApp (EVar "keep") (EVar "p")) (EApp (EVar "Some") (EVar "p")) (EVar "None")))
(DTypeSig false "params" (TyFun (TyApp (TyCon "Carrier") (TyVar "p")) (TyApp (TyCon "List") (TyVar "p"))))
(DFunDef false "params" ((PVar "c")) (EApp (EApp (EDictApp "flatMap") (EMethodRef "toList")) (EFieldAccess (EVar "c") "cSlots")))
(DTypeSig false "travels" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))) (TyFun (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "travels" ((PVar "cs")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EVar "fromListWith") (EVar "const")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (ETuple (EFieldAccess (EVar "c") "cName") (EVar "c")))) (EVar "cs")))) (DoLet false false (PVar "scores") (EApp (EApp (EVar "fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "handoffs") (EVar "byName"))) (EVar "cs")))) (DoExpr (ELam ((PVar "p")) (EBinOp ">=" (EApp (EApp (EApp (EVar "getOr") (ELit (LInt 0))) (EVar "p")) (EVar "scores")) (ELit (LInt 0)))))))
(DTypeSig false "handoffs" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String")))) (TyFun (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "handoffs" ((PVar "byName") (PVar "caller")) (EBlock (DoLet false false (PVar "own") (EApp (EVar "params") (EVar "caller"))) (DoLet false true (PVar "scoreCall") (ELam ((PTuple (PVar "callee") (PVar "args"))) (EMatch (EApp (EApp (EVar "get") (EVar "callee")) (EVar "byName")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "scoreArg") (EVar "own"))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "c") "cSlots")) (EVar "args"))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EVar "scoreCall")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declHeadHits") (EVar "namedCall"))) (EFieldAccess (EVar "caller") "cClauses"))))))
(DTypeSig false "scoreArg" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Param") (TyCon "String"))) (TyFun (TyTuple (TyApp (TyCon "Option") (TyApp (TyCon "Param") (TyCon "String"))) (TyCon "Expr")) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyCon "Int"))))))
(DFunDef false "scoreArg" ((PVar "own") (PTuple (PCon "Some" (PVar "p")) (PVar "arg"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "p")) (EVar "own")) (EListLit (ETuple (EVar "p") (EIf (EApp (EApp (EVar "isEVarNamed") (EApp (EVar "fst") (EVar "p"))) (EVar "arg")) (ELit (LInt 1)) (EUnOp "-" (ELit (LInt 2)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "scoreArg" (PWild PWild) (EListLit))
(DTypeSig false "namedCall" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Expr"))) (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "namedCall" ((PVar "e")) (EMatch (EApp (EVar "appSpineOf") (EVar "e")) (arm (PTuple (PCon "EVar" (PVar "name")) (PCons (PVar "arg") (PVar "rest"))) () (EApp (EVar "Some") (ETuple (ETuple (EVar "name") (EBinOp "::" (EVar "arg") (EVar "rest"))) (EBinOp "::" (EVar "arg") (EVar "rest"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "holders" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))))) (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "Int"))))))
(DFunDef false "holders" ((PVar "carriers")) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.fromListWith") (EVar "S.union")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "c"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EVar "p") (EApp (EVar "S.singleton") (EVar "i"))))) (EApp (EVar "params") (EVar "c"))))) (EVar "carriers")))))
(DTypeAlias false "Clump" () (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "Param") (TyCon "String"))) (TyApp (TyCon "S.Set") (TyCon "Int"))))
(DTypeSig false "clumps" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Param") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "Int")))) (TyApp (TyCon "List") (TyCon "Clump"))))
(DFunDef false "clumps" ((PVar "held")) (EBlock (DoLet false false (PVar "groups") (EApp (EApp (EVar "sortOn") (ELam ((PVar "g")) (EApp (EMethodRef "negate") (EApp (EVar "S.size") (EVar "g"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EBinOp ">=" (EApp (EVar "S.size") (EVar "g")) (EVar "minFunctions")))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "held"))))) (DoLet false false (PVar "members") (EApp (EApp (EApp (EApp (EVar "widest") (EVar "minParams")) (EApp (EVar "S.unions") (EVar "groups"))) (EVar "groups")) (EVar "S.empty"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "members")) (EListLit) (EBlock (DoLet false false (PTuple (PVar "common") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PTuple PWild (PVar "g"))) (EApp (EApp (EVar "S.isSubsetOf") (EVar "members")) (EVar "g")))) (EVar "held"))) (DoExpr (EBinOp "::" (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "common")) (EVar "members")) (EApp (EVar "clumps") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "p") (PVar "g"))) (ETuple (EVar "p") (EApp (EApp (EVar "S.difference") (EVar "g")) (EVar "members"))))) (EVar "others"))))))))))
(DTypeSig false "widest" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "S.Set") (TyCon "Int"))) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyApp (TyCon "S.Set") (TyCon "Int")))))))
(DFunDef false "widest" ((PLit (LInt 0)) (PVar "common") PWild PWild) (EVar "common"))
(DFunDef false "widest" (PWild PWild (PList) (PVar "best")) (EVar "best"))
(DFunDef false "widest" ((PVar "need") (PVar "common") (PCons (PVar "g") (PVar "rest")) (PVar "best")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "beats") (EVar "best")) (EVar "g"))) (EVar "best") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "both") (EApp (EApp (EVar "S.intersection") (EVar "common")) (EVar "g"))) (DoLet false false (PVar "best2") (EIf (EApp (EApp (EVar "beats") (EVar "best")) (EVar "both")) (EApp (EApp (EApp (EApp (EVar "widest") (EBinOp "-" (EVar "need") (ELit (LInt 1)))) (EVar "both")) (EVar "rest")) (EVar "best")) (EVar "best"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "widest") (EVar "need")) (EVar "common")) (EVar "rest")) (EVar "best2")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "beats" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "beats" ((PVar "best") (PVar "g")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "S.size") (EVar "g")) (EVar "minFunctions")) (EBinOp ">" (EApp (EVar "S.size") (EVar "g")) (EApp (EVar "S.size") (EVar "best")))))
(DTypeSig false "clumpFinding" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyApp (TyCon "Carrier") (TyApp (TyCon "Param") (TyCon "String"))))) (TyFun (TyCon "Clump") (TyCon "Finding"))))
(DFunDef false "clumpFinding" ((PVar "carriers") (PTuple (PVar "common") (PVar "members"))) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "i") PWild)) (EApp (EApp (EVar "S.has") (EVar "i")) (EVar "members")))) (EVar "carriers")))) (DoLet false false (PVar "first") (EApp (EVar "head") (EVar "functions"))) (DoLet false false (PVar "ordered") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EApp (EDictApp "elem") (EVar "p")) (EVar "common")))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "params")) (EVar "first")))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameParamClump")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "parameters ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "ordered"))))) (ELit (LString " travel together through "))) (EApp (EVar "$core.display") (EApp (EMethodRef "length") (EVar "functions")))) (ELit (LString " functions ("))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cName"))) (EVar "functions")))))) (ELit (LString ", …). Name the one concept they form and pass it as a record; if they form several, use several small records")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EApp (EMethodRef "andThen") (EVar "first")) (ELam ((PVar "c")) (EFieldAccess (EVar "c") "cSite")))) (fa "fix" (EVar "noFix")))))))
(DTypeSig false "quoted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quoted" ((PVar "names")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "`"))))) (EVar "names"))))
